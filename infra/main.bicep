// Entry point. Deploys, in one subscription-scope run:
//   1. a resource group
//   2. the foundation (network, private DNS, Foundry with no keys and no public access, Log Analytics, evidence
//      archive, Application Insights)
//   3. the gateway with its Foundry provider, models and aliases
//   4. the restricted reader role for prompt bodies
//   5. an Azure cost budget with alerts, scoped to the resource group
// The telemetry exporter is NOT here: it must wait for Azure to create the OTLP endpoints and for one role grant
// that Bicep cannot make. scripts/connect-telemetry.ps1 does that part. Run order is in RUNBOOK.md.
targetScope = 'subscription'

@description('Short environment name, used in names. Lower case letters and numbers.')
@minLength(2)
@maxLength(12)
param environmentName string

@description('Region for everything. Use one where the AI Gateway and your Foundry models are available.')
param location string

@description('Gateway name (24 characters or fewer).')
@maxLength(24)
param gatewayName string = take('aigw-${environmentName}', 24)

@description('Required tags. The tag names follow the FinOps notes: owner, cost center, workload, environment.')
param tags object = {
  owner: 'platform-team'
  costCenter: 'replace-me'
  workload: 'ai-gateway'
  environment: 'poc'
}

@description('Monthly Azure budget for the resource group, in the billing currency.')
param monthlyBudget int = 1000

@description('Who gets the budget alerts.')
param budgetContactEmails array

@description('First day of the current month. The budget needs this; the default fills it in.')
param budgetStartDate string = utcNow('yyyy-MM-01')

@description('Object IDs allowed to read prompt and response bodies (for example Legal).')
param promptReaderPrincipalIds array = []

@description('Dollar budget per developer. Fixed calendar window, see gateway.bicep.')
param developerBudgetAmount int = 200

@allowed([ 'hour', 'day', 'week', 'month', 'year' ])
param developerBudgetPeriod string = 'month'

@description('OpenAI-family models, mirroring the mix in Acme\'s catalogue (15 OpenAI-family aliases: Responses, chat, embeddings, images). name is the alias developers call; swap in Acme\'s own alias names here. apis: chat, responses, embeddings. Image generation and edit (row 5) and rerank (row 6) are not here: the gateway has no route for them. Claude (7 aliases) is added after deployment with scripts/import-claude.ps1. capacity is GlobalStandard thousands of tokens per minute.')
param models array = [
  // Responses aliases for Codex (Acme row 2: two Responses-API aliases)
  { name: 'gpt-5.3-codex', model: 'gpt-5.3-codex', version: '2026-02-24', apis: [ 'responses' ] }
  { name: 'gpt-5.1-codex-mini', model: 'gpt-5.1-codex-mini', version: '2025-11-13', apis: [ 'responses' ] }
  // Chat aliases (row 3). These models also answer on Responses.
  { name: 'gpt-5.5', model: 'gpt-5.5', version: '2026-04-24', apis: [ 'chat', 'responses' ] }
  { name: 'gpt-5.4', model: 'gpt-5.4', version: '2026-03-05', apis: [ 'chat', 'responses' ] }
  { name: 'gpt-5.4-mini', model: 'gpt-5.4-mini', version: '2026-03-17', apis: [ 'chat', 'responses' ] }
  { name: 'gpt-5.4-nano', model: 'gpt-5.4-nano', version: '2026-03-17', apis: [ 'chat', 'responses' ] }
  { name: 'gpt-5.1', model: 'gpt-5.1', version: '2025-11-13', apis: [ 'chat', 'responses' ] }
  { name: 'gpt-5-mini', model: 'gpt-5-mini', version: '2025-08-07', apis: [ 'chat', 'responses' ] }
  { name: 'gpt-5.6-terra', model: 'gpt-5.6-terra', version: '2026-07-09', apis: [ 'chat', 'responses' ] }
  // Embeddings (row 4: three aliases)
  { name: 'text-embedding-3-large', model: 'text-embedding-3-large', version: '1', apis: [ 'embeddings' ] }
  { name: 'text-embedding-3-small', model: 'text-embedding-3-small', version: '1', apis: [ 'embeddings' ] }
  { name: 'text-embedding-ada-002', model: 'text-embedding-ada-002', version: '2', apis: [ 'embeddings' ] }
]

@description('GlobalStandard capacity per model, in thousands of tokens per minute, unless a model sets capacity.')
param defaultModelCapacity int = 50

@description('One gateway key per developer: [{ key, team, monthlyUsd? }]. Team is recorded on the key for cost roll-up.')
param developers array = []

@description('Alert when estimated gateway spend in one UTC day passes this many USD.')
param dailySpendAlertUsd int = 100

@description('Set to Disabled only once an inbound private endpoint exists (preview, needs subscription access).')
@allowed([ 'Enabled', 'Disabled' ])
param gatewayPublicNetworkAccess string = 'Enabled'

var rgName = 'rg-${environmentName}-aigw'

module rg 'br/public:avm/res/resources/resource-group:0.4.4' = {
  name: 'resource-group'
  params: {
    name: rgName
    location: location
    tags: tags
  }
}

module foundation 'modules/network-foundry.bicep' = {
  name: 'foundation'
  scope: resourceGroup(rgName)
  dependsOn: [ rg ]
  params: {
    baseName: environmentName
    location: location
    tags: tags
    openAiDeployments: [for m in models: {
      name: m.name
      model: { format: 'OpenAI', name: m.model, version: m.version }
      sku: { name: m.?sku ?? 'GlobalStandard', capacity: m.?capacity ?? defaultModelCapacity }
    }]
  }
}

module gateway 'modules/gateway.bicep' = {
  name: 'gateway'
  scope: resourceGroup(rgName)
  dependsOn: [ rg ]
  params: {
    gatewayName: gatewayName
    location: location
    tags: tags
    backendSubnetId: foundation.outputs.gatewaySubnetId
    foundryAccountId: foundation.outputs.foundryResourceId
    publicNetworkAccess: gatewayPublicNetworkAccess
    budgetAmount: developerBudgetAmount
    budgetPeriod: developerBudgetPeriod
    developers: developers
    deployments: map(models, m => { name: m.name, version: m.version, apis: m.apis })
  }
}

module access 'modules/prompt-access.bicep' = {
  name: 'access'
  scope: resourceGroup(rgName)
  dependsOn: [ rg ]
  params: {
    workspaceName: foundation.outputs.workspaceName
    promptReaderPrincipalIds: promptReaderPrincipalIds
  }
}

// Cost layer (section 5.2): action group, tags inherited from the resource group, daily spend and 403 alerts.
module finops 'modules/finops.bicep' = {
  name: 'finops'
  scope: resourceGroup(rgName)
  dependsOn: [ rg ]
  params: {
    baseName: environmentName
    location: location
    tags: tags
    workspaceResourceId: foundation.outputs.workspaceResourceId
    alertEmails: budgetContactEmails
    dailySpendAlertUsd: dailySpendAlertUsd
  }
}

module budget 'br/public:avm/res/consumption/budget:0.3.8' = {
  name: 'budget'
  params: {
    name: 'budget-${environmentName}-aigw'
    amount: monthlyBudget
    category: 'Cost'
    resetPeriod: 'Monthly'
    startDate: budgetStartDate
    contactEmails: budgetContactEmails
    actionGroups: [ finops.outputs.actionGroupId ]
    thresholds: [ 50, 80, 100 ]
    resourceGroupFilter: [ rgName ]
  }
}

output resourceGroupName string = rg.outputs.name
output gatewayName string = gateway.outputs.gatewayName
output gatewayPrincipalId string = gateway.outputs.gatewayPrincipalId
output gatewayUrl string = gateway.outputs.chatCompletionsUrl
output anthropicBaseUrl string = gateway.outputs.anthropicBaseUrl
output aliasPolicies array = gateway.outputs.aliasPolicies
@description('Gateway-scope policies (the per-developer dollar budget). Apply with scripts/set-gateway-policies.ps1.')
output gatewayPolicies array = gateway.outputs.gatewayPolicies
output appInsightsName string = foundation.outputs.appInsightsName
output appInsightsId string = foundation.outputs.appInsightsId
output workspaceName string = foundation.outputs.workspaceName
output foundryName string = foundation.outputs.foundryName
