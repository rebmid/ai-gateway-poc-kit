// The gateway, its Foundry provider, the models, the aliases with their policies, and one runtime key.
// Follows Microsoft's lab 02 (publish a Foundry model) and lab 07 (cost budgets), with these additions:
//   - private routing (backend subnet) and public access control (Learn: aigateways, AiGatewayProperties)
//   - a content safety policy, a token limit and a dollar budget on every alias
// Everything here uses the 2026-11-01 resource schema from Microsoft Learn.
targetScope = 'resourceGroup'

@description('Gateway name. Becomes the first label of the runtime host name (letters, numbers, hyphens).')
@minLength(1)
@maxLength(24)
param gatewayName string

param location string = resourceGroup().location
param tags object = {}

@description('Delegated subnet (Microsoft.App/environments) for the gateway\'s outbound traffic to Foundry.')
param backendSubnetId string

@description('Resource ID of the Foundry account with the OpenAI-family deployments.')
param foundryAccountId string

@description('Deployments to publish. Each becomes a model, and an alias with the same name.')
param deployments array = [
  { name: 'gpt-5-mini', version: '2025-08-07' }
]

@description('Public access to the gateway endpoint. Disabled needs an inbound private endpoint, and inbound private endpoints are in preview and need subscription access (Learn, lab 18).')
@allowed([ 'Enabled', 'Disabled' ])
param publicNetworkAccess string = 'Enabled'

@description('Default dollar budget per developer. The gateway renews budgets in fixed calendar windows, so this is NOT a rolling 30 days (Learn: aigateways/workspaces/aliases, period).')
param budgetAmount int = 200

@allowed([ 'hour', 'day', 'week', 'month', 'year' ])
param budgetPeriod string = 'month'

@description('Tokens per minute per caller on each alias.')
param tokensPerMinute int = 100000

@description('Content safety thresholds. Lower blocks more. Lab 08 covers hate, self-harm, sexual and violence only.')
@allowed([ 'None', 'Low', 'Medium', 'High' ])
param contentSafetyThreshold string = 'Medium'

@description('Name of the runtime key to create for the first caller. The value is never an output.')
param firstKeyName string = 'pilot-first-key'

@description('Budget overrides. Each item is either { apiKeyResourceId, amount } or { claims: [{ name, value }], amount }. First match wins.')
param budgetOverrides array = []

var foundryAccountName = last(split(foundryAccountId, '/'))
var costPolicyId = guid(resourceGroup().id, gatewayName, 'dev-budget')

// The endpoint is read from the account itself, as in Microsoft's lab 02, not built from the name.
resource foundryAccount 'Microsoft.CognitiveServices/accounts@2025-04-01-preview' existing = {
  scope: resourceGroup(split(foundryAccountId, '/')[2], split(foundryAccountId, '/')[4])
  name: foundryAccountName
}

var foundryEndpointRaw = foundryAccount.properties.endpoint
var foundryEndpoint = endsWith(foundryEndpointRaw, '/') ? foundryEndpointRaw : '${foundryEndpointRaw}/'

resource gateway 'Microsoft.ApiManagement/aigateways@2026-11-01' = {
  name: gatewayName
  location: location
  tags: tags
  identity: {
    type: 'SystemAssigned'
  }
  properties: {
    backend: {
      subnet: { id: backendSubnetId }
    }
    publicNetworkAccess: publicNetworkAccess
  }
}

resource workspace 'Microsoft.ApiManagement/aigateways/workspaces@2026-11-01' existing = {
  parent: gateway
  name: 'default'
}

// The Foundry User role lets the gateway call Foundry with its own identity: no account key anywhere.
module foundryUserRole 'foundry-user-role.bicep' = {
  name: 'foundry-user-role'
  scope: resourceGroup(split(foundryAccountId, '/')[2], split(foundryAccountId, '/')[4])
  params: {
    foundryAccountName: foundryAccountName
    gatewayPrincipalId: gateway.identity.principalId
    gatewayResourceId: gateway.id
  }
}

resource provider 'Microsoft.ApiManagement/aigateways/workspaces/modelProviders@2026-11-01' = {
  parent: workspace
  name: 'foundry-models'
  dependsOn: [ foundryUserRole ]
  properties: {
    modelProviderType: 'Foundry'
    displayName: 'Foundry models'
    description: 'Managed-identity Foundry provider.'
    foundry: {
      endpoint: { url: foundryEndpoint }
      resourceIds: [ foundryAccountId ]
    }
    authentication: {
      managedIdentity: { resource: 'https://cognitiveservices.azure.com/' }
    }
  }
}

resource models 'Microsoft.ApiManagement/aigateways/workspaces/modelProviders/models@2026-11-01' = [for d in deployments: {
  parent: provider
  name: d.name
  properties: {
    displayName: d.name
    description: 'Foundry deployment ${d.name}.'
    supportedEndpoints: [
      '/openai/v1/chat/completions'
      '/openai/v1/responses'
    ]
    deployment: {
      resourceId: '${foundryAccountId}/deployments/${d.name}'
      modelName: d.name
      modelVersion: d.?version
    }
  }
}]

resource firstKey 'Microsoft.ApiManagement/aigateways/apiKeys@2026-11-01' = {
  parent: gateway
  name: firstKeyName
  properties: {
    displayName: firstKeyName
  }
}

// One alias per model. Every alias gets the same three controls, so a caller cannot get around a limit by
// switching model:
//   tokenLimit    429 with Retry-After when a caller bursts
//   costLimit     403 LlmCostQuotaExceeded when a caller reaches the dollar budget. scope 'workspace' asks for
//                 one counter per caller across the aliases that carry this policy id. That behaviour is
//                 UNVERIFIED: test case TC-10 in docs/TEST-PLAN.md proves it before anyone relies on it.
//   contentSafety 400 when a prompt or response reaches the threshold (lab 08)
resource aliases 'Microsoft.ApiManagement/aigateways/workspaces/aliases@2026-11-01' = [for (d, i) in deployments: {
  parent: workspace
  name: d.name
  dependsOn: [ firstKey ]
  properties: {
    aliasName: d.name
    backendModels: [
      { resourceId: models[i].id }
    ]
    policies: [
      {
        type: 'tokenLimit'
        count: tokensPerMinute
        period: 'minute'
        counterKey: [ 'identity' ]
      }
      {
        type: 'costLimit'
        id: costPolicyId
        scope: 'workspace'
        amount: budgetAmount
        period: budgetPeriod
        counterKey: [ 'identity' ]
        overrides: budgetOverrides
      }
      {
        type: 'contentSafety'
        hateSeverity: contentSafetyThreshold
        selfHarmSeverity: contentSafetyThreshold
        sexualSeverity: contentSafetyThreshold
        violenceSeverity: contentSafetyThreshold
      }
    ]
  }
}]

output gatewayName string = gateway.name
output gatewayId string = gateway.id
output gatewayPrincipalId string = gateway.identity.principalId
output gatewayHost string = gateway.properties.frontend.defaultHostname
output chatCompletionsUrl string = 'https://${gateway.properties.frontend.defaultHostname}/default/models/openai/v1'
output providerName string = provider.name
