// Entry point. Deploys, in one subscription-scope run:
//   1. a resource group
//   2. the foundation (network, private DNS, Foundry with no keys and no public access, Log Analytics, evidence
//      archive, Application Insights)
//   3. the gateway with its Foundry provider, models and aliases
//   4. the restricted reader role for prompt bodies
//   5. an Azure cost budget with alerts, scoped to the resource group
// The telemetry exporter is NOT here: it must wait for Azure to create the OTLP endpoints and for one role grant
// that Bicep cannot make. scripts/connect-telemetry.ps1 does that part. Run order is in v2/RUNBOOK.md.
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

@description('Set to Disabled only once an inbound private endpoint exists (preview, needs subscription access).')
@allowed([ 'Enabled', 'Disabled' ])
param gatewayPublicNetworkAccess string = 'Enabled'

var rgName = 'rg-${environmentName}-aigw'

resource rg 'Microsoft.Resources/resourceGroups@2024-03-01' = {
  name: rgName
  location: location
  tags: tags
}

module foundation 'foundation.bicep' = {
  name: 'foundation'
  scope: rg
  params: {
    baseName: environmentName
    location: location
    tags: tags
  }
}

module gateway 'gateway.bicep' = {
  name: 'gateway'
  scope: rg
  params: {
    gatewayName: gatewayName
    location: location
    tags: tags
    backendSubnetId: foundation.outputs.gatewaySubnetId
    foundryAccountId: foundation.outputs.foundryResourceId
    publicNetworkAccess: gatewayPublicNetworkAccess
    budgetAmount: developerBudgetAmount
    budgetPeriod: developerBudgetPeriod
  }
}

module access 'access.bicep' = {
  name: 'access'
  scope: rg
  params: {
    workspaceName: foundation.outputs.workspaceName
    promptReaderPrincipalIds: promptReaderPrincipalIds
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
    thresholds: [ 50, 80, 100 ]
    resourceGroupFilter: [ rgName ]
  }
  dependsOn: [ rg ]
}

output resourceGroupName string = rg.name
output gatewayName string = gateway.outputs.gatewayName
output gatewayPrincipalId string = gateway.outputs.gatewayPrincipalId
output gatewayUrl string = gateway.outputs.chatCompletionsUrl
output appInsightsName string = foundation.outputs.appInsightsName
output appInsightsId string = foundation.outputs.appInsightsId
output workspaceName string = foundation.outputs.workspaceName
output foundryName string = foundation.outputs.foundryName
