#requires -Version 7.4
param([Parameter(Mandatory)][string] $ArtifactRoot)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true

$templatePath = Join-Path $PSScriptRoot '../../infra/chat-appservice-foundation.bicep'
$template = (az bicep build --file $templatePath --stdout | Out-String) | ConvertFrom-Json
$chat = @($template.resources | Where-Object { $_.type -eq 'Microsoft.Web/sites' -and $_.name -match 'chat-release' })
if ($chat.Count -ne 1) { throw 'Expected one Chat App Service.' }
$hostSettings = @($chat[0].properties.siteConfig.appSettings | Where-Object name -eq 'AllowedHosts')
if ($hostSettings.Count -ne 1) { throw 'Chat App Service must configure allowed hosts.' }

$listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
$listener.Start()
$port = $listener.LocalEndpoint.Port
$listener.Stop()
$env:ASPNETCORE_URLS = "http://127.0.0.1:$port"
$env:ASPNETCORE_ENVIRONMENT = 'Production'
$env:AllowedHosts = $hostSettings[0].value
$env:Authentication__Enabled = 'true'
$env:Authentication__TenantId = '11111111-1111-1111-1111-111111111111'
$env:Authentication__ClientId = '22222222-2222-2222-2222-222222222222'
$env:Authentication__AllowedClientId = '33333333-3333-3333-3333-333333333333'
$env:Foundry__Endpoint = 'https://test.openai.azure.com/openai/v1'
$env:Foundry__DeploymentName = 'test'
$env:Foundry__Credential = 'ManagedIdentity'
$process = Start-Process dotnet -ArgumentList 'ChatApi.dll' -WorkingDirectory (Join-Path $ArtifactRoot 'ChatApi') -PassThru -NoNewWindow
try {
    $base = "http://127.0.0.1:$port"
    $headers = @{ Host = 'chat-release.azurewebsites.net' }
    $ready = $false
    for ($attempt = 1; $attempt -le 30; $attempt++) {
        try {
            $health = Invoke-WebRequest "$base/health" -Headers $headers -TimeoutSec 2 -SkipHttpErrorCheck -NoProxy
            if ($health.StatusCode -ne 200) { throw "Chat health returned HTTP $($health.StatusCode)." }
            $ready = $true
            break
        } catch [System.Net.Http.HttpRequestException] { Start-Sleep -Seconds 1 }
    }
    if (-not $ready) { throw 'ChatApi did not start.' }
    $anonymous = Invoke-WebRequest "$base/chat" -Headers $headers -Method Post -ContentType application/json `
        -Body '{}' -SkipHttpErrorCheck -TimeoutSec 10 -NoProxy
    if ($anonymous.StatusCode -ne 401) { throw "Anonymous ChatApi returned HTTP $($anonymous.StatusCode)." }
    Write-Host 'App Service host health and anonymous access rejection passed.'
} finally {
    if (-not $process.HasExited) { Stop-Process -Id $process.Id -ErrorAction SilentlyContinue }
}
