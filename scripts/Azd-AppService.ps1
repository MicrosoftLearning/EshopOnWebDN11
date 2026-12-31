#requires -Version 7.4
param([Parameter(Mandatory)][ValidateSet('Initialize', 'Verify')][string] $Phase)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true

$root = Split-Path $PSScriptRoot -Parent
$settings = (azd env get-values -o json | Out-String) | ConvertFrom-Json -AsHashtable
foreach ($key in 'AZURE_ENV_NAME', 'AZURE_SUBSCRIPTION_ID', 'AZURE_LOCATION', 'AZURE_RESOURCE_GROUP') {
    if (-not $settings.ContainsKey($key) -or [string]::IsNullOrWhiteSpace($settings[$key])) {
        throw "Configure $key using azd env set."
    }
}
az account set --subscription $settings.AZURE_SUBSCRIPTION_ID

if ($Phase -eq 'Initialize') {
    foreach ($key in 'USE_PREPARED_ACCESS', 'ENABLE_OBSERVABILITY') {
        if ($settings.ContainsKey($key) -and $settings[$key] -notin 'true', 'false') {
            throw "$key must be true or false."
        }
    }
    if ($settings.ContainsKey('USE_PREPARED_ACCESS') -and $settings.USE_PREPARED_ACCESS -eq 'true') {
        foreach ($key in 'PREPARED_WEB_IDENTITY_NAME', 'PREPARED_CHAT_IDENTITY_NAME', 'CHAT_API_CLIENT_ID') {
            if (-not $settings.ContainsKey($key) -or [string]::IsNullOrWhiteSpace($settings[$key])) {
                throw "Configure $key using azd env set for prepared access."
            }
        }
        if ($settings.PREPARED_WEB_IDENTITY_NAME -eq $settings.PREPARED_CHAT_IDENTITY_NAME) {
            throw 'The prepared Web and Chat identities must be distinct.'
        }
    }
    $sourceVersion = (git -C $root rev-parse HEAD).Trim()
    if ($settings.ContainsKey('ENABLE_OBSERVABILITY') -and $settings.ENABLE_OBSERVABILITY -eq 'true') {
        $changes = git -C $root status --porcelain -- src infra scripts deploy Directory.Packages.props Directory.Build.props global.json
        if ($changes) { throw 'Commit application and deployment changes before the observability build so source.commit identifies the deployed source.' }
    }
    azd env set SOURCE_VERSION $sourceVersion
    azd env set AZURE_DOTNET_RUNTIME_STACK (& (Join-Path $PSScriptRoot 'Get-AppServiceRuntime.ps1'))
    $account = (az account show -o json | Out-String) | ConvertFrom-Json
    if (-not $settings.ContainsKey('CHAT_API_CLIENT_ID') -or -not $settings.CHAT_API_CLIENT_ID) {
        $clientId = & (Join-Path $PSScriptRoot 'New-ChatApiRegistration.ps1') `
            -DisplayName "eshop-chat-$($settings.AZURE_ENV_NAME)" -TenantId $account.tenantId
        azd env set CHAT_API_CLIENT_ID $clientId
    }
    if (-not $settings.ContainsKey('FOUNDRY_LOCATION') -or -not $settings.FOUNDRY_LOCATION) {
        azd env set FOUNDRY_LOCATION $settings.AZURE_LOCATION
    }
    $artifacts = Join-Path $root "artifacts/azd-appservice/$($settings.AZURE_ENV_NAME)/$([guid]::NewGuid().ToString('N'))"
    & (Join-Path $PSScriptRoot 'Build-Course.ps1') -ArtifactRoot $artifacts `
        -SourceVersion $sourceVersion -PackageChatZip
    & (Join-Path $root 'tests/PowerShell/AppServiceChatHost.Tests.ps1') -ArtifactRoot $artifacts
    azd env set AZD_APP_SERVICE_ARTIFACT_ROOT $artifacts
    return
}

foreach ($key in 'CHAT_API_CLIENT_ID', 'SOURCE_VERSION', 'AZD_APP_SERVICE_ARTIFACT_ROOT', 'AZD_APP_SERVICE_FOUNDATION') {
    if (-not $settings.ContainsKey($key) -or [string]::IsNullOrWhiteSpace($settings[$key])) {
        throw "Missing azd value $key; run azd up."
    }
}
$artifacts = $settings.AZD_APP_SERVICE_ARTIFACT_ROOT
$metadata = Join-Path $artifacts 'Metadata'
New-Item $metadata -ItemType Directory -Force | Out-Null
$settings.AZD_APP_SERVICE_FOUNDATION | ConvertFrom-Json -AsHashtable | ConvertTo-Json -Depth 12 |
    Set-Content (Join-Path $metadata 'foundation.json') -Encoding utf8NoBOM
$env:AZURE_RESOURCE_GROUP = $settings.AZURE_RESOURCE_GROUP
$env:CHAT_API_CLIENT_ID = $settings.CHAT_API_CLIENT_ID
$env:SOURCE_VERSION = $settings.SOURCE_VERSION
& (Join-Path $artifacts 'Scripts/Deploy-AppServiceRelease.ps1') `
    -Phase Chat -ArtifactRoot $artifacts -MetadataRoot $metadata
