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
    TC-26    row 33   failover: a tiny primary that answers 429 and a backup of a different model behind one alias
    TC-51    row 35   Foundry refuses calls from the internet; the gateway reaches it privately
    TC-60    section 5  retention on the gateway tables and the evidence archive's write-once policy
    TC-14    section 5.2  tags on every resource, the resource group budget, and the blocked-call alert
  Not here: Claude (row 1, can't be deployed in this subscription), OpenCode (row 3), the prompt-reader test (TC-24,
  needs a second identity), and anything Acme didn't ask for.

  Test pieces (infra/test/batch-tests.bicep): two test keys, a tiny gpt-5-mini deployment, the tcb-failover and
  tcb-tiny-only aliases, and tcb-embed-nocs (an embedding alias without content safety, to find the cause of the
  embeddings 500). The run gives the test key tcb-dev-a a USD 0.02 budget override and removes it at the end, even if
  the run fails. No real developer's key or budget is used or changed. The evidence file gets no keys, IDs, emails or
  host names.

  If the embedding aliases answer 500 and tcb-embed-nocs answers 200, content safety on the embedding aliases is the
  cause: the script then takes content safety off the three embedding aliases (as infra/modules/gateway.bicep now
  defines them) and calls them again.

  Order:
    ./infra/test/batch-tests.ps1 -Plan       what-if only, changes nothing
    ./infra/test/batch-tests.ps1             deploy the test pieces, run every test, wait for the logs, write the
                                             results (about 25 to 35 minutes)
    ./infra/test/batch-tests.ps1 -Rerun      only what the first run left open: embeddings, streamed responses in
                                             the logs, failover, the blocked-call alert, retention (about 25 minutes)
    ./infra/test/batch-tests.ps1 -Collect    no calls: re-read the logs for the last run and rewrite the results
                                             (add -Rerun to collect the last re-run)
    ./infra/test/batch-tests.ps1 -Cleanup    remove the test pieces and any test budget override
  -Plan works with -Rerun too. Needs PowerShell 7 and Azure CLI, signed in to the subscription that holds the main
  deployment.
#>
param(
  [string] $EnvName = 'nonprod',
  [switch] $Plan,
  [switch] $Rerun,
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
# git-ignored; markers and call results, no secrets
$stateFile = Join-Path $PSScriptRoot $(if ($Rerun) { '.batch-rerun.json' } else { '.batch-run.json' })
$section = if ($Rerun) { 'rerun' } else { 'results' }
$api = '2026-11-01'
$deploymentName = 'batch-tests'
$keyA = 'tcb-dev-a'; $keyB = 'tcb-dev-b'
$teams = @{ 'tcb-dev-a' = 'platform'; 'tcb-dev-b' = 'delivery' }
$failoverAlias = 'tcb-failover'
$tinyOnlyAlias = 'tcb-tiny-only'
$noSafetyAlias = 'tcb-embed-nocs'
$tinyDeployment = 'gpt-5-mini-tiny'
$backupModel = 'gpt-5.4-nano'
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
# Times come back as strings or as DateTime of any kind; compare them only in UTC.
function ConvertTo-Utc($v) {
  if ($v -is [datetime]) { if ($v.Kind -eq [DateTimeKind]::Unspecified) { return [datetime]::SpecifyKind($v, [DateTimeKind]::Utc) }; return $v.ToUniversalTime() }
  ([DateTimeOffset]::Parse("$v", [Globalization.CultureInfo]::InvariantCulture)).UtcDateTime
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
  foreach ($a in @($failoverAlias, $tinyOnlyAlias, $noSafetyAlias)) { Remove-Arm "$ws/aliases/$a" $api }
  Remove-Arm "$ws/modelProviders/foundry-models/models/$tinyDeployment" $api
  Remove-Arm "$gwId/apiKeys/$keyA" $api
  Remove-Arm "$gwId/apiKeys/$keyB" $api
  az cognitiveservices account deployment delete -g $rg -n $o.foundryName.value --deployment-name $tinyDeployment --output none 2>$null
  if ($LASTEXITCODE -eq 0) { Write-Host "  removed $tinyDeployment" }
  az deployment group delete -g $rg -n $deploymentName --output none 2>$null
  Write-Host 'Done. The main deployment, its keys and budgets are untouched. The embedding aliases keep the policies the template defines.'
  return
}

$tc22 = az deployment group show -g $rg -n tc22-litellm --query properties.outputs -o json 2>$null | ConvertFrom-Json
$deployParams = @("gatewayName=$gw", "foundryAccountName=$($o.foundryName.value)")

if ($Plan) {
  az deployment group what-if -g $rg -n $deploymentName -f $template -p @deployParams
  Write-Host ''
  Write-Host 'Nothing was changed. The run will also:'
  if ($Rerun) {
    Write-Host '  - call the three embedding aliases and the test alias tcb-embed-nocs (same model, no content safety)'
    Write-Host '  - if only the test alias answers, take content safety off the three embedding aliases (what'
    Write-Host '    infra/modules/gateway.bicep now defines for them) and call them again'
    Write-Host '  - make 4 calls with Acme''s header names to see what the logs keep for streamed answers'
    Write-Host "  - send 10 calls to $tinyOnlyAlias, wait a minute, then 12 calls to $failoverAlias"
    Write-Host "  - put a USD $TestBudgetUsd budget override on the test key $keyA until it gets one 403, then take it off,"
    Write-Host '    and wait up to 20 minutes for the blocked-call alert'
    Write-Host '  - about 35 small calls in all (estimated under USD 0.05)'
  } else {
    Write-Host "  - put a USD $TestBudgetUsd budget override on the test key $keyA (first in the list) and take it off at the end"
    Write-Host '  - make about 60 to 80 small calls through the gateway with the two test keys (estimated under USD 0.20)'
    Write-Host '  - try one call straight to Foundry from this machine with your Azure sign-in (it should be refused)'
    if ($tc22) { Write-Host '  - send two calls through tc22-litellm with the developer LiteLLM key (TC-22 is deployed)' }
    else { Write-Host '  - skip the LiteLLM part of TC-25: TC-22 is not deployed' }
    Write-Host '  - take content safety off the three embedding aliases if that turns out to cause their 500'
  }
  Write-Host '  - read retention, tags, the resource group budget and alerts (read only)'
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

# Records a call. Marker: a unique word in the prompt, used to find the call's rows in the logs.
function Add-Call([string] $test, [string] $case, [string] $key, [string] $model, [string] $protocol, [bool] $stream, $c, [string] $marker = '', [string] $tail = '', [int] $promptChars = 0) {
  $script:state.calls.Add([pscustomobject]@{
    Test = $test; Case = $case; Key = $key; Model = $model; Protocol = $protocol; Stream = $stream
    Status = $c.Status; Detail = $c.Detail; Served = $c.Served; SentUtc = $c.SentUtc.ToString('o'); Ms = $c.Ms
    Events = $c.Events; Done = $c.Done; Dims = $c.Dims; Marker = $marker; Tail = $tail; PromptChars = $promptChars
    Snippet = (Get-Snippet $c.Text)
  })
  Write-Host ("  {0,-6} {1,-58} {2} {3}" -f $test, $case, $c.Status, $c.Detail)
}

# The test key answers once the gateway knows it. Every attempt is recorded, because each one reaches the logs.
function Wait-Ready([string] $key, [string] $keyName) {
  for ($i = 1; $i -le 20; $i++) {
    $c = Send-Call -Key $key -Body (Get-Chat $AliasA 'Say hello in five words.' 300 -Minimal)
    Add-Call 'setup' "wait for the test key, attempt $i" $keyName $AliasA 'chat' $false $c
    if ($c.Status -eq 200) { return }
    Start-Sleep -Seconds 15
  }
  throw "The test key never got 200 (last: $($c.Status) $($c.Detail))."
}

# TC-25 (gateway route) and TC-23: Acme's header names and a traceparent, streamed and not, chat and Responses.
function Invoke-HeaderCalls([string] $key, [string] $keyName) {
  $script:state.results.directSession = "tcbs$(New-Hex)"; $script:state.results.directEngagement = "tcbe$(New-Hex)"
  $script:state.results.traceIds = @()
  Write-Host 'TC-25/TC-23: Acme header names, traceparent, streamed and non-streamed, chat and Responses'
  foreach ($case in @(@{ P = 'chat'; S = $false }, @{ P = 'chat'; S = $true }, @{ P = 'responses'; S = $false }, @{ P = 'responses'; S = $true })) {
    $m = "tcbm$(New-Hex)"; $trace = New-Hex 32
    $script:state.results.traceIds += $trace
    $hdr = @{ 'x-litellm-session-id' = $script:state.results.directSession; 'x-litellm-tags' = "engagement:$($script:state.results.directEngagement),purpose:build,tool:codex"; traceparent = "00-$trace-$(New-Hex 16)-01" }
    $prompt = "Reference $m. Reply with two plain sentences about why unit tests matter."
    $body = if ($case.P -eq 'chat') { Get-Chat $AliasA $prompt 800 -Stream:$case.S -Minimal } else { Get-Responses $AliasA $prompt 800 -Stream:$case.S }
    $path = if ($case.P -eq 'chat') { 'chat/completions' } else { 'responses' }
    $c = Send-Call -Path $path -Key $key -Body $body -Headers $hdr
    Add-Call 'TC-25' "$($case.P), $(if ($case.S) { 'streamed' } else { 'not streamed' }), Acme headers + traceparent" $keyName $AliasA $case.P $case.S $c $m
  }
}

# Takes content safety off one alias and keeps its other policies (GET, then PATCH the policies array; PUT if the
# alias doesn't take PATCH). Used only when the test alias without content safety proves it is the cause.
function Remove-ContentSafety([string] $alias) {
  $u = "https://management.azure.com$gwId/workspaces/default/aliases/$($alias)?api-version=$api"
  $a = Invoke-Az rest --method get --url $u -o json | ConvertFrom-Json -AsHashtable
  $pol = @(@($a.properties.policies) | Where-Object { $_ -and $_.type -ne 'contentSafety' })
  $f = Join-Path ([IO.Path]::GetTempPath()) "tcb-alias-$([guid]::NewGuid()).json"
  try {
    ConvertTo-Json -InputObject @{ properties = @{ policies = $pol } } -Depth 10 | Set-Content -Path $f -Encoding utf8NoBOM
    az rest --method patch --url $u --body "@$f" --output none 2>$null
    if ($LASTEXITCODE -ne 0) {
      $a.properties.policies = $pol
      ConvertTo-Json -InputObject @{ properties = $a.properties } -Depth 20 | Set-Content -Path $f -Encoding utf8NoBOM
      Invoke-Az rest --method put --url $u --body "@$f" --output none
    }
  } finally { Remove-Item -Path $f -ErrorAction SilentlyContinue }
  Write-Host "  content safety taken off $alias"
}

# TC-05: the three embedding aliases, and the test alias with the same model but no content safety.
function Invoke-EmbeddingTest([string] $key, [string] $keyName) {
  Write-Host 'TC-05: the three embedding aliases, and tcb-embed-nocs (same model, no content safety)'
  $status = @{}
  foreach ($e in $embeddingAliases + $noSafetyAlias) {
    $c = Send-Call -Path 'embeddings' -Key $key -Body @{ model = $e; input = 'Unit tests catch regressions early.' }
    $label = if ($e -eq $noSafetyAlias) { "$e (test alias: text-embedding-3-small, token limit only)" } else { $e }
    Add-Call 'TC-05' $label $keyName $e 'embeddings' $false $c
    if ($c.Status -eq 200) { $script:state.calls[-1].Detail = "$($c.Dims) dimensions" }
    $status[$e] = $c.Status
  }
  $failing = @($embeddingAliases | Where-Object { $status[$_] -ne 200 })
  if (-not $failing) { $script:state.results.embeddingCause = 'All three embedding aliases answered 200.'; return }
  if ($status[$noSafetyAlias] -ne 200) {
    $script:state.results.embeddingCause = "Not confirmed: the test alias without content safety answered $($status[$noSafetyAlias]) too, so content safety is not shown to be the cause."
    return
  }
  $script:state.results.embeddingCause = "Confirmed: with content safety the embedding aliases answered $(($failing | ForEach-Object { $status[$_] } | Sort-Object -Unique) -join '/'), and the same model without it answered 200. Content safety was then taken off the three embedding aliases, as infra/modules/gateway.bicep now defines them."
  Write-Host 'Content safety on the embedding aliases causes the error. Taking it off them, as the template now does.'
  foreach ($e in $failing) { Remove-ContentSafety $e }
  for ($i = 1; $i -le 10 -and $failing; $i++) {
    Start-Sleep -Seconds 30
    $still = @()
    foreach ($e in $failing) {
      $c = Send-Call -Path 'embeddings' -Key $key -Body @{ model = $e; input = 'Unit tests catch regressions early.' }
      if ($c.Status -eq 200 -or $i -eq 10) {
        Add-Call 'TC-05' "$e, after content safety was taken off" $keyName $e 'embeddings' $false $c
        if ($c.Status -eq 200) { $script:state.calls[-1].Detail = "$($c.Dims) dimensions" }
      }
      if ($c.Status -ne 200) { $still += $e }
    }
    $failing = $still
  }
}

# TC-26: the tiny deployment alone first (it should answer 429), then the failover alias. The backup is a different
# model (gpt-5.4-nano), so x-ms-served-model shows which backend answered.
function Invoke-FailoverTest([string] $key, [string] $keyName) {
  $b = @{ messages = @(@{ role = 'user'; content = 'Reply with one word.' }); max_completion_tokens = 16 }
  Write-Host "TC-26: 10 calls to $tinyOnlyAlias (the tiny deployment alone), one a second"
  for ($i = 1; $i -le 10; $i++) {
    $b.model = $tinyOnlyAlias
    $c = Send-Call -Key $key -Body $b
    Add-Call 'TC-26' "tiny deployment alone, call $i" $keyName $tinyOnlyAlias 'chat' $false $c
    Start-Sleep -Seconds 1
  }
  Write-Host 'Waiting 65 seconds so the tiny deployment can answer again'
  Start-Sleep -Seconds 65
  Write-Host "TC-26: 12 calls to $failoverAlias, one a second"
  for ($i = 1; $i -le 12; $i++) {
    $b.model = $failoverAlias
    $c = Send-Call -Key $key -Body $b
    Add-Call 'TC-26' "failover alias, call $i" $keyName $failoverAlias 'chat' $false $c
    Start-Sleep -Seconds 1
  }
}

if (-not $Collect) {
  Write-Host 'Deploying the batch test pieces: two test keys, a tiny gpt-5-mini deployment and three test aliases'
  Invoke-Az deployment group create -g $rg -n $deploymentName -f $template -p @deployParams --output none
  $kA = Invoke-Az rest --method post --url "https://management.azure.com$gwId/apiKeys/$keyA/listSecrets?api-version=$api" --query primaryKey -o tsv
  $kB = Invoke-Az rest --method post --url "https://management.azure.com$gwId/apiKeys/$keyB/listSecrets?api-version=$api" --query primaryKey -o tsv

  $state = [ordered]@{
    run = "tcb-$(Get-Date -Format 'yyyyMMddHHmmss')"; startUtc = (Get-Date).ToUniversalTime().ToString('o'); rerun = [bool]$Rerun
    calls = [System.Collections.Generic.List[object]]::new()   # every call made, for the tally and TC-23/41
    results = [ordered]@{}
  }

  try {
    Wait-Ready $kB $keyB
    if ($Rerun) {
      Invoke-EmbeddingTest $kB $keyB
      Invoke-HeaderCalls $kB $keyB
      Invoke-FailoverTest $kB $keyB
      # TC-14: one 403 in this run, for the blocked-call alert. tcb-dev-a already spent past USD 0.02 this month.
      Write-Host "TC-14: a USD $TestBudgetUsd budget on $keyA until it is refused once, for the blocked-call alert"
      if (-not (Set-TestBudget $TestBudgetUsd)) { throw 'No costLimit policy to add the test budget to.' }
      for ($n = 0; $n -lt 10; $n++) {
        $c = Send-Call -Key $kA -Body (Get-Chat $AliasA 'Write about 300 words on why unit tests matter.' 1500)
        Add-Call 'TC-14' 'spend until refused, for the alert' $keyA $AliasA 'chat' $false $c
        if ($c.Status -eq 403) { $state.results.firstBlockUtc = $c.SentUtc.ToString('o'); break }
        Start-Sleep -Seconds 2
      }
      $c = Send-Call -Path 'embeddings' -Key $kA -Body @{ model = $embeddingAliases[1]; input = 'Unit tests catch regressions early.' }
      Add-Call 'TC-05' "$($embeddingAliases[1]) with $keyA while its budget is spent" $keyA $embeddingAliases[1] 'embeddings' $false $c
    } else {
      Write-Host "Setting a USD $TestBudgetUsd budget on $keyA (test key only)"
      if (-not (Set-TestBudget $TestBudgetUsd)) { throw 'No costLimit policy to add the test budget to.' }
      Invoke-HeaderCalls $kB $keyB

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

      Invoke-EmbeddingTest $kB $keyB

      # ---- TC-10, TC-11, TC-04: spend tcb-dev-a's budget on two aliases ----
      Write-Host "TC-10: spending the USD $TestBudgetUsd budget on $keyA across $AliasA and $AliasB"
      $stop = $null; $stopAlias = ''
      for ($n = 0; $n -lt $MaxBudgetCalls; $n++) {
        $al = @($AliasA, $AliasB)[$n % 2]
        $c = Send-Call -Key $kA -Body (Get-Chat $al 'Write about 300 words on why unit tests matter.' 1500)
        Add-Call 'TC-10' "spend on $al" $keyA $al 'chat' $false $c
        if ($c.Status -eq 0) { continue }
        if ($c.Status -ne 200) { $stop = $c; $stopAlias = $al; break }
        Start-Sleep -Seconds 2
      }
      if ($stop) {
        $other = if ($stopAlias -eq $AliasA) { $AliasB } else { $AliasA }
        Add-Call 'TC-10' "after the stop: $other (the other alias)" $keyA $other 'chat' $false (Send-Call -Key $kA -Body (Get-Chat $other 'Say hello in five words.' 300))
        Add-Call 'TC-05' "$($embeddingAliases[1]) with $keyA while its budget is spent" $keyA $embeddingAliases[1] 'embeddings' $false (Send-Call -Path 'embeddings' -Key $kA -Body @{ model = $embeddingAliases[1]; input = 'Unit tests catch regressions early.' })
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
        $state.results.litellmSession = "tcbs$(New-Hex)"; $state.results.litellmEngagement = "tcbe$(New-Hex)"
        $hdr = @{ 'x-litellm-api-key' = "Bearer $devLitellmKey"; 'x-litellm-session-id' = $state.results.litellmSession; 'x-litellm-tags' = "engagement:$($state.results.litellmEngagement),purpose:build,tool:codex" }
        foreach ($s in @($false, $true)) {
          $c = Send-Call -Key $tc22Key -Headers $hdr -Body (Get-Chat $tc22.aliasName.value 'Reply with two plain sentences about why unit tests matter.' 800 -Stream:$s)
          Add-Call 'TC-25' "through LiteLLM, $(if ($s) { 'streamed' } else { 'not streamed' }), Acme headers" $tc22.testKeyName.value $tc22.aliasName.value 'chat' $s $c
        }
        $devLitellmKey = $null
      } else { Write-Host 'TC-25 LiteLLM part skipped: TC-22 is not deployed' }

      Invoke-FailoverTest $kB $keyB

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
      $state.results.gatewayPublicAccess = "$(Invoke-Az resource show --ids $gwId --query properties.publicNetworkAccess -o tsv)"
    }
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
# The row's attributes that look like an answer (name has "output" or "completion", not a token count), with lengths.
function Get-OutputFields($row) {
  $attr = $row['Attributes']
  if ($attr -is [string]) { try { $attr = $attr | ConvertFrom-Json -Depth 50 -AsHashtable } catch { } }
  if ($attr -isnot [System.Collections.IDictionary]) { return @() }
  @($attr.Keys | Where-Object { $_ -match 'output|completion' -and $_ -notmatch 'token|usage' } | ForEach-Object { "$_ ($("$($attr[$_])".Length) chars)" })
}
$since = (ConvertTo-Utc $state.startUtc).AddMinutes(-5).ToString('yyyy-MM-ddTHH:mm:ssZ')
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
$spansQ = "OTelSpans | where TimeGenerated > datetime($since) | summarize Rows = count()"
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
# Every alert from the gateway-cost-blocked rule in the last day, oldest first, in UTC.
function Get-BlockAlerts {
  $al = az rest --method get --url $alertQ -o json 2>$null | ConvertFrom-Json
  @($al.value | Where-Object { "$($_.properties.essentials.alertRule)" -match 'gateway-cost-blocked' } |
    ForEach-Object { [pscustomobject]@{ Start = ConvertTo-Utc $_.properties.essentials.startDateTime; Condition = "$($_.properties.essentials.monitorCondition)" } } |
    Sort-Object Start)
}
$firstBlock = if ($state.results.firstBlockUtc) { ConvertTo-Utc $state.results.firstBlockUtc } else { $null }

# Wait until every call that answered 200 is in the logs, then two more minutes for the failed ones, and (if this
# run had a 403) until an alert starts after that 403.
$expectMarkers = @($markerCalls | Where-Object { $_.Status -eq 200 }).Count
$okMarkers = @($markerCalls | Where-Object { $_.Status -eq 200 } | ForEach-Object { $_.Marker })
$settleUntil = $null
Write-Host "Waiting for the logs (up to $LogWaitMinutes minutes). Ingestion usually takes under a minute; the alert can take 15."
$markerRows = @(); $keyRows = @(); $alerts = @(); $alertAfter = $null
$deadline = (Get-Date).AddMinutes($LogWaitMinutes)
do {
  Start-Sleep -Seconds 30
  $markerRows = @(Get-Rows $markerQ)
  $keyRows = @(Get-Rows $keyQ)
  $alerts = Get-BlockAlerts
  $alertAfter = if ($firstBlock) { $alerts | Where-Object { $_.Start -gt $firstBlock } | Select-Object -First 1 } else { $null }
  $found = @($markerRows.Marker | Where-Object { $_ -in $okMarkers } | Sort-Object -Unique).Count
  Write-Host "  $(Get-Date -Format HH:mm:ss) successful calls found by marker: $found of $expectMarkers; key rows: $($keyRows.Count); alert after this run's 403: $(if ($alertAfter) { 'fired' } elseif ($firstBlock) { 'not yet' } else { 'no 403 in this run' })"
  $alertDone = $alertAfter -or -not $firstBlock
  if (-not $settleUntil -and $found -ge $expectMarkers -and $keyRows.Count -ge 1) { $settleUntil = (Get-Date).AddMinutes(2) }
} while ((Get-Date) -lt $deadline -and -not ($settleUntil -and (Get-Date) -ge $settleUntil -and $alertDone))

$traceIds = @($state.results.traceIds)
$directHits = if ($state.results.directSession) { @(Get-Rows (& $valueQ (@($state.results.directSession, $state.results.directEngagement) + $traceIds))) } else { @() }
$spansInWindow = (@(Get-Rows $spansQ) | Select-Object -First 1).Rows
$spend = @(); $spendSource = ''
if ($state.results.litellmSession) {
  $lines = @(Get-Rows $spendQ | ForEach-Object { $_.Line })
  $spendSource = 'the Log Analytics workspace'
  if (-not ($lines -match $state.results.litellmSession) -and $tc22) {
    az extension add -n containerapp --upgrade --only-show-errors --yes 2>$null | Out-Null
    $lines = @(az containerapp logs show -n $tc22.appName.value -g $rg --container ops --type console --tail 300 --format text 2>$null)
    $spendSource = 'the container''s log stream (its console logs are not in the Log Analytics workspace)'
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
function Test-Ran([string] $t) { @($calls | Where-Object Test -eq $t).Count -gt 0 }
$started = (ConvertTo-Utc $state.startUtc).ToString('d MMM yyyy HH:mm')
$what = if ($state.rerun) { 'Re-run' } else { 'Run' }
$L.Add("$what ``$($state.run)`` started $started UTC in ``aigw-$EnvName``. Results written $((Get-Date).ToUniversalTime().ToString('d MMM yyyy HH:mm')) UTC$(if ($Collect) { ' with -Collect' }). Test keys ``$keyA`` (team $($teams[$keyA])) and ``$keyB`` (team $($teams[$keyB])); ``$keyA`` had a USD $TestBudgetUsd test budget during the run.")
$L.Add('')

if (Test-Ran 'TC-10') {
  $L.Add('### TC-10, TC-11, TC-04: one budget across two aliases, the calendar month, and the stop (rows 18, 21)'); $L.Add('')
  $tc10 = @($calls | Where-Object { $_.Test -in 'TC-10', 'TC-04' })
  $okA = @($tc10 | Where-Object { $_.Case -eq "spend on $AliasA" -and $_.Status -eq 200 }).Count
  $okB = @($tc10 | Where-Object { $_.Case -eq "spend on $AliasB" -and $_.Status -eq 200 }).Count
  $block = $tc10 | Where-Object { $_.Test -eq 'TC-10' -and $_.Status -notin 0, 200 } | Select-Object -First 1
  $L.Add("Calls that went through before the stop: $okA on ``$AliasA``, $okB on ``$AliasB``. $(if ($block) { "First refusal: $($block.Status) on ``$($block.Model)``." } else { 'No refusal.' })")
  $L.Add('')
  Add-Table @('Case', 'Status', 'Detail') @($tc10 | Where-Object { $_.Status -ne 200 -or $_.Test -eq 'TC-04' -or $_.Case -like 'after*' } | ForEach-Object { , @($_.Case, $_.Status, $_.Detail) })
  $L.Add("Renewal (TC-11): $($state.results.renewal)"); $L.Add('')
  $L.Add("Gateway log for ``$keyA`` (OTelLogs):"); $L.Add('')
  Add-Table @('Team', 'Key', 'Model', 'Calls', 'Calls with a cost', 'USD', 'Statuses') @($keyRows | Where-Object { $_.key -eq $keyA } | ForEach-Object { , @($_.team, $_.key, $_.model, $_.Calls, $_.WithCost, $_.Usd, $_.Statuses) })
}

if (Test-Ran 'TC-05') {
  $L.Add('### TC-05: embeddings (row 4)'); $L.Add('')
  Add-Table @('Alias', 'Key', 'Status', 'Detail') @($calls | Where-Object Test -eq 'TC-05' | ForEach-Object { , @($_.Case, $_.Key, $_.Status, $_.Detail) })
  if ($state.results.embeddingCause) { $L.Add("Cause: $($state.results.embeddingCause)"); $L.Add('') }
  $L.Add('Gateway log rows for the embedding aliases:'); $L.Add('')
  Add-Table @('Key', 'Model', 'Calls', 'Calls with a cost', 'USD', 'Statuses') @($keyRows | Where-Object { $_.model -in ($embeddingAliases + $noSafetyAlias) } | ForEach-Object { , @($_.key, $_.model, $_.Calls, $_.WithCost, $_.Usd, $_.Statuses) })
}

$L.Add('### TC-13: spend per key, team and model (rows 15, 26)'); $L.Add('')
$L.Add("The RUNBOOK step 8 query, limited to this run and the two test keys, compared with every call the script made with each key, including the calls that waited for the key to work. The gateway logs the alias the caller sent, so failover calls count under ``$failoverAlias``, not under the model that answered. Key ID in the log ends with the key name: ``$keyIdFormat``."); $L.Add('')
$tally = $calls | Where-Object { $_.Key -in $keyA, $keyB -and $_.Status -ne 0 } | Group-Object Key, Model
$cmp = @(foreach ($g in $tally) {
  $k, $mdl = $g.Name -split ', '
  $row = $keyRows | Where-Object { $_.key -eq $k -and $_.model -eq $mdl } | Select-Object -First 1
  , @($teams[$k], $k, $mdl, $g.Count, $(if ($row) { $row.Calls } else { 0 }), $(if ($row) { $row.Usd } else { '' }), $(if ($row -and [int]$row.Calls -eq $g.Count) { 'yes' } else { 'no' }))
})
Add-Table @('Team', 'Key', 'Model', 'Calls made', 'Calls in the query', 'USD', 'Match') @($cmp)

if ($markerCalls) {
  $L.Add('### TC-23 and TC-41: prompt and response bodies, and how soon they can be queried (rows 22, 24)'); $L.Add('')
  $L.Add('Each call carried a unique word in its prompt. The logs were searched for it in `OTelLogs` and `OTelSpans`. "Response captured" means a run of words from the answer was found in the same rows. "Answer fields" lists the row''s attributes whose name has output or completion in it, with their length, so an empty or missing answer shows. Delay is from sending the call to the row being ingested (`ingestion_time()`).'); $L.Add('')
  $delays = [System.Collections.Generic.List[double]]::new()
  $tc23 = @(foreach ($c in $markerCalls) {
    $rows = @($markerRows | Where-Object Marker -eq $c.Marker)
    $tables = ($rows.Table | Sort-Object -Unique) -join ', '
    $paths = @(); $outs = @()
    foreach ($r in $rows) { $h = $r.Row | ConvertFrom-Json -Depth 50 -AsHashtable; $paths += Find-Paths $h $c.Marker; $outs += Get-OutputFields $h }
    $req = if ($paths) { ($paths | ForEach-Object { "$($_.Path) ($($_.Length) chars)" } | Sort-Object -Unique | Select-Object -First 3) -join '; ' } else { 'no' }
    $resp = if (-not $c.Snippet) { 'n/a (no answer text)' } elseif (@($rows | Where-Object { $_.Row.Contains($c.Snippet) }).Count) { 'yes' } else { 'no' }
    $tailNote = ''
    if ($c.Tail) { $tailNote = if (@($rows | Where-Object { $_.Row.Contains($c.Tail) }).Count) { '; end of prompt captured' } else { "; end of prompt NOT captured (sent $($c.PromptChars) chars)" } }
    $delay = ''
    if ($rows) {
      $first = ($rows | ForEach-Object { ConvertTo-Utc $_.Ingested } | Sort-Object | Select-Object -First 1)
      $d = ($first - (ConvertTo-Utc $c.SentUtc)).TotalSeconds
      $delays.Add($d); $delay = [math]::Round($d)
    }
    , @($c.Case, $c.Status, $(if ($rows) { "$($rows.Count) in $tables" } else { 'none' }), "$req$tailNote", $resp, $(if ($outs) { ($outs | Sort-Object -Unique) -join '; ' } elseif ($rows) { 'none' } else { '' }), $delay)
  })
  Add-Table @('Call', 'Status', 'Rows found', 'Prompt captured (field, length)', 'Response captured', 'Answer fields', 'Delay (s)') @($tc23)
  if ($delays.Count) {
    $sorted = $delays | Sort-Object
    $L.Add("TC-41: delay from call to ingested row, over $($delays.Count) calls: shortest $([math]::Round($sorted[0])) s, median $([math]::Round($sorted[[int][math]::Floor($sorted.Count / 2)])) s, longest $([math]::Round($sorted[-1])) s."); $L.Add('')
  }
}

if (Test-Ran 'TC-25') {
  $L.Add('### TC-25: Acme''s header names, traceparent and streaming (rows 23, 25)'); $L.Add('')
  $L.Add('Sent on every call: `x-litellm-session-id` (a unique session value), `x-litellm-tags` (`engagement:<unique value>,purpose:build,tool:codex`) and, on the gateway route, a W3C `traceparent` with a unique trace ID. The tag format is a guess: Acme''s document names the header but not its values.'); $L.Add('')
  Add-Table @('Call', 'Status', 'Stream events', 'Stream finished', 'Detail') @($calls | Where-Object Test -eq 'TC-25' | ForEach-Object { , @($_.Case, $_.Status, $(if ($_.Stream) { $_.Events } else { '' }), $(if ($_.Stream) { $_.Done } else { '' }), $_.Detail) })
  $hitRow = {
    param($hits, [string] $what, [string] $value)
    $h = @($hits | Where-Object Hit -eq $value)
    , @($what, $(if ($h) { ($h | ForEach-Object { "$($_.Table) ($($_.Rows))" }) -join ', ' } else { 'not found in any table' }))
  }
  $L.Add("Gateway route: where the values turned up, searching every table in the workspace (``OTelSpans`` had $(if ($null -ne $spansInWindow) { $spansInWindow } else { 'no' }) rows in this window):"); $L.Add('')
  $rowsD = @((& $hitRow $directHits 'session value from x-litellm-session-id' $state.results.directSession), (& $hitRow $directHits 'engagement value from x-litellm-tags' $state.results.directEngagement))
  $i = 0; foreach ($t in $traceIds) { $i++; $rowsD += , (& $hitRow $directHits "trace ID from traceparent, call $i" $t) }
  Add-Table @('Value', 'Found in') $rowsD
  if ($state.results.litellmSession) {
    $L.Add("LiteLLM route: LiteLLM's spend rows for this session ($($spend.Count)), read from $($spendSource):"); $L.Add('')
    Add-Table @('Status', 'Model', 'User', 'Key alias', 'Session ID', 'Tags', 'Tokens', 'USD') @($spend | ForEach-Object { , @($_.status, $_.model, $_.user, $_.key_alias, $_.session_id, ((@($_.tags) | Where-Object { "$_" -notmatch '^User-Agent' }) -join '; '), $_.tokens, [math]::Round([double]$_.spend, 6)) })
  }
}

if (Test-Ran 'TC-26') {
  $L.Add('### TC-26: failover to a backup deployment (row 33)'); $L.Add('')
  $L.Add("``$tinyOnlyAlias`` has only ``$tinyDeployment`` (capacity 1). ``$failoverAlias`` has ``$tinyDeployment`` at priority 0 and ``$backupModel`` at priority 1, with one rule: on 429 move to the next backend and keep the throttled one out for 30 seconds. The backup is a different model, so ``x-ms-served-model`` shows which one answered. One call a second; a 65-second pause between the two sets."); $L.Add('')
  $fCalls = @($calls | Where-Object Test -eq 'TC-26')
  Add-Table @('Call', 'Status', 'Served by (x-ms-served-model)', 'Detail', 'Time (ms)') @($fCalls | ForEach-Object { , @($_.Case, $_.Status, $(if ($_.Served) { $_.Served } else { '-' }), $_.Detail, $_.Ms) })
  $alone = @($fCalls | Where-Object Model -eq $tinyOnlyAlias); $fo = @($fCalls | Where-Object Model -eq $failoverAlias)
  $byPrimary = @($fo | Where-Object { $_.Status -eq 200 -and $_.Served -like 'gpt-5-mini*' }).Count
  $byBackup = @($fo | Where-Object { $_.Status -eq 200 -and $_.Served -like "$backupModel*" }).Count
  $L.Add("Tiny deployment alone: $(@($alone | Where-Object Status -eq 429).Count) of $($alone.Count) calls answered 429. Failover alias: $(@($fo | Where-Object Status -eq 200).Count) of $($fo.Count) answered 200; $byPrimary served by the tiny ``gpt-5-mini`` deployment, $byBackup by the ``$backupModel`` backup.")
  $L.Add('')
}

if (Test-Ran 'TC-51') {
  $L.Add('### TC-51: private access to Foundry (row 35)'); $L.Add('')
  $t51 = $calls | Where-Object Test -eq 'TC-51' | Select-Object -First 1
  Add-Table @('Check', 'Result') @(
    , @('Foundry public network access', $state.results.foundryPublicAccess)
    , @('Foundry local (key) auth turned off', $state.results.foundryLocalAuthOff)
    , @('Call straight to Foundry from the internet with an Entra token', "$($t51.Status) $($t51.Detail)")
    , @('Calls to Foundry models through the gateway in this run', "$(@($calls | Where-Object { $_.Key -in $keyA, $keyB -and $_.Status -eq 200 }).Count) answered 200")
    , @('Gateway public network access (inbound private endpoint is preview)', $state.results.gatewayPublicAccess))
}

$L.Add('### TC-60 and TC-14: retention, archive, tags, budget and alert (section 5)'); $L.Add('')
$rowsS = @($retention | ForEach-Object { , @("$($_.Table) retention", "interactive $($_.Interactive) days, total $($_.Total) days") })
$rowsS += , @('Evidence archive (storage)', $archive)
$rowsS += , @('Log Analytics data exports to the archive', "$exports")
$rowsS += , @('Resources missing owner, costCenter or workload tag', $(if ($untagged.Count) { "$($untagged.Count): $untaggedTypes" } else { "none of $(@($resources).Count)" }))
$rowsS += , @('Resource group budget', $budget)
$alertText = if (-not $firstBlock) { 'no 403 in this run' }
  elseif ($alertAfter) { "fired at $($alertAfter.Start.ToString('HH:mm')) UTC, $([math]::Round(($alertAfter.Start - $firstBlock).TotalMinutes)) minutes after this run's first 403 at $($firstBlock.ToString('HH:mm')) UTC" }
  else { "no alert started after this run's first 403 at $($firstBlock.ToString('HH:mm')) UTC, within the $LogWaitMinutes-minute wait" }
$rowsS += , @('gateway-cost-blocked alert after this run''s first 403', $alertText)
$rowsS += , @('All alerts from that rule in the last day (start, UTC)', $(if ($alerts) { ($alerts | ForEach-Object { "$($_.Start.ToString('d MMM HH:mm')) ($($_.Condition))" }) -join '; ' } else { 'none' }))
Add-Table @('Check', 'Result') $rowsS

$doc = Get-Content -Raw -Path $evidence
$start = "<!-- $($section):start -->"; $end = "<!-- $($section):end -->"
if ($doc.IndexOf($start) -lt 0) { throw "docs/evidence-batch.md has no $start marker." }
$before = $doc.Substring(0, $doc.IndexOf($start) + $start.Length)
$after = $doc.Substring($doc.IndexOf($end))
Set-Content -Path $evidence -Value ($before + "`n" + ($L -join "`n") + "`n" + $after) -NoNewline -Encoding utf8NoBOM
Write-Host ''
Write-Host "Results written to docs/evidence-batch.md ($section section). If some calls weren't found in the logs yet, run -Collect$(if ($Rerun) { ' -Rerun' }) in 15 minutes."
Write-Host 'Remove the test pieces with: ./infra/test/batch-tests.ps1 -Cleanup'
