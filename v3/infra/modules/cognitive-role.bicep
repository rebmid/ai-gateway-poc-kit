// Gives one identity a role on one Foundry account, through the AVM resource-scoped role assignment pattern module.
// Default role is Foundry User, the role Microsoft's AI Gateway lab 02 gives the gateway
// (role ID 53ca6127-db72-4b80-b1b0-d745d6d5456d, taken from that lab).
targetScope = 'resourceGroup'

param accountName string
param principalId string

@description('Any stable string that identifies the caller, used to name the assignment.')
param assignmentSeed string

param roleDefinitionId string = '53ca6127-db72-4b80-b1b0-d745d6d5456d'

var accountId = resourceId('Microsoft.CognitiveServices/accounts', accountName)

module roleAssignment 'br/public:avm/ptn/authorization/resource-role-assignment:0.1.2' = {
  name: take('role-${uniqueString(accountId, assignmentSeed, principalId, roleDefinitionId)}', 64)
  params: {
    resourceId: accountId
    name: guid(accountId, assignmentSeed, principalId, roleDefinitionId)
    principalId: principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: roleDefinitionId
    roleName: 'Foundry User'
  }
}
