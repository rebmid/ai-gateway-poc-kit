// Core resources (resource-group scope). Used by main.bicep.
param location string
param suffix string
param tags object
param model1Name string
param model1Version string
param model1Capacity int
param model2Name string
param model2Version string
param model2Capacity int

var gatewayName = 'contoso-aigw-${suffix}'
var foundryName = 'contosofoundry${suffix}'

resource law 'Microsoft.OperationalInsights/workspaces@2023-09-01' = {
  name: 'contoso-law-${suffix}'
  location: location
  tags: tags
  properties: {
    sku: { name: 'PerGB2018' }
    retentionInDays: 30
  }
}

resource appi 'Microsoft.Insights/components@2020-02-02' = {
  name: 'contoso-appi-${suffix}'
  location: location
  kind: 'web'
  tags: tags
  properties: {
    Application_Type: 'web'
    WorkspaceResourceId: law.id
  }
}

resource agentIdentity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = {
  name: 'id-contoso-support-agent'
  location: location
  tags: tags
}

resource foundry 'Microsoft.CognitiveServices/accounts@2025-06-01' = {
  name: foundryName
  location: location
  tags: tags
  kind: 'AIServices'
  sku: { name: 'S0' }
  identity: { type: 'SystemAssigned' }
  properties: {
    customSubDomainName: foundryName
    allowProjectManagement: true
    publicNetworkAccess: 'Enabled'
    disableLocalAuth: true
  }
}

resource model1 'Microsoft.CognitiveServices/accounts/deployments@2025-06-01' = {
  parent: foundry
  name: model1Name
  sku: { name: 'GlobalStandard', capacity: model1Capacity }
  properties: {
    model: { format: 'OpenAI', name: model1Name, version: model1Version }
  }
}

resource model2 'Microsoft.CognitiveServices/accounts/deployments@2025-06-01' = if (!empty(model2Version)) {
  parent: foundry
  name: model2Name
  sku: { name: 'GlobalStandard', capacity: model2Capacity }
  properties: {
    model: { format: 'OpenAI', name: model2Name, version: model2Version }
  }
  dependsOn: [ model1 ]
}

// VERIFY: property schema for Microsoft.ApiManagement/aigateways@2026-11-01 (identity + location are documented
// by `az aigateway create --system-assigned true`; no other properties are required for a public gateway).
resource gateway 'Microsoft.ApiManagement/aigateways@2026-11-01' = {
  name: gatewayName
  location: location
  tags: tags
  identity: { type: 'SystemAssigned' }
  properties: {}
}

output gatewayName string = gateway.name
output foundryName string = foundry.name
output lawName string = law.name
output appiName string = appi.name
output agentIdentityName string = agentIdentity.name
