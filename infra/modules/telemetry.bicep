// Connects the gateway to Application Insights over OpenTelemetry, with prompt and response capture ON.
// Based on Microsoft's lab 13 (infra/otel-exporter.bicep). Deploy it only after scripts/connect-telemetry.ps1 has
// waited for the OTLP endpoints and granted the gateway's identity Monitoring Metrics Publisher on the data
// collection rule. Bicep cannot do that grant (the rule sits in a managed resource group with a deny assignment).
// Raw resource on purpose: there is no published AVM module for the AI Gateway or its telemetry exporter.
targetScope = 'resourceGroup'

param gatewayName string
param appInsightsName string

@description('Name of the exporter. The portal calls it appinsights.')
param exporterName string = 'appinsights'

@description('Log request and response bodies. ON here because the requirements doc asks for full prompt and response bodies on every call (rows 22 and 28). Turn it on only together with the restricted reader role in access.bicep. Completeness for streamed calls is NOT assumed: test case TC-21 proves it.')
param payloadCapture bool = true

@description('Token claims to add to the telemetry. Same defaults as the portal.')
param claimAttributes array = [
  { source: { kind: 'claims', value: 'tid' }, signals: [ 'logs', 'traces', 'metrics' ] }
  { source: { kind: 'claims', value: 'oid' }, signals: [ 'logs', 'traces', 'metrics' ] }
  { source: { kind: 'claims', value: 'appid' }, signals: [ 'logs', 'traces' ] }
  { source: { kind: 'claims', value: 'azp' }, signals: [ 'logs', 'traces' ] }
]

resource gateway 'Microsoft.ApiManagement/aigateways@2026-11-01' existing = {
  name: gatewayName
}

resource workspace 'Microsoft.ApiManagement/aigateways/workspaces@2026-11-01' existing = {
  parent: gateway
  name: 'default'
}

resource appInsights 'Microsoft.Insights/components@2020-02-02' existing = {
  name: appInsightsName
}

// The OTLP endpoints are not in the Bicep types yet, so any() skips the check (same as lab 13).
var otlp = any(appInsights.properties)

resource exporter 'Microsoft.ApiManagement/aigateways/workspaces/telemetryExporters@2026-11-01' = {
  parent: workspace
  name: exporterName
  properties: {
    telemetryExporterType: 'OpenTelemetry'
    payloadCapture: payloadCapture
    openTelemetry: {
      metricsEndpoint: { url: otlp.OTLPMetricsEndpoint }
      logsEndpoint: { url: otlp.OTLPLogsEndpoint }
      tracesEndpoint: { url: otlp.OTLPTracesEndpoint }
    }
    authentication: {
      managedIdentity: { resource: 'https://monitor.azure.com' }
    }
    telemetry: {
      attributes: claimAttributes
    }
  }
}

output exporterName string = exporter.name
