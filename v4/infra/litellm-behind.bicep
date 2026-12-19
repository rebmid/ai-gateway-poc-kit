// v4: LiteLLM BEHIND the AI Gateway, as the interim Acme described (requirements question 2).
//
//   reachable    only inside the VNet: an internal Container Apps environment with a private DNS zone. The AI
//                Gateway reaches it from its backend subnet. Developers reach it directly ONLY for images and
//                rerank, which the gateway cannot route, over Acme's private network.
//   keeps        session ID and tags (if the gateway passes the headers through, EDGE-TEST-PLAN ET-03), Langfuse,
//                the system message, guardrails, images and rerank.
//   gives up     per-developer text budgets, allow-lists and team budgets: the gateway is one caller here.
//                They move to the gateway (gateway-edge.bicep) and to scripts/team-spend.py.
//   identity     LiteLLM's managed identity calls Foundry core (text, Claude) and media (images, rerank), so no
//                Foundry key exists anywhere.
targetScope = 'resourceGroup'

param baseName string
param location string = resourceGroup().location
param tags object = {}

param litellmSubnetId string
param privateEndpointSubnetId string
param postgresDnsZoneId string
param redisDnsZoneId string
param keyVaultDnsZoneId string
param logAnalyticsWorkspaceId string

@description('Name and endpoint of the media Foundry account (images, rerank).')
param mediaFoundryAccountName string
param mediaFoundryEndpoint string

@description('Name and endpoint of the core Foundry account (text, Claude, embeddings).')
param coreFoundryAccountName string
param coreFoundryEndpoint string

@description('Gateway backend subnet CIDR: the only VNet range allowed to call LiteLLM for text.')
param gatewaySubnetCidr string

param vnetResourceId string

@description('Base URL for rerank calls. Empty uses the media account endpoint; confirm the path in CT-07.')
param rerankBaseUrl string = ''


@description('LiteLLM image, pinned by digest, for example ghcr.io/berriai/litellm-database@sha256:<digest>. No default on purpose: section 5.6 asks for a pinned image with its upstream version recorded.')
param litellmImage string

@description('Upstream LiteLLM version of that digest, recorded as a tag on the app.')
param litellmVersion string

@secure()
param litellmMasterKey string
@secure()
param litellmSaltKey string
@description('The LiteLLM virtual key the AI Gateway uses. Registered in LiteLLM by scripts/deploy.ps1.')
@secure()
param litellmKeyForGateway string
@secure()
param postgresAdminPassword string

param langfuseHost string = ''
@secure()
param langfusePublicKey string = ''
@secure()
param langfuseSecretKey string = ''

@description('Private CIDRs of Acme developers who call LiteLLM directly for images and rerank (VPN or peered ranges).')
param developerPrivateCidrs array = []

@description('Public IPs or CIDRs of operators who manage Key Vault from their machines.')
param operatorCidrs array = []

@description('Entra object IDs of the operators who mint and revoke developer keys (Key Vault Secrets Officer).')
param operatorPrincipalIds array = []

param minReplicas int = 2
param maxReplicas int = 20

@description('Zone redundancy for Container Apps, PostgreSQL and Redis. Off for a pilot to save cost.')
param zoneRedundant bool = false

param postgresSku string = 'Standard_D2ds_v5'
param redisSku string = 'Balanced_B1'

var suffix = take(uniqueString(resourceGroup().id, baseName), 6)
var postgresAdmin = 'litellmadmin'
var postgresServerName = 'psql-${baseName}-${suffix}'
var databaseName = 'litellm'

// ---- Identity ----
module identity 'br/public:avm/res/managed-identity/user-assigned-identity:0.6.0' = {
  name: 'litellm-identity'
  params: {
    name: 'id-litellm-${baseName}'
    location: location
    tags: tags
  }
}

module coreRole '../../v3/infra/modules/cognitive-role.bicep' = {
  name: 'litellm-core-foundry-user'
  params: {
    accountName: coreFoundryAccountName
    principalId: identity.outputs.principalId
    assignmentSeed: identity.outputs.resourceId
  }
}

module mediaRole '../../v3/infra/modules/cognitive-role.bicep' = {
  name: 'litellm-media-foundry-user'
  params: {
    accountName: mediaFoundryAccountName
    principalId: identity.outputs.principalId
    assignmentSeed: identity.outputs.resourceId
  }
}

// ---- PostgreSQL ----
module postgres 'br/public:avm/res/db-for-postgre-sql/flexible-server:0.16.2' = {
  name: 'litellm-postgres'
  params: {
    name: postgresServerName
    location: location
    tags: tags
    skuName: postgresSku
    tier: 'GeneralPurpose'
    availabilityZone: -1
    highAvailability: zoneRedundant ? 'ZoneRedundant' : 'Disabled'
    version: '16'
    // Prisma (LiteLLM's database layer) signs in with a password. Entra stays on for administrators.
    authConfig: {
      activeDirectoryAuth: 'Enabled'
      passwordAuth: 'Enabled'
    }
    administratorLogin: postgresAdmin
    administratorLoginPassword: postgresAdminPassword
    publicNetworkAccess: 'Disabled'
    databases: [
      { name: databaseName }
    ]
    privateEndpoints: [
      {
        subnetResourceId: privateEndpointSubnetId
        privateDnsZoneGroup: {
          privateDnsZoneGroupConfigs: [ { privateDnsZoneResourceId: postgresDnsZoneId } ]
        }
      }
    ]
    // Spend rows are the chargeback record (row 26): keep backups for the maximum.
    backupRetentionDays: 35
    geoRedundantBackup: 'Disabled'
  }
}

// ---- Azure Managed Redis ----
module redis 'br/public:avm/res/cache/redis-enterprise:0.6.0' = {
  name: 'litellm-redis'
  params: {
    name: 'amr-${baseName}-${suffix}'
    location: location
    tags: tags
    skuName: redisSku
    highAvailability: zoneRedundant ? 'Enabled' : 'Disabled'
    availabilityZones: zoneRedundant ? [ 1, 2, 3 ] : []
    publicNetworkAccess: 'Disabled'
    database: {
      accessKeysAuthentication: 'Enabled'
      clientProtocol: 'Encrypted'
      // One endpoint for clients that are not cluster-aware. CT-04 confirms LiteLLM's counters work on it.
      clusteringPolicy: 'EnterpriseCluster'
      evictionPolicy: 'NoEviction'
    }
    privateEndpoints: [
      {
        subnetResourceId: privateEndpointSubnetId
        privateDnsZoneGroup: {
          privateDnsZoneGroupConfigs: [ { privateDnsZoneResourceId: redisDnsZoneId } ]
        }
      }
    ]
  }
}

resource redisDatabase 'Microsoft.Cache/redisEnterprise/databases@2025-07-01' existing = {
  name: 'amr-${baseName}-${suffix}/default'
  dependsOn: [ redis ]
}

// ---- Key Vault ----
var kvName = take('kv-${replace(baseName, '_', '-')}-${suffix}', 24)
var langfuseSecrets = empty(langfuseHost) ? [] : [
  { name: 'langfuse-public-key', value: langfusePublicKey }
  { name: 'langfuse-secret-key', value: langfuseSecretKey }
]

module vault 'br/public:avm/res/key-vault/vault:0.15.0' = {
  name: 'litellm-vault'
  params: {
    name: kvName
    location: location
    tags: tags
    sku: 'standard'
    enableRbacAuthorization: true
    enablePurgeProtection: true
    softDeleteRetentionInDays: 90
    publicNetworkAccess: 'Enabled'
    networkAcls: {
      defaultAction: 'Deny'
      bypass: 'AzureServices'
      ipRules: [for c in operatorCidrs: { value: c }]
    }
    privateEndpoints: [
      {
        subnetResourceId: privateEndpointSubnetId
        privateDnsZoneGroup: {
          privateDnsZoneGroupConfigs: [ { privateDnsZoneResourceId: keyVaultDnsZoneId } ]
        }
      }
    ]
    secrets: concat([
      { name: 'litellm-master-key', value: litellmMasterKey }
      { name: 'litellm-salt-key', value: litellmSaltKey }
      { name: 'litellm-key-for-gateway', value: litellmKeyForGateway }
      {
        name: 'database-url'
        value: 'postgresql://${postgresAdmin}:${postgresAdminPassword}@${postgresServerName}.postgres.database.azure.com:5432/${databaseName}?sslmode=require'
      }
    ], langfuseSecrets)
    roleAssignments: concat(
      [
        {
          principalId: identity.outputs.principalId
          principalType: 'ServicePrincipal'
          roleDefinitionIdOrName: 'Key Vault Secrets User'
        }
      ],
      map(operatorPrincipalIds, p => {
        principalId: p
        roleDefinitionIdOrName: 'Key Vault Secrets Officer'
      })
    )
  }
}

resource vaultRef 'Microsoft.KeyVault/vaults@2023-07-01' existing = {
  name: kvName
  dependsOn: [ vault ]
}

resource redisSecret 'Microsoft.KeyVault/vaults/secrets@2023-07-01' = {
  parent: vaultRef
  name: 'redis-password'
  properties: {
    value: redisDatabase.listKeys().primaryKey
  }
}

// ---- Container Apps environment ----
module environment 'br/public:avm/res/app/managed-environment:0.17.1' = {
  name: 'litellm-env'
  params: {
    name: 'cae-${baseName}'
    location: location
    tags: tags
    infrastructureSubnetResourceId: litellmSubnetId
    internal: true
    publicNetworkAccess: 'Disabled'
    zoneRedundant: zoneRedundant
    workloadProfiles: [
      { name: 'Consumption', workloadProfileType: 'Consumption' }
    ]
    appLogsConfiguration: {
      destination: 'log-analytics'
      logAnalyticsWorkspaceResourceId: logAnalyticsWorkspaceId
    }
  }
}

// Private DNS for the internal environment: *.<default domain> -> its internal IP.
module envDns 'br/public:avm/res/network/private-dns-zone:0.8.1' = {
  name: 'litellm-env-dns'
  params: {
    name: environment.outputs.defaultDomain
    tags: tags
    virtualNetworkLinks: [ { virtualNetworkResourceId: vnetResourceId } ]
    a: [
      { name: '*', ttl: 300, aRecords: [ { ipv4Address: environment.outputs.staticIp! } ] }
    ]
  }
}

// ---- LiteLLM ----
var kvSecretNames = concat(
  [ 'litellm-master-key', 'litellm-salt-key', 'database-url', 'redis-password' ],
  empty(langfuseHost) ? [] : [ 'langfuse-public-key', 'langfuse-secret-key' ]
)

var langfuseEnv = empty(langfuseHost) ? [] : [
  { name: 'LANGFUSE_HOST', value: langfuseHost }
  { name: 'LANGFUSE_PUBLIC_KEY', secretRef: 'langfuse-public-key' }
  { name: 'LANGFUSE_SECRET_KEY', secretRef: 'langfuse-secret-key' }
]

module litellm 'br/public:avm/res/app/container-app:0.23.1' = {
  name: 'litellm-app'
  dependsOn: [ redisSecret, mediaRole, coreRole, envDns ]
  params: {
    name: 'ca-litellm-${baseName}'
    location: location
    tags: union(tags, { 'litellm-version': litellmVersion })
    environmentResourceId: environment.outputs.resourceId
    workloadProfileName: 'Consumption'
    managedIdentities: {
      userAssignedResourceIds: [ identity.outputs.resourceId ]
    }
    ingressExternal: true
    ingressTargetPort: 4000
    ingressAllowInsecure: false
    // The gateway's subnet for text; developer ranges for images and rerank only (their keys allow nothing else).
    ipSecurityRestrictions: concat(
      [ { name: 'ai-gateway', action: 'Allow', ipAddressRange: gatewaySubnetCidr } ],
      map(range(0, length(developerPrivateCidrs)), i => {
        name: 'developers-${i}'
        action: 'Allow'
        ipAddressRange: developerPrivateCidrs[i]
      })
    )
    scaleSettings: {
      minReplicas: minReplicas
      maxReplicas: maxReplicas
      rules: [
        {
          name: 'http-concurrency'
          http: { metadata: { concurrentRequests: '50' } }
        }
      ]
    }
    secrets: concat(
      map(kvSecretNames, n => {
        name: n
        keyVaultUrl: '${vault.outputs.uri}secrets/${n}'
        identity: identity.outputs.resourceId
      }),
      [
        { name: 'litellm-config', value: loadTextContent('../litellm/config.yaml') }
      ]
    )
    volumes: [
      {
        name: 'config'
        storageType: 'Secret'
        secrets: [ { secretRef: 'litellm-config', path: 'config.yaml' } ]
      }
    ]
    containers: [
      {
        name: 'litellm'
        image: litellmImage
        args: [ '--config', '/app/config/config.yaml', '--port', '4000' ]
        resources: {
          cpu: json('1.0')
          memory: '2Gi'
        }
        volumeMounts: [ { volumeName: 'config', mountPath: '/app/config' } ]
        env: concat([
          { name: 'LITELLM_MASTER_KEY', secretRef: 'litellm-master-key' }
          { name: 'LITELLM_SALT_KEY', secretRef: 'litellm-salt-key' }
          { name: 'DATABASE_URL', secretRef: 'database-url' }
          { name: 'CORE_FOUNDRY_ENDPOINT', value: coreFoundryEndpoint }
          { name: 'CORE_FOUNDRY_ANTHROPIC_BASE', value: '${replace(replace(coreFoundryEndpoint, 'cognitiveservices.azure.com', 'services.ai.azure.com'), 'openai.azure.com', 'services.ai.azure.com')}anthropic' }
          { name: 'MEDIA_FOUNDRY_ENDPOINT', value: mediaFoundryEndpoint }
          { name: 'MEDIA_FOUNDRY_RERANK_BASE', value: empty(rerankBaseUrl) ? mediaFoundryEndpoint : rerankBaseUrl }
          { name: 'AZURE_CLIENT_ID', value: identity.outputs.clientId }
          { name: 'REDIS_HOST', value: redis.outputs.hostName }
          { name: 'REDIS_PORT', value: string(redis.outputs.port) }
          { name: 'REDIS_PASSWORD', secretRef: 'redis-password' }
          { name: 'REDIS_SSL', value: 'true' }
          { name: 'STORE_MODEL_IN_DB', value: 'False' }
        ], langfuseEnv)
        probes: [
          {
            type: 'Liveness'
            httpGet: { path: '/health/liveliness', port: 4000 }
            initialDelaySeconds: 20
            periodSeconds: 15
          }
          {
            type: 'Readiness'
            httpGet: { path: '/health/readiness', port: 4000 }
            initialDelaySeconds: 20
            periodSeconds: 15
          }
        ]
      }
    ]
  }
}

output litellmUrl string = 'https://${litellm.outputs.fqdn}'
output litellmAppName string = litellm.outputs.name
output keyVaultName string = vault.outputs.name
output identityPrincipalId string = identity.outputs.principalId
output postgresServerName string = postgres.outputs.name
output redisName string = redis.outputs.name
