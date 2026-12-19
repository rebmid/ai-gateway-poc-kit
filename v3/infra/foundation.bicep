// Foundation for the v3 architecture: LiteLLM in front, Azure AI Gateway as the only path to the text models.
//
//   network     one virtual network with three subnets:
//                 snet-gateway            AI Gateway outbound traffic to Foundry (delegated, as in v2)
//                 snet-private-endpoints  Foundry, PostgreSQL, Managed Redis and Key Vault private endpoints
//                 snet-litellm            the LiteLLM Container Apps environment (delegated)
//               plus a NAT gateway on snet-litellm, so LiteLLM leaves from one fixed public IP. The AI Gateway
//               allows that IP and nothing else by default (see gateway.bicep, ipFilter).
//   DNS         private DNS zones for every private endpoint above
//   evidence    Log Analytics, Application Insights with OTLP (for the gateway's OpenTelemetry), and the write-once
//               evidence archive, unchanged from v2
//   Foundry     TWO accounts, both with local auth off and no public access:
//                 core   the chat, Responses, Claude and embedding deployments. Only the AI Gateway's identity
//                        gets a role on it, so every text call goes through the gateway's cost controls.
//                 media  image generation and edit, and rerank. The AI Gateway has no image or rerank route yet,
//                        so LiteLLM calls this account directly with its own managed identity. Keeping these
//                        models in a separate account means LiteLLM's identity cannot reach the text models.
//
// Built on Azure Verified Modules wherever one exists. Application Insights stays a plain resource for the reason
// given in v2/infra/foundation.bicep.
targetScope = 'resourceGroup'

@description('Short name used to build resource names.')
param baseName string

param location string = resourceGroup().location
param tags object = {}

@description('Address space for the virtual network. A /22 fits the three subnets.')
param vnetAddressPrefix string = '10.40.0.0/22'

@minValue(30)
@maxValue(730)
param analyticsRetentionDays int = 90

param evidenceRetentionDays int = 2555

@description('Deployments in the core Foundry account (text and embeddings). AVM shape. Claude is added with scripts/import-claude.ps1, because its deployment needs Marketplace attestation values that belong to Acme.')
param coreDeployments array

@description('Deployments in the media Foundry account (image generation and edit, rerank). AVM shape. Empty by default: image and rerank model versions and quota differ by region, so Acme names them.')
param mediaDeployments array = []

@description('Availability zone for the NAT gateway and its public IP. -1 means no zone.')
@allowed([ -1, 1, 2, 3 ])
param natZone int = -1

var suffix = take(uniqueString(resourceGroup().id, baseName), 6)

// ---- Fixed outbound IP for LiteLLM ----
module natIp 'br/public:avm/res/network/public-ip-address:0.9.1' = {
  name: 'nat-ip'
  params: {
    name: 'pip-nat-${baseName}'
    location: location
    tags: tags
    availabilityZones: natZone == -1 ? [] : [ natZone ]
  }
}

module nat 'br/public:avm/res/network/nat-gateway:2.1.1' = {
  name: 'nat'
  params: {
    name: 'ng-${baseName}'
    location: location
    tags: tags
    availabilityZone: natZone
    publicIpResourceIds: [ natIp.outputs.resourceId ]
  }
}

// ---- Network ----
module vnet 'br/public:avm/res/network/virtual-network:0.11.0' = {
  name: 'vnet'
  params: {
    name: 'vnet-${baseName}'
    location: location
    tags: tags
    addressPrefixes: [ vnetAddressPrefix ]
    subnets: [
      {
        name: 'snet-gateway'
        addressPrefix: cidrSubnet(vnetAddressPrefix, 26, 0)
        delegation: 'Microsoft.App/environments'
      }
      {
        name: 'snet-private-endpoints'
        addressPrefix: cidrSubnet(vnetAddressPrefix, 26, 1)
      }
      {
        // Workload-profile Container Apps environments need a delegated subnet of /27 or larger. /24 leaves room
        // for 20 replicas and revision changes.
        name: 'snet-litellm'
        addressPrefix: cidrSubnet(vnetAddressPrefix, 24, 1)
        delegation: 'Microsoft.App/environments'
        natGatewayResourceId: nat.outputs.resourceId
      }
    ]
  }
}

// ---- Private DNS ----
var foundryDnsZones = [
  'privatelink.cognitiveservices.azure.com'
  'privatelink.openai.azure.com'
  'privatelink.services.ai.azure.com'
]
var otherDnsZones = [
  'privatelink.postgres.database.azure.com'
  'privatelink.redis.azure.net'
  'privatelink.vaultcore.azure.net'
]
var allDnsZones = concat(foundryDnsZones, otherDnsZones)

module dnsZones 'br/public:avm/res/network/private-dns-zone:0.8.1' = [for zone in allDnsZones: {
  name: 'dns-${replace(zone, '.', '-')}'
  params: {
    name: zone
    tags: tags
    virtualNetworkLinks: [
      { virtualNetworkResourceId: vnet.outputs.resourceId }
    ]
  }
}]

// ---- Log Analytics ----
module workspace 'br/public:avm/res/operational-insights/workspace:0.16.2' = {
  name: 'law'
  params: {
    name: 'law-${baseName}-${suffix}'
    location: location
    tags: tags
    skuName: 'PerGB2018'
    dataRetention: analyticsRetentionDays
  }
}

// ---- Foundry accounts ----
var foundryPrivateEndpoint = {
  subnetResourceId: vnet.outputs.subnetResourceIds[1]
  privateDnsZoneGroup: {
    privateDnsZoneGroupConfigs: [
      { privateDnsZoneResourceId: dnsZones[0].outputs.resourceId }
      { privateDnsZoneResourceId: dnsZones[1].outputs.resourceId }
      { privateDnsZoneResourceId: dnsZones[2].outputs.resourceId }
    ]
  }
}

module foundryCore 'br/public:avm/res/cognitive-services/account:0.19.3' = {
  name: 'foundry-core'
  params: {
    name: 'aif-${baseName}-${suffix}'
    location: location
    tags: union(tags, { 'acme-role': 'text-models' })
    kind: 'AIServices'
    sku: 'S0'
    customSubDomainName: 'aif-${baseName}-${suffix}'
    disableLocalAuth: true
    publicNetworkAccess: 'Disabled'
    networkAcls: {
      defaultAction: 'Deny'
      bypass: 'AzureServices'
    }
    deployments: coreDeployments
    privateEndpoints: [ foundryPrivateEndpoint ]
  }
}

module foundryMedia 'br/public:avm/res/cognitive-services/account:0.19.3' = {
  name: 'foundry-media'
  params: {
    name: 'aif-${baseName}-media-${suffix}'
    location: location
    tags: union(tags, { 'acme-role': 'image-and-rerank-models' })
    kind: 'AIServices'
    sku: 'S0'
    customSubDomainName: 'aif-${baseName}-media-${suffix}'
    disableLocalAuth: true
    publicNetworkAccess: 'Disabled'
    networkAcls: {
      defaultAction: 'Deny'
      bypass: 'AzureServices'
    }
    deployments: mediaDeployments
    privateEndpoints: [ foundryPrivateEndpoint ]
  }
}

// ---- Evidence archive (unchanged from v2) ----
module evidence 'br/public:avm/res/storage/storage-account:0.33.4' = {
  name: 'evidence'
  params: {
    name: take('stev${replace(baseName, '-', '')}${suffix}', 24)
    location: location
    tags: tags
    skuName: 'Standard_GRS'
    kind: 'StorageV2'
    allowSharedKeyAccess: false
    allowBlobPublicAccess: false
    minimumTlsVersion: 'TLS1_2'
    supportsHttpsTrafficOnly: true
    immutableStorageWithVersioning: {
      enabled: true
      immutabilityPolicy: {
        immutabilityPeriodSinceCreationInDays: evidenceRetentionDays
        state: 'Unlocked'
      }
    }
    blobServices: {
      containers: [
        {
          name: 'gateway-evidence'
          publicAccess: 'None'
          immutableStorageWithVersioningEnabled: true
        }
      ]
    }
  }
}

// ---- Application Insights with OTLP ingestion (as in v2) ----
// Raw resource on purpose: the AVM module (avm/res/insights/component 0.8.0) has no parameter for
// AzureMonitorWorkspaceIngestionMode, which the gateway's OTLP export needs.
resource appInsights 'Microsoft.Insights/components@2020-02-02' = {
  name: 'appi-${baseName}-${suffix}'
  location: location
  kind: 'web'
  tags: tags
  properties: any({
    Application_Type: 'web'
    WorkspaceResourceId: workspace.outputs.resourceId
    AzureMonitorWorkspaceIngestionMode: 'Enabled'
  })
}

output vnetResourceId string = vnet.outputs.resourceId
output gatewaySubnetId string = vnet.outputs.subnetResourceIds[0]
output privateEndpointSubnetId string = vnet.outputs.subnetResourceIds[1]
output litellmSubnetId string = vnet.outputs.subnetResourceIds[2]
output litellmEgressIp string = natIp.outputs.ipAddress
output postgresDnsZoneId string = dnsZones[3].outputs.resourceId
output redisDnsZoneId string = dnsZones[4].outputs.resourceId
output keyVaultDnsZoneId string = dnsZones[5].outputs.resourceId
output workspaceResourceId string = workspace.outputs.resourceId
output workspaceName string = workspace.outputs.name
output foundryCoreId string = foundryCore.outputs.resourceId
output foundryCoreName string = foundryCore.outputs.name
output foundryCoreEndpoint string = foundryCore.outputs.endpoint
output foundryMediaId string = foundryMedia.outputs.resourceId
output foundryMediaName string = foundryMedia.outputs.name
output foundryMediaEndpoint string = foundryMedia.outputs.endpoint
output evidenceStorageId string = evidence.outputs.resourceId
output appInsightsId string = appInsights.id
output appInsightsName string = appInsights.name
