// azd entry point (subscription scope): resource group + core resources for the Contoso AI gateway demo.
// Gateway configuration that has no stable Bicep schema in this kit (provider import, aliases, policies, RBAC,
// telemetry claims) is applied by the postprovision hook with the documented az aigateway commands.
// VERIFY: compile with `az bicep build -f infra/main.bicep` before the session; the aigateways schema is new.
targetScope = 'subscription'

@minLength(1)
@maxLength(20)
@description('azd environment name, e.g. contoso-demo')
param environmentName string

@description('Region with Azure AI Gateway and the models, e.g. eastus2 or swedencentral')
param location string

param model1Name string = 'gpt-5-mini'
param model1Version string = '2025-08-07'
param model1Capacity int = 100
@description('Second OpenAI model for chat-premium and the alias swap. Empty version = skip (deploy.sh resolves it).')
param model2Name string = 'gpt-5.5'
param model2Version string = ''
param model2Capacity int = 50

var suffix = take(uniqueString(subscription().id, environmentName), 5)
var tags = { 'azd-env-name': environmentName, purpose: 'contoso-ai-gateway-demo' }

resource rg 'Microsoft.Resources/resourceGroups@2024-03-01' = {
  name: 'rg-${environmentName}'
  location: location
  tags: tags
}

module core 'resources.bicep' = {
  scope: rg
  name: 'contoso-aigw-core'
  params: {
    location: location
    suffix: suffix
    tags: tags
    model1Name: model1Name
    model1Version: model1Version
    model1Capacity: model1Capacity
    model2Name: model2Name
    model2Version: model2Version
    model2Capacity: model2Capacity
  }
}

output AZURE_RESOURCE_GROUP string = rg.name
output GATEWAY_NAME string = core.outputs.gatewayName
output FOUNDRY_ACCOUNT string = core.outputs.foundryName
output LAW_NAME string = core.outputs.lawName
output APPI_NAME string = core.outputs.appiName
output AGENT_IDENTITY_NAME string = core.outputs.agentIdentityName
