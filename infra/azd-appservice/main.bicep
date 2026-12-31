targetScope = 'resourceGroup'

param environmentName string
param location string
param foundryLocation string = location
param foundryDeploymentName string = 'gpt-5.4-mini'
param chatApiClientId string
param runtimeStack string
param webSku string = 'B1'
param enableObservability bool = false
param sourceVersion string = ''
param usePreparedAccess bool = false
param preparedWebIdentityName string = ''
param preparedChatIdentityName string = ''

var suffix = uniqueString(resourceGroup().id)
var webIdentityName = usePreparedAccess ? preparedWebIdentityName : 'id-web-azd-${suffix}'
var chatIdentityName = usePreparedAccess ? preparedChatIdentityName : 'id-chat-azd-${suffix}'
var tags = { 'azd-env-name': environmentName }

resource webIdentity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = if (!usePreparedAccess) {
  name: webIdentityName
  location: location
  tags: tags
}
resource chatIdentity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = if (!usePreparedAccess) {
  name: chatIdentityName
  location: location
  tags: tags
}
resource preparedWebIdentity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' existing = {
  name: preparedWebIdentityName
}
resource preparedChatIdentity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' existing = {
  name: preparedChatIdentityName
}
var webPrincipalId = usePreparedAccess ? preparedWebIdentity.properties.principalId : webIdentity!.properties.principalId
var chatPrincipalId = usePreparedAccess ? preparedChatIdentity.properties.principalId : chatIdentity!.properties.principalId

resource logs 'Microsoft.OperationalInsights/workspaces@2023-09-01' = if (enableObservability) {
  name: 'log-eshop-${suffix}'
  location: location
  tags: tags
  properties: { sku: { name: 'PerGB2018' }, retentionInDays: 30 }
}
module observability '../chat-observability.bicep' = if (enableObservability) {
  name: 'appservice-observability'
  params: {
    location: location
    workspaceResourceId: logs!.id
    webPrincipalId: webPrincipalId
    chatPrincipalId: chatPrincipalId
    tags: tags
    createRoleAssignments: !usePreparedAccess
  }
}
module foundation '../chat-appservice-foundation.bicep' = {
  name: 'azd-appservice-foundation'
  params: {
    location: location
    runtimeStack: runtimeStack
    chatIdentityName: chatIdentityName
    chatApiClientId: chatApiClientId
    foundryLocation: foundryLocation
    foundryDeploymentName: foundryDeploymentName
    useExistingWebIdentity: true
    webIdentityName: webIdentityName
    webSku: webSku
    enableObservability: enableObservability
    observabilityConnectionString: enableObservability ? observability!.outputs.connectionString : ''
    observabilityEnvironmentName: environmentName
    observabilitySourceVersion: sourceVersion
  }
  // The foundation references these identities by name, including when telemetry is disabled.
#disable-next-line no-unnecessary-dependson
  dependsOn: [webIdentity, chatIdentity]
}
module inferenceAccess '../chat-foundry-access.bicep' = if (!usePreparedAccess) {
  name: 'appservice-foundry-inference-access'
  params: {
    accountName: foundation.outputs.foundryAccountName
    principalId: chatPrincipalId
  }
}

output AZURE_RESOURCE_GROUP string = resourceGroup().name
output AZURE_WEBAPP_NAME string = foundation.outputs.webAppName
output AZURE_CHAT_APP_NAME string = foundation.outputs.chatAppName
output WEB_URI string = foundation.outputs.webAppUrl
output CHAT_URI string = foundation.outputs.chatUrl
output AZURE_APPLICATION_INSIGHTS_NAME string = enableObservability ? observability!.outputs.name : ''
output AZURE_LOG_ANALYTICS_WORKSPACE_NAME string = enableObservability ? logs!.name : ''
output AZURE_LOG_ANALYTICS_WORKSPACE_RESOURCE_ID string = enableObservability ? logs!.id : ''
output AZD_APP_SERVICE_FOUNDATION object = {
  webAppName: { value: foundation.outputs.webAppName }
  webAppUrl: { value: foundation.outputs.webAppUrl }
  webIdentityClientId: { value: foundation.outputs.webIdentityClientId }
  chatAppName: { value: foundation.outputs.chatAppName }
  chatUrl: { value: foundation.outputs.chatUrl }
  observabilityEnabled: { value: enableObservability }
  observabilityConnectionString: { value: enableObservability ? observability!.outputs.connectionString : '' }
  observabilityEnvironmentName: { value: environmentName }
  observabilitySourceVersion: { value: sourceVersion }
}
