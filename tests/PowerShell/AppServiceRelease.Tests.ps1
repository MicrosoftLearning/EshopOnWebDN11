#requires -Version 7.4
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$root = Join-Path ([IO.Path]::GetTempPath()) "eshop-release-tests-$([guid]::NewGuid())"
$artifact = Join-Path $root 'Course'
$metadata = Join-Path $root 'Metadata'
$script = Join-Path $PSScriptRoot '../../scripts/Deploy-AppServiceRelease.ps1'
$azureCli = (Get-Command az -CommandType Application | Select-Object -First 1).Source
$global:ReleaseTestCalls = [Collections.Generic.List[string]]::new()
$global:ReleaseAnonymousStatus = 401
function global:az {
    $global:ReleaseTestCalls.Add(($args -join ' '))
    if ($args[0] -eq 'webapp' -and $args[1] -eq 'list-runtimes') { return '["dotnet:11"]' }
    if ($args[0] -eq 'deployment' -and $args -contains 'eshop-appservice-foundation') {
        return '{"webAppName":{"value":"web"},"webAppUrl":{"value":"https://web.example"},"webIdentityClientId":{"value":"22222222-2222-2222-2222-222222222222"},"chatAppName":{"value":"chat"},"chatUrl":{"value":"https://chat.example"}}'
    }
    if ($args[0] -eq 'deployment') { return '{}' }
}
function global:Invoke-WebRequest {
    param([string] $Uri)
    if ($Uri.EndsWith('/chat')) { return @{ StatusCode = $global:ReleaseAnonymousStatus } }
    return @{ StatusCode = 200 }
}
function Assert($Condition, [string] $Message) {
    if (-not $Condition) { throw $Message }
}
function Invoke-Phase([string] $Phase) {
    & $script -Phase $Phase -ArtifactRoot $artifact -MetadataRoot $metadata
}
try {
    New-Item (Join-Path $artifact 'Website'), (Join-Path $artifact 'Scripts'), $metadata -ItemType Directory -Force | Out-Null
    Set-Content (Join-Path $artifact 'Website/Web.zip') 'web'
    Set-Content (Join-Path $artifact 'ChatApi.zip') 'chat'
    $env:AZURE_RESOURCE_GROUP = 'lab'
    $env:AZURE_LOCATION = 'eastus'
    $env:FOUNDRY_LOCATION = 'eastus2'
    $env:FOUNDRY_DEPLOYMENT_NAME = 'gpt-5.4-mini'
    $env:CHAT_IDENTITY_NAME = 'chat-identity'
    $env:SOURCE_VERSION = 'a' * 40
    $env:CHAT_API_CLIENT_ID = '11111111-1111-1111-1111-111111111111'
    $manifest = @{
        sourceVersion = $env:SOURCE_VERSION
        webZipSha256 = (Get-FileHash (Join-Path $artifact 'Website/Web.zip') -Algorithm SHA256).Hash.ToLowerInvariant()
        chatZipSha256 = (Get-FileHash (Join-Path $artifact 'ChatApi.zip') -Algorithm SHA256).Hash.ToLowerInvariant()
    }
    $manifest | ConvertTo-Json | Set-Content (Join-Path $artifact 'manifest.json')
    Invoke-Phase Foundation
    $foundationParameters = (Get-Content (Join-Path $metadata 'appservice-foundation.parameters.json') -Raw |
        ConvertFrom-Json -AsHashtable).parameters
    Assert ($foundationParameters.foundryLocation.value -eq 'eastus2') 'Foundation must use the configured Foundry region.'
    Assert ($foundationParameters.foundryDeploymentName.value -eq 'gpt-5.4-mini') 'Foundation must use the configured deployment name.'
    Assert (-not $foundationParameters.ContainsKey('foundryEndpoint')) 'Foundation must not require a predeployed Foundry endpoint.'
    Assert (Test-Path (Join-Path $metadata 'foundation.json')) 'Foundation must publish metadata for later stages.'
    $global:ReleaseTestCalls.Clear()

    Invoke-Phase Web
    Assert ($global:ReleaseTestCalls.Count -eq 2) 'Web must disable chat and deploy once.'
    Assert ($global:ReleaseTestCalls[0] -match 'ShopChat__Enabled=false') 'Chat must be disabled before deploying Web.'
    Assert ($global:ReleaseTestCalls[1] -match '^webapp deploy .*--name web ') 'The Web artifact must be deployed.'
    $global:ReleaseTestCalls.Clear()
    $manifest.webZipSha256 = 'invalid'
    $manifest | ConvertTo-Json | Set-Content (Join-Path $artifact 'manifest.json')
    try { Invoke-Phase Web; throw 'Expected an invalid Web artifact to fail.' }
    catch { if ($_ -notmatch 'does not match the tested artifact') { throw } }
    Assert ($global:ReleaseTestCalls.Count -eq 0) 'A mismatched Web artifact must not be deployed.'

    Set-Content (Join-Path $artifact 'Scripts/Test-CourseDeployment.ps1') 'param($WebUrl, $ChatUrl) throw "simulated verification failure"'
    try { Invoke-Phase Chat; throw 'Expected verification to fail.' }
    catch { if ($_ -notmatch 'simulated verification failure') { throw } }
    Assert ($global:ReleaseTestCalls.Count -eq 4) 'Chat must deploy, configure and restart Web, and disable chat after verification fails.'
    Assert ($global:ReleaseTestCalls[0] -match '^webapp deploy .*--name chat ') 'The Chat artifact must be deployed.'
    Assert ($global:ReleaseTestCalls[1] -match '^deployment group create ') 'Web must be configured before verification.'
    Assert ($global:ReleaseTestCalls[2] -match '^webapp restart .*--name web') 'Web must restart after its chat configuration changes.'
    Assert ($global:ReleaseTestCalls[3] -match 'ShopChat__Enabled=false') 'A failed verification must disable chat.'
    $global:ReleaseTestCalls.Clear()
    $foundation = Get-Content (Join-Path $metadata 'foundation.json') -Raw | ConvertFrom-Json -AsHashtable
    $foundation.observabilityEnabled = @{ value = $true }
    $foundation.observabilityConnectionString = @{ value = 'instrumentation' }
    $foundation.observabilityEnvironmentName = @{ value = 'lab' }
    $foundation.observabilitySourceVersion = @{ value = $env:SOURCE_VERSION }
    $foundation | ConvertTo-Json -Depth 4 | Set-Content (Join-Path $metadata 'foundation.json')
    try { Invoke-Phase Chat; throw 'Expected verification to fail.' }
    catch { if ($_ -notmatch 'simulated verification failure') { throw } }
    $webParameters = (Get-Content (Join-Path $metadata 'web-config.parameters.json') -Raw |
        ConvertFrom-Json -AsHashtable).parameters
    Assert ($webParameters.enableObservability.value -eq $true) 'Web configuration must retain observability.'
    Assert ($webParameters.observabilitySourceVersion.value -eq $env:SOURCE_VERSION) 'Web telemetry must retain the deployed source version.'
    $global:ReleaseTestCalls.Clear()
    $global:ReleaseAnonymousStatus = 200
    try { Invoke-Phase Chat; throw 'Expected anonymous access to fail the release.' }
    catch { if ($_ -notmatch 'must reject anonymous inference') { throw } }
    Assert ($global:ReleaseTestCalls.Count -eq 2) 'An anonymous Chat API must not enable Web chat.'
    Assert ($global:ReleaseTestCalls[1] -match 'ShopChat__Enabled=false') 'An anonymous Chat API must leave chat disabled.'

    $template = & $azureCli bicep build --file (Join-Path $PSScriptRoot '../../infra/chat-appservice-foundation.bicep') --stdout |
        Out-String | ConvertFrom-Json -AsHashtable
    if ($LASTEXITCODE -ne 0) { throw 'Failed to compile the release foundation.' }
    $foundry = ($template.resources | Where-Object name -eq 'release-foundry').properties.template
    Assert (@($foundry.resources | Where-Object type -eq 'Microsoft.CognitiveServices/accounts').Count -eq 1) 'Foundation must create a Foundry account.'
    Assert (@($foundry.resources | Where-Object type -eq 'Microsoft.CognitiveServices/accounts/deployments').Count -eq 1) 'Foundation must create a model deployment.'
    Assert (@($template.resources + $foundry.resources | Where-Object type -eq 'Microsoft.Authorization/roleAssignments').Count -eq 0) 'Foundation must not create Azure role assignments.'
    $chat = $template.resources | Where-Object { $_.type -eq 'Microsoft.Web/sites' -and $_.name -match 'chat-release' }
    $endpoint = ($chat.properties.siteConfig.appSettings | Where-Object name -eq 'Foundry__Endpoint').value
    Assert ($endpoint -match 'release-foundry.*outputs\.endpoint') 'Chat must use the deployed Foundry endpoint.'
    Write-Host 'App Service release tests passed.'
} finally {
    Remove-Item $root -Recurse -Force
    Remove-Item Function:\az, Function:\Invoke-WebRequest
    Remove-Variable ReleaseTestCalls, ReleaseAnonymousStatus -Scope Global
}
