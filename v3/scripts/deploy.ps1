<#
.SYNOPSIS
  Deploys the v3 architecture: LiteLLM in front, Azure AI Gateway as the only path to the text models, and the
  Azure cost layer. Generates every secret here, so no secret is typed, stored in a parameter file or printed.

.DESCRIPTION
  1. Generates the LiteLLM master and salt keys, the AI Gateway upstream key and the PostgreSQL password.
  2. Deploys infra/main.bicep at subscription scope. The secrets go in as secure parameters and land in Key Vault.
  3. Publishes the Claude deployments through the gateway with exactly the alias policies the Bicep used
     (scripts/import-claude.ps1), so Claude spend joins the same cost counter.
  4. Connects the gateway's OpenTelemetry to Application Insights (v2/scripts/connect-telemetry.ps1, unchanged).

  Re-running reads the current secrets back from Key Vault (your IP must be in operatorCidrs). Pass -RotateKeys to
  replace the master key and the AI Gateway upstream key. The salt key and the database password never rotate here:
  changing the salt key makes LiteLLM's stored credentials unreadable.

.EXAMPLE
  ./deploy.ps1 -EnvironmentName acme-pilot -Location swedencentral `
    -LitellmImage ghcr.io/berriai/litellm-database@sha256:<digest> -LitellmVersion v1.xx.x `
    -CostAlertEmails finops@acme.example -ClaudeFoundryResourceGroup rg-existing -ClaudeFoundryAccount acme-foundry `
    -ClaudeDeployments claude-opus-5-5,claude-sonnet-5-5,claude-haiku-5-5
#>
param(
  [Parameter(Mandatory)] [string] $EnvironmentName,
  [Parameter(Mandatory)] [string] $Location,
  [Parameter(Mandatory)] [string] $LitellmImage,
  [Parameter(Mandatory)] [string] $LitellmVersion,
  [Parameter(Mandatory)] [string[]] $CostAlertEmails,
  [string] $ParametersFile = '',
  [string] $ClaudeFoundryResourceGroup = '',
  [string] $ClaudeFoundryAccount = '',
  [string[]] $ClaudeDeployments = @(),
  [switch] $RotateKeys
)
$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$infra = Join-Path $here '../infra/main.bicep'

function New-Secret([int] $bytes = 32) {
  $b = [byte[]]::new($bytes)
  [System.Security.Cryptography.RandomNumberGenerator]::Fill($b)
  # Hex keeps the value safe inside a PostgreSQL URL without encoding.
  -join ($b | ForEach-Object { $_.ToString('x2') })
}

$kv = az deployment sub show -n "v3-$EnvironmentName" --query properties.outputs.keyVaultName.value -o tsv 2>$null
if ($kv) {
  Write-Host "Existing deployment: reading secrets from $kv"
  $salt = az keyvault secret show --vault-name $kv -n litellm-salt-key --query value -o tsv
  $dbUrl = az keyvault secret show --vault-name $kv -n database-url --query value -o tsv
  $pgPassword = ([uri]$dbUrl).UserInfo.Split(':')[1]
  if ($RotateKeys) {
    $master = "sk-$(New-Secret)"
    $upstream = New-Secret
  } else {
    $master = az keyvault secret show --vault-name $kv -n litellm-master-key --query value -o tsv
    $upstream = az keyvault secret show --vault-name $kv -n aigw-upstream-key --query value -o tsv
  }
} else {
  # LiteLLM expects the master key to start with sk-.
  $master = "sk-$(New-Secret)"
  # Moving Acme's existing LiteLLM database? Set LITELLM_SALT_KEY to its current salt key first, because LiteLLM
  # encrypts stored credentials with it.
  $salt = if ($env:LITELLM_SALT_KEY) { $env:LITELLM_SALT_KEY } else { "sk-$(New-Secret)" }
  $upstream = New-Secret
  $pgPassword = New-Secret 24
}

$deployArgs = @(
  'deployment', 'sub', 'create',
  '--name', "v3-$EnvironmentName",
  '--location', $Location,
  '--template-file', $infra,
  '--parameters', "environmentName=$EnvironmentName", "location=$Location",
  "litellmImage=$LitellmImage", "litellmVersion=$LitellmVersion",
  "costAlertEmails=$(ConvertTo-Json -Compress @($CostAlertEmails))"
)
if ($ParametersFile) { $deployArgs += @('--parameters', "@$ParametersFile") }

# Secure values go through a temporary parameters file, so they never appear on a command line.
$secretFile = Join-Path ([IO.Path]::GetTempPath()) "v3-secrets-$([guid]::NewGuid()).json"
@{
  '$schema' = 'https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#'
  contentVersion = '1.0.0.0'
  parameters = @{
    litellmMasterKey      = @{ value = $master }
    litellmSaltKey        = @{ value = $salt }
    aiGatewayUpstreamKey  = @{ value = $upstream }
    postgresAdminPassword = @{ value = $pgPassword }
    # Langfuse keys come from the environment when langfuseHost is set in the parameters file.
    langfusePublicKey     = @{ value = "$env:LANGFUSE_PUBLIC_KEY" }
    langfuseSecretKey     = @{ value = "$env:LANGFUSE_SECRET_KEY" }
  }
} | ConvertTo-Json -Depth 5 | Set-Content -Path $secretFile
try {
  Write-Host "Deploying v3 to $Location"
  az @deployArgs --parameters "@$secretFile" --only-show-errors -o none
  if ($LASTEXITCODE -ne 0) { throw 'Deployment failed' }
} finally {
  Remove-Item $secretFile -Force -ErrorAction SilentlyContinue
}

$out = az deployment sub show -n "v3-$EnvironmentName" --query properties.outputs -o json | ConvertFrom-Json
$rg = $out.resourceGroupName.value

if ($ClaudeDeployments.Count -gt 0) {
  $policies = $out.aliasPolicies.value | ConvertTo-Json -Depth 6 -Compress
  & (Join-Path $here 'import-claude.ps1') -ResourceGroup $rg -GatewayName $out.gatewayName.value `
    -FoundryResourceGroup $ClaudeFoundryResourceGroup -FoundryAccount $ClaudeFoundryAccount `
    -Deployments $ClaudeDeployments -PoliciesJson $policies
}

& (Join-Path $here '../../v2/scripts/connect-telemetry.ps1') -ResourceGroup $rg -GatewayName $out.gatewayName.value `
  -AppInsightsId $out.appInsightsId.value -GatewayPrincipalId $out.gatewayPrincipalId.value

Write-Host ''
Write-Host "LiteLLM:     $($out.litellmUrl.value)"
Write-Host "Key Vault:   $($out.keyVaultName.value)"
Write-Host "NAT IP:      $($out.litellmEgressIp.value) (the only address the AI Gateway accepts by default)"
Write-Host 'Next: scripts/check-pricing.py, then scripts/new-team.sh and scripts/new-developer-key.sh.'
