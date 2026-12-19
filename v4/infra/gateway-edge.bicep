// v4 edge: Azure AI Gateway is what developers and apps connect to. This is the shape Acme described:
// "That is why Acme wants APIM at the edge" (requirements 5.8), with LiteLLM behind it as an interim (question 2).
//
//   developers   one gateway key each (Claude Code sends it as a bearer token, lab 25; Codex and OpenCode as
//                Authorization or api-key). Developers no longer hold a LiteLLM key for text models.
//   cost         costLimit, the same policy id on every alias with scope 'workspace': one USD counter per key
//                across all aliases. USD 200 per CALENDAR month (the gateway has no rolling window), with
//                per-developer overrides. Entra apps get their own budget per identity.
//   limits       tokenLimit and requestRateLimit per caller (row 19)
//   network      ipFilter: Acme's developer egress and app ranges only
//   backend      routeVia = 'litellm': every alias points at a custom provider, LiteLLM, reachable only inside the
//                VNet. LiteLLM keeps the session ID, tags, Langfuse, the system message and guardrails.
//                routeVia = 'foundry': aliases point straight at Foundry with the gateway's managed identity.
//                This is the fallback if EDGE-TEST-PLAN ET-01 shows the gateway cannot price models it reaches
//                through LiteLLM, because then the budget would count zero.
//
// Images and rerank cannot pass through: the gateway's model routes are v1/chat/completions, v1/responses,
// v1/messages and v1/embeddings only (AiGatewayModelEndpoint, 2026-11-01). They stay on LiteLLM (litellm-behind.bicep).
targetScope = 'resourceGroup'

@minLength(1)
@maxLength(24)
param gatewayName string
param location string = resourceGroup().location
param tags object = {}

param backendSubnetId string

@allowed([ 'litellm', 'foundry' ])
param routeVia string = 'litellm'

@description('LiteLLM base URL inside the VNet, for example https://ca-litellm-x.<env domain>.')
param litellmBaseUrl string

@description('LiteLLM virtual key the gateway uses. One key: LiteLLM sees one caller and enforces no budget on it.')
@secure()
param litellmKeyForGateway string

@description('Core Foundry account, used when routeVia is foundry.')
param foundryAccountId string

@description('Models: { name, version?, apis[] }. name is the LiteLLM model_name AND the Foundry deployment name, so the gateway sees the public model name either way. apis are canonical gateway APIs: v1/chat/completions, v1/responses, v1/messages, v1/embeddings.')
param models array

@description('Developers: { key, team, tier?, monthlyUsd? }. key becomes the gateway key name, for example dev-jdoe. team is recorded in the key display name for chargeback. tier is standard (default) or premium; only premium keys reach premiumModels.')
param developers array

@description('Aliases only premium keys may use (G5). Other callers get 503 from that alias: no eligible backend.')
param premiumModels array = [ 'claude-opus-5-5' ]

@description('Optional daily cap per caller in USD beside the monthly budget, so a month cannot be spent in a few days (G1). 0 turns it off.')
param developerDailyUsd int = 0

@description('Default monthly budget per caller, USD. Calendar month, not rolling 30 days.')
param developerMonthlyUsd int = 200

@description('Claims overrides for Entra apps: [{ claims: [{ name, value }], amount }].')
param claimOverrides array = []

param tokensPerMinute int = 400000
param requestsPerMinute int = 120

@description('Public CIDRs allowed to call the gateway: Acme developer egress and app ranges.')
param allowedCidrs array

@allowed([ 'Enabled', 'Disabled' ])
param publicNetworkAccess string = 'Enabled'

var costPolicyId = 'acme-developer-budget'
var dailyPolicyId = 'acme-developer-daily'

// G5: alias backend condition on the runtime key's name (lab 27, "Route by caller instead of by header").
// Entra callers have no key, so they are excluded from premium aliases too.
var premiumKeys = map(filter(developers, d => (d.?tier ?? 'standard') == 'premium'), d => d.key)
var premiumCondition = '@cel(has(authorization.key) && authorization.key.resource.name in [${join(map(premiumKeys, k => '\'${k}\''), ', ')}])'
var foundryAccountName = last(split(foundryAccountId, '/'))
var viaLitellm = routeVia == 'litellm'

// Raw resources on purpose: there is no AVM module for Microsoft.ApiManagement/aigateways yet.
resource gateway 'Microsoft.ApiManagement/aigateways@2026-11-01' = {
  name: gatewayName
  location: location
  tags: tags
  identity: { type: 'SystemAssigned' }
  properties: {
    backend: { subnet: { id: backendSubnetId } }
    publicNetworkAccess: publicNetworkAccess
  }
}

resource workspace 'Microsoft.ApiManagement/aigateways/workspaces@2026-11-01' existing = {
  parent: gateway
  name: 'default'
}

// ---- Backend A: LiteLLM, inside the VNet ----
resource litellmProvider 'Microsoft.ApiManagement/aigateways/workspaces/modelProviders@2026-11-01' = if (viaLitellm) {
  parent: workspace
  name: 'litellm'
  properties: {
    modelProviderType: 'Custom'
    displayName: 'LiteLLM (interim, behind the gateway)'
    description: 'Keeps session ID capture, Langfuse, the system message and guardrails until the gateway can.'
    custom: { endpoint: { url: litellmBaseUrl } }
    authentication: {
      headers: [ { name: 'Authorization', value: 'Bearer ${litellmKeyForGateway}' } ]
    }
  }
}

resource litellmModels 'Microsoft.ApiManagement/aigateways/workspaces/modelProviders/models@2026-11-01' = [for m in models: if (viaLitellm) {
  parent: litellmProvider
  name: m.name
  properties: {
    displayName: m.name
    description: 'Served by LiteLLM as ${m.name}.'
    deployment: { modelName: m.name, modelVersion: m.?version }
    endpoints: [for a in m.apis: { api: a, path: '/${a}' }]
  }
}]

// ---- Backend B: Foundry directly, with the gateway's managed identity ----
module foundryUserRole '../../v3/infra/modules/cognitive-role.bicep' = if (!viaLitellm) {
  name: 'edge-gateway-foundry-user'
  scope: resourceGroup(split(foundryAccountId, '/')[2], split(foundryAccountId, '/')[4])
  params: {
    accountName: foundryAccountName
    principalId: gateway.identity.principalId
    assignmentSeed: gateway.id
  }
}

resource foundryAccount 'Microsoft.CognitiveServices/accounts@2025-04-01-preview' existing = {
  scope: resourceGroup(split(foundryAccountId, '/')[2], split(foundryAccountId, '/')[4])
  name: foundryAccountName
}

resource foundryProvider 'Microsoft.ApiManagement/aigateways/workspaces/modelProviders@2026-11-01' = if (!viaLitellm) {
  parent: workspace
  name: 'foundry-core'
  dependsOn: [ foundryUserRole ]
  properties: {
    modelProviderType: 'Foundry'
    displayName: 'Foundry core'
    foundry: {
      endpoint: { url: endsWith(foundryAccount.properties.endpoint, '/') ? foundryAccount.properties.endpoint : '${foundryAccount.properties.endpoint}/' }
      resourceIds: [ foundryAccountId ]
    }
    authentication: { managedIdentity: { resource: 'https://cognitiveservices.azure.com/' } }
  }
}

// Claude via Foundry needs scripts/import-claude.ps1 (lab 25), so only non-Messages models are declared here.
resource foundryModels 'Microsoft.ApiManagement/aigateways/workspaces/modelProviders/models@2026-11-01' = [for m in filter(models, x => !contains(x.apis, 'v1/messages')): if (!viaLitellm) {
  parent: foundryProvider
  name: m.name
  properties: {
    displayName: m.name
    supportedEndpoints: map(m.apis, a => '/openai/${a}')
    deployment: {
      resourceId: '${foundryAccountId}/deployments/${m.name}'
      modelName: m.name
      modelVersion: m.?version
    }
  }
}]

// ---- Developer keys ----
resource developerKeys 'Microsoft.ApiManagement/aigateways/apiKeys@2026-11-01' = [for d in developers: {
  parent: gateway
  name: d.key
  properties: {
    // The display name carries the team, so telemetry and chargeback can map key -> team.
    displayName: '${d.key} | team=${d.team}'
  }
}]

var keyOverrides = [for (d, i) in developers: {
  apiKeyResourceId: developerKeys[i].id
  amount: d.?monthlyUsd ?? developerMonthlyUsd
}]

var aliasPolicies = [
  { type: 'ipFilter', action: 'Allow', cidrRanges: allowedCidrs }
  { type: 'tokenLimit', count: tokensPerMinute, period: 'minute', counterKey: [ 'identity' ] }
  { type: 'requestRateLimit', count: requestsPerMinute, period: 'minute', counterKey: [ 'identity' ] }
  {
    type: 'costLimit'
    id: costPolicyId
    scope: 'workspace'
    amount: developerMonthlyUsd
    period: 'month'
    counterKey: [ 'identity' ]
    // An override per key only when that developer's amount differs, then the Entra app overrides.
    overrides: concat(filter(keyOverrides, o => o.amount != developerMonthlyUsd), claimOverrides)
  }
]

// Two cost limits with different ids on one alias: untested (EDGE-TEST-PLAN ET-12).
var dailyPolicy = developerDailyUsd > 0 ? [
  {
    type: 'costLimit'
    id: dailyPolicyId
    scope: 'workspace'
    amount: developerDailyUsd
    period: 'day'
    counterKey: [ 'identity' ]
  }
] : []

var aliasModels = viaLitellm ? models : filter(models, x => !contains(x.apis, 'v1/messages'))

resource aliases 'Microsoft.ApiManagement/aigateways/workspaces/aliases@2026-11-01' = [for m in aliasModels: {
  parent: workspace
  name: m.name
  dependsOn: [ litellmModels, foundryModels, developerKeys ]
  properties: {
    aliasName: m.name
    backendModels: [
      {
        resourceId: resourceId('Microsoft.ApiManagement/aigateways/workspaces/modelProviders/models', gatewayName, 'default', viaLitellm ? 'litellm' : 'foundry-core', m.name)
        when: contains(premiumModels, m.name) ? premiumCondition : null
      }
    ]
    policies: concat(aliasPolicies, dailyPolicy)
  }
}]

output gatewayName string = gateway.name
output gatewayId string = gateway.id
output gatewayPrincipalId string = gateway.identity.principalId
output gatewayHost string = gateway.properties.frontend.defaultHostname
output openAiBaseUrl string = 'https://${gateway.properties.frontend.defaultHostname}/default/models/openai/v1'
output anthropicBaseUrl string = 'https://${gateway.properties.frontend.defaultHostname}/default/models/anthropic'
output aliasPolicies array = concat(aliasPolicies, dailyPolicy)
output premiumCondition string = premiumCondition
