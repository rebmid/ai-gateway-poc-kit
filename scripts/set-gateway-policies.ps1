<#
.SYNOPSIS
  Applies the gateway-scope policies (the per-developer dollar budget) from the deployment output gatewayPolicies.

.DESCRIPTION
  Gateway-scope policies live in the policies array of the gateway's default workspace. That workspace supports only
  GET, PATCH and HEAD, so Bicep cannot set them. This script follows Microsoft's lab 21 apply-baselines.ps1:
    1. GET the current array.
    2. For each policy in -PoliciesJson, replace the policy with the same id, or else the one of the same type,
       keeping that policy's id. A costLimit keeps its id, so the spend so far is kept.
    3. Leave every other policy untouched (for example one added in the portal), and append new ones.
    4. PATCH the whole array back (a PATCH replaces the array).
  Running it twice gives the same result. Re-run it after any redeploy that changes developers or budgets.

.EXAMPLE
  ./set-gateway-policies.ps1 -ResourceGroup $rg -GatewayName $gw `
      -PoliciesJson ($o.gatewayPolicies.value | ConvertTo-Json -Depth 10 -Compress -AsArray)
#>
param(
  [Parameter(Mandatory)] [string] $ResourceGroup,
  [Parameter(Mandatory)] [string] $GatewayName,
  [Parameter(Mandatory)] [string] $PoliciesJson,
  [switch] $DryRun
)
$ErrorActionPreference = 'Stop'
$apiVersion = '2026-11-01'
$desired = @($PoliciesJson | ConvertFrom-Json -AsHashtable)
$sub = az account show --query id -o tsv
$url = "https://management.azure.com/subscriptions/$sub/resourceGroups/$ResourceGroup/providers/Microsoft.ApiManagement/aigateways/$GatewayName/workspaces/default?api-version=$apiVersion"

$current = az rest --method get --url $url | ConvertFrom-Json -AsHashtable
if ($LASTEXITCODE -ne 0) { throw "Could not read the gateway's default workspace: $url" }
$policies = [System.Collections.Generic.List[object]]::new()
foreach ($p in @($current.properties.policies)) { if ($p) { $policies.Add($p) } }

foreach ($d in $desired) {
  $match = $policies | Where-Object { $d.id -and $_.id -eq $d.id } | Select-Object -First 1
  if (-not $match) { $match = $policies | Where-Object { $_.type -eq $d.type } | Select-Object -First 1 }
  if ($match) {
    $keepId = $match.id
    foreach ($key in $d.Keys) { $match[$key] = $d[$key] }
    if ($keepId) { $match['id'] = $keepId }
  } else {
    $policies.Add($d)
  }
}

Write-Host 'Gateway-scope policies after merge:'
Write-Host (ConvertTo-Json -InputObject @($policies) -Depth 10)
if ($DryRun) { Write-Host '-DryRun: nothing was changed.'; return }

$bodyFile = Join-Path ([IO.Path]::GetTempPath()) "aigw-gateway-policies-$([guid]::NewGuid()).json"
try {
  ConvertTo-Json -InputObject @{ properties = @{ policies = @($policies) } } -Depth 10 -Compress |
    Set-Content -Path $bodyFile -Encoding utf8NoBOM
  az rest --method patch --url $url --body "@$bodyFile" --output none
  if ($LASTEXITCODE -ne 0) { throw 'PATCH of the gateway-scope policies failed.' }
} finally {
  Remove-Item -Path $bodyFile -ErrorAction SilentlyContinue
}
Write-Host 'Applied. Gateway-scope policies now:'
az rest --method get --url $url --query 'properties.policies[].{type:type, scope:scope, amount:amount, period:period, overrides:length(overrides || `[]`)}' -o table
