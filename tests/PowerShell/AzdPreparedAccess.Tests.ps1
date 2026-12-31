#requires -Version 7.4
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$root = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$compiled = az bicep build --file (Join-Path $root 'infra/azd/main.bicep') --stdout |
    Out-String | ConvertFrom-Json -AsHashtable

function Assert($Condition, [string] $Message) {
    if (-not $Condition) { throw $Message }
}

Assert ($compiled.'$schema'.EndsWith('/deploymentTemplate.json#')) 'The azd template must target an existing resource group.'
$foundation = ($compiled.resources | Where-Object name -eq 'eshop-chat-foundation').properties.template
Assert ($foundation.parameters.usePreparedAccess.defaultValue -eq $false) 'Self-managed access must remain the default.'
$registry = $foundation.resources | Where-Object type -eq 'Microsoft.ContainerRegistry/registries'
Assert ($registry.properties.roleAssignmentMode -eq 'LegacyRegistryPermissions') 'AcrPush and AcrPull require registry RBAC mode.'
$identities = @($foundation.resources | Where-Object type -eq 'Microsoft.ManagedIdentity/userAssignedIdentities')
Assert ($identities.Count -eq 2) 'Expected Web and Chat identity resources.'
foreach ($identity in $identities) {
    Assert ($identity.condition -eq "[not(parameters('usePreparedAccess'))]") 'Prepared deployments must use existing identities.'
}
$registryGrants = @($foundation.resources | Where-Object type -eq 'Microsoft.Authorization/roleAssignments')
Assert ($registryGrants.Count -eq 2) 'Expected the registry push and pull grants.'
foreach ($grant in $registryGrants) {
    Assert ($grant.condition -eq "[not(parameters('usePreparedAccess'))]") 'Prepared deployments must skip registry role assignments.'
}
$foundry = $foundation.resources | Where-Object name -eq 'foundry-inference-access'
Assert ($foundry.condition -eq "[not(parameters('usePreparedAccess'))]") 'Prepared deployments must skip the Foundry role assignment.'
$observability = $foundation.resources | Where-Object name -eq 'chat-observability'
Assert ($observability.properties.parameters.createRoleAssignments.value -eq "[not(parameters('usePreparedAccess'))]") 'Prepared deployments must disable telemetry role assignments.'
$ingestion = $observability.properties.template.resources | Where-Object type -eq 'Microsoft.Authorization/roleAssignments'
Assert ($ingestion.condition -eq "[parameters('createRoleAssignments')]") 'Telemetry grants must honor the prepared-access setting.'

$global:preparedSettings = @{
    AZURE_ENV_NAME = 'test'
    AZURE_SUBSCRIPTION_ID = 'subscription'
    AZURE_LOCATION = 'eastus2'
    USE_PREPARED_ACCESS = 'true'
}
function global:azd { $global:preparedSettings | ConvertTo-Json -Compress }
function global:az {}
function global:git { throw 'Reached source checkout' }
function Expect-InitializationError([string] $Expected) {
    try {
        & (Join-Path $root 'scripts/Azd-Chat.ps1') -Phase Initialize
        throw 'Initialization unexpectedly succeeded.'
    } catch {
        if ($_.ToString() -notlike "*$Expected*") { throw }
    }
}
try {
    Expect-InitializationError 'Configure AZURE_RESOURCE_GROUP'
    $global:preparedSettings.AZURE_RESOURCE_GROUP = 'lab'
    $global:preparedSettings.PREPARED_WEB_IDENTITY_NAME = 'web'
    $global:preparedSettings.PREPARED_CHAT_IDENTITY_NAME = 'web'
    $global:preparedSettings.CHAT_API_CLIENT_ID = 'client'
    Expect-InitializationError 'must be distinct'
    $global:preparedSettings.PREPARED_CHAT_IDENTITY_NAME = 'chat'
    Expect-InitializationError 'Reached source checkout'
    $global:preparedSettings.USE_PREPARED_ACCESS = 'invalid'
    Expect-InitializationError 'USE_PREPARED_ACCESS must be true or false'
    $global:preparedSettings.USE_PREPARED_ACCESS = 'false'
    Expect-InitializationError 'Reached source checkout'
    Write-Host 'Prepared azd access tests passed.'
} finally {
    Remove-Item Function:\az, Function:\azd, Function:\git
    Remove-Variable preparedSettings -Scope Global
}
