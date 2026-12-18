<#
.SYNOPSIS
  Publishes Acme's existing Claude deployments through the AI Gateway with the SAME policies as the Bicep aliases.

.DESCRIPTION
  Differences from v2/scripts/import-claude.ps1:
    - The policy list comes from the deployment output aliasPolicies, so the costLimit id, the ipFilter and the
      token limit are identical to the other aliases. (v2 used a different costLimit id in Bicep and in this
      script, which would have created two separate dollar counters.)
    - The routing name is the deployment name with no account prefix, so it matches the model name in
      litellm/config.yaml (azure_ai/<name>) and LiteLLM's price map can find it.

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
