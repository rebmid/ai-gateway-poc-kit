<#
.SYNOPSIS
  TC-22: LiteLLM behind the AI Gateway. Plans, deploys, runs and removes the test in the non-production environment.

.DESCRIPTION
  Proves, through the gateway's custom-provider route:
    A  A developer's own LiteLLM key (header x-litellm-api-key) works, and LiteLLM's spend log records that developer,
       the session ID and the client tags (x-session-id, x-client-engagement, x-purpose, x-tool).
    B  A missing or made-up LiteLLM key is refused by LiteLLM, and a call without a gateway key is refused by the gateway.
    C1 The gateway's own per-developer USD budget still stops the caller (403 LlmCostQuotaExceeded).
       Finding from the first run: it doesn't, because the gateway puts no cost on custom-provider calls.
    C2 LiteLLM's own per-key budget stops a developer on this route (a second LiteLLM key, max_budget USD 0.005).
    S  With -StoreTest: LiteLLM keeps the full prompt and answer of streamed and non-streamed calls in its spend log,
       with the session ID from Acme's header x-litellm-session-id (row 22, and rows 23 and 25 for streamed calls).
  For C the test key gets a tiny budget override (default USD 0.02) on the gateway-scope costLimit, added with
  scripts/set-gateway-policies.ps1. -Cleanup puts the policy back exactly as the main deployment defines it.

  Results go into docs/evidence-tc22.md between the results markers. No keys, IDs or emails are written there.

  Order:
    ./infra/test/tc22-litellm.ps1 -Plan       what-if only, changes nothing
    ./infra/test/tc22-litellm.ps1             deploy, run A, B and C, write the results (about 15 to 25 minutes)
    ./infra/test/tc22-litellm.ps1 -LiteLLMBudget   redeploy (LiteLLM restarts with an empty database), run A, B and C2,
                                                   skip C1; write the results (about 15 minutes)
    ./infra/test/tc22-litellm.ps1 -StoreTest -Plan   what-if for the stored-prompts test, changes nothing
    ./infra/test/tc22-litellm.ps1 -StoreTest  redeploy with LiteLLM's store_prompts_in_spend_logs on (LiteLLM restarts
                                              with an empty database), make 3 calls with Acme's header names, compare
                                              what the spend log stored with what was sent and received, write the
                                              results (about 15 minutes, a few US cents). No budget override.
    ./infra/test/tc22-litellm.ps1 -Collect    no redeploy: run A and B again on what is deployed, read the logs,
                                              record C from the gateway's logs, write the results (about 10 minutes)
    ./infra/test/tc22-litellm.ps1 -Cleanup    remove every test piece and the test budget override
  Run -Cleanup before redeploying infra/main.bicep: the main template's virtual network removes subnets it doesn't define.
  Needs PowerShell 7 and Azure CLI, signed in to the subscription that holds the main deployment.
#>
param(
  [string] $EnvName = 'nonprod',
  [switch] $Plan,
  [switch] $Cleanup,
  [switch] $Collect,
  [switch] $LiteLLMBudget,
  [switch] $StoreTest,
  [double] $TestBudgetUsd = 0.02,
  [int] $MaxBudgetCalls = 40
)
$ErrorActionPreference = 'Stop'
if ($StoreTest -and ($Collect -or $LiteLLMBudget -or $Cleanup)) { throw '-StoreTest runs on its own (with or without -Plan).' }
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

if (-not $Collect) {
# ---- Parameters. Secrets are new on every run, go to Azure in a temporary file, and are never printed. ----
$devLitellmKey = "sk-$(New-Secret 40)"
$budgetLitellmKey = "sk-$(New-Secret 40)"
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
    budgetLitellmKey = @{ value = $budgetLitellmKey }
    postgresPassword = @{ value = (New-Secret 32) }
    gatewayBackendSecret = @{ value = (New-Secret 40) }
    storePromptsInSpendLogs = @{ value = [bool]$StoreTest }
  }
} | ConvertTo-Json -Depth 5 | Set-Content -Path $paramFile -Encoding utf8NoBOM

try {
  if ($Plan) {
    az deployment group what-if -g $rg -n $deploymentName -f $template -p "@$paramFile"
    if ($StoreTest) {
      Write-Host "`nNothing was changed. The run turns on LiteLLM's stored prompts and answers (STORE_PROMPTS_IN_SPEND_LOGS) in ca-tc22-litellm only. It adds no budget override."
    } else {
      Write-Host "`nNothing was changed. The run also adds a USD $TestBudgetUsd budget override for the '$testKeyName' key on the gateway-scope costLimit."
    }
    return
  }
  Write-Host 'Deploying the TC-22 pieces (about 5 to 10 minutes)'
  Invoke-Az deployment group create -g $rg -n $deploymentName -f $template -p "@$paramFile" --output none
} finally {
  Remove-Item -Path $paramFile -ErrorAction SilentlyContinue
}
$t = Invoke-Az deployment group show -g $rg -n $deploymentName --query properties.outputs -o json | ConvertFrom-Json

# ---- Test budget for the test key only, first in the override list (first match wins) ----
if (-not $LiteLLMBudget -and -not $StoreTest) {
$pol = @($mainPolicies | ConvertFrom-Json -AsHashtable)
$cost = $pol | Where-Object { $_.type -eq 'costLimit' } | Select-Object -First 1
$cost['overrides'] = @(@{ apiKeyResourceId = $t.testKeyId.value; amount = $TestBudgetUsd }) + @($cost['overrides'] | Where-Object { $_ })
& $setPolicies -ResourceGroup $rg -GatewayName $gw -PoliciesJson (ConvertTo-Json -InputObject $pol -Depth 10 -Compress)
}
} else {
  # -Collect: use what is deployed. The developer's LiteLLM key is read back from the Container App's secrets.
  $t = Invoke-Az deployment group show -g $rg -n $deploymentName --query properties.outputs -o json | ConvertFrom-Json
  $appSecrets = Invoke-Az rest --method post --url "https://management.azure.com$($t.appId.value)/listSecrets?api-version=2024-03-01" -o json | ConvertFrom-Json
  $devLitellmKey = ($appSecrets.value | Where-Object { $_.name -eq 'dev-litellm-key' }).value
  $appSecrets = $null
  if (-not $devLitellmKey) { throw 'Could not read the developer LiteLLM key from ca-tc22-litellm. Is the test deployed?' }
}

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
  if ($text -match '"type"\s*:\s*"([^"]+)"') { $code = "$code $($Matches[1])".Trim() }
  if ($text -match '(?i)budget') { $code = "$code (budget)".Trim() }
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

$wsId = Invoke-Az monitor log-analytics workspace show -g $rg -n $o.workspaceName.value --query customerId -o tsv
# Log Analytics query API through az rest, so no CLI extension is needed. Returns one object per row.
function Get-Rows([string] $q) {
  $f = Join-Path ([IO.Path]::GetTempPath()) "tc22-q-$([guid]::NewGuid()).json"
  try {
    @{ query = $q } | ConvertTo-Json -Compress | Set-Content -Path $f -Encoding utf8NoBOM
    $r = az rest --method post --url "https://api.loganalytics.io/v1/workspaces/$wsId/query" --resource 'https://api.loganalytics.io' --body "@$f" -o json 2>$null | ConvertFrom-Json
  } finally { Remove-Item -Path $f -ErrorAction SilentlyContinue }
  if (-not $r) { return @() }
  $cols = @($r.tables[0].columns.name)
  foreach ($row in $r.tables[0].rows) { $h = [ordered]@{}; for ($i = 0; $i -lt $cols.Count; $i++) { $h[$cols[$i]] = $row[$i] }; [pscustomobject]$h }
}

if ($StoreTest) {
  # ---- S: what LiteLLM's spend log keeps of the prompt and the answer, streamed and not ----
  $storeSession = "tc22-store-$(Get-Date -Format 'yyyyMMddHHmmss')"
  $acme = @{ Authorization = "Bearer $gwKey"; 'x-litellm-api-key' = "Bearer $devLitellmKey"; 'x-litellm-session-id' = $storeSession; 'x-litellm-tags' = 'engagement:store-test,purpose:build,tool:codex' }
  function Send-StoreCall([string] $prompt, [int] $maxTokens, [bool] $stream) {
    $b = @{ model = $alias; messages = @(@{ role = 'user'; content = $prompt }); max_completion_tokens = $maxTokens }
    if ($stream) { $b.stream = $true }
    try {
      $r = Invoke-WebRequest -Method Post -Uri $url -Headers $acme -ContentType 'application/json' -Body ($b | ConvertTo-Json -Depth 5) -SkipHttpErrorCheck -TimeoutSec 300
    } catch { return [pscustomobject]@{ Status = 0; Answer = '' } }
    $raw = if ($r.Content -is [byte[]]) { [Text.Encoding]::UTF8.GetString($r.Content) } else { "$($r.Content)" }
    $answer = ''
    if ([int]$r.StatusCode -eq 200) {
      if ($stream) {
        $sb = [Text.StringBuilder]::new()
        foreach ($line in $raw -split "`n") {
          $l = $line.Trim()
          if (-not $l.StartsWith('data:')) { continue }
          $d = $l.Substring(5).Trim()
          if (-not $d -or $d -eq '[DONE]') { continue }
          try { $j = $d | ConvertFrom-Json -Depth 50 } catch { continue }
          foreach ($ch in @($j.choices)) { if ($ch.delta.content) { [void]$sb.Append($ch.delta.content) } }
        }
        $answer = $sb.ToString()
      } else {
        try { $answer = "$((($raw | ConvertFrom-Json -Depth 50).choices | Select-Object -First 1).message.content)" } catch { }
      }
    }
    [pscustomobject]@{ Status = [int]$r.StatusCode; Answer = $answer }
  }
  # The third prompt is over 2,048 characters, LiteLLM's default limit for stored text, and asks for a longer answer.
  $long = (1..14 | ForEach-Object { "Paragraph $($_): a team keeps its build green by running unit tests on every change, reviewing failures the same day, and deleting flaky tests instead of retrying them." }) -join ' '
  $calls = @(
    @{ Id = 'S1'; Case = 'Chat, not streamed, short prompt'; Prompt = 'Reply with two plain sentences about why code review matters.'; Max = 1500; Stream = $false }
    @{ Id = 'S2'; Case = 'Chat, streamed, short prompt'; Prompt = 'Reply with two plain sentences about why unit tests matter.'; Max = 1500; Stream = $true }
    @{ Id = 'S3'; Case = 'Chat, streamed, prompt over 2,048 characters, long answer'; Prompt = "$long Summarise the advice above in about 500 words of plain prose."; Max = 6000; Stream = $true }
  )
  foreach ($c in $calls) {
    $r = Send-StoreCall $c.Prompt $c.Max $c.Stream
    $c.Status = $r.Status; $c.AnswerChars = $r.Answer.Length; $c.PromptChars = $c.Prompt.Length
    Write-Host "  $($c.Id) $($c.Case) -> $($r.Status), answer $($r.Answer.Length) characters"
  }

  $storeQ = @"
union isfuzzy=true ContainerAppConsoleLogs_CL, ContainerAppConsoleLogs
| where TimeGenerated > ago(24h)
| extend Line = coalesce(tostring(column_ifexists('Log_s', '')), tostring(column_ifexists('Log', '')))
| where Line has 'tc22-store '
| project Log_s = Line
"@
  function ConvertFrom-StoreLines($lines) {
    @($lines | ForEach-Object { if ("$_" -match 'tc22-store (\{.*\})') { try { $Matches[1] | ConvertFrom-Json } catch { } } } |
      Where-Object { $_.session_id -eq $storeSession } | Sort-Object { "$($_.start)" })
  }
  Write-Host 'Waiting for the spend log (up to 10 minutes)'
  $stored = @()
  for ($i = 1; $i -le 20; $i++) {
    Start-Sleep -Seconds 30
    $stored = ConvertFrom-StoreLines (@(Get-Rows $storeQ) | ForEach-Object { $_.Log_s })
    if ($stored.Count -lt $calls.Count) {
      az extension add -n containerapp --upgrade --only-show-errors --yes 2>$null | Out-Null
      $stored = ConvertFrom-StoreLines @(az containerapp logs show -n $t.appName.value -g $rg --container ops --type console --tail 300 --format text 2>$null)
    }
    if ($stored.Count -ge $calls.Count) { break }
  }
  # Each row is matched to a call by the stored prompt's first words.
  function Get-Head([string] $text) { (($text.Substring(0, [math]::Min(60, $text.Length))) -replace '[|\r\n]', ' ') }
  $lines = [System.Collections.Generic.List[string]]::new()
  $lines.Add("Run with -StoreTest on $((Get-Date).ToUniversalTime().ToString('d MMM yyyy HH:mm')) UTC in ``aigw-$EnvName``. LiteLLM setting ``store_prompts_in_spend_logs`` on, stored text limit raised to 1,000,000 characters. Session ``$storeSession`` sent in ``x-litellm-session-id``; tags in ``x-litellm-tags``. Spend log rows found for the session: $($stored.Count) of $($calls.Count).")
  $lines.Add(''); $lines.Add('| Id | Case | Status | Prompt sent / stored (characters) | Answer received / stored (characters) | Session ID stored | Cut by LiteLLM | Stored answer starts |')
  $lines.Add('|---|---|---|---|---|---|---|---|')
  foreach ($c in $calls) {
    $row = $stored | Where-Object { "$($_.prompt_head)" -eq (Get-Head $c.Prompt) -or $c.Prompt.StartsWith("$($_.prompt_head)") } | Select-Object -First 1
    if ($row) {
      $lines.Add("| $($c.Id) | $($c.Case) | $($c.Status) | $($c.PromptChars) / $($row.prompt_chars) | $($c.AnswerChars) / $($row.answer_chars) | $(if ($row.session_id -eq $storeSession) { 'yes' } else { 'no' }) | $(if ($row.cut) { 'yes' } else { 'no' }) | $(Get-Head "$($row.answer_head)") |")
    } else {
      $lines.Add("| $($c.Id) | $($c.Case) | $($c.Status) | $($c.PromptChars) / not found | $($c.AnswerChars) / not found | not found | | |")
    }
  }
  if ($stored.Count -eq 0) { $lines.Add(''); $lines.Add('No stored rows were found for this session. Check the ops container log of ca-tc22-litellm for lines starting tc22-store.') }
  $doc = Get-Content -Raw -Path $evidence
  $start = '<!-- store:start -->'; $end = '<!-- store:end -->'
  $before = $doc.Substring(0, $doc.IndexOf($start) + $start.Length)
  $after = $doc.Substring($doc.IndexOf($end))
  Set-Content -Path $evidence -Value ($before + "`n" + ($lines -join "`n") + "`n" + $after) -NoNewline -Encoding utf8NoBOM
  $lines | Select-Object -Skip 2 | ForEach-Object { Write-Host $_ }
  Write-Host "Results written to docs/evidence-tc22.md (Stored prompts and answers). LiteLLM keeps storing prompts until the next run without -StoreTest or -Cleanup."
  return
}

$results = [System.Collections.Generic.List[object]]::new()
function Add-Result($id, $case, $expected, $call) {
  $results.Add([pscustomobject]@{ Id = $id; Case = $case; Expected = $expected; Status = $call.Status; Detail = $call.Detail })
}
Add-Result 'A1' 'Gateway key + valid LiteLLM key + session and tags' '200' $ready
Add-Result 'A2' 'Same, second call in the session' '200' (Send-Call $valid)
Add-Result 'B1' 'Gateway key, no LiteLLM key' '401 from LiteLLM' (Send-Call (@{ Authorization = "Bearer $gwKey" } + $tags))
Add-Result 'B2' 'Gateway key + made-up LiteLLM key' '401 from LiteLLM' (Send-Call (@{ Authorization = "Bearer $gwKey"; 'x-litellm-api-key' = "Bearer sk-$(New-Secret 40)" } + $tags))
Add-Result 'B3' 'Valid LiteLLM key, no gateway key' '401 from the gateway' (Send-Call (@{ 'x-litellm-api-key' = "Bearer $devLitellmKey" } + $tags))

$stop = $null; $n = 0
if (-not $Collect -and -not $LiteLLMBudget) {
Write-Host "Spending the USD $TestBudgetUsd test budget"
for ($n = 1; $n -le $MaxBudgetCalls; $n++) {
  $c = Send-Call $valid 'Write about 300 words on why unit tests matter.' 1500
  if ($c.Status -eq 0) { continue }   # timeout: try again, it isn't the budget
  if ($c.Status -ne 200) { $stop = $c; break }
}
}
if ($Collect -or $LiteLLMBudget) { }
elseif ($stop) { Add-Result 'C1' "Keep calling until the budget stops the key (stopped after $($n - 1) successful calls)" '403 LlmCostQuotaExceeded' $stop }
else { Add-Result 'C1' "Keep calling until the budget stops the key ($MaxBudgetCalls calls, no stop)" '403 LlmCostQuotaExceeded' ([pscustomobject]@{ Status = 200; Detail = 'no stop' }) }

# ---- C2: LiteLLM's own budget on the second key (registered with max_budget by the ops sidecar) ----
if (-not $Collect) {
  Write-Host 'Spending the LiteLLM test budget on the dev-budget-test key (USD 0.005)'
  $budgetHeaders = @{ Authorization = "Bearer $gwKey"; 'x-litellm-api-key' = "Bearer $budgetLitellmKey" } + $tags
  $stop2 = $null; $ok2 = 0
  for ($m = 1; $m -le $MaxBudgetCalls; $m++) {
    $c = Send-Call $budgetHeaders 'Write about 300 words on why unit tests matter.' 1500
    if ($c.Status -eq 0) { continue }
    if ($c.Status -ne 200) { $stop2 = $c; break }
    $ok2++
    Start-Sleep -Seconds 3   # LiteLLM updates the key's spend just after each call
  }
  if ($stop2) { Add-Result 'C2' "LiteLLM key with max_budget USD 0.005: keep calling (stopped after $ok2 successful calls)" 'refused by LiteLLM (budget exceeded)' $stop2 }
  else { Add-Result 'C2' "LiteLLM key with max_budget USD 0.005 ($MaxBudgetCalls calls, no stop)" 'refused by LiteLLM (budget exceeded)' ([pscustomobject]@{ Status = 200; Detail = 'no stop' }) }
}

# ---- Logs: LiteLLM spend rows (container log) and the gateway's own cost rows ----
# Container console logs land in ContainerAppConsoleLogs_CL or ContainerAppConsoleLogs depending on the workspace;
# isfuzzy skips whichever doesn't exist.
$spendQ = @"
union isfuzzy=true ContainerAppConsoleLogs_CL, ContainerAppConsoleLogs
| where TimeGenerated > ago(24h)
| extend Line = coalesce(tostring(column_ifexists('Log_s', '')), tostring(column_ifexists('Log', '')))
| where Line has 'tc22-spend '
| project Log_s = Line
"@
# The gateway logs every call to the test alias. Filter by alias, not by key: the key ID's format isn't documented.
$gwQ = @"
OTelLogs | where TimeGenerated > ago(24h)
| where tostring(Attributes["gen_ai.request.model"]) == '$alias'
| summarize Calls = count(),
            WithCost = countif(isnotempty(tostring(Attributes["azure.ai_gateway.client.token.cost"]))),
            Usd = round(sum(todouble(Attributes["azure.ai_gateway.client.token.cost"])), 6),
            PriceMissing = strcat_array(make_set(tostring(Attributes["azure.ai_gateway.price_missing"]), 5), ', ')
            by Model = tostring(Attributes["gen_ai.request.model"])
"@
# Fallback when the console logs aren't in Log Analytics: read the ops container's log stream directly.
function Get-OpsSpendLines {
  az extension add -n containerapp --upgrade --only-show-errors --yes 2>$null | Out-Null
  $out = az containerapp logs show -n $t.appName.value -g $rg --container ops --type console --tail 300 --format text 2>$null
  @($out | ForEach-Object { if ("$_" -match 'tc22-spend (\{.*\})') { [pscustomobject]@{ Log_s = "tc22-spend $($Matches[1])" } } })
}
function ConvertFrom-SpendLines($rows) {
  @($rows | ForEach-Object { $j = "$($_.Log_s)"; $k = $j.IndexOf('tc22-spend '); if ($k -ge 0) { try { $j.Substring($k + 11) | ConvertFrom-Json } catch { } } } |
    Where-Object { "$($_.session_id) $($_.tags)" -match [regex]::Escape($session) })
}
Write-Host 'Waiting for the logs (up to 10 minutes)'
$spend = @(); $gwRows = @()
for ($i = 1; $i -le 20; $i++) {
  Start-Sleep -Seconds 30
  $spend = ConvertFrom-SpendLines (Get-Rows $spendQ)
  if ($spend.Count -lt 2) { $spend = ConvertFrom-SpendLines (Get-OpsSpendLines) }
  $gwRows = @(Get-Rows $gwQ)
  if ($spend.Count -ge 2 -and $gwRows.Count -ge 1) { break }
}
if ($spend.Count -eq 0) {
  Write-Host 'No spend rows for this session. Last lines of the ops container (it prints no keys):'
  az containerapp logs show -n $t.appName.value -g $rg --container ops --type console --tail 20 --format text 2>$null
}
# C1 from the gateway's own logs: does it put a cost on calls to the custom provider?
$g = $gwRows | Select-Object -First 1
$costNote = if ($g) { "$($g.Calls) calls to $alias in the gateway logs, $($g.WithCost) with a cost; price_missing: $($g.PriceMissing)" } else { 'no gateway log rows found' }
if ($Collect -or $LiteLLMBudget) {
  Add-Result 'C1' 'Gateway budget stop (not re-run: the first run made 40 calls with no stop)' '403 LlmCostQuotaExceeded' ([pscustomobject]@{ Status = 'no stop'; Detail = "($costNote)" })
} else { $c1 = $results | Where-Object Id -eq 'C1'; if ($c1) { $c1.Detail = "$($c1.Detail) ($costNote)" } }

# ---- Write the results into docs/evidence-tc22.md ----
$lines = [System.Collections.Generic.List[string]]::new()
$mode = if ($Collect) { 'Collected with -Collect (A and B re-run on the deployed test, no redeploy)' } elseif ($LiteLLMBudget) { 'Run with -LiteLLMBudget (A, B and C2; C1 not re-run)' } else { 'Full run' }
$lines.Add("$mode on $((Get-Date).ToUniversalTime().ToString('d MMM yyyy HH:mm')) UTC in ``aigw-$EnvName``. Session ``$session``. Test budget USD $TestBudgetUsd on ``$testKeyName``.")
$lines.Add(''); $lines.Add('| Id | Case | Expected | Got |'); $lines.Add('|---|---|---|---|')
foreach ($r in $results) { $lines.Add("| $($r.Id) | $($r.Case) | $($r.Expected) | $($r.Status) $($r.Detail) |") }
$lines.Add(''); $lines.Add("LiteLLM spend log rows for this session ($($spend.Count)):"); $lines.Add('')
$lines.Add('| Status | Model | User | Key alias | Session ID | Tags | Tokens | USD |'); $lines.Add('|---|---|---|---|---|---|---|---|')
foreach ($s in $spend) { $lines.Add("| $($s.status) | $($s.model) | $($s.user) | $($s.key_alias) | $($s.session_id) | $((@($s.tags) -join '; ')) | $($s.tokens) | $([math]::Round([double]$s.spend, 6)) |") }
$lines.Add(''); $lines.Add("Gateway log rows (OTelLogs) for the ``$alias`` alias, last 24 hours:"); $lines.Add('')
$lines.Add('| Alias | Calls | Calls with a cost | USD | price_missing |'); $lines.Add('|---|---|---|---|---|')
foreach ($g in $gwRows) { $lines.Add("| $($g.Model) | $($g.Calls) | $($g.WithCost) | $($g.Usd) | $($g.PriceMissing) |") }
if ($spend.Count -eq 0) { $lines.Add(''); $lines.Add('No LiteLLM spend rows were found for this session, so A is not proven. See the ops container lines the script printed.') }

$doc = Get-Content -Raw -Path $evidence
$start = '<!-- results:start -->'; $end = '<!-- results:end -->'
$before = $doc.Substring(0, $doc.IndexOf($start) + $start.Length)
$after = $doc.Substring($doc.IndexOf($end))
Set-Content -Path $evidence -Value ($before + "`n" + ($lines -join "`n") + "`n" + $after) -NoNewline -Encoding utf8NoBOM
$results | Format-Table -AutoSize
Write-Host "Results written to docs/evidence-tc22.md. Remove the test with: ./infra/test/tc22-litellm.ps1 -Cleanup"
