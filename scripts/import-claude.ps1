<#
.SYNOPSIS
  Publishes Acme's existing Claude deployments through the AI Gateway with the SAME policies as the Bicep aliases.

.DESCRIPTION
  The policy list comes from the deployment output aliasPolicies, so the token limit and content safety are
  identical to the other aliases. The dollar budget needs nothing here: it is a gateway-scope policy
  (scripts/set-gateway-policies.ps1) and covers every alias, including these. The routing name is the deployment name with no
  account prefix, so callers use the public model name.

  Uses the CLI path from Microsoft's lab 25: `az aigateway model-provider import` then `az aigateway model-alias set`.
  Needs the aigateway CLI extension 1.0.0b30 or later.
#>
param(
  [Parameter(Mandatory)] [string] $ResourceGroup,
  [Parameter(Mandatory)] [string] $GatewayName,
  [Parameter(Mandatory)] [string] $FoundryResourceGroup,
  [Parameter(Mandatory)] [string] $FoundryAccount,
  [Parameter(Mandatory)] [string[]] $Deployments,
  [Parameter(Mandatory)] [string] $PoliciesJson
)
$ErrorActionPreference = 'Stop'
$provider = "claude-$FoundryAccount"
$gatewayId = az aigateway show -g $ResourceGroup -n $GatewayName --query id -o tsv
$foundryId = az cognitiveservices account show -g $FoundryResourceGroup -n $FoundryAccount --query id -o tsv

Write-Host "Importing the deployments of $FoundryAccount as provider $provider"
az aigateway model-provider import -g $ResourceGroup --gateway-name $GatewayName --name $provider `
  --foundry-resource-id $foundryId --query "join(', ', models[].name)" -o tsv

$policyFile = Join-Path ([IO.Path]::GetTempPath()) "claude-policies-$([guid]::NewGuid()).json"
Set-Content -Path $policyFile -Value $PoliciesJson
try {
  foreach ($m in $Deployments) {
    az aigateway model-alias set -g $ResourceGroup --gateway-name $GatewayName -n $m `
      --routing-name $m `
      --backend-model resource-id="$gatewayId/workspaces/default/modelProviders/$provider/models/$m" `
      --policies "@$policyFile" --only-show-errors -o none
    if ($LASTEXITCODE -eq 0) { Write-Host "Alias $m published" } else { throw "Alias for $m failed" }
  }
} finally {
  Remove-Item $policyFile -Force -ErrorAction SilentlyContinue
}
