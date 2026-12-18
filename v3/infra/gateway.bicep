// Azure AI Gateway in the v3 architecture: the only path from LiteLLM (and from Entra-authenticated apps) to the
// core Foundry account. Its job here is the org-level cost layer, not the per-developer one:
//
//   - one runtime key for LiteLLM ("litellm-upstream"). Developers never hold an AI Gateway key, so nobody can
//     skip LiteLLM's per-developer budget, session ID and tags.
//   - costLimit, the same policy id on every alias with scope 'workspace', so ONE dollar counter per caller runs
//     across all aliases (Learn: AiGatewayPolicyScope "Aggregate counters across the workspace").
//       * the LiteLLM key gets an override: the org-wide monthly backstop for all developer traffic
//       * any other caller (an Entra app or agent) gets defaultCallerMonthlyUsd, unless a claims override matches
//   - tokenLimit per caller per minute, a burst guard. LiteLLM enforces the per-developer TPM/RPM.
//   - ipFilter: only LiteLLM's NAT IP and the CIDRs you list may call the gateway.
//   - PTU first: an alias can list several targets with priorities, so provisioned deployments are used before
//     pay-as-you-go ones (row 33).
//
// The workspace resource ('default') supports GET and PATCH only, not PUT, so gateway-wide policies cannot be
// declared in Bicep. The policies are therefore on every alias, as in Microsoft's lab 07.
targetScope = 'resourceGroup'

@minLength(1)
@maxLength(24)
param gatewayName string

param location string = resourceGroup().location
param tags object = {}

@description('Delegated subnet for the gateway\'s outbound traffic to Foundry.')
param backendSubnetId string

@description('Resource ID of the core Foundry account.')
param foundryAccountId string

@description('Models to publish. Each is a Foundry deployment name with the routes it serves: { name, version?, endpoints[] }.')
param models array

@description('Aliases. Each is { name, targets: [{ model, priority? , weight? }] }. Lower priority is used first, so put a PTU deployment at 0 and its pay-as-you-go twin at 1. Empty means one alias per model.')
param aliasDefinitions array = []

@allowed([ 'Enabled', 'Disabled' ])
param publicNetworkAccess string = 'Enabled'

@description('Runtime key for LiteLLM. Set on create so it can also go into Key Vault without being read back.')
@secure()
param litellmUpstreamKey string

@description('Org-wide monthly backstop for all LiteLLM traffic through the gateway, in USD. Set above the sum of developer budgets (26 x 200 = 5,200) so it only trips if LiteLLM\'s own budgets fail.')
param litellmMonthlyBackstopUsd int = 6000

@description('Monthly budget, in USD, for any other caller (each Entra app or agent identity counts separately).')
param defaultCallerMonthlyUsd int = 200

@description('Extra budget overrides for Entra callers: [{ claims: [{ name, value }], amount }]. First match wins.')
param claimOverrides array = []

@description('Tokens per minute per caller on each alias. LiteLLM is one caller carrying every developer, so keep this high and let LiteLLM limit each developer.')
param tokensPerMinute int = 2000000

@description('Public IPs or CIDRs allowed to call the gateway: LiteLLM\'s NAT IP is added by main.bicep. Add the egress ranges of any Entra apps. Empty turns the filter off.')
param allowedCidrs array = []

var foundryAccountName = last(split(foundryAccountId, '/'))

// A fixed string, so scripts/import-claude.ps1 and any later alias join the same counter.
var costPolicyId = 'acme-cost-backstop'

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

module foundryUserRole 'modules/cognitive-role.bicep' = {
  name: 'gateway-foundry-user'
  scope: resourceGroup(split(foundryAccountId, '/')[2], split(foundryAccountId, '/')[4])
  params: {
    accountName: foundryAccountName
    principalId: gateway.identity.principalId
    assignmentSeed: gateway.id
  }
}

resource provider 'Microsoft.ApiManagement/aigateways/workspaces/modelProviders@2026-11-01' = {
  parent: workspace
  name: 'foundry-core'
  dependsOn: [ foundryUserRole ]
  properties: {
    modelProviderType: 'Foundry'
    displayName: 'Foundry core (text and embeddings)'
    description: 'Managed-identity Foundry provider. The only identity with a role on this account is the gateway.'
    foundry: {
      endpoint: { url: foundryEndpoint }
      resourceIds: [ foundryAccountId ]
    }
    authentication: {
      managedIdentity: { resource: 'https://cognitiveservices.azure.com/' }
    }
  }
}

resource modelResources 'Microsoft.ApiManagement/aigateways/workspaces/modelProviders/models@2026-11-01' = [for m in models: {
  parent: provider
  name: m.name
  properties: {
    displayName: m.name
    description: 'Foundry deployment ${m.name}.'
    supportedEndpoints: m.endpoints
    deployment: {
      resourceId: '${foundryAccountId}/deployments/${m.name}'
      modelName: m.?modelName ?? m.name
      modelVersion: m.?version
    }
  }
}]

resource litellmKey 'Microsoft.ApiManagement/aigateways/apiKeys@2026-11-01' = {
  parent: gateway
  name: 'litellm-upstream'
  properties: {
    displayName: 'LiteLLM upstream (all developer traffic)'
    primaryKey: litellmUpstreamKey
  }
}

var budgetOverrides = concat(
  [ { apiKeyResourceId: litellmKey.id, amount: litellmMonthlyBackstopUsd } ],
  claimOverrides
)

var ipPolicy = empty(allowedCidrs) ? [] : [
  {
    type: 'ipFilter'
    action: 'Allow'
    cidrRanges: allowedCidrs
  }
]

// The same list goes on every alias, and is an output so scripts/import-claude.ps1 applies exactly this list to
// the Claude aliases.
var aliasPolicies = concat(ipPolicy, [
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
    amount: defaultCallerMonthlyUsd
    period: 'month'
    counterKey: [ 'identity' ]
    overrides: budgetOverrides
  }
])

var effectiveAliases = empty(aliasDefinitions)
  ? map(models, m => { name: m.name, targets: [ { model: m.name, priority: 0 } ] })
  : aliasDefinitions

resource aliases 'Microsoft.ApiManagement/aigateways/workspaces/aliases@2026-11-01' = [for a in effectiveAliases: {
  parent: workspace
  name: a.name
  dependsOn: [ modelResources ]
  properties: {
    aliasName: a.name
    backendModels: [for t in a.targets: {
      resourceId: resourceId('Microsoft.ApiManagement/aigateways/workspaces/modelProviders/models', gatewayName, 'default', provider.name, t.model)
      priority: t.?priority ?? 0
      weight: t.?weight ?? 1
    }]
    // One more attempt per extra target, so a 429 on the PTU deployment can spill to pay-as-you-go.
    // Spillover behaviour on 429 is UNVERIFIED: COST-TEST-PLAN.md CT-09 proves it.
    maxRetryAttempts: length(a.targets) - 1
    policies: aliasPolicies
  }
}]

output gatewayName string = gateway.name
output gatewayId string = gateway.id
output gatewayPrincipalId string = gateway.identity.principalId
output gatewayHost string = gateway.properties.frontend.defaultHostname
output openAiBaseUrl string = 'https://${gateway.properties.frontend.defaultHostname}/default/models/openai/v1'
output anthropicBaseUrl string = 'https://${gateway.properties.frontend.defaultHostname}/default/models/anthropic'
output providerName string = provider.name
output litellmKeyId string = litellmKey.id
output aliasPolicies array = aliasPolicies
