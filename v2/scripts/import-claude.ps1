<#
.SYNOPSIS
  Publishes the customer's existing Claude deployments through the gateway, with the same three controls as the
  OpenAI-family aliases (token limit, dollar budget, content safety).

.DESCRIPTION
  Follows Microsoft's lab 25 (Claude Code on AI Gateway), CLI track:
    - `az aigateway model-provider import --foundry-resource-id` imports the account's deployments as models. Lab 25
      says it also turns on the gateway identity and grants it the Foundry User role on the account.
    - `az aigateway model-alias set` publishes an alias per model, named <account>/<deployment>.
  This is a script and not Bicep because the Learn model schema does not give the Claude backend path, and the lab
  uses this CLI step. Claude deployments are NOT created here: creating them needs Marketplace attestation values
  (organisation name, country, industry) that belong to the customer. Point this at the account that already has them.

  Needs the aigateway CLI extension 1.0.0b30 or later (lab 25).

.EXAMPLE
  ./import-claude.ps1 -ResourceGroup rg-poc-aigw -GatewayName aigw-poc `
      -FoundryResourceGroup rg-existing -FoundryAccount my-foundry `
      -Deployments claude-opus-5-5,claude-sonnet-5-5,claude-haiku-5-5
#>
param(
  [Parameter(Mandatory)] [string] $ResourceGroup,
  [Parameter(Mandatory)] [string] $GatewayName,
  [Parameter(Mandatory)] [string] $FoundryResourceGroup,
  [Parameter(Mandatory)] [string] $FoundryAccount,
  [Parameter(Mandatory)] [string[]] $Deployments,
  [int] $TokensPerMinute = 100000,
  [int] $BudgetAmount = 200,
  [ValidateSet('hour', 'day', 'week', 'month', 'year')] [string] $BudgetPeriod = 'month',
  [ValidateSet('None', 'Low', 'Medium', 'High')] [string] $ContentSafetyThreshold = 'Medium'
)
$ErrorActionPreference = 'Stop'
$provider = $FoundryAccount
$gatewayId = az aigateway show -g $ResourceGroup -n $GatewayName --query id -o tsv
$foundryId = az cognitiveservices account show -g $FoundryResourceGroup -n $FoundryAccount --query id -o tsv

Write-Host "Importing the deployments of $FoundryAccount as provider $provider"
az aigateway model-provider import -g $ResourceGroup --gateway-name $GatewayName --name $provider `
  --foundry-resource-id $foundryId --query "join(', ', models[].name)" -o tsv

# Same policy ID as the Bicep aliases: it names the cost counter. scope 'workspace' asks for one counter per caller
# across aliases and is UNVERIFIED (docs/TEST-PLAN.md TC-10).
$costPolicyId = 'dev-budget'
$policies = @(
  @{ type = 'tokenLimit'; count = $TokensPerMinute; period = 'minute'; counterKey = @('identity') }
  @{ type = 'costLimit'; id = $costPolicyId; scope = 'workspace'; amount = $BudgetAmount; period = $BudgetPeriod; counterKey = @('identity') }
  @{ type = 'contentSafety'; hateSeverity = $ContentSafetyThreshold; selfHarmSeverity = $ContentSafetyThreshold; sexualSeverity = $ContentSafetyThreshold; violenceSeverity = $ContentSafetyThreshold }
)
$policyFile = Join-Path $env:TEMP "claude-policies-$([guid]::NewGuid()).json"
ConvertTo-Json -Depth 5 -Compress -InputObject $policies | Set-Content -Path $policyFile

try {
  foreach ($m in $Deployments) {
    az aigateway model-alias set -g $ResourceGroup --gateway-name $GatewayName -n "$FoundryAccount-$m" `
      --routing-name "$FoundryAccount/$m" `
      --backend-model resource-id="$gatewayId/workspaces/default/modelProviders/$provider/models/$m" `
      --policies "@$policyFile" --only-show-errors -o none
    if ($LASTEXITCODE -eq 0) { Write-Host "Alias $FoundryAccount/$m published" } else { throw "Alias for $m failed" }
  }
} finally {
  Remove-Item $policyFile -ErrorAction SilentlyContinue
}
Write-Host 'Done. Point Claude Code at the gateway with clients/claude-code.env.ps1.'
