// v3: LiteLLM in front, Azure AI Gateway as the only path to the text models, three cost layers.
//
//   developers (Claude Code, Codex, OpenCode)
//     -> LiteLLM            per-developer USD 200 / rolling 30 days, team budgets, model allow-lists, TPM/RPM
//        -> AI Gateway      org backstop on LiteLLM's key, budgets for Entra apps, PTU-first routing
//           -> Foundry core (text, Claude, embeddings; only the gateway's identity has a role)
//        -> Foundry media   (images, rerank; only LiteLLM's identity has a role)
//   Azure: resource-group budgets (actual and forecast), inherited cost tags, spend alerts, reconciliation
//
// Deploy with scripts/deploy.ps1, which generates the secrets and passes them in. docs/COST-COVERAGE.md maps each
// cost requirement to the resource here that meets it.
targetScope = 'subscription'

@description('Short environment name, for example acme-pilot.')
param environmentName string

param location string

param gatewayName string = take('aigw-${environmentName}', 24)

param tags object = {
  owner: 'platform-team'
  costCenter: 'ai-platform'
  workload: 'ai-gateway'
  environment: environmentName
}

// ---------- Azure cost layer ----------
@description('Monthly Azure budget for the resource group, in the billing currency. Developer spend (26 x 200) plus the platform itself.')
param monthlyBudget int = 7000

param budgetStartDate string = utcNow('yyyy-MM-01')

@description('Who receives budget and spend alerts.')
param costAlertEmails array

@description('Alert when AI Gateway estimated spend in one UTC day passes this many USD.')
param dailySpendAlertUsd int = 400

// ---------- AI Gateway cost layer ----------
@description('Org-wide monthly backstop on LiteLLM\'s key, in USD. Above the sum of developer budgets.')
param litellmMonthlyBackstopUsd int = 6000

@description('Monthly budget per Entra app or agent calling the gateway directly, in USD.')
param defaultCallerMonthlyUsd int = 200

param claimOverrides array = []

@description('Egress CIDRs of Entra apps that may call the gateway directly. LiteLLM\'s NAT IP is always allowed.')
param appCidrs array = []

param gatewayPublicNetworkAccess string = 'Enabled'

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

@description('What the gateway publishes from the core account: { name, version?, endpoints[] }.')
param gatewayModels array = [
  { name: 'gpt-5-mini', version: '2025-08-07', endpoints: [ '/openai/v1/chat/completions', '/openai/v1/responses' ] }
  { name: 'text-embedding-3-large', version: '1', endpoints: [ '/openai/v1/embeddings' ] }
]

@description('Aliases with PTU-first targets, for example { name: "gpt-5", targets: [{ model: "gpt-5-ptu", priority: 0 }, { model: "gpt-5", priority: 1 }] }. Empty means one alias per model.')
param gatewayAliases array = []

param mediaDeployments array = []

// ---------- LiteLLM ----------
param litellmImage string
param litellmVersion string
param developerCidrs array = []
param operatorCidrs array = []
param operatorPrincipalIds array = []
param langfuseHost string = ''
param zoneRedundant bool = false

@secure()
param litellmMasterKey string
@secure()
param litellmSaltKey string
@secure()
param aiGatewayUpstreamKey string
@secure()
param postgresAdminPassword string
@secure()
param langfusePublicKey string = ''
@secure()
param langfuseSecretKey string = ''

// ---------- Evidence access (unchanged from v2) ----------
param promptReaderPrincipalIds array = []

var rgName = 'rg-${environmentName}-aigw'

resource rg 'Microsoft.Resources/resourceGroups@2024-03-01' = {
  name: rgName
  location: location
  tags: tags
}

module foundation 'foundation.bicep' = {
  name: 'v3-foundation'
  scope: rg
  params: {
    baseName: environmentName
    location: location
    tags: tags
    coreDeployments: coreDeployments
    mediaDeployments: mediaDeployments
  }
}

module gateway 'gateway.bicep' = {
  name: 'v3-gateway'
  scope: rg
  params: {
    gatewayName: gatewayName
    location: location
    tags: tags
    backendSubnetId: foundation.outputs.gatewaySubnetId
    foundryAccountId: foundation.outputs.foundryCoreId
    models: gatewayModels
    aliasDefinitions: gatewayAliases
    publicNetworkAccess: gatewayPublicNetworkAccess
    litellmUpstreamKey: aiGatewayUpstreamKey
    litellmMonthlyBackstopUsd: litellmMonthlyBackstopUsd
    defaultCallerMonthlyUsd: defaultCallerMonthlyUsd
    claimOverrides: claimOverrides
    allowedCidrs: concat([ '${foundation.outputs.litellmEgressIp}/32' ], appCidrs)
  }
}

module litellm 'litellm.bicep' = {
  name: 'v3-litellm'
  scope: rg
  params: {
    baseName: environmentName
    location: location
    tags: tags
    litellmSubnetId: foundation.outputs.litellmSubnetId
    privateEndpointSubnetId: foundation.outputs.privateEndpointSubnetId
    postgresDnsZoneId: foundation.outputs.postgresDnsZoneId
    redisDnsZoneId: foundation.outputs.redisDnsZoneId
    keyVaultDnsZoneId: foundation.outputs.keyVaultDnsZoneId
    logAnalyticsWorkspaceId: foundation.outputs.workspaceResourceId
    mediaFoundryAccountName: foundation.outputs.foundryMediaName
    mediaFoundryEndpoint: foundation.outputs.foundryMediaEndpoint
    aiGatewayOpenAiBaseUrl: gateway.outputs.openAiBaseUrl
    aiGatewayAnthropicBaseUrl: gateway.outputs.anthropicBaseUrl
    litellmImage: litellmImage
    litellmVersion: litellmVersion
    litellmMasterKey: litellmMasterKey
    litellmSaltKey: litellmSaltKey
    aiGatewayUpstreamKey: aiGatewayUpstreamKey
    postgresAdminPassword: postgresAdminPassword
    langfuseHost: langfuseHost
    langfusePublicKey: langfusePublicKey
    langfuseSecretKey: langfuseSecretKey
    developerCidrs: developerCidrs
    operatorCidrs: operatorCidrs
    operatorPrincipalIds: operatorPrincipalIds
    zoneRedundant: zoneRedundant
  }
}

module finops 'finops.bicep' = {
  name: 'v3-finops'
  scope: rg
  params: {
    baseName: environmentName
    location: location
    tags: tags
    workspaceResourceId: foundation.outputs.workspaceResourceId
    alertEmails: costAlertEmails
    dailySpendAlertUsd: dailySpendAlertUsd
  }
}

module access '../../v2/infra/access.bicep' = {
  name: 'v3-access'
  scope: rg
  params: {
    workspaceName: foundation.outputs.workspaceName
    promptReaderPrincipalIds: promptReaderPrincipalIds
  }
}

// Azure budgets on the resource group: one on actual spend, one on forecast, both to the cost action group.
module budgetActual 'br/public:avm/res/consumption/budget:0.3.8' = {
  name: 'v3-budget-actual'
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
  name: 'v3-budget-forecast'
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

output resourceGroupName string = rg.name
output litellmUrl string = litellm.outputs.litellmUrl
output keyVaultName string = litellm.outputs.keyVaultName
output gatewayName string = gateway.outputs.gatewayName
output gatewayId string = gateway.outputs.gatewayId
output gatewayPrincipalId string = gateway.outputs.gatewayPrincipalId
output gatewayOpenAiBaseUrl string = gateway.outputs.openAiBaseUrl
output litellmKeyId string = gateway.outputs.litellmKeyId
output aliasPolicies array = gateway.outputs.aliasPolicies
output litellmEgressIp string = foundation.outputs.litellmEgressIp
output appInsightsId string = foundation.outputs.appInsightsId
output workspaceName string = foundation.outputs.workspaceName
output foundryCoreName string = foundation.outputs.foundryCoreName
output foundryMediaName string = foundation.outputs.foundryMediaName
