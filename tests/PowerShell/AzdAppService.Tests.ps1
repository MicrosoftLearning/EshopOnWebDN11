#requires -Version 7.4
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$root = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$compiled = az bicep build --file (Join-Path $root 'infra/azd-appservice/main.bicep') --stdout |
    Out-String | ConvertFrom-Json -AsHashtable

function Assert($Condition, [string] $Message) {
    if (-not $Condition) { throw $Message }
}

Assert ($compiled.'$schema'.EndsWith('/deploymentTemplate.json#')) 'The deployment must target an existing resource group.'
$foundation = $compiled.resources | Where-Object name -eq 'azd-appservice-foundation'
$resources = @($compiled.resources) + @($foundation.properties.template.resources)
Assert (@($resources | Where-Object { $_.type -in 'Microsoft.App/containerApps', 'Microsoft.App/managedEnvironments', 'Microsoft.ContainerRegistry/registries' }).Count -eq 0) 'App Service deployment must not create container resources.'
Assert (@($foundation.properties.template.resources | Where-Object type -eq 'Microsoft.Web/sites').Count -eq 2) 'The foundation must provision two App Services.'
Assert (@($foundation.dependsOn | Where-Object { $_ -match 'userAssignedIdentities' }).Count -eq 2) 'The foundation must wait for both newly created identities.'
$inference = $compiled.resources | Where-Object name -eq 'appservice-foundry-inference-access'
Assert ($inference.condition -eq "[not(parameters('usePreparedAccess'))]") 'Prepared deployments must skip the Foundry role assignment.'
$telemetry = $compiled.resources | Where-Object name -eq 'appservice-observability'
Assert ($telemetry.properties.parameters.createRoleAssignments.value -eq "[not(parameters('usePreparedAccess'))]") 'Prepared deployments must skip telemetry role assignments.'
Assert ($foundation.properties.parameters.enableObservability.value -eq "[parameters('enableObservability')]") 'App Service must receive the telemetry setting.'
Assert ($foundation.properties.parameters.observabilitySourceVersion.value -eq "[parameters('sourceVersion')]") 'App Service telemetry must identify the deployed source.'
Assert ($compiled.outputs.AZD_APP_SERVICE_FOUNDATION.value.observabilityConnectionString.value -match 'appservice-observability') 'The verification hook must receive the telemetry connection string.'
$alert = az bicep build --file (Join-Path $root 'infra/chat-observability-alert.bicep') --stdout |
    Out-String | ConvertFrom-Json -AsHashtable
$query = $alert.resources[0].properties.criteria.allOf[0].query
Assert ($query -match "base64\(parameters\('chatRole'\)\)") 'The alert must safely interpolate the configured Chat role.'
Assert ($query -notmatch 'eshop-chat"') 'The alert must not hard-code the Chat role.'

$workbookPath = Join-Path ([IO.Path]::GetTempPath()) "eshop-workbook-$([guid]::NewGuid().ToString('N')).json"
try {
    & (Join-Path $root 'observability/New-Workbook.ps1') `
        -WorkspaceResourceId '/subscriptions/test/resourceGroups/lab/providers/Microsoft.OperationalInsights/workspaces/logs' `
        -EnvironmentName 'lab-env' -SourceVersion ('a' * 40) `
        -WebRole 'web-example' -ChatRole 'chat-example' -OutputPath $workbookPath
    $workbook = Get-Content $workbookPath -Raw | ConvertFrom-Json -AsHashtable
    $queries = @($workbook.items | Where-Object type -eq 3)
    Assert ($queries.Count -eq 3) 'The workbook must contain the three monitoring queries.'
    foreach ($item in $queries) {
        Assert ($item.content.query -match '"web-example"' -and $item.content.query -match '"chat-example"') 'Each query must use both selected service roles.'
        Assert ($item.content.query -notmatch 'YOUR-(WEB-ROLE|CHAT-ROLE|ENVIRONMENT|SOURCE-VERSION)') 'The workbook must not retain query placeholders.'
    }
}
finally {
    if (Test-Path -LiteralPath $workbookPath) { Remove-Item -LiteralPath $workbookPath }
}
Write-Host 'App Service azd infrastructure tests passed.'
