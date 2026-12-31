param location string = resourceGroup().location
param runtimeStack string
param chatIdentityName string
param chatApiClientId string
param foundryLocation string
param foundryDeploymentName string
param useExistingWebIdentity bool = false
param webIdentityName string = ''
param webSku string = 'B1'
param enableObservability bool = false
param observabilityConnectionString string = ''
param observabilityEnvironmentName string = ''
param observabilitySourceVersion string = ''

var suffix = uniqueString(resourceGroup().id)

module foundry 'chat-foundry.bicep' = {
  name: 'release-foundry'
  params: {
    accountName: 'aoai-release-${suffix}'
    location: foundryLocation
    deploymentName: foundryDeploymentName
  }
}

resource chatIdentity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' existing = {
  name: chatIdentityName
}

resource preparedWebIdentity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' existing = {
  name: webIdentityName
}

resource webIdentity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = if (!useExistingWebIdentity) {
  name: 'id-web-${suffix}'
  location: location
}

var webIdentityId = useExistingWebIdentity ? preparedWebIdentity.id : webIdentity!.id
var webIdentityClientId = useExistingWebIdentity ? preparedWebIdentity.properties.clientId : webIdentity!.properties.clientId

resource plan 'Microsoft.Web/serverfarms@2022-09-01' = {
  name: 'plan-release-${suffix}'
  location: location
  kind: 'linux'
  sku: { name: webSku }
  properties: { reserved: true }
}

resource web 'Microsoft.Web/sites@2022-09-01' = {
  name: 'web-release-${suffix}'
  location: location
  kind: 'app,linux'
  identity: { type: 'UserAssigned', userAssignedIdentities: { '${webIdentityId}': {} } }
  properties: {
    serverFarmId: plan.id
    httpsOnly: true
    siteConfig: {
      linuxFxVersion: runtimeStack
      appCommandLine: 'dotnet Web.dll'
      minTlsVersion: '1.2'
      ftpsState: 'Disabled'
      alwaysOn: true
      healthCheckPath: '/health/live'
      appSettings: [
        { name: 'ASPNETCORE_ENVIRONMENT', value: 'Production' }
        { name: 'UseOnlyInMemoryDatabase', value: 'true' }
        { name: 'ShopChat__Enabled', value: 'false' }
        { name: 'SCM_DO_BUILD_DURING_DEPLOYMENT', value: 'false' }
        { name: 'WEBSITE_RUN_FROM_PACKAGE', value: '1' }
        { name: 'Observability__Enabled', value: string(enableObservability) }
        { name: 'Observability__ConnectionString', value: observabilityConnectionString }
        { name: 'Observability__ManagedIdentityClientId', value: webIdentityClientId }
        { name: 'Observability__EnvironmentName', value: observabilityEnvironmentName }
        { name: 'Observability__SourceVersion', value: observabilitySourceVersion }
      ]
    }
  }
}

resource chat 'Microsoft.Web/sites@2022-09-01' = {
  name: 'chat-release-${suffix}'
  location: location
  kind: 'app,linux'
  identity: { type: 'UserAssigned', userAssignedIdentities: { '${chatIdentity.id}': {} } }
  properties: {
    serverFarmId: plan.id
    httpsOnly: true
    siteConfig: {
      linuxFxVersion: runtimeStack
      appCommandLine: 'dotnet ChatApi.dll'
      minTlsVersion: '1.2'
      ftpsState: 'Disabled'
      alwaysOn: true
      healthCheckPath: '/health'
      appSettings: [
        { name: 'ASPNETCORE_ENVIRONMENT', value: 'Production' }
        { name: 'AllowedHosts', value: '*' }
        { name: 'Authentication__Enabled', value: 'true' }
        { name: 'Authentication__TenantId', value: tenant().tenantId }
        { name: 'Authentication__ClientId', value: chatApiClientId }
        { name: 'Authentication__AllowedClientId', value: webIdentityClientId }
        { name: 'Foundry__Endpoint', value: foundry.outputs.endpoint }
        { name: 'Foundry__DeploymentName', value: foundryDeploymentName }
        { name: 'Foundry__Credential', value: 'ManagedIdentity' }
        { name: 'Foundry__ManagedIdentityClientId', value: chatIdentity.properties.clientId }
        { name: 'SCM_DO_BUILD_DURING_DEPLOYMENT', value: 'false' }
        { name: 'WEBSITE_RUN_FROM_PACKAGE', value: '1' }
        { name: 'Observability__Enabled', value: string(enableObservability) }
        { name: 'Observability__ConnectionString', value: observabilityConnectionString }
        { name: 'Observability__ManagedIdentityClientId', value: chatIdentity.properties.clientId }
        { name: 'Observability__EnvironmentName', value: observabilityEnvironmentName }
        { name: 'Observability__SourceVersion', value: observabilitySourceVersion }
      ]
    }
  }
}

output webAppName string = web.name
output webAppUrl string = 'https://${web.properties.defaultHostName}'
output webIdentityClientId string = webIdentityClientId
output chatAppName string = chat.name
output chatUrl string = 'https://${chat.properties.defaultHostName}'
output foundryAccountName string = foundry.outputs.name
