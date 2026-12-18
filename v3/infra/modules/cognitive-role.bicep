// Gives one identity a role on one Foundry account. Default role is Foundry User, the role Microsoft's AI Gateway
// lab 02 gives the gateway (role ID 53ca6127-db72-4b80-b1b0-d745d6d5456d, taken from that lab).
targetScope = 'resourceGroup'

param accountName string
param principalId string

@description('Any stable string that identifies the caller, used to name the assignment.')
param assignmentSeed string

param roleDefinitionId string = '53ca6127-db72-4b80-b1b0-d745d6d5456d'

resource account 'Microsoft.CognitiveServices/accounts@2025-04-01-preview' existing = {
  name: accountName
}

resource roleAssignment 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: account
  name: guid(account.id, assignmentSeed, principalId, roleDefinitionId)
  properties: {
    principalId: principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roleDefinitionId)
  }
}
