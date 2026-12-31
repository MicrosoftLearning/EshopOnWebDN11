#requires -Version 7.4
param(
    [Parameter(Mandatory)][ValidateSet('Foundation', 'Web', 'Chat', 'DisableChat')][string] $Phase,
    [Parameter(Mandatory)][string] $ArtifactRoot,
    [Parameter(Mandatory)][string] $MetadataRoot
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true

function Get-RequiredEnvironment([string] $Name) {
    $value = [Environment]::GetEnvironmentVariable($Name)
    if ([string]::IsNullOrWhiteSpace($value)) { throw "Configure $Name." }
    return $value
}

function Deploy-Template([string] $Name, [hashtable] $Values) {
    $parameters = @{}
    foreach ($key in $Values.Keys) { $parameters[$key] = @{ value = $Values[$key] } }
    $path = Join-Path $MetadataRoot "$Name.parameters.json"
    @{ parameters = $parameters } | ConvertTo-Json -Depth 12 | Set-Content $path -Encoding utf8NoBOM
    return ((az deployment group create --name "eshop-$Name" --resource-group $resourceGroup `
        --template-file (Join-Path $ArtifactRoot "Bicep/chat-$Name.bicep") `
        --parameters "@$path" --query properties.outputs -o json | Out-String) | ConvertFrom-Json -AsHashtable)
}

function Wait-ForHealth([string] $Url) {
    for ($attempt = 1; $attempt -le 12; $attempt++) {
        try {
            $response = Invoke-WebRequest $Url -TimeoutSec 30 -SkipHttpErrorCheck
            if ($response.StatusCode -eq 200) { return }
            if ($response.StatusCode -notin 404, 502, 503) {
                throw "Health check for $Url failed: HTTP $($response.StatusCode)."
            }
            Write-Host "Waiting for $Url : HTTP $($response.StatusCode) ($attempt/12)."
        } catch [System.Net.Http.HttpRequestException], [System.OperationCanceledException] {
            Write-Host "Waiting for $Url : $($_.Exception.Message) ($attempt/12)."
        }
        if ($attempt -lt 12) { Start-Sleep -Seconds 10 }
    }
    throw "Health check for $Url did not succeed."
}

function Disable-Chat {
    az webapp config appsettings set --resource-group $resourceGroup --name $foundation.webAppName.value `
        --settings ShopChat__Enabled=false -o none
}

$resourceGroup = Get-RequiredEnvironment 'AZURE_RESOURCE_GROUP'
$sourceVersion = Get-RequiredEnvironment 'SOURCE_VERSION'
$manifest = Get-Content (Join-Path $ArtifactRoot 'manifest.json') -Raw | ConvertFrom-Json -AsHashtable
if ($manifest.sourceVersion -ne $sourceVersion) { throw 'Artifact does not match the current source revision.' }
New-Item $MetadataRoot -ItemType Directory -Force | Out-Null

if ($Phase -eq 'Foundation') {
    $apiClient = Get-RequiredEnvironment 'CHAT_API_CLIENT_ID'
    $parsed = [guid]::Empty
    if (-not [guid]::TryParse($apiClient, [ref] $parsed)) { throw 'CHAT_API_CLIENT_ID must be a GUID.' }
    $parameters = @{
        location = Get-RequiredEnvironment 'AZURE_LOCATION'
        runtimeStack = & (Join-Path $PSScriptRoot 'Get-AppServiceRuntime.ps1')
        chatIdentityName = Get-RequiredEnvironment 'CHAT_IDENTITY_NAME'
        chatApiClientId = $parsed.ToString()
        foundryLocation = Get-RequiredEnvironment 'FOUNDRY_LOCATION'
        foundryDeploymentName = Get-RequiredEnvironment 'FOUNDRY_DEPLOYMENT_NAME'
    }
    $outputs = Deploy-Template 'appservice-foundation' $parameters
    $outputs | ConvertTo-Json -Depth 12 | Set-Content (Join-Path $MetadataRoot 'foundation.json') -Encoding utf8NoBOM
    return
}

$foundation = Get-Content (Join-Path $MetadataRoot 'foundation.json') -Raw | ConvertFrom-Json -AsHashtable
if ($Phase -eq 'DisableChat') {
    Disable-Chat
    return
}

if ($Phase -eq 'Web') {
    $zip = Join-Path $ArtifactRoot 'Website/Web.zip'
    if ((Get-FileHash $zip -Algorithm SHA256).Hash.ToLowerInvariant() -ne $manifest.webZipSha256) {
        throw 'The Web package does not match the tested artifact.'
    }
    Disable-Chat
    az webapp deploy --resource-group $resourceGroup --name $foundation.webAppName.value `
        --src-path $zip --type zip --clean true --restart true
    Wait-ForHealth "$($foundation.webAppUrl.value)/health/live"
    Write-Host "Web URL: $($foundation.webAppUrl.value)"
    return
}

try {
    $zip = Join-Path $ArtifactRoot 'ChatApi.zip'
    if (-not $manifest.ContainsKey('chatZipSha256') -or
        (Get-FileHash $zip -Algorithm SHA256).Hash.ToLowerInvariant() -ne $manifest.chatZipSha256) {
        throw 'The ChatApi package does not match the tested artifact.'
    }
    az webapp deploy --resource-group $resourceGroup --name $foundation.chatAppName.value `
        --src-path $zip --type zip --clean true --restart true
    Wait-ForHealth "$($foundation.chatUrl.value)/health"
    $anonymous = Invoke-WebRequest "$($foundation.chatUrl.value)/chat" -Method Post `
        -ContentType application/json -Body '{}' -SkipHttpErrorCheck -TimeoutSec 30
    if ($anonymous.StatusCode -ne 401) {
        throw "ChatApi must reject anonymous inference; received HTTP $($anonymous.StatusCode)."
    }
    $apiClient = Get-RequiredEnvironment 'CHAT_API_CLIENT_ID'
    $parsed = [guid]::Empty
    if (-not [guid]::TryParse($apiClient, [ref] $parsed)) { throw 'CHAT_API_CLIENT_ID must be a GUID.' }
    $webParameters = @{
        webAppName = $foundation.webAppName.value
        chatUrl = $foundation.chatUrl.value
        chatApiClientId = $parsed.ToString()
        webIdentityClientId = $foundation.webIdentityClientId.value
    }
    if ($foundation.ContainsKey('observabilityEnabled')) {
        foreach ($key in 'observabilityEnabled', 'observabilityConnectionString', 'observabilityEnvironmentName', 'observabilitySourceVersion') {
            if (-not $foundation.ContainsKey($key)) { throw "Missing foundation output $key." }
        }
        $webParameters.enableObservability = $foundation.observabilityEnabled.value
        $webParameters.observabilityConnectionString = $foundation.observabilityConnectionString.value
        $webParameters.observabilityEnvironmentName = $foundation.observabilityEnvironmentName.value
        $webParameters.observabilitySourceVersion = $foundation.observabilitySourceVersion.value
    }
    Deploy-Template 'web-config' $webParameters | Out-Null
    az webapp restart --resource-group $resourceGroup --name $foundation.webAppName.value
    & (Join-Path $ArtifactRoot 'Scripts/Test-CourseDeployment.ps1') `
        -WebUrl $foundation.webAppUrl.value -ChatUrl $foundation.chatUrl.value
} catch {
    $failure = $_
    try { Disable-Chat }
    catch { throw "Chat release failed: $failure. Disabling chat also failed: $_" }
    throw $failure
}
