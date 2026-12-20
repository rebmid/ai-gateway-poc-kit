// The gateway, its Foundry provider, the models, the aliases with their policies, and one runtime key per developer.
// Follows Microsoft's lab 02 (publish a Foundry model) and lab 07 (cost budgets), with these additions:
//   - private routing (backend subnet) and public access control (Learn: aigateways, AiGatewayProperties)
//   - a content safety policy and a token limit on every alias, and one dollar budget per developer across the gateway
// Everything here uses the 2026-11-01 resource schema from Microsoft Learn.
// The gateway resources are raw on purpose: there is no published AVM module for Microsoft.ApiManagement/aigateways
// yet (an AVM module is proposed in Azure/bicep-registry-modules PR 7576, not merged). The role assignment uses AVM.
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

@description('Deployments to publish: [{ name, version?, apis }], apis from chat, responses, embeddings. Each becomes a model, and an alias with the same name.')
param deployments array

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


@description('Budget overrides. Each item is either { apiKeyResourceId, amount } or { claims: [{ name, value }], amount }. First match wins.')
param budgetOverrides array = []

@description('One key per developer: [{ key, team, monthlyUsd? }]. The team goes in the key display name, so spend can be grouped per key, team and model (rows 15 and 26). monthlyUsd overrides the default budget for that developer.')
param developers array = []

var foundryAccountName = last(split(foundryAccountId, '/'))
var endpointPaths = {
  chat: '/openai/v1/chat/completions'
  responses: '/openai/v1/responses'
  embeddings: '/openai/v1/embeddings'
}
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
// The gateway's identity gets Foundry User on the account, so it calls the deployments without keys (lab 02).
module foundryUserRole 'br/public:avm/ptn/authorization/resource-role-assignment:0.1.2' = {
  name: 'foundry-user-role'
  scope: resourceGroup(split(foundryAccountId, '/')[2], split(foundryAccountId, '/')[4])
  params: {
    resourceId: foundryAccountId
    name: guid(foundryAccountId, gateway.id, '53ca6127-db72-4b80-b1b0-d745d6d5456d')
    principalId: gateway.identity.principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: '53ca6127-db72-4b80-b1b0-d745d6d5456d' // Foundry User
    roleName: 'Foundry User'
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
    supportedEndpoints: map(d.apis, a => endpointPaths[a])
    deployment: {
      resourceId: '${foundryAccountId}/deployments/${d.name}'
      modelName: d.name
      modelVersion: d.?version
    }
  }
}]

resource developerKeys 'Microsoft.ApiManagement/aigateways/apiKeys@2026-11-01' = [for d in developers: {
  parent: gateway
  name: d.key
  properties: {
    displayName: '${d.key} | team=${d.team}'
  }
}]

var developerOverrides = [for (d, i) in developers: {
  apiKeyResourceId: developerKeys[i].id
  amount: d.?monthlyUsd ?? budgetAmount
}]

// One alias per model. Every chat and Responses alias carries the same two asset-level controls (scope 'resource', the only scope an
// alias accepts):
//   tokenLimit    429 with Retry-After when a caller bursts (lab 06)
//   contentSafety hate, self-harm, sexual, violence (lab 08). Lab 08: the gateway saves it but doesn't block with it
//                 yet; until it does, each Foundry deployment's default content filter returns the 400.
var aliasPolicies = [
  {
    type: 'tokenLimit'
    scope: 'resource'
    count: tokensPerMinute
    period: 'minute'
    counterKey: [ 'identity' ]
  }
  {
    type: 'contentSafety'
    scope: 'resource'
    hateSeverity: contentSafetyThreshold
    selfHarmSeverity: contentSafetyThreshold
    sexualSeverity: contentSafetyThreshold
    violenceSeverity: contentSafetyThreshold
  }
]

// Embedding aliases carry the token limit only. In the lab on 20 Dec, every embedding alias with contentSafety answered
// 500 "The managed input content-safety service is not configured correctly on this gateway", while the chat and
// Responses aliases with the same policy answered 200 (docs/evidence-batch.md, TC-05). An embedding returns vectors,
// not text, so there is no answer to screen.
var embeddingAliasPolicies = filter(aliasPolicies, p => p.type != 'contentSafety')

// The dollar budget is a gateway-scope policy: one counter per caller across ALL models, including Claude aliases
// imported later (lab 07, "Choose where the budget applies"). Gateway-scope policies live in the policies array of
// the default workspace, which has no PUT (GET, PATCH, HEAD only), so Bicep cannot write them.
// scripts/set-gateway-policies.ps1 PATCHes this array after deployment, as in Microsoft's lab 21 apply-baselines.
//   costLimit     403 LlmCostQuotaExceeded when a caller reaches the budget. The id is stable, so re-applying keeps
//                 the spend so far. Overrides need counterKey [identity]; the first match wins.
var gatewayPolicies = [
  {
    type: 'costLimit'
    id: costPolicyId
    scope: 'workspace'
    amount: budgetAmount
    period: budgetPeriod
    counterKey: [ 'identity' ]
    // Developers whose amount differs from the default first, then any other overrides.
    overrides: concat(filter(developerOverrides, o => o.amount != budgetAmount), budgetOverrides)
  }
]

resource aliases 'Microsoft.ApiManagement/aigateways/workspaces/aliases@2026-11-01' = [for (d, i) in deployments: {
  parent: workspace
  name: d.name
  dependsOn: [ developerKeys ]
  properties: {
    aliasName: d.name
    backendModels: [
      { resourceId: models[i].id }
    ]
    policies: contains(d.apis, 'embeddings') ? embeddingAliasPolicies : aliasPolicies
  }
}]

output gatewayName string = gateway.name
output gatewayId string = gateway.id
output gatewayPrincipalId string = gateway.identity.principalId
output gatewayHost string = gateway.properties.frontend.defaultHostname
output chatCompletionsUrl string = 'https://${gateway.properties.frontend.defaultHostname}/default/models/openai/v1'
output providerName string = provider.name
output anthropicBaseUrl string = 'https://${gateway.properties.frontend.defaultHostname}/default/models/anthropic'
@description('The alias policies, so scripts/import-claude.ps1 puts the same token limit and content safety on Claude.')
output aliasPolicies array = aliasPolicies
@description('The gateway-scope policies (the per-developer dollar budget) for scripts/set-gateway-policies.ps1.')
output gatewayPolicies array = gatewayPolicies
