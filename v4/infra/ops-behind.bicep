// v4 operations inside the VNet, on LiteLLM's internal Container Apps environment:
//
//   budget-sync job   every 15 minutes, scripts/budget_sync.py: one cap across gateway and LiteLLM (G2), team hard
//                     stop by suspending keys (G6), 80 percent warnings (G7), premium-model condition (G5)
//   budget alert      BUDGET-WARN / BUDGET-OVER / TEAM-OVER lines from the job -> the cost action group (G7)
//   otel collector    receives Claude Code's own OpenTelemetry (session.id, user.email, cost_usd, request_id) from
//                     developer machines on the private network and exports it to Application Insights (G11)
targetScope = 'resourceGroup'

param baseName string
param location string = resourceGroup().location
param tags object = {}

param environmentResourceId string
param gatewayName string
param workspaceName string
param appInsightsName string
param keyVaultName string
param actionGroupId string
param litellmUrl string

@description('Same developers parameter as the gateway: { key, team, tier?, monthlyUsd? }.')
param developers array
param developerMonthlyUsd int
@description('Team budgets: [{ team, monthlyUsd }].')
param teams array = []
param enforceTeams bool = true
param premiumModels array
param premiumCondition string
param costPolicyId string = 'acme-developer-budget'

param budgetSyncCron string = '*/15 * * * *'
@description('Azure CLI image for the job (has az and python3). Pin a digest for production.')
param opsImage string = 'mcr.microsoft.com/azure-cli:2.94.1'

param deployOtelCollector bool = true
@description('OpenTelemetry Collector contrib image (has the azuremonitor exporter). Pin a digest for production.')
param otelCollectorImage string = 'ghcr.io/open-telemetry/opentelemetry-collector-releases/opentelemetry-collector-contrib:0.167.0'
@description('Private CIDRs of developer machines that send Claude Code telemetry.')
param developerPrivateCidrs array = []

resource workspace 'Microsoft.OperationalInsights/workspaces@2023-09-01' existing = {
  name: workspaceName
}

resource appInsights 'Microsoft.Insights/components@2020-02-02' existing = {
  name: appInsightsName
}

resource vault 'Microsoft.KeyVault/vaults@2023-07-01' existing = {
  name: keyVaultName
}

// ---- Identity for the job: change aliases and keys on the gateway, read cost from the workspace, read the
// LiteLLM master key. Contributor is scoped to the gateway alone.
module jobIdentity 'br/public:avm/res/managed-identity/user-assigned-identity:0.6.0' = {
  name: 'budget-sync-identity'
  params: {
    name: 'id-budget-sync-${baseName}'
    location: location
    tags: tags
  }
}

var jobRoles = [
  {
    name: 'gateway-contributor'
    scope: resourceId('Microsoft.ApiManagement/aigateways', gatewayName)
    role: 'b24988ac-6180-42a0-ab88-20f7382dd24c' // Contributor
  }
  {
    // Note: OTelLogs may also hold prompt bodies (QUESTIONS-FOR-MICROSOFT Q4). This identity is a job, not a person.
    name: 'workspace-reader'
    scope: workspace.id
    role: '73c42c96-874c-492b-b04d-ab87d138a893' // Log Analytics Reader
  }
  {
    name: 'vault-secrets-user'
    scope: vault.id
    role: '4633458b-17de-408a-b874-0445c86b69e6' // Key Vault Secrets User
  }
]

module jobRoleAssignments 'br/public:avm/ptn/authorization/resource-role-assignment:0.1.2' = [for r in jobRoles: {
  name: 'budget-sync-${r.name}'
  params: {
    resourceId: r.scope
    principalId: jobIdentity.outputs.principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: r.role
    roleName: r.name
  }
}]

var syncConfig = {
  subscriptionId: subscription().subscriptionId
  resourceGroup: resourceGroup().name
  gatewayName: gatewayName
  workspaceCustomerId: workspace.properties.customerId
  litellmUrl: litellmUrl
  developers: developers
  defaultMonthlyUsd: developerMonthlyUsd
  teams: teams
  warnShare: json('0.8')
  costPolicyId: costPolicyId
  premiumModels: premiumModels
  premiumCondition: premiumCondition
  enforceTeams: enforceTeams
}

module budgetSync 'br/public:avm/res/app/job:0.7.2' = {
  name: 'budget-sync-job'
  dependsOn: [ jobRoleAssignments ]
  params: {
    name: take('job-budget-sync-${baseName}', 32)
    location: location
    tags: tags
    environmentResourceId: environmentResourceId
    workloadProfileName: 'Consumption'
    triggerType: 'Schedule'
    scheduleTriggerConfig: { cronExpression: budgetSyncCron, parallelism: 1, replicaCompletionCount: 1 }
    replicaTimeout: 600
    replicaRetryLimit: 0
    managedIdentities: { userAssignedResourceIds: [ jobIdentity.outputs.resourceId ] }
    secrets: [
      // Not secrets: a secret volume is how Container Apps mounts a file.
      #disable-next-line use-secure-value-for-secure-inputs
      { name: 'budget-sync-script', value: loadTextContent('../scripts/budget_sync.py') }
      { name: 'budget-sync-config', value: string(syncConfig) }
      {
        name: 'litellm-master-key'
        keyVaultUrl: '${vault.properties.vaultUri}secrets/litellm-master-key'
        identity: jobIdentity.outputs.resourceId
      }
    ]
    volumes: [
      {
        name: 'ops'
        storageType: 'Secret'
        secrets: [
          { secretRef: 'budget-sync-script', path: 'budget_sync.py' }
          { secretRef: 'budget-sync-config', path: 'config.json' }
        ]
      }
    ]
    containers: [
      {
        name: 'budget-sync'
        image: opsImage
        command: [ '/bin/sh', '-c' ]
        args: [ 'az login --identity --client-id "$AZURE_CLIENT_ID" -o none && python3 -I /ops/budget_sync.py --config /ops/config.json' ]
        resources: { cpu: json('0.5'), memory: '1Gi' }
        volumeMounts: [ { volumeName: 'ops', mountPath: '/ops' } ]
        env: [
          { name: 'AZURE_CLIENT_ID', value: jobIdentity.outputs.clientId }
          { name: 'LITELLM_MASTER_KEY', secretRef: 'litellm-master-key' }
        ]
      }
    ]
  }
}

// ---- G7: warn the platform team at 80 percent and on a team stop. Developers are not emailed directly. ----
module budgetWarning 'br/public:avm/res/insights/scheduled-query-rule:0.6.1' = {
  name: 'alert-budget-warning'
  params: {
    name: 'sqr-${baseName}-developer-budget'
    location: location
    tags: tags
    alertDescription: 'A developer reached 80 or 100 percent of their monthly cap across the gateway and LiteLLM, a team was stopped, or the budget sync failed.'
    severity: 2
    evaluationFrequency: 'PT15M'
    windowSize: 'PT30M'
    scopes: [ workspace.id ]
    skipQueryValidation: true
    autoMitigate: true
    criterias: {
      allOf: [
        {
          query: '''
ContainerAppConsoleLogs_CL
| where ContainerName_s == "budget-sync"
| where Log_s has_any ("BUDGET-WARN", "BUDGET-OVER", "TEAM-OVER", "SYNC-ERROR")
| summarize Hits = count() by Line = Log_s
'''
          timeAggregation: 'Count'
          operator: 'GreaterThan'
          threshold: 0
          failingPeriods: { numberOfEvaluationPeriods: 1, minFailingPeriodsToAlert: 1 }
        }
      ]
    }
    actions: { actionGroupResourceIds: [ actionGroupId ] }
  }
}

// ---- G11: Claude Code telemetry collector ----
var collectorConfig = '''
receivers:
  otlp:
    protocols:
      http:
        endpoint: 0.0.0.0:4318
      grpc:
        endpoint: 0.0.0.0:4317
processors:
  batch: {}
exporters:
  azuremonitor:
    connection_string: ${env:APPLICATIONINSIGHTS_CONNECTION_STRING}
service:
  pipelines:
    logs:
      receivers: [otlp]
      processors: [batch]
      exporters: [azuremonitor]
    metrics:
      receivers: [otlp]
      processors: [batch]
      exporters: [azuremonitor]
'''

module collector 'br/public:avm/res/app/container-app:0.23.1' = if (deployOtelCollector) {
  name: 'claude-code-otel-collector'
  params: {
    name: take('ca-otel-${baseName}', 32)
    location: location
    tags: tags
    environmentResourceId: environmentResourceId
    workloadProfileName: 'Consumption'
    ingressExternal: true
    ingressTargetPort: 4318
    ingressAllowInsecure: false
    ipSecurityRestrictions: map(range(0, length(developerPrivateCidrs)), i => {
      name: 'developers-${i}'
      action: 'Allow'
      ipAddressRange: developerPrivateCidrs[i]
    })
    scaleSettings: { minReplicas: 1, maxReplicas: 3 }
    secrets: [
      #disable-next-line use-secure-value-for-secure-inputs
      { name: 'otel-config', value: collectorConfig }
      { name: 'appinsights-connection-string', value: appInsights.properties.ConnectionString }
    ]
    volumes: [
      {
        name: 'config'
        storageType: 'Secret'
        secrets: [ { secretRef: 'otel-config', path: 'config.yaml' } ]
      }
    ]
    containers: [
      {
        name: 'otel-collector'
        image: otelCollectorImage
        args: [ '--config=/etc/otelcol/config.yaml' ]
        resources: { cpu: json('0.5'), memory: '1Gi' }
        volumeMounts: [ { volumeName: 'config', mountPath: '/etc/otelcol' } ]
        env: [ { name: 'APPLICATIONINSIGHTS_CONNECTION_STRING', secretRef: 'appinsights-connection-string' } ]
      }
    ]
  }
}

output budgetSyncJobName string = budgetSync.outputs.name
output budgetSyncPrincipalId string = jobIdentity.outputs.principalId
output otelCollectorUrl string = deployOtelCollector ? 'https://${collector!.outputs.fqdn}' : ''
