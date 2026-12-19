// v4: Azure AI Gateway at the edge, LiteLLM behind it as an interim. This is the shape in Acme's requirements
// ("That is why Acme wants APIM at the edge", section 5.8; "LiteLLM-behind-APIM a supportable interim", question 2).
//
//   developers -> AI Gateway (per-developer key, USD per calendar month, rate limits, IP filter)
//                   -> LiteLLM, internal only (session ID, Langfuse, system message)  [routeVia = 'litellm']
//                   -> or Foundry directly with the gateway's identity                 [routeVia = 'foundry']
//                        -> Foundry core (no keys, private)
//   developers -> LiteLLM directly, private network, images and rerank only -> Foundry media
//   Azure: resource-group budgets (actual and forecast), inherited cost tags, spend alerts (from v3)
//
// docs/GAPS.md lists what this shape does not cover. docs/EDGE-TEST-PLAN.md lists the tests that decide whether
// routeVia can stay 'litellm'.
targetScope = 'subscription'

param environmentName string
param location string
param gatewayName string = take('aigw-${environmentName}', 24)
param tags object = {
  owner: 'platform-team'
  costCenter: 'ai-platform'
  workload: 'ai-gateway'
  environment: environmentName
}

@allowed([ 'litellm', 'foundry' ])
param routeVia string = 'litellm'

// ---------- Cost ----------
param monthlyBudget int = 7000
param budgetStartDate string = utcNow('yyyy-MM-01')
param costAlertEmails array
param dailySpendAlertUsd int = 400

@description('USD per developer per calendar month at the gateway.')
param developerMonthlyUsd int = 200

@description('Developers: [{ key: "dev-jdoe", team: "platform", tier?: "premium", monthlyUsd?: 300 }].')
param developers array

@description('Aliases only premium-tier keys may call (G5).')
param premiumModels array = [ 'claude-opus-5-5' ]

@description('Optional daily cap per caller beside the monthly one (G1). 0 = off.')
param developerDailyUsd int = 0

@description('Team budgets for the hard stop (G6): [{ team, monthlyUsd }].')
param teams array = []
param enforceTeams bool = true
param deployOtelCollector bool = true

param claimOverrides array = []
param tokensPerMinute int = 400000
param requestsPerMinute int = 120

// ---------- Network ----------
param vnetAddressPrefix string = '10.40.0.0/22'

@description('Public egress CIDRs of Acme developers and of any Entra apps. Required: the gateway allows nothing else.')
param gatewayAllowedCidrs array

@description('Private CIDRs from which developers reach LiteLLM for images and rerank.')
param developerPrivateCidrs array = []

param operatorCidrs array = []
param operatorPrincipalIds array = []

// ---------- Models ----------
param coreDeployments array = [
  {
    name: 'gpt-5-mini'
    model: { format: 'OpenAI', name: 'gpt-5-mini', version: '2025-08-07' }
    sku: { name: 'GlobalStandard', capacity: 100 }
  }
  {
    name: 'text-embedding-3-large'
    model: { format: 'OpenAI', name: 'text-embedding-3-large', version: '1' }
    sku: { name: 'GlobalStandard', capacity: 50 }
  }
]
param mediaDeployments array = []

@description('What the gateway publishes. name = LiteLLM model_name = Foundry deployment name.')
param gatewayModels array = [
  { name: 'gpt-5-mini', apis: [ 'v1/chat/completions', 'v1/responses' ] }
  { name: 'text-embedding-3-large', apis: [ 'v1/embeddings' ] }
  { name: 'claude-sonnet-5-5', apis: [ 'v1/messages' ] }
  { name: 'claude-opus-5-5', apis: [ 'v1/messages' ] }
  { name: 'claude-haiku-5-5', apis: [ 'v1/messages' ] }
]

// ---------- LiteLLM ----------
param litellmImage string
param litellmVersion string
param langfuseHost string = ''
param zoneRedundant bool = false

@secure()
param litellmMasterKey string
@secure()
param litellmSaltKey string
@secure()
param litellmKeyForGateway string
@secure()
param postgresAdminPassword string
@secure()
param langfusePublicKey string = ''
@secure()
param langfuseSecretKey string = ''

param promptReaderPrincipalIds array = []

var rgName = 'rg-${environmentName}-aigw'

module rg 'br/public:avm/res/resources/resource-group:0.4.4' = {
  name: 'v4-resource-group'
  params: {
    name: rgName
    location: location
    tags: tags
  }
}

module foundation '../../v3/infra/foundation.bicep' = {
  name: 'v4-foundation'
  scope: resourceGroup(rgName)
  dependsOn: [ rg ]
  params: {
    baseName: environmentName
    location: location
    tags: tags
    vnetAddressPrefix: vnetAddressPrefix
    coreDeployments: coreDeployments
    mediaDeployments: mediaDeployments
  }
}

module litellm 'litellm-behind.bicep' = {
  name: 'v4-litellm'
  scope: resourceGroup(rgName)
  dependsOn: [ rg ]
  params: {
    baseName: environmentName
    location: location
    tags: tags
    vnetResourceId: foundation.outputs.vnetResourceId
    litellmSubnetId: foundation.outputs.litellmSubnetId
    privateEndpointSubnetId: foundation.outputs.privateEndpointSubnetId
    postgresDnsZoneId: foundation.outputs.postgresDnsZoneId
    redisDnsZoneId: foundation.outputs.redisDnsZoneId
    keyVaultDnsZoneId: foundation.outputs.keyVaultDnsZoneId
    logAnalyticsWorkspaceId: foundation.outputs.workspaceResourceId
    coreFoundryAccountName: foundation.outputs.foundryCoreName
    coreFoundryEndpoint: foundation.outputs.foundryCoreEndpoint
    mediaFoundryAccountName: foundation.outputs.foundryMediaName
    mediaFoundryEndpoint: foundation.outputs.foundryMediaEndpoint
    // Same split as foundation.bicep: the gateway subnet is the first /26.
    gatewaySubnetCidr: cidrSubnet(vnetAddressPrefix, 26, 0)
    developerPrivateCidrs: developerPrivateCidrs
    litellmImage: litellmImage
    litellmVersion: litellmVersion
    litellmMasterKey: litellmMasterKey
    litellmSaltKey: litellmSaltKey
    litellmKeyForGateway: litellmKeyForGateway
    postgresAdminPassword: postgresAdminPassword
    langfuseHost: langfuseHost
    langfusePublicKey: langfusePublicKey
    langfuseSecretKey: langfuseSecretKey
    operatorCidrs: operatorCidrs
    operatorPrincipalIds: operatorPrincipalIds
    zoneRedundant: zoneRedundant
  }
}

module gateway 'gateway-edge.bicep' = {
  name: 'v4-gateway'
  scope: resourceGroup(rgName)
  dependsOn: [ rg ]
  params: {
    gatewayName: gatewayName
    location: location
    tags: tags
    backendSubnetId: foundation.outputs.gatewaySubnetId
    routeVia: routeVia
    litellmBaseUrl: litellm.outputs.litellmUrl
    litellmKeyForGateway: litellmKeyForGateway
    foundryAccountId: foundation.outputs.foundryCoreId
    models: gatewayModels
    developers: developers
    developerMonthlyUsd: developerMonthlyUsd
    premiumModels: premiumModels
    developerDailyUsd: developerDailyUsd
    claimOverrides: claimOverrides
    tokensPerMinute: tokensPerMinute
    requestsPerMinute: requestsPerMinute
    allowedCidrs: gatewayAllowedCidrs
  }
}

module finops '../../v3/infra/finops.bicep' = {
  name: 'v4-finops'
  scope: resourceGroup(rgName)
  dependsOn: [ rg ]
  params: {
    baseName: environmentName
    location: location
    tags: tags
    workspaceResourceId: foundation.outputs.workspaceResourceId
    alertEmails: costAlertEmails
    dailySpendAlertUsd: dailySpendAlertUsd
  }
}

module ops 'ops-behind.bicep' = {
  name: 'v4-ops'
  scope: resourceGroup(rgName)
  dependsOn: [ rg ]
  params: {
    baseName: environmentName
    location: location
    tags: tags
    environmentResourceId: litellm.outputs.environmentResourceId
    gatewayName: gateway.outputs.gatewayName
    workspaceName: foundation.outputs.workspaceName
    appInsightsName: foundation.outputs.appInsightsName
    keyVaultName: litellm.outputs.keyVaultName
    actionGroupId: finops.outputs.actionGroupId
    litellmUrl: litellm.outputs.litellmUrl
    developers: developers
    developerMonthlyUsd: developerMonthlyUsd
    teams: teams
    enforceTeams: enforceTeams
    premiumModels: premiumModels
    premiumCondition: gateway.outputs.premiumCondition
    deployOtelCollector: deployOtelCollector
    developerPrivateCidrs: developerPrivateCidrs
  }
}

module access '../../v2/infra/access.bicep' = {
  name: 'v4-access'
  scope: resourceGroup(rgName)
  dependsOn: [ rg ]
  params: {
    workspaceName: foundation.outputs.workspaceName
    promptReaderPrincipalIds: promptReaderPrincipalIds
  }
}

// Azure budgets on the resource group: one on actual spend, one on forecast, both to the cost action group.
module budgetActual 'br/public:avm/res/consumption/budget:0.3.8' = {
  name: 'v4-budget-actual'
  params: {
    name: 'budget-${environmentName}-aigw-actual'
    amount: monthlyBudget
    category: 'Cost'
    resetPeriod: 'Monthly'
    startDate: budgetStartDate
    contactEmails: costAlertEmails
    actionGroups: [ finops.outputs.actionGroupId ]
    thresholds: [ 50, 80, 100 ]
    thresholdType: 'Actual'
    resourceGroupFilter: [ rgName ]
  }
}

module budgetForecast 'br/public:avm/res/consumption/budget:0.3.8' = {
  name: 'v4-budget-forecast'
  params: {
    name: 'budget-${environmentName}-aigw-forecast'
    amount: monthlyBudget
    category: 'Cost'
    resetPeriod: 'Monthly'
    startDate: budgetStartDate
    contactEmails: costAlertEmails
    actionGroups: [ finops.outputs.actionGroupId ]
    thresholds: [ 90, 100, 110 ]
    thresholdType: 'Forecasted'
    resourceGroupFilter: [ rgName ]
  }
}

output resourceGroupName string = rg.outputs.name
output gatewayName string = gateway.outputs.gatewayName
output gatewayId string = gateway.outputs.gatewayId
output gatewayPrincipalId string = gateway.outputs.gatewayPrincipalId
output gatewayOpenAiBaseUrl string = gateway.outputs.openAiBaseUrl
output gatewayAnthropicBaseUrl string = gateway.outputs.anthropicBaseUrl
output aliasPolicies array = gateway.outputs.aliasPolicies
output litellmUrl string = litellm.outputs.litellmUrl
output keyVaultName string = litellm.outputs.keyVaultName
output appInsightsId string = foundation.outputs.appInsightsId
output workspaceName string = foundation.outputs.workspaceName
output workspaceResourceId string = foundation.outputs.workspaceResourceId
output budgetSyncJobName string = ops.outputs.budgetSyncJobName
output otelCollectorUrl string = ops.outputs.otelCollectorUrl
