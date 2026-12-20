// Batch test only: the pieces the batch run (infra/test/batch-tests.ps1) needs, in the existing resource group.
//
//   two test keys     tcb-dev-a (team platform) and tcb-dev-b (team delivery), so the tests never touch a real
//                     developer's key or budget. The run gives tcb-dev-a a tiny budget override and takes it off again.
//   failover (row 33) a deliberately tiny gpt-5-mini deployment (capacity 1), the alias tcb-tiny-only that calls only
//                     it (to show it answers 429), and the alias tcb-failover, which prefers it and moves a request to
//                     the existing gpt-5.4-nano model when it answers 429. Same pattern as Microsoft's lab 29
//                     (failover-alias.bicep). The backup is a different model so x-ms-served-model tells them apart.
//   embeddings (row 4) tcb-embed-nocs: the existing text-embedding-3-small model with only the token limit, no
//                     content safety, to test whether content safety causes the embedding aliases' 500.
//
// Raw resources on purpose: there is no AVM module for Microsoft.ApiManagement/aigateways, and a single deployment in
// an existing Foundry account has no AVM module either (the AVM account module owns the whole account).
// Remove everything here with ./infra/test/batch-tests.ps1 -Cleanup.
targetScope = 'resourceGroup'

@description('Existing AI Gateway name (main deployment output gatewayName).')
param gatewayName string

@description('Existing Foundry account (main deployment output foundryName).')
param foundryAccountName string

@description('The gateway\'s existing Foundry provider (gateway.bicep names it foundry-models).')
param providerName string = 'foundry-models'

@description('Existing backend model used as the failover backup. A different model from the primary, so x-ms-served-model shows which one answered. It must already be registered under the provider.')
param backupModelName string = 'gpt-5.4-nano'

@description('Existing embedding model behind the test alias without content safety.')
param embeddingModelName string = 'text-embedding-3-small'

param tokensPerMinute int = 100000

@description('Test keys: [{ key, team }]. The team goes in the display name, as gateway.bicep does for developers.')
param testKeys array = [
  { key: 'tcb-dev-a', team: 'platform' }
  { key: 'tcb-dev-b', team: 'delivery' }
]

@description('Tiny primary deployment for the failover test. Capacity 1 (thousand tokens per minute) answers 429 after a couple of calls.')
param primaryDeploymentName string = 'gpt-5-mini-tiny'
param primaryModelVersion string = '2025-08-07'
@minValue(1)
param primaryCapacity int = 1

param failoverAliasName string = 'tcb-failover'
param tinyOnlyAliasName string = 'tcb-tiny-only'
param noSafetyAliasName string = 'tcb-embed-nocs'

resource gateway 'Microsoft.ApiManagement/aigateways@2026-11-01' existing = {
  name: gatewayName
}

resource workspace 'Microsoft.ApiManagement/aigateways/workspaces@2026-11-01' existing = {
  parent: gateway
  name: 'default'
}

resource provider 'Microsoft.ApiManagement/aigateways/workspaces/modelProviders@2026-11-01' existing = {
  parent: workspace
  name: providerName
}

resource backup 'Microsoft.ApiManagement/aigateways/workspaces/modelProviders/models@2026-11-01' existing = {
  parent: provider
  name: backupModelName
}

resource embeddingModel 'Microsoft.ApiManagement/aigateways/workspaces/modelProviders/models@2026-11-01' existing = {
  parent: provider
  name: embeddingModelName
}

resource foundry 'Microsoft.CognitiveServices/accounts@2025-04-01-preview' existing = {
  name: foundryAccountName
}

resource keys 'Microsoft.ApiManagement/aigateways/apiKeys@2026-11-01' = [for k in testKeys: {
  parent: gateway
  name: k.key
  properties: {
    displayName: '${k.key} | team=${k.team}'
  }
}]

// GlobalStandard is billed per token, so the tiny deployment costs nothing while idle.
resource tinyDeployment 'Microsoft.CognitiveServices/accounts/deployments@2025-04-01-preview' = {
  parent: foundry
  name: primaryDeploymentName
  sku: {
    name: 'GlobalStandard'
    capacity: primaryCapacity
  }
  properties: {
    model: {
      format: 'OpenAI'
      name: 'gpt-5-mini'
      version: primaryModelVersion
    }
  }
}

// The gateway calls the Foundry deployment that deployment.modelName names, so it matches the deployment name.
resource primary 'Microsoft.ApiManagement/aigateways/workspaces/modelProviders/models@2026-11-01' = {
  parent: provider
  name: primaryDeploymentName
  properties: {
    displayName: primaryDeploymentName
    description: 'Batch test: tiny primary of the ${failoverAliasName} alias.'
    supportedEndpoints: [
      '/openai/v1/chat/completions'
      '/openai/v1/responses'
    ]
    deployment: {
      resourceId: tinyDeployment.id
      modelName: primaryDeploymentName
      modelVersion: primaryModelVersion
    }
  }
}

// A 429 from a backend moves the request to the next backend at once and keeps the throttled one out for 30 seconds
// (lab 29). maxRetryAttempts must be above 0, or a matching rule has nowhere to send the request (lab 29: empty 503).
resource failoverAlias 'Microsoft.ApiManagement/aigateways/workspaces/aliases@2026-11-01' = {
  parent: workspace
  name: failoverAliasName
  properties: {
    aliasName: failoverAliasName
    description: 'Batch test: prefers ${primaryDeploymentName}, fails over to ${backupModelName} on 429.'
    backendModels: [
      { resourceId: primary.id, priority: 0, weight: 1 }
      { resourceId: backup.id, priority: 1, weight: 1 }
    ]
    selectionOrder: [ 'priority' ]
    maxRetryAttempts: 3
    failures: [
      { when: '@cel(response != null && response.status_code == 429)', excludeFor: 'PT30S' }
    ]
  }
}

// The tiny deployment alone, with no failover, so the test can show that it answers 429.
resource tinyOnlyAlias 'Microsoft.ApiManagement/aigateways/workspaces/aliases@2026-11-01' = {
  parent: workspace
  name: tinyOnlyAliasName
  properties: {
    aliasName: tinyOnlyAliasName
    description: 'Batch test: only ${primaryDeploymentName}, no failover.'
    backendModels: [
      { resourceId: primary.id, priority: 0, weight: 1 }
    ]
  }
}

// Same embedding model as text-embedding-3-small, with the token limit the main aliases carry and no content safety.
resource noSafetyAlias 'Microsoft.ApiManagement/aigateways/workspaces/aliases@2026-11-01' = {
  parent: workspace
  name: noSafetyAliasName
  properties: {
    aliasName: noSafetyAliasName
    description: 'Batch test: ${embeddingModelName} without content safety.'
    backendModels: [
      { resourceId: embeddingModel.id }
    ]
    policies: [
      {
        type: 'tokenLimit'
        scope: 'resource'
        count: tokensPerMinute
        period: 'minute'
        counterKey: [ 'identity' ]
      }
    ]
  }
}

output keyIds array = [for (k, i) in testKeys: keys[i].id]
output keyNames array = [for (k, i) in testKeys: keys[i].name]
output failoverAlias string = failoverAlias.name
output primaryModelId string = primary.id
output tinyDeploymentName string = tinyDeployment.name
