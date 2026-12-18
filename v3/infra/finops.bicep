// The Azure cost layer, independent of either gateway (section 5.2: "No Azure budgets, chargeback tags or
// forecasting at subscription level"). Resource-group scope; the budgets themselves are in main.bicep because the
// budget module deploys at subscription scope.
//
//   action group     who hears about cost: the FinOps owner and the platform team
//   tag policies     every resource inherits owner, costCenter and workload from the resource group, so Cost
//                    Management can group spend even for resources Azure creates on our behalf (private endpoint
//                    NICs, the NAT IP). A second assignment reports, without blocking, anything still missing
//                    costCenter.
//   log alerts       spend signals that Azure budgets cannot see in time (budgets refresh about daily):
//                      gateway-daily-spend   AI Gateway estimated spend today is above the daily threshold
//                      gateway-cost-blocked  the AI Gateway returned 403 to a caller (a backstop or app budget hit)
//                      litellm-budget-hit    LiteLLM refused a call because a developer or team budget ran out
targetScope = 'resourceGroup'

param baseName string
param location string = resourceGroup().location
param tags object = {}

param workspaceResourceId string

@description('Who receives cost alerts.')
param alertEmails array

@description('Alert when AI Gateway estimated spend in one UTC day passes this many USD.')
param dailySpendAlertUsd int = 400

@description('Tags every resource inherits from the resource group.')
param inheritedTags array = [ 'owner', 'costCenter', 'workload' ]

// ---- Action group ----
module actionGroup 'br/public:avm/res/insights/action-group:0.8.0' = {
  name: 'cost-action-group'
  params: {
    name: 'ag-${baseName}-cost'
    groupShortName: take('aicost${replace(baseName, '-', '')}', 12)
    location: 'global'
    tags: tags
    emailReceivers: [for (e, i) in alertEmails: {
      name: 'cost-${i}'
      emailAddress: e
      useCommonAlertSchema: true
    }]
  }
}

// ---- Tag policies ----
// Built-in "Inherit a tag from the resource group if missing" (ea3f2387-9b95-492a-a190-fcdc54f7b070, modify effect,
// needs Contributor for remediation) and "Require a tag on resources" (871b6d14-10aa-478d-b590-94f262ecfa99),
// IDs read from Azure/azure-policy built-in-policies/policyDefinitions/Tags.
module inheritTags 'br/public:avm/res/authorization/policy-assignment/rg-scope:0.1.0' = [for t in inheritedTags: {
  name: 'inherit-tag-${t}'
  params: {
    name: take('inherit-${t}-${baseName}', 64)
    displayName: 'Inherit the ${t} tag from the resource group'
    policyDefinitionId: '/providers/Microsoft.Authorization/policyDefinitions/ea3f2387-9b95-492a-a190-fcdc54f7b070'
    parameters: {
      tagName: { value: t }
    }
    location: location
    roleDefinitionIds: [
      '/providers/microsoft.authorization/roleDefinitions/b24988ac-6180-42a0-ab88-20f7382dd24c'
    ]
  }
}]

module auditCostCenter 'br/public:avm/res/authorization/policy-assignment/rg-scope:0.1.0' = {
  name: 'audit-costcenter'
  params: {
    name: take('audit-costCenter-${baseName}', 64)
    displayName: 'Report resources without a costCenter tag'
    policyDefinitionId: '/providers/Microsoft.Authorization/policyDefinitions/871b6d14-10aa-478d-b590-94f262ecfa99'
    parameters: {
      tagName: { value: 'costCenter' }
    }
    // Reports only: a deny here would block resources Azure creates for us.
    enforcementMode: 'DoNotEnforce'
    location: location
  }
}

// ---- Log alerts ----
// The OTelLogs and ContainerAppConsoleLogs_CL tables appear only after the first rows arrive, so query
// validation is skipped at deploy time.
var alerts = [
  {
    name: 'gateway-daily-spend'
    description: 'AI Gateway estimated spend today (UTC) is above ${dailySpendAlertUsd} USD.'
    severity: 2
    frequency: 'PT1H'
    window: 'P1D'
    query: '''
OTelLogs
| where TimeGenerated >= startofday(now())
| where isnotempty(tostring(Attributes["gen_ai.request.model"]))
| summarize SpendUsd = sum(todouble(Attributes["azure.ai_gateway.client.token.cost"]))
| where SpendUsd > THRESHOLD
'''
  }
  {
    name: 'gateway-cost-blocked'
    description: 'The AI Gateway returned 403 to a caller: the LiteLLM backstop or an app budget was reached.'
    severity: 1
    frequency: 'PT5M'
    window: 'PT15M'
    query: '''
OTelLogs
| where isnotempty(tostring(Attributes["gen_ai.request.model"]))
| where toint(Attributes["http.response.status_code"]) == 403
| summarize Blocked = count() by Caller = coalesce(tostring(Attributes["azure.ai_gateway.api_key_id"]), tostring(Attributes["azure.ai_gateway.identity.claims.oid"]))
'''
  }
  {
    name: 'litellm-budget-hit'
    description: 'LiteLLM refused calls because a developer or team budget was exhausted.'
    severity: 3
    frequency: 'PT15M'
    window: 'PT15M'
    query: '''
ContainerAppConsoleLogs_CL
| where ContainerName_s == "litellm"
| where Log_s has_any ("budget_exceeded", "ExceededBudget", "Budget has been exceeded")
| summarize Hits = count()
'''
  }
]

module logAlerts 'br/public:avm/res/insights/scheduled-query-rule:0.6.1' = [for a in alerts: {
  name: 'alert-${a.name}'
  params: {
    name: 'sqr-${baseName}-${a.name}'
    location: location
    tags: tags
    alertDescription: a.description
    severity: a.severity
    evaluationFrequency: a.frequency
    windowSize: a.window
    scopes: [ workspaceResourceId ]
    skipQueryValidation: true
    autoMitigate: true
    criterias: {
      allOf: [
        {
          query: replace(a.query, 'THRESHOLD', string(dailySpendAlertUsd))
          timeAggregation: 'Count'
          operator: 'GreaterThan'
          threshold: 0
          failingPeriods: {
            numberOfEvaluationPeriods: 1
            minFailingPeriodsToAlert: 1
          }
        }
      ]
    }
    actions: {
      actionGroupResourceIds: [ actionGroup.outputs.resourceId ]
    }
  }
}]

output actionGroupId string = actionGroup.outputs.resourceId
