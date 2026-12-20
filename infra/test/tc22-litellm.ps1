<#
.SYNOPSIS
  TC-22: LiteLLM behind the AI Gateway. Plans, deploys, runs and removes the test in the non-production environment.

.DESCRIPTION
  Proves, through the gateway's custom-provider route:
    A  A developer's own LiteLLM key (header x-litellm-api-key) works, and LiteLLM's spend log records that developer,
       the session ID and the client tags (x-session-id, x-client-engagement, x-purpose, x-tool).
    B  A missing or made-up LiteLLM key is refused by LiteLLM, and a call without a gateway key is refused by the gateway.
    C  The gateway's own per-developer USD budget still stops the caller (403 LlmCostQuotaExceeded).
  For C the test key gets a tiny budget override (default USD 0.02) on the gateway-scope costLimit, added with
  scripts/set-gateway-policies.ps1. -Cleanup puts the policy back exactly as the main deployment defines it.

  Results go into docs/evidence-tc22.md between the results markers. No keys, IDs or emails are written there.

  Order:
    ./infra/test/tc22-litellm.ps1 -Plan       what-if only, changes nothing
    ./infra/test/tc22-litellm.ps1             deploy, run A, B and C, write the results (about 15 to 25 minutes)
    ./infra/test/tc22-litellm.ps1 -Cleanup    remove every test piece and the test budget override
  Run -Cleanup before redeploying infra/main.bicep: the main template's virtual network removes subnets it doesn't define.
  Needs PowerShell 7 and Azure CLI, signed in to the subscription that holds the main deployment.
#>
param(
  [string] $EnvName = 'nonprod',
  [switch] $Plan,
  [switch] $Cleanup,
  [double] $TestBudgetUsd = 0.02,
  [int] $MaxBudgetCalls = 40
)
$ErrorActionPreference = 'Stop'
$repo = Resolve-Path (Join-Path $PSScriptRoot '../..')
$template = Join-Path $PSScriptRoot 'tc22-litellm.bicep'
$evidence = Join-Path $repo 'docs/evidence-tc22.md'
$api = '2026-11-01'
$deploymentName = 'tc22-litellm'
$alias = 'tc22-litellm'
$testKeyName = 'tc22-test'

function New-Secret([int] $length = 40) {
  $chars = [char[]]'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789'
  -join (1..$length | ForEach-Object { $chars[[System.Security.Cryptography.RandomNumberGenerator]::GetInt32($chars.Length)] })
}
function Invoke-Az { $out = az @args; if ($LASTEXITCODE -ne 0) { throw "az $($args -join ' ') failed" }; $out }

# ---- Main deployment outputs ----
$o = Invoke-Az deployment sub show -n "aigw-$EnvName" --query properties.outputs -o json | ConvertFrom-Json
$rg = $o.resourceGroupName.value
$gw = $o.gatewayName.value
$gwId = Invoke-Az resource show -g $rg -n $gw --resource-type Microsoft.ApiManagement/aigateways --query id -o tsv
$vnet = Invoke-Az network vnet list -g $rg --query '[0].name' -o tsv
$mainPolicies = $o.gatewayPolicies.value | ConvertTo-Json -Depth 10 -Compress -AsArray
$setPolicies = Join-Path $repo 'scripts/set-gateway-policies.ps1'

function Remove-Arm([string] $id, [string] $apiVersion) {
  for ($i = 1; $i -le 10; $i++) {
    if ($apiVersion) { az rest --method delete --url "https://management.azure.com$($id)?api-version=$apiVersion" --output none 2>$null }
    else { az resource delete --ids $id --output none 2>$null }
    if ($LASTEXITCODE -eq 0) { Write-Host "  removed $(($id -split '/')[-1])"; return }
    Start-Sleep -Seconds 30
  }
  Write-Warning "Could not remove $id. Remove it in the portal."
}

if ($Cleanup) {
  Write-Host 'Putting the gateway-scope budget back as the main deployment defines it'
  & $setPolicies -ResourceGroup $rg -GatewayName $gw -PoliciesJson $mainPolicies
  Write-Host 'Removing the TC-22 pieces'
  $ws = "$gwId/workspaces/default"
  Remove-Arm "$ws/aliases/$alias" $api
  Remove-Arm "$ws/modelProviders/tc22-litellm/models/gpt-5-mini" $api
  Remove-Arm "$ws/modelProviders/tc22-litellm" $api
  Remove-Arm "$gwId/apiKeys/$testKeyName" $api
  $t = az deployment group show -g $rg -n $deploymentName --query properties.outputs -o json 2>$null | ConvertFrom-Json
  if ($t) {
    Remove-Arm $t.appId.value
    Remove-Arm "$($t.dnsZoneId.value)/virtualNetworkLinks/tc22-link"
    Remove-Arm $t.dnsZoneId.value
    Remove-Arm $t.environmentId.value
    $foundryId = Invoke-Az cognitiveservices account show -g $rg -n $o.foundryName.value --query id -o tsv
    az role assignment delete --ids "$foundryId/providers/Microsoft.Authorization/roleAssignments/$($t.roleAssignmentName.value)" --output none 2>$null
    Remove-Arm $t.identityId.value
  }
  # The environment releases the subnet a few minutes after it is deleted.
  for ($i = 1; $i -le 15; $i++) {
    az network vnet subnet delete -g $rg --vnet-name $vnet -n snet-tc22 --output none 2>$null
    if ($LASTEXITCODE -eq 0) { Write-Host '  removed snet-tc22'; break }
    Start-Sleep -Seconds 60
  }
  az deployment group delete -g $rg -n $deploymentName --output none 2>$null
  Write-Host 'Done. The main deployment is untouched; its own aliases and keys were not changed.'
  return
}

# ---- Parameters. Secrets are new on every run, go to Azure in a temporary file, and are never printed. ----
$devLitellmKey = "sk-$(New-Secret 40)"
$paramFile = Join-Path ([IO.Path]::GetTempPath()) "tc22-$([guid]::NewGuid()).json"
@{
  '$schema' = 'https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#'
  contentVersion = '1.0.0.0'
  parameters = @{
    gatewayName = @{ value = $gw }
    vnetName = @{ value = $vnet }
    workspaceName = @{ value = $o.workspaceName.value }
    foundryAccountName = @{ value = $o.foundryName.value }
    testKeyName = @{ value = $testKeyName }
    litellmMasterKey = @{ value = "sk-$(New-Secret 40)" }
    developerLitellmKey = @{ value = $devLitellmKey }
    postgresPassword = @{ value = (New-Secret 32) }
    gatewayBackendSecret = @{ value = (New-Secret 40) }
  }
} | ConvertTo-Json -Depth 5 | Set-Content -Path $paramFile -Encoding utf8NoBOM

try {
  if ($Plan) {
    az deployment group what-if -g $rg -n $deploymentName -f $template -p "@$paramFile"
    Write-Host "`nNothing was changed. The run also adds a USD $TestBudgetUsd budget override for the '$testKeyName' key on the gateway-scope costLimit."
    return
  }
  Write-Host 'Deploying the TC-22 pieces (about 5 to 10 minutes)'
  Invoke-Az deployment group create -g $rg -n $deploymentName -f $template -p "@$paramFile" --output none
} finally {
  Remove-Item -Path $paramFile -ErrorAction SilentlyContinue
}
$t = Invoke-Az deployment group show -g $rg -n $deploymentName --query properties.outputs -o json | ConvertFrom-Json

# ---- Test budget for the test key only, first in the override list (first match wins) ----
$pol = @($mainPolicies | ConvertFrom-Json -AsHashtable)
$cost = $pol | Where-Object { $_.type -eq 'costLimit' } | Select-Object -First 1
$cost['overrides'] = @(@{ apiKeyResourceId = $t.testKeyId.value; amount = $TestBudgetUsd }) + @($cost['overrides'] | Where-Object { $_ })
& $setPolicies -ResourceGroup $rg -GatewayName $gw -PoliciesJson (ConvertTo-Json -InputObject $pol -Depth 10 -Compress)

# ---- Calls through the gateway ----
$gwKey = Invoke-Az rest --method post --url "https://management.azure.com$gwId/apiKeys/$testKeyName/listSecrets?api-version=$api" --query primaryKey -o tsv
$url = "$($o.gatewayUrl.value)/chat/completions"
$session = "tc22-$(Get-Date -Format 'yyyyMMddHHmmss')"
$tags = @{ 'x-session-id' = $session; 'x-client-engagement' = 'tailspin'; 'x-purpose' = 'build'; 'x-tool' = 'codex' }

# A call that times out or can't connect comes back as status 0 instead of stopping the script.
function Send-Call([hashtable] $headers, [string] $prompt = 'Say hello in five words.', [int] $maxTokens = 400) {
  $body = @{ model = $alias; messages = @(@{ role = 'user'; content = $prompt }); max_completion_tokens = $maxTokens } | ConvertTo-Json -Depth 5
  try {
    $r = Invoke-WebRequest -Method Post -Uri $url -Headers $headers -ContentType 'application/json' -Body $body -SkipHttpErrorCheck -TimeoutSec 120
  } catch {
    $why = if ($_.Exception.Message -match 'Timeout|canceled') { 'timeout after 120 s' } else { 'no response' }
    return [pscustomobject]@{ Status = 0; Detail = $why }
  }
  $text = "$($r.Content)"
  # Keep only the error code or message, never echo headers.
  $code = if ($text -match '"code"\s*:\s*"([^"]+)"') { $Matches[1] } elseif ($text -match '"message"\s*:\s*"([^"]{0,120})') { $Matches[1] } else { '' }
  [pscustomobject]@{ Status = [int]$r.StatusCode; Detail = $code }
}
# LiteLLM reads x-litellm-api-key like an Authorization header: the value must be "Bearer <key>".
# On a timeout, show whether LiteLLM's containers are restarting (a restart drops calls in flight).
function Show-Replicas {
  $revs = az rest --method get --url "https://management.azure.com$($t.appId.value)/revisions?api-version=2024-03-01" -o json 2>$null | ConvertFrom-Json
  foreach ($rev in @($revs.value | Where-Object { $_.properties.active })) {
    $reps = az rest --method get --url "https://management.azure.com$($rev.id)/replicas?api-version=2024-03-01" -o json 2>$null | ConvertFrom-Json
    foreach ($rep in @($reps.value)) {
      $c = ($rep.properties.containers | ForEach-Object { "$($_.name): ready=$($_.ready) restarts=$($_.restartCount)" }) -join ', '
      Write-Host "    $($rev.name) $($rep.properties.runningState) | $c"
    }
  }
}
$valid = @{ Authorization = "Bearer $gwKey"; 'x-litellm-api-key' = "Bearer $devLitellmKey" } + $tags

Write-Host 'Waiting for LiteLLM to answer through the gateway (first start takes a few minutes)'
$ready = $null
for ($i = 1; $i -le 60; $i++) {
  $ready = Send-Call $valid
  if ($ready.Status -eq 200) { break }
  Write-Host "  attempt $i -> $(if ($ready.Status) { $ready.Status } else { 'no answer' }) $($ready.Detail)"
  if ($ready.Status -eq 0) { Show-Replicas }
  Start-Sleep -Seconds 20
}
if ($ready.Status -ne 200) { throw "LiteLLM never answered 200 through the gateway (last: $($ready.Status) $($ready.Detail)). Check the ca-tc22-litellm container logs." }

$results = [System.Collections.Generic.List[object]]::new()
function Add-Result($id, $case, $expected, $call) {
  $results.Add([pscustomobject]@{ Id = $id; Case = $case; Expected = $expected; Status = $call.Status; Detail = $call.Detail })
}
Add-Result 'A1' 'Gateway key + valid LiteLLM key + session and tags' '200' $ready
Add-Result 'A2' 'Same, second call in the session' '200' (Send-Call $valid)
Add-Result 'B1' 'Gateway key, no LiteLLM key' '401 from LiteLLM' (Send-Call (@{ Authorization = "Bearer $gwKey" } + $tags))
Add-Result 'B2' 'Gateway key + made-up LiteLLM key' '401 from LiteLLM' (Send-Call (@{ Authorization = "Bearer $gwKey"; 'x-litellm-api-key' = "Bearer sk-$(New-Secret 40)" } + $tags))
Add-Result 'B3' 'Valid LiteLLM key, no gateway key' '401 from the gateway' (Send-Call (@{ 'x-litellm-api-key' = "Bearer $devLitellmKey" } + $tags))

Write-Host "Spending the USD $TestBudgetUsd test budget"
$stop = $null; $n = 0
for ($n = 1; $n -le $MaxBudgetCalls; $n++) {
  $c = Send-Call $valid 'Write about 300 words on why unit tests matter.' 1500
  if ($c.Status -eq 0) { continue }   # timeout: try again, it isn't the budget
  if ($c.Status -ne 200) { $stop = $c; break }
}
if ($stop) { Add-Result 'C1' "Keep calling until the budget stops the key (stopped after $($n - 1) successful calls)" '403 LlmCostQuotaExceeded' $stop }
else { Add-Result 'C1' "Keep calling until the budget stops the key ($MaxBudgetCalls calls, no stop)" '403 LlmCostQuotaExceeded' ([pscustomobject]@{ Status = 200; Detail = 'no stop' }) }

# ---- Logs: LiteLLM spend rows (container log) and the gateway's own cost rows ----
$wsId = Invoke-Az monitor log-analytics workspace show -g $rg -n $o.workspaceName.value --query customerId -o tsv
# Log Analytics query API through az rest, so no CLI extension is needed. Returns one object per row.
function Get-Rows([string] $q) {
  $f = Join-Path ([IO.Path]::GetTempPath()) "tc22-q-$([guid]::NewGuid()).json"
  try {
    @{ query = $q } | ConvertTo-Json -Compress | Set-Content -Path $f -Encoding utf8NoBOM
    $r = az rest --method post --url "https://api.loganalytics.io/v1/workspaces/$wsId/query" --resource 'https://api.loganalytics.io' --body "@$f" -o json 2>$null | ConvertFrom-Json
  } finally { Remove-Item -Path $f -ErrorAction SilentlyContinue }
  if (-not $r) { return @() }
  $cols = $r.tables[0].columns.name
  foreach ($row in $r.tables[0].rows) { $h = [ordered]@{}; for ($i = 0; $i -lt $cols.Count; $i++) { $h[$cols[$i]] = $row[$i] }; [pscustomobject]$h }
}
$spendQ = "ContainerAppConsoleLogs_CL | where TimeGenerated > ago(2h) and ContainerAppName_s == '$($t.appName.value)' and Log_s startswith 'tc22-spend ' | project Log_s"
$gwQ = @"
OTelLogs | where TimeGenerated > ago(2h)
| where tostring(Attributes["azure.ai_gateway.api_key_id"]) endswith '/$testKeyName'
| summarize Calls = count(), Usd = round(sum(todouble(Attributes["azure.ai_gateway.client.token.cost"])), 4) by Model = tostring(Attributes["gen_ai.request.model"])
"@
Write-Host 'Waiting for the logs (up to 10 minutes)'
$spend = @(); $gwRows = @()
for ($i = 1; $i -le 20; $i++) {
  Start-Sleep -Seconds 30
  $spend = @(Get-Rows $spendQ | ForEach-Object { $_.Log_s.Substring(11) | ConvertFrom-Json } | Where-Object { "$($_.session_id)$($_.tags)" -match $session })
  $gwRows = @(Get-Rows $gwQ)
  if ($spend.Count -ge 2 -and $gwRows.Count -ge 1) { break }
}

# ---- Write the results into docs/evidence-tc22.md ----
$lines = [System.Collections.Generic.List[string]]::new()
$lines.Add("Run on $((Get-Date).ToUniversalTime().ToString('d MMM yyyy HH:mm')) UTC in ``aigw-$EnvName``. Session ``$session``. Test budget USD $TestBudgetUsd on ``$testKeyName``.")
$lines.Add(''); $lines.Add('| Id | Case | Expected | Got |'); $lines.Add('|---|---|---|---|')
foreach ($r in $results) { $lines.Add("| $($r.Id) | $($r.Case) | $($r.Expected) | $($r.Status) $($r.Detail) |") }
$lines.Add(''); $lines.Add("LiteLLM spend log rows for this session ($($spend.Count)):"); $lines.Add('')
$lines.Add('| Status | Model | User | Key alias | Session ID | Tags | Tokens | USD |'); $lines.Add('|---|---|---|---|---|---|---|---|')
foreach ($s in $spend) { $lines.Add("| $($s.status) | $($s.model) | $($s.user) | $($s.key_alias) | $($s.session_id) | $((@($s.tags) -join '; ')) | $($s.tokens) | $([math]::Round([double]$s.spend, 6)) |") }
$lines.Add(''); $lines.Add("Gateway cost rows (OTelLogs) for ``$testKeyName``:"); $lines.Add('')
$lines.Add('| Model | Calls | USD |'); $lines.Add('|---|---|---|')
foreach ($g in $gwRows) { $lines.Add("| $($g.Model) | $($g.Calls) | $($g.Usd) |") }
if ($spend.Count -eq 0) { $lines.Add(''); $lines.Add('No LiteLLM spend rows arrived within 10 minutes. Re-run the spend query in this file later.') }

$doc = Get-Content -Raw -Path $evidence
$start = '<!-- results:start -->'; $end = '<!-- results:end -->'
$before = $doc.Substring(0, $doc.IndexOf($start) + $start.Length)
$after = $doc.Substring($doc.IndexOf($end))
Set-Content -Path $evidence -Value ($before + "`n" + ($lines -join "`n") + "`n" + $after) -NoNewline -Encoding utf8NoBOM
$results | Format-Table -AutoSize
Write-Host "Results written to docs/evidence-tc22.md. Remove the test with: ./infra/test/tc22-litellm.ps1 -Cleanup"
