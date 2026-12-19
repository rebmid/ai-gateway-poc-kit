<#
.SYNOPSIS
  Deploys v4: Azure AI Gateway at the edge, LiteLLM behind it (internal only), and the Azure cost layer.
  Generates every secret here, so no secret is typed, stored in a parameter file or printed.

.DESCRIPTION
  1. Generates the LiteLLM master and salt keys, the LiteLLM key the gateway uses and the PostgreSQL password.
  2. Deploys infra/main.bicep at subscription scope. The secrets go in as secure parameters and land in Key Vault.
  3. Registers the gateway's key in LiteLLM (no budget on it: the gateway enforces budgets). LiteLLM is internal,
     so run this from a machine on Acme's private network.
  4. Connects the gateway's OpenTelemetry to Application Insights (v2/scripts/connect-telemetry.ps1, unchanged).
  5. With -RouteVia foundry, publishes Claude straight from Foundry (v3/scripts/import-claude.ps1).

  Re-running reads the current secrets back from Key Vault (your IP must be in operatorCidrs). Pass -RotateKeys to
  replace the master key and the gateway's LiteLLM key. The salt key and the database password never rotate here:
  changing the salt key makes LiteLLM's stored credentials unreadable.

.EXAMPLE
  ./deploy.ps1 -EnvironmentName acme-pilot -Location swedencentral `
    -LitellmImage ghcr.io/berriai/litellm-database@sha256:<digest> -LitellmVersion v1.xx.x `
    -CostAlertEmails finops@acme.example -ParametersFile ../infra/main.sample.parameters.json
#>
param(
  [Parameter(Mandatory)] [string] $EnvironmentName,
  [Parameter(Mandatory)] [string] $Location,
  [Parameter(Mandatory)] [string] $LitellmImage,
  [Parameter(Mandatory)] [string] $LitellmVersion,
  [Parameter(Mandatory)] [string[]] $CostAlertEmails,
  [string] $ParametersFile = '',
  [ValidateSet('litellm', 'foundry')] [string] $RouteVia = 'litellm',
  [string] $ClaudeFoundryResourceGroup = '',
  [string] $ClaudeFoundryAccount = '',
  [string[]] $ClaudeDeployments = @(),
  [switch] $RotateKeys,
  [switch] $SkipSignatureCheck
)
$ErrorActionPreference = 'Stop'

# G12: run only a LiteLLM image pinned by digest and signed by LiteLLM's release workflow. LiteLLM signs its GHCR
# images with cosign, keyless from v1.111.0-dev.3 (docs.litellm.ai, "Docker Image Security Guide").
if ($LitellmImage -notmatch '@sha256:[0-9a-f]{64}$') {
  throw "Pin the LiteLLM image by digest, for example ghcr.io/berriai/litellm-database@sha256:<digest>."
}
if (-not $SkipSignatureCheck) {
  if (-not (Get-Command cosign -ErrorAction SilentlyContinue)) {
    throw 'cosign is not installed. Install it, or pass -SkipSignatureCheck to deploy an unverified image.'
  }
  cosign verify `
    --certificate-identity 'https://github.com/BerriAI/project-releaser/.github/workflows/release.yml@refs/heads/main' `
    --certificate-oidc-issuer 'https://token.actions.githubusercontent.com' $LitellmImage | Out-Null
  if ($LASTEXITCODE -ne 0) { throw "The signature on $LitellmImage did not verify. Not deploying it." }
  Write-Host 'LiteLLM image signature verified'
}
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$infra = Join-Path $here '../infra/main.bicep'

function New-Secret([int] $bytes = 32) {
  $b = [byte[]]::new($bytes)
  [System.Security.Cryptography.RandomNumberGenerator]::Fill($b)
  # Hex keeps the value safe inside a PostgreSQL URL without encoding.
  -join ($b | ForEach-Object { $_.ToString('x2') })
}

$kv = az deployment sub show -n "v4-$EnvironmentName" --query properties.outputs.keyVaultName.value -o tsv 2>$null
if ($kv) {
  Write-Host "Existing deployment: reading secrets from $kv"
  $salt = az keyvault secret show --vault-name $kv -n litellm-salt-key --query value -o tsv
  $dbUrl = az keyvault secret show --vault-name $kv -n database-url --query value -o tsv
  $pgPassword = ([uri]$dbUrl).UserInfo.Split(':')[1]
  if ($RotateKeys) {
    $master = "sk-$(New-Secret)"
    $upstream = "sk-$(New-Secret)"
  } else {
    $master = az keyvault secret show --vault-name $kv -n litellm-master-key --query value -o tsv
    $upstream = az keyvault secret show --vault-name $kv -n litellm-key-for-gateway --query value -o tsv
  }
} else {
  # LiteLLM expects the master key to start with sk-.
  $master = "sk-$(New-Secret)"
  # Moving Acme's existing LiteLLM database? Set LITELLM_SALT_KEY to its current salt key first, because LiteLLM
  # encrypts stored credentials with it.
  $salt = if ($env:LITELLM_SALT_KEY) { $env:LITELLM_SALT_KEY } else { "sk-$(New-Secret)" }
  $upstream = "sk-$(New-Secret)"
  $pgPassword = New-Secret 24
}

$deployArgs = @(
  'deployment', 'sub', 'create',
  '--name', "v4-$EnvironmentName",
  '--location', $Location,
  '--template-file', $infra,
  '--parameters', "environmentName=$EnvironmentName", "location=$Location",
  "litellmImage=$LitellmImage", "litellmVersion=$LitellmVersion", "routeVia=$RouteVia",
  "costAlertEmails=$(ConvertTo-Json -Compress @($CostAlertEmails))"
)
if ($ParametersFile) { $deployArgs += @('--parameters', "@$ParametersFile") }

# Secure values go through a temporary parameters file, so they never appear on a command line.
$secretFile = Join-Path ([IO.Path]::GetTempPath()) "v4-secrets-$([guid]::NewGuid()).json"
@{
  '$schema' = 'https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#'
  contentVersion = '1.0.0.0'
  parameters = @{
    litellmMasterKey      = @{ value = $master }
    litellmSaltKey        = @{ value = $salt }
    litellmKeyForGateway  = @{ value = $upstream }
    postgresAdminPassword = @{ value = $pgPassword }
    # Langfuse keys come from the environment when langfuseHost is set in the parameters file.
    langfusePublicKey     = @{ value = "$env:LANGFUSE_PUBLIC_KEY" }
    langfuseSecretKey     = @{ value = "$env:LANGFUSE_SECRET_KEY" }
  }
} | ConvertTo-Json -Depth 5 | Set-Content -Path $secretFile
try {
  Write-Host "Deploying v4 to $Location"
  az @deployArgs --parameters "@$secretFile" --only-show-errors -o none
  if ($LASTEXITCODE -ne 0) { throw 'Deployment failed' }
} finally {
  Remove-Item $secretFile -Force -ErrorAction SilentlyContinue
}

$out = az deployment sub show -n "v4-$EnvironmentName" --query properties.outputs -o json | ConvertFrom-Json
$rg = $out.resourceGroupName.value

# Register the gateway's key in LiteLLM with its exact value. No budget: the gateway already applied it.
$litellmUrl = $out.litellmUrl.value
$body = @{ key = $upstream; key_alias = 'ai-gateway'; metadata = @{ caller = 'azure-ai-gateway' } } | ConvertTo-Json -Compress
try {
  Invoke-RestMethod -Method Post -Uri "$litellmUrl/key/generate" -Headers @{ Authorization = "Bearer $master" } `
    -ContentType 'application/json' -Body $body | Out-Null
  Write-Host 'Gateway key registered in LiteLLM'
} catch {
  if ("$_" -match 'already exists|duplicate|unique') { Write-Host 'Gateway key already registered' }
  else { Write-Warning "Could not reach LiteLLM at $litellmUrl. It is internal: run from Acme's private network. $_" }
}

if ($RouteVia -eq 'foundry' -and $ClaudeDeployments.Count -gt 0) {
  $policies = $out.aliasPolicies.value | ConvertTo-Json -Depth 6 -Compress
  & (Join-Path $here '../../v3/scripts/import-claude.ps1') -ResourceGroup $rg -GatewayName $out.gatewayName.value `
    -FoundryResourceGroup $ClaudeFoundryResourceGroup -FoundryAccount $ClaudeFoundryAccount `
    -Deployments $ClaudeDeployments -PoliciesJson $policies
}

# Run the budget sync once now, so the premium-model condition and the overrides apply without waiting 15 minutes.
az containerapp job start -g $rg -n $out.budgetSyncJobName.value -o none 2>$null
if ($LASTEXITCODE -ne 0) { Write-Warning 'Could not start the budget sync job; it runs on its schedule anyway.' }

& (Join-Path $here '../../v2/scripts/connect-telemetry.ps1') -ResourceGroup $rg -GatewayName $out.gatewayName.value `
  -AppInsightsId $out.appInsightsId.value -GatewayPrincipalId $out.gatewayPrincipalId.value

Write-Host ''
Write-Host "Gateway (OpenAI):    $($out.gatewayOpenAiBaseUrl.value)"
Write-Host "Gateway (Anthropic): $($out.gatewayAnthropicBaseUrl.value)"
Write-Host "LiteLLM (internal):  $litellmUrl"
Write-Host "Key Vault:           $($out.keyVaultName.value)"
Write-Host "Claude Code OTLP:    $($out.otelCollectorUrl.value)   (put it in client/managed-settings.json)"
Write-Host 'Next: run the gating tests in docs/EDGE-TEST-PLAN.md, then scripts/new-developer.ps1 for each developer.'
