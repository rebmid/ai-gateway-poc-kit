<#
.SYNOPSIS
  Connects the gateway to Application Insights over OpenTelemetry (PowerShell version of Microsoft's lab 13
  connect-telemetry.sh), with prompt and response capture on.

.DESCRIPTION
  Order matters, and Bicep cannot do steps 1 and 2:
    1. Wait until the component reports its OTLP endpoints and Data Collection Rule. Azure creates them a few
       minutes after OTLP ingestion turns on.
    2. Give the gateway's identity "Monitoring Metrics Publisher" on that rule.
    3. Deploy telemetry.bicep, retrying while the role assignment propagates.
  Running it again is harmless. It changes only this resource group and the rule's role assignment.

.EXAMPLE
  ./connect-telemetry.ps1 -ResourceGroup rg-poc-aigw -GatewayName aigw-poc `
      -AppInsightsId <id> -GatewayPrincipalId <object id>
#>
param(
  [Parameter(Mandatory)] [string] $ResourceGroup,
  [Parameter(Mandatory)] [string] $GatewayName,
  [Parameter(Mandatory)] [string] $AppInsightsId,
  [Parameter(Mandatory)] [string] $GatewayPrincipalId,
  [bool] $PayloadCapture = $true
)
$ErrorActionPreference = 'Stop'
$appInsightsName = ($AppInsightsId -split '/')[-1]
$subscriptionId = ($AppInsightsId -split '/')[2]

# The managed Azure Monitor workspace behind OTLP ingestion needs this resource provider.
$state = az provider show -n Microsoft.Monitor --subscription $subscriptionId --query registrationState -o tsv
if ($state -ne 'Registered') {
  Write-Host 'Registering Microsoft.Monitor'
  az provider register -n Microsoft.Monitor --subscription $subscriptionId --wait
}

# 1. Wait up to 10 minutes for the three OTLP endpoints and the Data Collection Rule.
Write-Host "Waiting for the OTLP endpoints of $appInsightsName"
$ready = '(properties.OTLPMetricsEndpoint && properties.OTLPLogsEndpoint && properties.OTLPTracesEndpoint)'
$dcrId = ''
for ($i = 1; $i -le 60; $i++) {
  $dcrId = az resource show --ids $AppInsightsId --api-version 2020-02-02 `
    --query "$ready && properties.DataCollectionRuleResourceId || ''" -o tsv 2>$null
  if ($dcrId) { break }
  Start-Sleep -Seconds 10
}
if (-not $dcrId) { throw "$appInsightsName has no OTLP endpoints after 10 minutes." }
Write-Host "Data Collection Rule: $(($dcrId -split '/')[-1])"

# 2. Let the gateway's identity publish to the rule.
az role assignment create --assignee-object-id $GatewayPrincipalId --assignee-principal-type ServicePrincipal `
  --role 'Monitoring Metrics Publisher' --scope $dcrId -o none
Write-Host 'The gateway can publish to the Data Collection Rule'

# 3. Create or update the exporter, retrying for up to 5 minutes while the role assignment propagates.
$template = Join-Path $PSScriptRoot '..\infra\modules\telemetry.bicep'
for ($i = 1; $i -le 10; $i++) {
  az deployment group create --subscription $subscriptionId -g $ResourceGroup -n aigw-telemetry `
    -f $template -p gatewayName=$GatewayName appInsightsName=$appInsightsName payloadCapture=$($PayloadCapture.ToString().ToLower()) -o none
  if ($LASTEXITCODE -eq 0) {
    Write-Host "The gateway now sends metrics, logs and traces to $appInsightsName (payload capture: $PayloadCapture)"
    return
  }
  Write-Host 'The role assignment may still be propagating. Retrying in 30 seconds.'
  Start-Sleep -Seconds 30
}
throw 'The telemetry exporter deployment failed. Run this script again in a few minutes.'
