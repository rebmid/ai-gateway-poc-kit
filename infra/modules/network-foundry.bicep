// Foundation for the gateway: network, private DNS, Foundry (no keys, no public access), Log Analytics for the
// evidence, a locked evidence archive, and Application Insights for the gateway's OpenTelemetry.
// Built on Azure Verified Modules (AVM) wherever a module exists. Application Insights is a plain resource because
// the OTLP ingestion property is not in the Bicep types yet (Microsoft's lab 13 does the same).
targetScope = 'resourceGroup'

@description('Short name used to build resource names.')
param baseName string

param location string = resourceGroup().location
param tags object = {}

@description('Address space for the gateway virtual network.')
param vnetAddressPrefix string = '10.40.0.0/22'

@description('Analytics retention for the whole workspace, in days (Learn: up to 730).')
@minValue(30)
@maxValue(730)
param analyticsRetentionDays int = 90

@description('Retention for the evidence archive, in days. 2556 is seven years (the requirements doc\'s seven-year evidence position), the same figure Log Analytics accepts for seven years.')
param evidenceRetentionDays int = 2556

@description('OpenAI-family deployments to create in Foundry. Claude is not created here: it needs Marketplace attestation values that belong to Acme (see docs/requirements-coverage.md).')
param openAiDeployments array

var suffix = take(uniqueString(resourceGroup().id, baseName), 6)

// ---- Network: one subnet for the gateway's outbound traffic, one for private endpoints ----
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
        // Documented requirement for the gateway's backend subnet (Learn: aigateways, AiGatewaySubnet).
        delegation: 'Microsoft.App/environments'
      }
      {
        name: 'snet-private-endpoints'
        addressPrefix: cidrSubnet(vnetAddressPrefix, 26, 1)
      }
    ]
  }
}

// ---- Private DNS for Foundry ----
var foundryDnsZones = [
  'privatelink.cognitiveservices.azure.com'
  'privatelink.openai.azure.com'
  'privatelink.services.ai.azure.com'
]

module dnsZones 'br/public:avm/res/network/private-dns-zone:0.8.1' = [for zone in foundryDnsZones: {
  name: 'dns-${replace(zone, '.', '-')}'
  params: {
    name: zone
    tags: tags
    virtualNetworkLinks: [
      { virtualNetworkResourceId: vnet.outputs.resourceId }
    ]
  }
}]

// ---- Log Analytics: the evidence store ----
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

// ---- Foundry: no account keys, no public access, reached only through a private endpoint ----
module foundry 'br/public:avm/res/cognitive-services/account:0.19.3' = {
  name: 'foundry'
  params: {
    name: 'aif-${baseName}-${suffix}'
    location: location
    tags: tags
    kind: 'AIServices'
    sku: 'S0'
    customSubDomainName: 'aif-${baseName}-${suffix}'
    // Closes the architect's P0: "local auth on the Foundry account is still enabled".
    disableLocalAuth: true
    publicNetworkAccess: 'Disabled'
    networkAcls: {
      defaultAction: 'Deny'
      bypass: 'AzureServices'
    }
    deployments: openAiDeployments
    privateEndpoints: [
      {
        subnetResourceId: vnet.outputs.subnetResourceIds[1]
        privateDnsZoneGroup: {
          privateDnsZoneGroupConfigs: [for (zone, i) in foundryDnsZones: {
            privateDnsZoneResourceId: dnsZones[i].outputs.resourceId
          }]
        }
      }
    ]
  }
}

// ---- Evidence archive: write-once storage for the long-term copy ----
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
    // Time-based retention for every new blob. It is created Unlocked on purpose: locking is irreversible, so it
    // waits for Acme's Legal decision on retention (the architect's doc, section 5.3).
    immutableStorageWithVersioning: {
      enabled: true
      immutabilityPolicy: {
        immutabilityPeriodSinceCreationInDays: evidenceRetentionDays
        state: 'Unlocked'
        // The Log Analytics data export rule that copies the gateway tables here writes append blobs. Learn: an
        // immutable account needs protected append writes allowed for data export. Blobs still can't be changed or
        // deleted; new blocks can only be added at the end.
        allowProtectedAppendWrites: true
      }
    }
    blobServices: {
      // Version-level (account) WORM requires blob versioning. The AVM default turns versioning off, which Azure
      // rejects with ConflictFeatureEnabled, so it is set on explicitly.
      isVersioningEnabled: true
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

// ---- Application Insights with OTLP ingestion, as in Microsoft's lab 13 ----
resource appInsights 'Microsoft.Insights/components@2020-02-02' = {
  name: 'appi-${baseName}-${suffix}'
  location: location
  kind: 'web'
  tags: tags
  // AzureMonitorWorkspaceIngestionMode is not in the Bicep types for this API version yet, so any() skips the check.
  properties: any({
    Application_Type: 'web'
    WorkspaceResourceId: workspace.outputs.resourceId
    AzureMonitorWorkspaceIngestionMode: 'Enabled'
  })
}

output vnetResourceId string = vnet.outputs.resourceId
output gatewaySubnetId string = vnet.outputs.subnetResourceIds[0]
output privateEndpointSubnetId string = vnet.outputs.subnetResourceIds[1]
output workspaceResourceId string = workspace.outputs.resourceId
output workspaceName string = workspace.outputs.name
output foundryResourceId string = foundry.outputs.resourceId
output foundryName string = foundry.outputs.name
output evidenceStorageId string = evidence.outputs.resourceId
output appInsightsId string = appInsights.id
output appInsightsName string = appInsights.name
