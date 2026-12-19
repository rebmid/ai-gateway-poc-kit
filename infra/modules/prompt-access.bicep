// Who can read prompt and response bodies. Log Analytics supports read access per table with data actions of the
// form Microsoft.OperationalInsights/workspaces/query/<Table>/read (Learn: "Manage access to Log Analytics
// workspaces", table-level access). The built-in Log Analytics Reader role includes query/*/read, so it must NOT be
// given to anyone who should not read prompts.
//
// OPEN QUESTION (docs/QUESTIONS-FOR-MICROSOFT.md, Q4): which table carries the bodies, OTelLogs or OTelSpans, and
// does that same table carry the usage rows finance needs? If it does, a table-level role cannot separate the two
// and the design needs a second workspace or a data collection rule transform. Run TC-23 and look before relying
// on this role.
targetScope = 'resourceGroup'

@description('Tables that may contain prompt or response bodies. Confirm with TC-23, then trim.')
param payloadTables array = [ 'OTelLogs', 'OTelSpans' ]

@description('Object IDs of the people or group that may read prompt and response bodies (for example Legal and the evidence owners).')
param promptReaderPrincipalIds array = []

@description('Log Analytics workspace that holds the telemetry.')
param workspaceName string

var promptReaderActions = concat(
  [
    'Microsoft.OperationalInsights/workspaces/read'
    'Microsoft.OperationalInsights/workspaces/query/read'
  ],
  map(payloadTables, t => 'Microsoft.OperationalInsights/workspaces/query/${t}/read')
)

// Raw resource on purpose: the AVM role-definition module (avm/ptn/authorization/role-definition) deploys only at
// management group scope, and this role must be scoped to the resource group.
resource promptReaderRole 'Microsoft.Authorization/roleDefinitions@2022-04-01' = {
  name: guid(resourceGroup().id, 'gateway-prompt-reader')
  properties: {
    roleName: 'Gateway Prompt Reader (${resourceGroup().name})'
    description: 'Read gateway telemetry tables that can contain prompt and response bodies. Grant only to Legal and the evidence owners.'
    type: 'CustomRole'
    permissions: [
      { actions: promptReaderActions, notActions: [] }
    ]
    assignableScopes: [ resourceGroup().id ]
  }
}

var workspaceId = resourceId('Microsoft.OperationalInsights/workspaces', workspaceName)

module assignments 'br/public:avm/ptn/authorization/resource-role-assignment:0.1.2' = [for (principalId, i) in promptReaderPrincipalIds: {
  name: 'prompt-reader-${i}'
  params: {
    resourceId: workspaceId
    name: guid(workspaceId, principalId, promptReaderRole.id)
    principalId: principalId
    roleDefinitionId: promptReaderRole.id
    roleName: 'Gateway Prompt Reader'
  }
}]

output promptReaderRoleId string = promptReaderRole.id
