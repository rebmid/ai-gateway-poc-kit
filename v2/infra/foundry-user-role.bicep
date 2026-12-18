// Gives the gateway's managed identity the Foundry User role on the Foundry account, so the gateway calls the
// model deployments without keys. Same role as Microsoft's lab 02 (infra/foundry-user-role.bicep); the role ID
// 53ca6127-db72-4b80-b1b0-d745d6d5456d is taken from that file.
targetScope = 'resourceGroup'

param foundryAccountName string
param gatewayPrincipalId string
param gatewayResourceId string

var foundryUserRoleDefinitionId = '53ca6127-db72-4b80-b1b0-d745d6d5456d'

resource foundryAccount 'Microsoft.CognitiveServices/accounts@2025-04-01-preview' existing = {
  name: foundryAccountName
}

resource roleAssignment 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: foundryAccount
  name: guid(foundryAccount.id, gatewayResourceId, gatewayPrincipalId, foundryUserRoleDefinitionId)
  properties: {
    principalId: gatewayPrincipalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', foundryUserRoleDefinitionId)
  }
}

output roleAssignmentName string = roleAssignment.name
