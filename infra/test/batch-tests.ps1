<#
.SYNOPSIS
  Batch test: runs the cheap tests that are still open against the non-production environment in one go and writes
  the results to docs/evidence-batch.md.

.DESCRIPTION
  Each test traces to a row of Acme's requirements matrix (docs/test-plan.md has the full list):
    TC-10/11 row 18   one budget counter across two aliases; the window is a calendar month
    TC-04    row 21   the budget stop is readable, and another developer keeps working
    TC-05    row 4    the three embedding aliases answer, carry a cost, and are stopped by the budget
    TC-13    rows 15, 26  the RUNBOOK spend query gives spend per key, team and model that matches the calls made
    TC-23    row 22   prompt and response bodies on streamed, non-streamed, failed, blocked and large calls
    TC-41    row 24   delay from a call to its row being queryable in Log Analytics
    TC-25    rows 23, 25  Acme's real header names (x-litellm-session-id, x-litellm-tags) and traceparent, streamed and
                      not, on the gateway's own logs and through LiteLLM behind the gateway (if TC-22 is deployed)
    TC-26    row 33   failover: a tiny primary that answers 429 and a backup behind one alias
    TC-51    row 35   Foundry refuses calls from the internet; the gateway reaches it privately
    TC-60    section 5  retention on the gateway tables and the evidence archive's write-once policy
    TC-14    section 5.2  tags on every resource, the resource group budget, and the blocked-call alert
  Not here: Claude (row 1, can't be deployed in this subscription), OpenCode (row 3), the prompt-reader test (TC-24,
  needs a second identity), and anything Acme didn't ask for.

  Test pieces (infra/test/batch-tests.bicep): two test keys, a tiny gpt-5-mini deployment and the tcb-failover alias.
  The run gives the test key tcb-dev-a a USD 0.02 budget override and removes it at the end, even if the run fails.
  No real developer's key or budget is used or changed. The evidence file gets no keys, IDs, emails or host names.

  Order:
    ./infra/test/batch-tests.ps1 -Plan       what-if only, changes nothing
    ./infra/test/batch-tests.ps1             deploy the test pieces, run every test, wait for the logs, write the
                                             results (about 25 to 35 minutes)
    ./infra/test/batch-tests.ps1 -Collect    no calls: re-read the logs for the last run and rewrite the results
    ./infra/test/batch-tests.ps1 -Cleanup    remove the test pieces and any test budget override
  Needs PowerShell 7 and Azure CLI, signed in to the subscription that holds the main deployment.
#>
param(
  [string] $EnvName = 'nonprod',
  [switch] $Plan,
  [switch] $Collect,
  [switch] $Cleanup,
  [double] $TestBudgetUsd = 0.02,
  [int] $MaxBudgetCalls = 40,
  [string] $AliasA = 'gpt-5-mini',
  [string] $AliasB = 'gpt-5.4-nano',
  [int] $LogWaitMinutes = 20
)
$ErrorActionPreference = 'Stop'
$repo = Resolve-Path (Join-Path $PSScriptRoot '../..')
$template = Join-Path $PSScriptRoot 'batch-tests.bicep'
$evidence = Join-Path $repo 'docs/evidence-batch.md'
$stateFile = Join-Path $PSScriptRoot '.batch-run.json'   # git-ignored; markers and call results, no secrets
$api = '2026-11-01'
$deploymentName = 'batch-tests'
$keyA = 'tcb-dev-a'; $keyB = 'tcb-dev-b'
$teams = @{ 'tcb-dev-a' = 'platform'; 'tcb-dev-b' = 'delivery' }
$failoverAlias = 'tcb-failover'
$tinyDeployment = 'gpt-5-mini-tiny'
$embeddingAliases = @('text-embedding-3-large', 'text-embedding-3-small', 'text-embedding-ada-002')

function Invoke-Az { $out = az @args; if ($LASTEXITCODE -ne 0) { throw "az $($args -join ' ') failed" }; $out }
function New-Hex([int] $n = 12) { -join (1..$n | ForEach-Object { '{0:x}' -f [System.Security.Cryptography.RandomNumberGenerator]::GetInt32(16) }) }
# Anything written to the evidence file goes through this: no URLs, host names, GUIDs or long digit strings.
function Protect-Text([string] $s, [int] $max = 160) {
  if (-not $s) { return '' }
  $s = $s -replace 'https?://\S+', '<url>'
  $s = $s -replace '[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)*\.(azure\.com|azure\.net|windows\.net|azurecontainerapps\.io|microsoft\.com)', '<host>'
  $s = $s -replace '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}', '<id>'
  $s = $s -replace '\|', '/' -replace '[\r\n]+', ' '
  if ($s.Length -gt $max) { $s = $s.Substring(0, $max) + '…' }
  $s
}

# ---- Main deployment outputs ----
$o = Invoke-Az deployment sub show -n "aigw-$EnvName" --query properties.outputs -o json | ConvertFrom-Json
$rg = $o.resourceGroupName.value
$gw = $o.gatewayName.value
$gwId = Invoke-Az resource show -g $rg -n $gw --resource-type Microsoft.ApiManagement/aigateways --query id -o tsv
$sub = ($gwId -split '/')[2]
$wsUrl = "https://management.azure.com$gwId/workspaces/default?api-version=$api"
$setPolicies = Join-Path $repo 'scripts/set-gateway-policies.ps1'

# The live costLimit policy, with the test keys' overrides taken out (or a new override for tcb-dev-a put first;
# first match wins). Everything else in the policy, including other tests' overrides, is left as it is.
function Set-TestBudget([double] $amount = -1) {
  $ws = Invoke-Az rest --method get --url $wsUrl -o json | ConvertFrom-Json -AsHashtable
  $cost = @($ws.properties.policies) | Where-Object { $_ -and $_.type -eq 'costLimit' } | Select-Object -First 1
  if (-not $cost) { Write-Warning 'No costLimit policy on the gateway. Run scripts/set-gateway-policies.ps1 first.'; return $false }
  $kept = @(@($cost['overrides']) | Where-Object { $_ -and -not ("$($_.apiKeyResourceId)" -match '/apiKeys/tcb-') })
  $removed = @($cost['overrides']).Count - $kept.Count
  if ($amount -ge 0) { $cost['overrides'] = @(@{ apiKeyResourceId = "$gwId/apiKeys/$keyA"; amount = $amount }) + $kept }
  elseif ($removed -gt 0) { $cost['overrides'] = $kept }
  else { Write-Host '  no test budget override to remove'; return $true }
  & $setPolicies -ResourceGroup $rg -GatewayName $gw -PoliciesJson (ConvertTo-Json -InputObject @($cost) -Depth 10 -Compress) | Out-Null
  $true
}

function Remove-Arm([string] $id, [string] $apiVersion) {
  for ($i = 1; $i -le 6; $i++) {
    az rest --method delete --url "https://management.azure.com$($id)?api-version=$apiVersion" --output none 2>$null
    if ($LASTEXITCODE -eq 0) { Write-Host "  removed $(($id -split '/')[-1])"; return }
    Start-Sleep -Seconds 20
  }
  Write-Warning "Could not remove $(($id -split '/')[-1]). Remove it in the portal."
}

if ($Cleanup) {
  Write-Host 'Taking the test budget override off'
  [void](Set-TestBudget)
  Write-Host 'Removing the batch test pieces'
  $ws = "$gwId/workspaces/default"
  Remove-Arm "$ws/aliases/$failoverAlias" $api
  Remove-Arm "$ws/modelProviders/foundry-models/models/$tinyDeployment" $api
  Remove-Arm "$gwId/apiKeys/$keyA" $api
  Remove-Arm "$gwId/apiKeys/$keyB" $api
  az cognitiveservices account deployment delete -g $rg -n $o.foundryName.value --deployment-name $tinyDeployment --output none 2>$null
  if ($LASTEXITCODE -eq 0) { Write-Host "  removed $tinyDeployment" }
  az deployment group delete -g $rg -n $deploymentName --output none 2>$null
  Write-Host 'Done. The main deployment, its keys and budgets are untouched.'
  return
}

$tc22 = az deployment group show -g $rg -n tc22-litellm --query properties.outputs -o json 2>$null | ConvertFrom-Json
$deployParams = @("gatewayName=$gw", "foundryAccountName=$($o.foundryName.value)")

if ($Plan) {
  az deployment group what-if -g $rg -n $deploymentName -f $template -p @deployParams
  Write-Host ''
  Write-Host 'Nothing was changed. The run will also:'
  Write-Host "  - put a USD $TestBudgetUsd budget override on the test key $keyA (first in the list) and take it off at the end"
  Write-Host "  - make about 40 to 60 small calls through the gateway with the two test keys (estimated under USD 0.20)"
  Write-Host "  - try one call straight to Foundry from this machine with your Azure sign-in (it should be refused)"
  Write-Host "  - read retention, tags, the resource group budget and alerts (read only)"
  if ($tc22) { Write-Host '  - send two calls through tc22-litellm with the developer LiteLLM key (TC-22 is deployed)' }
  else { Write-Host '  - skip the LiteLLM part of TC-25: TC-22 is not deployed' }
  Write-Host 'No real developer key or budget is used or changed.'
  return
}

# ---- Calls ----
$baseUrl = $o.gatewayUrl.value
# One call through the gateway (or anywhere, with -Url). A timeout comes back as status 0 instead of stopping the run.
function Send-Call {
  param([string] $Path = 'chat/completions', [string] $Key, [hashtable] $Body, [hashtable] $Headers = @{}, [string] $Url)
  $h = @{} + $Headers
  if ($Key) { $h['Authorization'] = "Bearer $Key" }
  $u = if ($Url) { $Url } else { "$baseUrl/$Path" }
  $sent = (Get-Date).ToUniversalTime()
  $sw = [Diagnostics.Stopwatch]::StartNew()
  try {
    $r = Invoke-WebRequest -Method Post -Uri $u -Headers $h -ContentType 'application/json' -Body ($Body | ConvertTo-Json -Depth 20) -SkipHttpErrorCheck -TimeoutSec 180
  } catch {
    return [pscustomobject]@{ Status = 0; Detail = 'no response or timeout'; Text = ''; Served = ''; SentUtc = $sent; Ms = $sw.ElapsedMilliseconds; Events = 0; Done = $false; Dims = 0 }
  }
  $raw = if ($r.Content -is [byte[]]) { [Text.Encoding]::UTF8.GetString($r.Content) } else { "$($r.Content)" }
  $served = (@($r.Headers['x-ms-served-model']) -join ',')
  $res = [pscustomobject]@{ Status = [int]$r.StatusCode; Detail = ''; Text = ''; Served = $served; SentUtc = $sent; Ms = $sw.ElapsedMilliseconds; Events = 0; Done = $false; Dims = 0 }
  if ($res.Status -ne 200) {
    $msg = if ($raw -match '"message"\s*:\s*"([^"]{0,200})') { $Matches[1] } else { $raw }
    $code = if ($raw -match '"code"\s*:\s*"([^"]+)"') { $Matches[1] } else { '' }
    $res.Detail = Protect-Text "$code $msg".Trim()
    return $res
  }
  if ($Body.stream) {
    $sb = [Text.StringBuilder]::new()
    foreach ($line in $raw -split "`n") {
      $l = $line.Trim()
      if (-not $l.StartsWith('data:')) { continue }
      $d = $l.Substring(5).Trim()
      if ($d -eq '[DONE]') { $res.Done = $true; continue }
      $res.Events++
      try { $j = $d | ConvertFrom-Json -Depth 50 } catch { continue }
      if ($j.choices) { foreach ($c in $j.choices) { if ($c.delta.content) { [void]$sb.Append($c.delta.content) } } }
      elseif ($j.type -eq 'response.output_text.delta') { [void]$sb.Append($j.delta) }
      elseif ($j.type -eq 'response.completed') { $res.Done = $true }
    }
    $res.Text = $sb.ToString()
  } else {
    try {
      $j = $raw | ConvertFrom-Json -Depth 50
      if ($j.choices) { $res.Text = "$($j.choices[0].message.content)" }
      elseif ($j.output) { $res.Text = (@($j.output | ForEach-Object { $_.content } | Where-Object { $_.type -eq 'output_text' } | ForEach-Object { $_.text }) -join '') }
      elseif ($j.data) { $res.Dims = @($j.data[0].embedding).Count }
    } catch { }
  }
  $res
}
function Get-Chat([string] $model, [string] $prompt, [int] $max = 800, [switch] $Stream, [switch] $Minimal) {
  $b = @{ model = $model; messages = @(@{ role = 'user'; content = $prompt }); max_completion_tokens = $max }
  if ($Stream) { $b.stream = $true }
  if ($Minimal) { $b.reasoning_effort = 'minimal' }
  $b
}
function Get-Responses([string] $model, [string] $prompt, [int] $max = 800, [switch] $Stream) {
  $b = @{ model = $model; input = $prompt; max_output_tokens = $max; reasoning = @{ effort = 'minimal' } }
  if ($Stream) { $b.stream = $true }
  $b
}
# A run of plain words from the answer, used to look for the response body in the logs.
function Get-Snippet([string] $text) { if ($text -match '[A-Za-z][A-Za-z ,]{23,}') { $Matches[0].Substring(0, 24) } else { '' } }

if (-not $Collect) {
  Write-Host 'Deploying the batch test pieces: two test keys, a tiny gpt-5-mini deployment and the tcb-failover alias'
  Invoke-Az deployment group create -g $rg -n $deploymentName -f $template -p @deployParams --output none
  $kA = Invoke-Az rest --method post --url "https://management.azure.com$gwId/apiKeys/$keyA/listSecrets?api-version=$api" --query primaryKey -o tsv
  $kB = Invoke-Az rest --method post --url "https://management.azure.com$gwId/apiKeys/$keyB/listSecrets?api-version=$api" --query primaryKey -o tsv

  $state = [ordered]@{
    run = "tcb-$(Get-Date -Format 'yyyyMMddHHmmss')"; startUtc = (Get-Date).ToUniversalTime().ToString('o')
    calls = [System.Collections.Generic.List[object]]::new()   # every call made, for the tally and TC-23/41
    results = [ordered]@{}
  }
  # Records a call. Marker: a unique word in the prompt, used to find the call's rows in the logs.
  function Add-Call([string] $test, [string] $case, [string] $key, [string] $model, [string] $protocol, [bool] $stream, $c, [string] $marker = '', [string] $tail = '', [int] $promptChars = 0) {
    $state.calls.Add([pscustomobject]@{
      Test = $test; Case = $case; Key = $key; Model = $model; Protocol = $protocol; Stream = $stream
      Status = $c.Status; Detail = $c.Detail; Served = $c.Served; SentUtc = $c.SentUtc.ToString('o'); Ms = $c.Ms
      Events = $c.Events; Done = $c.Done; Dims = $c.Dims; Marker = $marker; Tail = $tail; PromptChars = $promptChars
      Snippet = (Get-Snippet $c.Text)
    })
    Write-Host ("  {0,-6} {1,-58} {2} {3}" -f $test, $case, $c.Status, $c.Detail)
  }

  try {
    Write-Host "Setting a USD $TestBudgetUsd budget on $keyA (test key only)"
    if (-not (Set-TestBudget $TestBudgetUsd)) { throw 'No costLimit policy to add the test budget to.' }

    Write-Host 'Waiting for the new keys to work (up to 5 minutes)'
    for ($i = 1; $i -le 20; $i++) {
      $c = Send-Call -Key $kB -Body (Get-Chat $AliasA 'Say hello in five words.' 300 -Minimal)
      if ($c.Status -eq 200) { break }
      Write-Host "  attempt $i -> $($c.Status) $($c.Detail)"; Start-Sleep -Seconds 15
    }
    if ($c.Status -ne 200) { throw "The test key never got 200 (last: $($c.Status) $($c.Detail))." }

    # ---- TC-25 and TC-23: Acme's header names and traceparent on the gateway route, streamed and not ----
    $directSession = "tcbs$(New-Hex)"; $directEngagement = "tcbe$(New-Hex)"
    $state.results.directSession = $directSession; $state.results.directEngagement = $directEngagement
    $state.results.traceIds = @()
    Write-Host 'TC-25/TC-23: Acme header names, traceparent, streamed and non-streamed, chat and Responses'
    foreach ($case in @(
        @{ P = 'chat'; S = $false }, @{ P = 'chat'; S = $true }, @{ P = 'responses'; S = $false }, @{ P = 'responses'; S = $true })) {
      $m = "tcbm$(New-Hex)"; $trace = New-Hex 32
      $state.results.traceIds += $trace
      $hdr = @{ 'x-litellm-session-id' = $directSession; 'x-litellm-tags' = "engagement:$directEngagement,purpose:build,tool:codex"; traceparent = "00-$trace-$(New-Hex 16)-01" }
      $prompt = "Reference $m. Reply with two plain sentences about why unit tests matter."
      $body = if ($case.P -eq 'chat') { Get-Chat $AliasA $prompt 800 -Stream:$case.S -Minimal } else { Get-Responses $AliasA $prompt 800 -Stream:$case.S }
      $path = if ($case.P -eq 'chat') { 'chat/completions' } else { 'responses' }
      $c = Send-Call -Path $path -Key $kB -Body $body -Headers $hdr
      Add-Call 'TC-25' "$($case.P), $(if ($case.S) { 'streamed' } else { 'not streamed' }), Acme headers + traceparent" $keyB $AliasA $case.P $case.S $c $m
    }

    # ---- TC-23: failed and large calls ----
    Write-Host 'TC-23: failed calls and one large prompt'
    $m = "tcbm$(New-Hex)"
    $b = Get-Chat $AliasA "Reference $m. Reply with one word." 300; $b.temperature = 0.2   # gpt-5-mini accepts only 1: Foundry answers 400
    Add-Call 'TC-23' 'chat, not streamed, rejected by the model (400)' $keyB $AliasA 'chat' $false (Send-Call -Key $kB -Body $b) $m
    $m = "tcbm$(New-Hex)"
    $b = Get-Chat $AliasA "Reference $m. Reply with one word." 300 -Stream; $b.temperature = 0.2
    Add-Call 'TC-23' 'chat, streamed, rejected by the model (400)' $keyB $AliasA 'chat' $true (Send-Call -Key $kB -Body $b) $m
    $m = "tcbm$(New-Hex)"
    Add-Call 'TC-23' 'chat, no gateway key (401)' '' $AliasA 'chat' $false (Send-Call -Body (Get-Chat $AliasA "Reference $m. Reply with one word." 300 -Minimal)) $m
    $m = "tcbm$(New-Hex)"; $tail = "tcbt$(New-Hex)"
    $big = "Reference $m. " + ('The quick brown fox jumps over the lazy dog. ' * 1450) + "End $tail. Reply with the word done."
    Add-Call 'TC-23' "chat, large prompt ($([math]::Round($big.Length / 1024)) KB)" $keyB $AliasA 'chat' $false (Send-Call -Key $kB -Body (Get-Chat $AliasA $big 300 -Minimal)) $m $tail $big.Length

    # ---- TC-05: embeddings ----
    Write-Host 'TC-05: the three embedding aliases'
    foreach ($e in $embeddingAliases) {
      $c = Send-Call -Path 'embeddings' -Key $kB -Body @{ model = $e; input = 'Unit tests catch regressions early.' }
      Add-Call 'TC-05' "$e" $keyB $e 'embeddings' $false $c
      $state.calls[-1].Detail = if ($c.Status -eq 200) { "$($c.Dims) dimensions" } else { $c.Detail }
    }

    # ---- TC-10, TC-11, TC-04: spend tcb-dev-a's budget on two aliases ----
    Write-Host "TC-10: spending the USD $TestBudgetUsd budget on $keyA across $AliasA and $AliasB"
    $stop = $null; $stopAlias = ''; $okByAlias = @{ $AliasA = 0; $AliasB = 0 }
    for ($n = 0; $n -lt $MaxBudgetCalls; $n++) {
      $al = @($AliasA, $AliasB)[$n % 2]
      $c = Send-Call -Key $kA -Body (Get-Chat $al 'Write about 300 words on why unit tests matter.' 1500)
      Add-Call 'TC-10' "spend on $al" $keyA $al 'chat' $false $c
      if ($c.Status -eq 0) { continue }
      if ($c.Status -ne 200) { $stop = $c; $stopAlias = $al; break }
      $okByAlias[$al]++
      Start-Sleep -Seconds 2
    }
    $state.results.okByAlias = $okByAlias; $state.results.stopAlias = $stopAlias
    if ($stop) {
      $other = if ($stopAlias -eq $AliasA) { $AliasB } else { $AliasA }
      Add-Call 'TC-10' "after the stop: $other (the other alias)" $keyA $other 'chat' $false (Send-Call -Key $kA -Body (Get-Chat $other 'Say hello in five words.' 300))
      Add-Call 'TC-05' "after the stop: $($embeddingAliases[1]) with $keyA" $keyA $embeddingAliases[1] 'embeddings' $false (Send-Call -Path 'embeddings' -Key $kA -Body @{ model = $embeddingAliases[1]; input = 'Unit tests catch regressions early.' })
      $m = "tcbm$(New-Hex)"
      Add-Call 'TC-23' 'chat, not streamed, refused by the budget (403)' $keyA $AliasA 'chat' $false (Send-Call -Key $kA -Body (Get-Chat $AliasA "Reference $m. Reply with one word." 300 -Minimal)) $m
      Add-Call 'TC-04' "another developer ($keyB) on $AliasA right after" $keyB $AliasA 'chat' $false (Send-Call -Key $kB -Body (Get-Chat $AliasA 'Say hello in five words.' 300 -Minimal))
      # TC-11: the 403 says when the budget renews. A calendar month renews at 00:00 UTC on the 1st.
      $span = [TimeSpan]::Zero
      foreach ($u in @(@('day', 'Days'), @('hour', 'Hours'), @('minute', 'Minutes'), @('second', 'Seconds'))) {
        if ($stop.Detail -match "(\d+) $($u[0])") { $span += [TimeSpan]::"From$($u[1])"([double]$Matches[1]) }
      }
      $now = $stop.SentUtc
      $nextMonth = [datetime]::new($now.Year, $now.Month, 1, 0, 0, 0, [DateTimeKind]::Utc).AddMonths(1)
      $state.results.renewal = if ($span -gt [TimeSpan]::Zero) {
        $at = $now + $span
        "the 403 says the budget renews at $($at.ToString('yyyy-MM-dd HH:mm')) UTC; the next calendar month starts $($nextMonth.ToString('yyyy-MM-dd HH:mm')) UTC ($([math]::Round(($at - $nextMonth).TotalMinutes, 1)) minutes apart)"
      } else { 'the 403 did not say when the budget renews' }
      $state.results.firstBlockUtc = $stop.SentUtc.ToString('o')
    }

    # ---- TC-25 through LiteLLM behind the gateway (only if TC-22 is deployed) ----
    if ($tc22) {
      Write-Host 'TC-25: Acme header names through LiteLLM behind the gateway (tc22-litellm)'
      $secrets = Invoke-Az rest --method post --url "https://management.azure.com$($tc22.appId.value)/listSecrets?api-version=2024-03-01" -o json | ConvertFrom-Json
      $devLitellmKey = ($secrets.value | Where-Object { $_.name -eq 'dev-litellm-key' }).value; $secrets = $null
      $tc22Key = Invoke-Az rest --method post --url "https://management.azure.com$gwId/apiKeys/$($tc22.testKeyName.value)/listSecrets?api-version=$api" --query primaryKey -o tsv
      $llSession = "tcbs$(New-Hex)"; $llEngagement = "tcbe$(New-Hex)"
      $state.results.litellmSession = $llSession; $state.results.litellmEngagement = $llEngagement
      $hdr = @{ 'x-litellm-api-key' = "Bearer $devLitellmKey"; 'x-litellm-session-id' = $llSession; 'x-litellm-tags' = "engagement:$llEngagement,purpose:build,tool:codex" }
      foreach ($s in @($false, $true)) {
        $c = Send-Call -Key $tc22Key -Headers $hdr -Body (Get-Chat $tc22.aliasName.value 'Reply with two plain sentences about why unit tests matter.' 800 -Stream:$s)
        Add-Call 'TC-25' "through LiteLLM, $(if ($s) { 'streamed' } else { 'not streamed' }), Acme headers" $tc22.testKeyName.value $tc22.aliasName.value 'chat' $s $c
      }
      $devLitellmKey = $null
    } else { Write-Host 'TC-25 LiteLLM part skipped: TC-22 is not deployed' }

    # ---- TC-26: failover ----
    Write-Host "TC-26: eight quick calls to $failoverAlias (tiny primary, gpt-5-mini backup)"
    for ($i = 1; $i -le 8; $i++) {
      $c = Send-Call -Key $kB -Body (Get-Chat $failoverAlias 'Reply with two plain sentences about why unit tests matter.' 600 -Minimal)
      Add-Call 'TC-26' "call $i" $keyB $failoverAlias 'chat' $false $c
      $state.calls[-1].Detail = "served by $(if ($c.Served) { $c.Served } else { 'not reported' }) $($c.Detail)".Trim()
    }

    # ---- TC-51: Foundry from the internet ----
    Write-Host 'TC-51: Foundry settings, and one call straight to Foundry from this machine'
    $f = Invoke-Az cognitiveservices account show -g $rg -n $o.foundryName.value -o json | ConvertFrom-Json
    $state.results.foundryPublicAccess = "$($f.properties.publicNetworkAccess)"
    $state.results.foundryLocalAuthOff = "$($f.properties.disableLocalAuth)"
    $token = az account get-access-token --resource https://cognitiveservices.azure.com --query accessToken -o tsv 2>$null
    $ep = "$($f.properties.endpoint)".TrimEnd('/')
    $c = Send-Call -Url "$ep/openai/v1/chat/completions" -Key $token -Body (Get-Chat $AliasA 'Say hello in five words.' 300 -Minimal)
    $token = $null
    Add-Call 'TC-51' 'straight to Foundry from the internet, with an Entra token' 'your sign-in' $AliasA 'chat' $false $c
    $gwAccess = Invoke-Az resource show --ids $gwId --query properties.publicNetworkAccess -o tsv
    $state.results.gatewayPublicAccess = "$gwAccess"
  } finally {
    Write-Host "Taking the test budget override off $keyA"
    try { [void](Set-TestBudget) } catch { Write-Warning "Could not take the test budget off. Run: ./infra/test/batch-tests.ps1 -Cleanup" }
    $kA = $null; $kB = $null; $tc22Key = $null
    $state | ConvertTo-Json -Depth 10 | Set-Content -Path $stateFile -Encoding utf8NoBOM
  }
} else {
  if (-not (Test-Path $stateFile)) { throw "No earlier run to collect: $stateFile is missing." }
  $state = Get-Content -Raw $stateFile | ConvertFrom-Json -AsHashtable
  $state.calls = @($state.calls | ForEach-Object { [pscustomobject]$_ })
}

# ---- Read-only checks: retention, archive, tags, budget (TC-60, TC-14) ----
Write-Host 'TC-60 and TC-14: retention, archive, tags, resource group budget'
$wsName = $o.workspaceName.value
$retention = foreach ($t in @('OTelLogs', 'OTelSpans')) {
  $r = az monitor log-analytics workspace table show -g $rg --workspace-name $wsName -n $t -o json 2>$null | ConvertFrom-Json
  [pscustomobject]@{ Table = $t; Interactive = $r.retentionInDays; Total = $r.totalRetentionInDays }
}
$st = az storage account list -g $rg -o json 2>$null | ConvertFrom-Json | Where-Object { $_.immutableStorageWithVersioning } | Select-Object -First 1
$archive = if ($st) { "immutable storage with versioning: $($st.immutableStorageWithVersioning.enabled); policy $($st.immutableStorageWithVersioning.immutabilityPolicy.state), $($st.immutableStorageWithVersioning.immutabilityPolicy.immutabilityPeriodSinceCreationInDays) days" } else { 'no evidence storage account found' }
$exports = @(az monitor log-analytics workspace data-export list -g $rg --workspace-name $wsName -o json 2>$null | ConvertFrom-Json).Count
$resources = az resource list -g $rg -o json | ConvertFrom-Json
$untagged = @($resources | Where-Object { -not ($_.tags.owner -and $_.tags.costCenter -and $_.tags.workload) })
$untaggedTypes = ($untagged | Group-Object type | ForEach-Object { "$($_.Name) ($($_.Count))" }) -join ', '
$envShort = ($rg -replace '^rg-', '' -replace '-aigw$', '')
$bud = az consumption budget show --budget-name "budget-$envShort-aigw" -o json 2>$null | ConvertFrom-Json
$budget = if ($bud) { "amount $($bud.amount), spend so far $([math]::Round([double]$bud.currentSpend.amount, 2)) $($bud.currentSpend.unit), reset $($bud.timeGrain)" } else { 'budget not found' }

# ---- Logs ----
$wsId = Invoke-Az monitor log-analytics workspace show -g $rg -n $wsName --query customerId -o tsv
function Get-Rows([string] $q) {
  $f = Join-Path ([IO.Path]::GetTempPath()) "tcb-q-$([guid]::NewGuid()).json"
  try {
    @{ query = $q } | ConvertTo-Json -Compress | Set-Content -Path $f -Encoding utf8NoBOM
    $r = az rest --method post --url "https://api.loganalytics.io/v1/workspaces/$wsId/query" --resource 'https://api.loganalytics.io' --body "@$f" -o json 2>$null | ConvertFrom-Json
  } finally { Remove-Item -Path $f -ErrorAction SilentlyContinue }
  if (-not $r) { return @() }
  $cols = @($r.tables[0].columns.name)
  foreach ($row in $r.tables[0].rows) { $h = [ordered]@{}; for ($i = 0; $i -lt $cols.Count; $i++) { $h[$cols[$i]] = $row[$i] }; [pscustomobject]$h }
}
# The names of the fields that hold a value: walks the row's JSON.
function Find-Paths($node, [string] $needle, [string] $path = '') {
  if ($null -eq $node) { return }
  if ($node -is [string]) {
    if ($node.Contains($needle)) { [pscustomobject]@{ Path = $path.TrimStart('.'); Length = $node.Length } }
    elseif ($node.Length -gt 1 -and $node.TrimStart()[0] -in '{', '[') { try { Find-Paths ($node | ConvertFrom-Json -Depth 50 -AsHashtable) $needle $path } catch { } }
    return
  }
  if ($node -is [System.Collections.IDictionary]) { foreach ($k in $node.Keys) { Find-Paths $node[$k] $needle "$path.$k" }; return }
  if ($node -is [System.Collections.IEnumerable]) { $i = 0; foreach ($v in $node) { Find-Paths $v $needle "$path[$i]"; $i++ } }
}
$since = ([datetime]$state.startUtc).ToUniversalTime().AddMinutes(-5).ToString('yyyy-MM-ddTHH:mm:ssZ')
$markerCalls = @($state.calls | Where-Object { $_.Marker })
$markerList = ($markerCalls | ForEach-Object { "'$($_.Marker)'" }) -join ','
$markerQ = @"
union withsource=Table isfuzzy=true OTelLogs, OTelSpans
| where TimeGenerated > datetime($since)
| extend Ingested = ingestion_time(), Row = tostring(pack_all())
| extend Marker = extract('(tcbm[0-9a-f]{12})', 1, Row)
| where Marker in ($markerList)
| project Table, Marker, Ingested, Row
"@
$keyQ = @"
let teams = datatable(key:string, team:string)['$keyA','$($teams[$keyA])','$keyB','$($teams[$keyB])'];
OTelLogs
| where TimeGenerated > datetime($since)
| where isnotempty(tostring(Attributes["gen_ai.request.model"]))
| extend key = tostring(split(tostring(Attributes["azure.ai_gateway.api_key_id"]), "/")[-1]),
         model = tostring(Attributes["gen_ai.request.model"]),
         status = tostring(Attributes["http.response.status_code"]),
         usd = todouble(Attributes["azure.ai_gateway.client.token.cost"]),
         hasCost = isnotempty(tostring(Attributes["azure.ai_gateway.client.token.cost"]))
| where key in ('$keyA', '$keyB')
| lookup kind=leftouter teams on key
| summarize Calls = count(), WithCost = countif(hasCost), Usd = round(sum(usd), 6), Statuses = strcat_array(make_set(status, 6), ' ') by team, key, model
| order by key asc, model asc
"@
$keyIdQ = @"
OTelLogs | where TimeGenerated > datetime($since)
| extend id = tostring(Attributes["azure.ai_gateway.api_key_id"]) | where id endswith '$keyB' | take 1 | project id
"@
$valueQ = {
  param([string[]] $values)
  $list = ($values | Where-Object { $_ } | ForEach-Object { "'$_'" }) -join ','
  @"
union withsource=Table isfuzzy=true *
| where TimeGenerated > datetime($since)
| extend Row = tostring(pack_all())
| where Row has_any ($list)
| mv-expand Hit = pack_array($list) to typeof(string)
| where Row has Hit
| summarize Rows = count() by Table, Hit
"@
}
$spendQ = @"
union isfuzzy=true ContainerAppConsoleLogs_CL, ContainerAppConsoleLogs
| where TimeGenerated > datetime($since)
| extend Line = coalesce(tostring(column_ifexists('Log_s', '')), tostring(column_ifexists('Log', '')))
| where Line has 'tc22-spend '
| project Line
"@
$alertQ = "https://management.azure.com/subscriptions/$sub/providers/Microsoft.AlertsManagement/alerts?api-version=2019-05-05-preview&targetResourceGroup=$rg&timeRange=1d"

# Wait until every call that answered 200 is in the logs, then two more minutes for the failed ones.
$expectMarkers = @($markerCalls | Where-Object { $_.Status -eq 200 }).Count
$okMarkers = @($markerCalls | Where-Object { $_.Status -eq 200 } | ForEach-Object { $_.Marker })
$settleUntil = $null
Write-Host "Waiting for the logs (up to $LogWaitMinutes minutes). Ingestion usually takes 3 to 5 minutes."
$markerRows = @(); $keyRows = @(); $alertFired = $null
$deadline = (Get-Date).AddMinutes($LogWaitMinutes)
do {
  Start-Sleep -Seconds 30
  $markerRows = @(Get-Rows $markerQ)
  $keyRows = @(Get-Rows $keyQ)
  if ($state.results.firstBlockUtc -and -not $alertFired) {
    $al = az rest --method get --url $alertQ -o json 2>$null | ConvertFrom-Json
    $alertFired = @($al.value | Where-Object { "$($_.properties.essentials.alertRule)" -match 'gateway-cost-blocked' -and [datetime]$_.properties.essentials.startDateTime -gt [datetime]$state.results.firstBlockUtc }) | Select-Object -First 1
  }
  $found = @($markerRows.Marker | Where-Object { $_ -in $okMarkers } | Sort-Object -Unique).Count
  Write-Host "  $(Get-Date -Format HH:mm:ss) successful calls found by marker: $found of $expectMarkers; key rows: $($keyRows.Count); blocked-call alert: $(if ($alertFired) { 'fired' } else { 'not yet' })"
  $alertDone = $alertFired -or -not $state.results.firstBlockUtc
  if (-not $settleUntil -and $found -ge $expectMarkers -and $keyRows.Count -ge 4) { $settleUntil = (Get-Date).AddMinutes(2) }
} while ((Get-Date) -lt $deadline -and -not ($settleUntil -and (Get-Date) -ge $settleUntil -and $alertDone))

$traceIds = @($state.results.traceIds)
$directHits = @(Get-Rows (& $valueQ (@($state.results.directSession, $state.results.directEngagement) + $traceIds)))
$llHits = if ($state.results.litellmSession) { @(Get-Rows (& $valueQ @($state.results.litellmSession, $state.results.litellmEngagement))) } else { @() }
$spend = @()
if ($state.results.litellmSession) {
  $lines = @(Get-Rows $spendQ | ForEach-Object { $_.Line })
  if (-not ($lines -match $state.results.litellmSession) -and $tc22) {
    az extension add -n containerapp --upgrade --only-show-errors --yes 2>$null | Out-Null
    $lines = @(az containerapp logs show -n $tc22.appName.value -g $rg --container ops --type console --tail 300 --format text 2>$null)
  }
  $spend = @($lines | ForEach-Object { if ("$_" -match 'tc22-spend (\{.*\})') { try { $Matches[1] | ConvertFrom-Json } catch { } } } |
    Where-Object { "$($_.session_id) $($_.tags)" -match $state.results.litellmSession })
}
$keyIdFormat = (@(Get-Rows $keyIdQ) | Select-Object -First 1).id
$keyIdFormat = if ($keyIdFormat) { Protect-Text (($keyIdFormat -replace '/subscriptions/[^/]+', '/subscriptions/<subscription>' -replace '/resourceGroups/[^/]+', '/resourceGroups/<rg>' -replace '/aigateways/[^/]+', '/aigateways/<gateway>')) 200 } else { 'not found' }

# ---- Build the results ----
$L = [System.Collections.Generic.List[string]]::new()
function Add-Table([string[]] $head, $rows) {
  $L.Add('| ' + ($head -join ' | ') + ' |'); $L.Add('|' + ('---|' * $head.Count))
  foreach ($r in $rows) { $L.Add('| ' + (($r | ForEach-Object { Protect-Text "$_" 200 }) -join ' | ') + ' |') }
  $L.Add('')
}
$calls = @($state.calls)
$started = ([datetime]$state.startUtc).ToUniversalTime().ToString('d MMM yyyy HH:mm')
$L.Add("Run ``$($state.run)`` started $started UTC in ``aigw-$EnvName``. Results written $((Get-Date).ToUniversalTime().ToString('d MMM yyyy HH:mm')) UTC$(if ($Collect) { ' with -Collect' }). Test keys ``$keyA`` (team $($teams[$keyA])) and ``$keyB`` (team $($teams[$keyB])); ``$keyA`` had a USD $TestBudgetUsd test budget during the run.")
$L.Add('')

# Row 18 / 21 / TC-10, TC-11, TC-04
$L.Add('### TC-10, TC-11, TC-04: one budget across two aliases, the calendar month, and the stop (rows 18, 21)'); $L.Add('')
$tc10 = @($calls | Where-Object { $_.Test -in 'TC-10', 'TC-04' })
$okA = @($tc10 | Where-Object { $_.Case -eq "spend on $AliasA" -and $_.Status -eq 200 }).Count
$okB = @($tc10 | Where-Object { $_.Case -eq "spend on $AliasB" -and $_.Status -eq 200 }).Count
$block = $tc10 | Where-Object { $_.Test -eq 'TC-10' -and $_.Status -notin 0, 200 } | Select-Object -First 1
$L.Add("Calls that went through before the stop: $okA on ``$AliasA``, $okB on ``$AliasB``. $(if ($block) { "First refusal: $($block.Status) on ``$($block.Model)``." } else { 'No refusal.' })")
$L.Add('')
Add-Table @('Case', 'Status', 'Detail') @($tc10 | Where-Object { $_.Status -ne 200 -or $_.Test -eq 'TC-04' -or $_.Case -like 'after*' } | ForEach-Object { , @($_.Case, $_.Status, $_.Detail) })
$L.Add("Renewal (TC-11): $($state.results.renewal)"); $L.Add('')
$aRows = @($keyRows | Where-Object { $_.key -eq $keyA })
$L.Add("Gateway log for ``$keyA`` (OTelLogs):"); $L.Add('')
Add-Table @('Team', 'Key', 'Model', 'Calls', 'Calls with a cost', 'USD', 'Statuses') @($aRows | ForEach-Object { , @($_.team, $_.key, $_.model, $_.Calls, $_.WithCost, $_.Usd, $_.Statuses) })

# Row 4 / TC-05
$L.Add('### TC-05: embeddings (row 4)'); $L.Add('')
Add-Table @('Alias', 'Key', 'Status', 'Detail') @($calls | Where-Object Test -eq 'TC-05' | ForEach-Object { , @($_.Model, $_.Key, $_.Status, $_.Detail) })
$eRows = @($keyRows | Where-Object { $_.model -in $embeddingAliases })
$L.Add('Gateway log rows for the embedding aliases:'); $L.Add('')
Add-Table @('Key', 'Model', 'Calls', 'Calls with a cost', 'USD') @($eRows | ForEach-Object { , @($_.key, $_.model, $_.Calls, $_.WithCost, $_.Usd) })

# Rows 15, 26 / TC-13
$L.Add('### TC-13: spend per key, team and model (rows 15, 26)'); $L.Add('')
$L.Add("The RUNBOOK step 8 query, limited to this run and the two test keys, compared with the calls the script made. Key ID format in the log: ``$keyIdFormat``."); $L.Add('')
$tally = $calls | Where-Object { $_.Key -in $keyA, $keyB -and $_.Status -ne 0 -and $_.Model -ne $failoverAlias } | Group-Object Key, Model
$cmp = @(foreach ($g in $tally) {
  $k, $mdl = $g.Name -split ', '
  $row = $keyRows | Where-Object { $_.key -eq $k -and $_.model -eq $mdl } | Select-Object -First 1
  , @($teams[$k], $k, $mdl, $g.Count, $(if ($row) { $row.Calls } else { 0 }), $(if ($row) { $row.Usd } else { '' }), $(if ($row -and [int]$row.Calls -eq $g.Count) { 'yes' } else { 'no' }))
})
Add-Table @('Team', 'Key', 'Model', 'Calls made', 'Calls in the query', 'USD', 'Match') @($cmp)
$fo = @($keyRows | Where-Object { $_.model -eq $failoverAlias })
if ($fo) { $L.Add("Failover alias rows (counted separately, the gateway logs the alias the caller sent): $(($fo | ForEach-Object { "$($_.key) $($_.Calls) calls, USD $($_.Usd)" }) -join '; ')."); $L.Add('') }

# Row 22 / TC-23 and row 24 / TC-41
$L.Add('### TC-23 and TC-41: prompt and response bodies, and how soon they can be queried (rows 22, 24)'); $L.Add('')
$L.Add('Each call carried a unique word in its prompt. The logs were searched for it in `OTelLogs` and `OTelSpans`. "Response captured" means a run of words from the answer was found in the same rows. Delay is from sending the call to the row being ingested (`ingestion_time()`).'); $L.Add('')
$delays = [System.Collections.Generic.List[double]]::new()
$tc23 = @(foreach ($c in $markerCalls) {
  $rows = @($markerRows | Where-Object Marker -eq $c.Marker)
  $tables = ($rows.Table | Sort-Object -Unique) -join ', '
  $paths = @(); foreach ($r in $rows) { $paths += Find-Paths ($r.Row | ConvertFrom-Json -Depth 50 -AsHashtable) $c.Marker }
  $req = if ($paths) { ($paths | ForEach-Object { "$($_.Path) ($($_.Length) chars)" } | Sort-Object -Unique | Select-Object -First 3) -join '; ' } else { 'no' }
  $resp = if (-not $c.Snippet) { 'n/a (no answer text)' } elseif (@($rows | Where-Object { $_.Row.Contains($c.Snippet) }).Count) { 'yes' } else { 'no' }
  $tailNote = ''
  if ($c.Tail) { $tailNote = if (@($rows | Where-Object { $_.Row.Contains($c.Tail) }).Count) { '; end of prompt captured' } else { "; end of prompt NOT captured (sent $($c.PromptChars) chars)" } }
  $delay = ''
  if ($rows) {
    $first = ($rows | ForEach-Object { [datetime]$_.Ingested } | Sort-Object | Select-Object -First 1)
    $d = ($first.ToUniversalTime() - ([datetime]$c.SentUtc).ToUniversalTime()).TotalSeconds
    $delays.Add($d); $delay = [math]::Round($d)
  }
  , @($c.Case, $c.Status, $(if ($rows) { "$($rows.Count) in $tables" } else { 'none' }), "$req$tailNote", $resp, $delay)
})
Add-Table @('Call', 'Status', 'Rows found', 'Prompt captured (field, length)', 'Response captured', 'Delay (s)') @($tc23)
if ($delays.Count) {
  $sorted = $delays | Sort-Object
  $L.Add("TC-41: delay from call to ingested row, over $($delays.Count) calls: shortest $([math]::Round($sorted[0])) s, median $([math]::Round($sorted[[int][math]::Floor($sorted.Count / 2)])) s, longest $([math]::Round($sorted[-1])) s."); $L.Add('')
}

# Rows 23, 25 / TC-25
$L.Add('### TC-25: Acme''s header names, traceparent and streaming (rows 23, 25)'); $L.Add('')
$L.Add('Sent on every call: `x-litellm-session-id` (a unique session value), `x-litellm-tags` (`engagement:<unique value>,purpose:build,tool:codex`) and, on the gateway route, a W3C `traceparent` with a unique trace ID. The tag format is a guess: Acme''s document names the header but not its values.'); $L.Add('')
Add-Table @('Call', 'Status', 'Stream events', 'Stream finished', 'Detail') @($calls | Where-Object Test -eq 'TC-25' | ForEach-Object { , @($_.Case, $_.Status, $(if ($_.Stream) { $_.Events } else { '' }), $(if ($_.Stream) { $_.Done } else { '' }), $_.Detail) })
$hitRow = {
  param($hits, [string] $what, [string] $value)
  $h = @($hits | Where-Object Hit -eq $value)
  , @($what, $(if ($h) { ($h | ForEach-Object { "$($_.Table) ($($_.Rows))" }) -join ', ' } else { 'not found in any table' }))
}
$L.Add('Gateway route: where the values turned up, searching every table in the workspace:'); $L.Add('')
$rowsD = @((& $hitRow $directHits 'session value from x-litellm-session-id' $state.results.directSession), (& $hitRow $directHits 'engagement value from x-litellm-tags' $state.results.directEngagement))
$i = 0; foreach ($t in $traceIds) { $i++; $rowsD += , (& $hitRow $directHits "trace ID from traceparent, call $i" $t) }
Add-Table @('Value', 'Found in') $rowsD
if ($state.results.litellmSession) {
  $L.Add('LiteLLM route: where the values turned up (LiteLLM''s spend rows are printed to the container log):'); $L.Add('')
  Add-Table @('Value', 'Found in') @((& $hitRow $llHits 'session value' $state.results.litellmSession), (& $hitRow $llHits 'engagement value' $state.results.litellmEngagement))
  $L.Add("LiteLLM spend rows for this session ($($spend.Count)):"); $L.Add('')
  Add-Table @('Status', 'Model', 'User', 'Key alias', 'Session ID', 'Tags', 'Tokens', 'USD') @($spend | ForEach-Object { , @($_.status, $_.model, $_.user, $_.key_alias, $_.session_id, ((@($_.tags) | Where-Object { "$_" -notmatch '^User-Agent' }) -join '; '), $_.tokens, [math]::Round([double]$_.spend, 6)) })
} else { $L.Add('LiteLLM route: not run, TC-22 was not deployed.'); $L.Add('') }

# Row 33 / TC-26
$L.Add('### TC-26: failover to a backup deployment (row 33)'); $L.Add('')
$L.Add("Alias ``$failoverAlias``: ``$tinyDeployment`` (capacity 1) at priority 0, ``gpt-5-mini`` at priority 1, one rule: on 429 move to the next backend and keep the throttled one out for 30 seconds. Eight quick calls:"); $L.Add('')
Add-Table @('Call', 'Status', 'Served by (x-ms-served-model)', 'Time (ms)') @($calls | Where-Object Test -eq 'TC-26' | ForEach-Object { , @($_.Case, $_.Status, $_.Detail, $_.Ms) })

# Row 35 / TC-51, section 5 / TC-60, TC-14
$L.Add('### TC-51: private access to Foundry (row 35)'); $L.Add('')
$t51 = $calls | Where-Object Test -eq 'TC-51' | Select-Object -First 1
Add-Table @('Check', 'Result') @(
  , @('Foundry public network access', $state.results.foundryPublicAccess)
  , @('Foundry local (key) auth turned off', $state.results.foundryLocalAuthOff)
  , @('Call straight to Foundry from the internet with an Entra token', "$($t51.Status) $($t51.Detail)")
  , @('Calls to Foundry models through the gateway in this run', "$(@($calls | Where-Object { $_.Key -in $keyA, $keyB -and $_.Status -eq 200 }).Count) answered 200")
  , @('Gateway public network access (inbound private endpoint is preview)', $state.results.gatewayPublicAccess))
$L.Add('### TC-60 and TC-14: retention, archive, tags, budget and alert (section 5)'); $L.Add('')
$rowsS = @($retention | ForEach-Object { , @("$($_.Table) retention", "interactive $($_.Interactive) days, total $($_.Total) days") })
$rowsS += , @('Evidence archive (storage)', $archive)
$rowsS += , @('Log Analytics data exports to the archive', "$exports")
$rowsS += , @('Resources missing owner, costCenter or workload tag', $(if ($untagged.Count) { "$($untagged.Count): $untaggedTypes" } else { "none of $(@($resources).Count)" }))
$rowsS += , @('Resource group budget', $budget)
$rowsS += , @('gateway-cost-blocked alert after the first 403', $(if ($alertFired) { "fired at $(([datetime]$alertFired.properties.essentials.startDateTime).ToUniversalTime().ToString('HH:mm')) UTC, first 403 at $(([datetime]$state.results.firstBlockUtc).ToUniversalTime().ToString('HH:mm')) UTC" } elseif ($state.results.firstBlockUtc) { "not fired within the $LogWaitMinutes-minute wait" } else { 'no 403 in this run' }))
Add-Table @('Check', 'Result') $rowsS

$doc = Get-Content -Raw -Path $evidence
$start = '<!-- results:start -->'; $end = '<!-- results:end -->'
$before = $doc.Substring(0, $doc.IndexOf($start) + $start.Length)
$after = $doc.Substring($doc.IndexOf($end))
Set-Content -Path $evidence -Value ($before + "`n" + ($L -join "`n") + "`n" + $after) -NoNewline -Encoding utf8NoBOM
Write-Host ''
Write-Host "Results written to docs/evidence-batch.md. If some calls weren't found in the logs yet, run -Collect in 15 minutes."
Write-Host 'Remove the test pieces with: ./infra/test/batch-tests.ps1 -Cleanup'
