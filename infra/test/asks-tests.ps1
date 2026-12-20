<#
.SYNOPSIS
  Transcript asks test: tries each ask raised on Acme's calls on the AI Gateway first, and writes what the gateway
  did to docs/evidence-asks.md.

.DESCRIPTION
  Rule for every item: the AI Gateway is tried first and the attempt is recorded, whether the gateway accepts it or
  refuses it. LiteLLM is a last resort, only for an item the gateway has failed in this lab.

    TC-70  model-call hook for Acme's prompt monitoring tool: agentHooks preModelCall/postModelCall on an alias
           (70a) and on a model (70b), calling a stand-in decision service. Control: lab 30's tool hook on the same
           stand-in (in TC-73).
    TC-71  cheaper model when a budget runs out: a budget on gpt-5-mini, then gpt-5.4-nano, through an alias failure
           rule on 403 (71a) and through the model's fallback policy (71b).
    TC-72  cost per product: one key per product, spend per product from the gateway logs.
    TC-73  MCP tool blocking (A9): allow and block lists, and the tool hook control.
    TC-74  per-user tool rights (A9): AI Gateway Tools User on one MCP server only, called with your Entra sign-in.
    TC-75  model access by developer group (row 11): AI Gateway Models User on one alias only, granted to a test
           group if your tenant lets you create one, otherwise to you.
    TC-76  team budget (row 20): one budget shared by every caller of a team alias.
    TC-77  copy the gateway logs into the write-once archive: a Log Analytics data export rule.

  Test pieces (infra/test/asks-tests.bicep), each deployed on its own so a refused shape is recorded and the rest
  carries on: a stand-in decision service (one Container App in the existing TC-22 environment, scale to zero),
  three test tool servers over Microsoft Learn's public MCP server, two product keys, test models and aliases named
  tcf-*, and a data export rule. Calls use the batch test keys tcb-dev-a and tcb-dev-b and the product keys. No real
  developer's key or budget is used or changed. The evidence file gets no keys, IDs, emails or host names.

  Also, outside the template:
    - tries to create the Entra group aigw-lab-model-access with you as its only member (TC-75)
    - grants AI Gateway Models User on tcf-access-a and AI Gateway Tools User on tcf-tools-limited
    - allows protected append writes on the archive's immutability policy if it doesn't yet (Learn: data export to
      an immutable account needs it). The policy stays Unlocked. infra/modules/network-foundry.bicep now sets it too.

  Order:
    ./infra/test/asks-tests.ps1 -Plan      what-if for every part, changes nothing
    ./infra/test/asks-tests.ps1            deploy, run every test, wait for the logs, write the results (about 45 to
                                           60 minutes, most of it waiting for role assignments and the logs)
    ./infra/test/asks-tests.ps1 -Only hook  only the model-call hook (TC-70c, managed identity) and its tool hook
                                           control, written to their own section; the budgets spent in the first
                                           run stay spent, so the other tests aren't repeated
    ./infra/test/asks-tests.ps1 -Cleanup   remove every test piece, the role assignments and the test group
  Needs PowerShell 7, Azure CLI signed in to the subscription with the main deployment, the batch test pieces
  (batch-tests.ps1) and the TC-22 environment (tc22-litellm.ps1).
#>
param(
  [string] $EnvName = 'nonprod',
  [switch] $Plan,
  [switch] $Cleanup,
  [int] $MaxBudgetCalls = 25,
  [int] $RoleWaitMinutes = 10,
  [int] $LogWaitMinutes = 30,
  [ValidateSet('all', 'hook')] [string] $Only = 'all'
)
$ErrorActionPreference = 'Stop'
$repo = Resolve-Path (Join-Path $PSScriptRoot '../..')
$template = Join-Path $PSScriptRoot 'asks-tests.bicep'
$evidence = Join-Path $repo 'docs/evidence-asks.md'
$api = '2026-11-01'
$keyA = 'tcb-dev-a'; $keyB = 'tcb-dev-b'
$groupName = 'aigw-lab-model-access'
$hookApp = 'ca-tcf-hook'
$blockMarker = 'TCF-BLOCK-ME'
$cheap = 'gpt-5.4-nano'
$roleModels = 'a6b68e3d-a1f0-4c60-8678-237c050cf4ea'   # AI Gateway Models User (lab 11)
$roleTools = 'dce03f8d-857f-4e40-a90d-67770fa6ecd2'    # AI Gateway Tools User (lab 11)
$allParts = @('base', 'archive', 'hook-alias', 'hook-model', 'hook-model-mi', 'step-alias', 'step-fallback', 'products', 'tools', 'access', 'team')
# -Only hook redeploys the stand-in with a new secret, so the tool servers are redeployed with it too.
$parts = if ($Only -eq 'hook') { @('base', 'hook-model-mi', 'tools') } else { $allParts }
function Test-On([string] $t) { $Only -eq 'all' -or $t -in @('hook', 'toolhook') }

function Invoke-Az { $out = az @args; if ($LASTEXITCODE -ne 0) { throw "az $($args -join ' ') failed" }; $out }
function New-Hex([int] $n = 12) { -join (1..$n | ForEach-Object { '{0:x}' -f [System.Security.Cryptography.RandomNumberGenerator]::GetInt32(16) }) }
# Anything written to the evidence file goes through this: no URLs, host names, GUIDs, tokens or long digit strings.
function Protect-Text([string] $s, [int] $max = 200) {
  if (-not $s) { return '' }
  $s = $s -replace 'https?://\S+', '<url>'
  $s = $s -replace '[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)*\.(azure\.com|azure\.net|windows\.net|azurecontainerapps\.io|microsoft\.com)', '<host>'
  $s = $s -replace '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}', '<id>'
  $s = $s -replace '/subscriptions/[^\s"'']+', '<resource>'
  $s = $s -replace 'eyJ[A-Za-z0-9_-]{10,}(\.[A-Za-z0-9_.-]+)?', '<token>'
  $s = $s -replace '\d{9,}', '<number>'
  $s = $s -replace '\|', '/' -replace '[\r\n]+', ' '
  if ($s.Length -gt $max) { $s = $s.Substring(0, $max) + '…' }
  $s.Trim()
}

# ---- Main deployment outputs ----
$o = Invoke-Az deployment sub show -n "aigw-$EnvName" --query properties.outputs -o json | ConvertFrom-Json
$rg = $o.resourceGroupName.value
$gw = $o.gatewayName.value
$gwId = Invoke-Az resource show -g $rg -n $gw --resource-type Microsoft.ApiManagement/aigateways --query id -o tsv
$wsPath = "$gwId/workspaces/default"
$wsName = $o.workspaceName.value
$baseUrl = $o.gatewayUrl.value
$hostUrl = $baseUrl -replace '/default/models/openai/v1/?$', ''
$tc22 = az deployment group show -g $rg -n tc22-litellm --query properties.outputs -o json 2>$null | ConvertFrom-Json
$envId = if ($tc22) { $tc22.environmentId.value } else { '' }
$archive = az storage account list -g $rg -o json 2>$null | ConvertFrom-Json | Where-Object { $_.immutableStorageWithVersioning } | Select-Object -First 1

function Remove-Arm([string] $id, [string] $apiVersion = $api) {
  for ($i = 1; $i -le 6; $i++) {
    $null = az rest --method get --url "https://management.azure.com$($id)?api-version=$apiVersion" -o none 2>$null
    if ($LASTEXITCODE -ne 0) { return }
    az rest --method delete --url "https://management.azure.com$($id)?api-version=$apiVersion" --output none 2>$null
    if ($LASTEXITCODE -eq 0) { Write-Host "  removed $(($id -split '/')[-1])"; return }
    Start-Sleep -Seconds 20
  }
  Write-Warning "Could not remove $(($id -split '/')[-1]). Remove it in the portal."
}
function Remove-RoleAt([string] $scope) {
  $ids = @(az role assignment list --scope $scope --query "[?scope=='$scope'].id" -o tsv 2>$null)
  foreach ($id in $ids) { if ($id) { az role assignment delete --ids $id --output none 2>$null; Write-Host "  removed a role assignment on $(($scope -split '/')[-1])" } }
}

if ($Cleanup) {
  Write-Host 'Removing the transcript asks test pieces'
  Remove-RoleAt "$wsPath/aliases/tcf-access-a"
  Remove-RoleAt "$wsPath/toolServers/tcf-tools-limited"
  foreach ($a in @('tcf-hook-alias', 'tcf-hook-model', 'tcf-hook-mi', 'tcf-step-alias', 'tcf-step-fallback', 'tcf-access-a', 'tcf-access-b', 'tcf-team-platform')) { Remove-Arm "$wsPath/aliases/$a" }
  foreach ($m in @('tcf-nano-hooked', 'tcf-nano-hooked-mi', 'tcf-mini-capped', 'tcf-mini-fallback')) { Remove-Arm "$wsPath/modelProviders/foundry-models/models/$m" }
  foreach ($t in @('tcf-tools-limited', 'tcf-tools-full', 'tcf-tools-hooked')) { Remove-Arm "$wsPath/toolServers/$t" }
  foreach ($k in @('tcf-prod-alpha', 'tcf-prod-beta')) { Remove-Arm "$gwId/apiKeys/$k" }
  az monitor log-analytics workspace data-export delete -g $rg --workspace-name $wsName -n tcf-archive-copy --yes --output none 2>$null
  if ($LASTEXITCODE -eq 0) { Write-Host '  removed the data export rule tcf-archive-copy' }
  az containerapp delete -n $hookApp -g $rg --yes --output none 2>$null
  if ($LASTEXITCODE -eq 0) { Write-Host "  removed $hookApp" }
  $gid = az ad group list --display-name $groupName --query '[0].id' -o tsv 2>$null
  if ($gid) { az ad group delete --group $gid --output none 2>$null; if ($LASTEXITCODE -eq 0) { Write-Host "  removed the group $groupName" } }
  foreach ($p in $allParts) { az deployment group delete -g $rg -n "asks-$p" --output none 2>$null }
  Write-Host 'Done. The archive keeps "protected append writes" allowed: the main template sets it too, for the archive copy.'
  Write-Host 'Exported blobs already in the archive stay: they are write-once until their retention ends.'
  return
}

if (-not $envId) { throw 'The TC-22 environment is not deployed (deployment tc22-litellm). The stand-in decision service runs in it.' }
if (-not $archive) { throw 'No evidence archive storage account found in the resource group.' }

# ---- Deploying one part ----
# Parameters go through a temporary file so the hook secret never appears on a command line.
$envDomain = Invoke-Az containerapp env show --ids $envId --query properties.defaultDomain -o tsv
function Get-PartParams([string] $p, [string] $hookUrl, [string] $hookKey) {
  $v = [ordered]@{ part = $p; gatewayName = $gw; foundryAccountName = $o.foundryName.value }
  switch ($p) {
    'base' { $v.environmentId = $envId; $v.hookKey = $hookKey }
    { $_ -in 'hook-alias', 'hook-model', 'hook-model-mi', 'tools' } { $v.hookUrl = $hookUrl; $v.hookKey = $hookKey }
    'archive' { $v.archiveStorageId = $archive.id; $v.workspaceName = $wsName }
  }
  $f = Join-Path ([IO.Path]::GetTempPath()) "asks-p-$(New-Hex 8).json"
  $j = [ordered]@{ '$schema' = 'https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#'; contentVersion = '1.0.0.0'; parameters = [ordered]@{} }
  foreach ($k in $v.Keys) { $j.parameters[$k] = @{ value = $v[$k] } }
  $j | ConvertTo-Json -Depth 10 | Set-Content -Path $f -Encoding utf8NoBOM
  $f
}
# All the messages in an Azure error, innermost included, without IDs or host names.
function Get-AzError([string] $text) {
  $msgs = [regex]::Matches($text, '"message"\s*:\s*"((?:[^"\\]|\\.)*)"') | ForEach-Object { $_.Groups[1].Value -replace '\\"', '"' }
  $codes = [regex]::Matches($text, '"code"\s*:\s*"([^"]+)"') | ForEach-Object { $_.Groups[1].Value }
  $m = @($msgs | Where-Object { $_ -and $_ -notmatch 'see details|At least one resource deployment operation failed' } | Select-Object -Unique)
  if (-not $m) { $m = @(($text -split "`n" | Where-Object { $_ -match 'ERROR|error' } | Select-Object -First 2)) }
  Protect-Text ("$(@($codes | Select-Object -Unique) -join ', '): $($m -join ' / ')") 400
}
function Deploy-Part([string] $p, [string] $hookUrl, [string] $hookKey) {
  $f = Get-PartParams $p $hookUrl $hookKey
  $errFile = Join-Path ([IO.Path]::GetTempPath()) "asks-e-$(New-Hex 8).txt"
  try {
    Write-Host "  deploying $p"
    $out = az deployment group create -g $rg -n "asks-$p" -f $template -p "@$f" -o json 2>$errFile
    if ($LASTEXITCODE -eq 0) {
      return [pscustomobject]@{ Part = $p; Ok = $true; Detail = 'accepted'; Outputs = ($out | ConvertFrom-Json).properties.outputs }
    }
    $d = Get-AzError (Get-Content -Raw -Path $errFile)
    Write-Host "    refused: $d"
    [pscustomobject]@{ Part = $p; Ok = $false; Detail = $d; Outputs = $null }
  } finally { Remove-Item -Path $f, $errFile -ErrorAction SilentlyContinue }
}

if ($Plan) {
  $planUrl = "https://$hookApp.$envDomain/hook"
  foreach ($p in $parts) {
    Write-Host ''
    Write-Host "==== what-if: $p ===="
    $f = Get-PartParams $p $planUrl 'what-if-placeholder'
    try { az deployment group what-if -g $rg -n "asks-$p" -f $template -p "@$f" } finally { Remove-Item -Path $f -ErrorAction SilentlyContinue }
  }
  if ($Only -eq 'hook') {
    Write-Host ''
    Write-Host 'Nothing was changed. The run will also make about 6 small model calls and 4 tool calls (well under USD 0.01).'
    return
  }
  $pol = $archive.immutableStorageWithVersioning.immutabilityPolicy
  Write-Host ''
  Write-Host 'Nothing was changed. The run will also:'
  Write-Host "  - try to create the Entra group $groupName with you as its only member; if your tenant refuses, use you"
  Write-Host '  - grant AI Gateway Models User on tcf-access-a and AI Gateway Tools User on tcf-tools-limited to that group (or you)'
  if (-not $pol.allowProtectedAppendWrites) { Write-Host "  - allow protected append writes on the archive's immutability policy (it stays $($pol.state))" }
  else { Write-Host "  - leave the archive's immutability policy as it is (protected append writes already allowed)" }
  Write-Host '  - make about 60 to 90 small calls through the gateway with the batch test keys, the product keys and your'
  Write-Host '    Entra sign-in (estimated under USD 0.10), and about 15 tool calls to Microsoft Learn through the gateway'
  Write-Host "  - put about USD $(0.003 * 2 + 0.002) of tiny test budgets on the test models and the team alias (not on any developer)"
  Write-Host 'Running cost after the run: the stand-in scales to zero (no charge idle); data export about USD 0.10 per GB.'
  return
}

# ---- Calls ----
function Send-Call {
  param([string] $Bearer, [hashtable] $Body, [string] $Path = 'chat/completions')
  $h = @{ Authorization = "Bearer $Bearer" }
  try {
    $r = Invoke-WebRequest -Method Post -Uri "$baseUrl/$Path" -Headers $h -ContentType 'application/json' -Body ($Body | ConvertTo-Json -Depth 20) -SkipHttpErrorCheck -TimeoutSec 180
  } catch {
    return [pscustomobject]@{ Status = 0; Detail = 'no response or timeout'; Served = ''; Text = '' }
  }
  $raw = if ($r.Content -is [byte[]]) { [Text.Encoding]::UTF8.GetString($r.Content) } else { "$($r.Content)" }
  $served = (@($r.Headers['x-ms-served-model']) -join ',')
  $res = [pscustomobject]@{ Status = [int]$r.StatusCode; Detail = ''; Served = $served; Text = '' }
  if ($res.Status -ne 200) {
    $msg = if ($raw -match '"message"\s*:\s*"([^"]{0,200})') { $Matches[1] } else { $raw }
    $code = if ($raw -match '"code"\s*:\s*"([^"]+)"') { $Matches[1] } else { '' }
    $res.Detail = Protect-Text "$code $msg".Trim()
    return $res
  }
  try {
    $j = $raw | ConvertFrom-Json -Depth 50
    $res.Text = "$($j.choices[0].message.content)"
    if (-not $res.Served) { $res.Served = "$($j.model)" }
  } catch { }
  $res
}
function Get-Chat([string] $model, [string] $prompt, [int] $max = 400) {
  @{ model = $model; messages = @(@{ role = 'user'; content = $prompt }); max_completion_tokens = $max }
}

# One MCP request with the Streamable HTTP handshake (initialize, notifications/initialized, then the request), as
# in lab 30's call-tool.ps1. Returns the HTTP status, and the JSON-RPC error or result.
function Get-Rpc($r, [int] $id) {
  $text = if ($r.Content -is [byte[]]) { [Text.Encoding]::UTF8.GetString($r.Content) } else { "$($r.Content)" }
  $lines = if ($text -match '(?m)^data:') { $text -split "`r?`n" | Where-Object { $_ -like 'data:*' } | ForEach-Object { $_.Substring(5).Trim() } } else { @($text) }
  foreach ($l in $lines) { try { $m = $l | ConvertFrom-Json -Depth 50 } catch { continue }; if ($m.id -eq $id) { return $m } }
  $null
}
function Invoke-Mcp([string] $Server, [string] $Bearer, [string] $Method, [hashtable] $Params = @{}) {
  $uri = "$hostUrl/default/toolservers/$Server/mcp"
  $h = @{ Authorization = "Bearer $Bearer"; Accept = 'application/json, text/event-stream' }
  $res = [pscustomobject]@{ Status = 0; Error = ''; IsError = $false; Tools = @(); Text = '' }
  function Send-Rpc($msg) { Invoke-WebRequest -Method Post -Uri $uri -Headers $h -ContentType 'application/json' -Body ($msg | ConvertTo-Json -Depth 20 -Compress) -TimeoutSec 120 -SkipHttpErrorCheck }
  try {
    $r = Send-Rpc @{ jsonrpc = '2.0'; id = 1; method = 'initialize'; params = @{ protocolVersion = '2025-06-18'; capabilities = @{}; clientInfo = @{ name = 'asks-tests'; version = '1.0' } } }
    $res.Status = [int]$r.StatusCode
    if ($res.Status -lt 200 -or $res.Status -gt 299) { $b = if ($r.Content -is [byte[]]) { [Text.Encoding]::UTF8.GetString($r.Content) } else { "$($r.Content)" }; $res.Error = Protect-Text "initialize: $b"; return $res }
    $init = Get-Rpc $r 1
    if ($init.result.protocolVersion) { $h['MCP-Protocol-Version'] = $init.result.protocolVersion }
    $sid = @($r.Headers['Mcp-Session-Id']) | Select-Object -First 1
    if ($sid) { $h['Mcp-Session-Id'] = $sid }
    $null = Send-Rpc @{ jsonrpc = '2.0'; method = 'notifications/initialized' }
    $r = Send-Rpc @{ jsonrpc = '2.0'; id = 2; method = $Method; params = $Params }
    $res.Status = [int]$r.StatusCode
    $m = Get-Rpc $r 2
    if (-not $m) { $b = if ($r.Content -is [byte[]]) { [Text.Encoding]::UTF8.GetString($r.Content) } else { "$($r.Content)" }; $res.Error = Protect-Text "no JSON-RPC answer: $b"; return $res }
    if ($m.error) { $res.Error = Protect-Text "$($m.error.code) $($m.error.message)"; return $res }
    if ($Method -eq 'tools/list') { $res.Tools = @($m.result.tools | ForEach-Object { $_.name }) }
    $res.IsError = [bool]$m.result.isError
    $t = (@($m.result.content | Where-Object { $_.type -eq 'text' } | ForEach-Object { $_.text }) -join ' ')
    $res.Text = Protect-Text $t 120
  } catch { $res.Error = Protect-Text "no response: $($_.Exception.Message)" }
  $res
}

# ---- Results ----
$rows = [System.Collections.Generic.List[object]]::new()
function Add-Row([string] $test, [string] $case, [string] $expect, [string] $got) {
  $rows.Add([pscustomobject]@{ Test = $test; Case = $case; Expect = $expect; Got = (Protect-Text $got 260) })
  Write-Host ("  {0,-6} {1,-60} {2}" -f $test, $case, $got)
}
$verdict = [ordered]@{}
$runStart = (Get-Date).ToUniversalTime()
$runEpoch = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()

# ---- Deploy ----
Write-Host 'Deploying the test pieces, one part at a time'
$hookKey = New-Hex 40
$deploy = [ordered]@{}
$deploy['base'] = Deploy-Part 'base' '' $hookKey
$hookUrl = if ($deploy['base'].Ok) { $deploy['base'].Outputs.hookUrl.value } else { "https://$hookApp.$envDomain/hook" }

if ($Only -eq 'all') {
# TC-77 first, so the export has the whole run to copy rows. Learn: an immutable account needs protected append writes.
$pol = $archive.immutableStorageWithVersioning.immutabilityPolicy
$archiveNote = "immutability policy $($pol.state), $($pol.immutabilityPeriodSinceCreationInDays) days; protected append writes before the run: $([bool]$pol.allowProtectedAppendWrites); public network access $($archive.publicNetworkAccess), default action $($archive.networkRuleSet.defaultAction), bypass $($archive.networkRuleSet.bypass); shared key access $($archive.allowSharedKeyAccess)"
if (-not $pol.allowProtectedAppendWrites) {
  $patch = @{ properties = @{ immutableStorageWithVersioning = @{ enabled = $true; immutabilityPolicy = @{ immutabilityPeriodSinceCreationInDays = $pol.immutabilityPeriodSinceCreationInDays; state = $pol.state; allowProtectedAppendWrites = $true } } } }
  $pf = Join-Path ([IO.Path]::GetTempPath()) "asks-s-$(New-Hex 8).json"
  $patch | ConvertTo-Json -Depth 10 | Set-Content -Path $pf -Encoding utf8NoBOM
  $err = az rest --method patch --url "https://management.azure.com$($archive.id)?api-version=2023-05-01" --body "@$pf" -o none 2>&1
  $archiveNote += if ($LASTEXITCODE -eq 0) { '; the run allowed protected append writes' } else { "; allowing protected append writes failed: $(Get-AzError ($err | Out-String))" }
  Remove-Item -Path $pf -ErrorAction SilentlyContinue
}
$deploy['archive'] = Deploy-Part 'archive' '' ''
}
foreach ($p in @($parts | Where-Object { $_ -notin 'base', 'archive' })) {
  $deploy[$p] = Deploy-Part $p $hookUrl $hookKey
}
foreach ($p in $allParts) { if (-not $deploy.Contains($p)) { $deploy[$p] = [pscustomobject]@{ Part = $p; Ok = $false; Skipped = $true; Detail = 'not part of this run'; Outputs = $null } } }

$kA = Invoke-Az rest --method post --url "https://management.azure.com$gwId/apiKeys/$keyA/listSecrets?api-version=$api" --query primaryKey -o tsv
$kB = Invoke-Az rest --method post --url "https://management.azure.com$gwId/apiKeys/$keyB/listSecrets?api-version=$api" --query primaryKey -o tsv
Write-Host 'Waiting a minute for the gateway to load the new pieces'
Start-Sleep -Seconds 60

# ---- Stand-in log lines ----
# Two sources: the running replica's console log, and Log Analytics (a few minutes behind). Each source's outcome is
# kept in $hookRead and written to the results, so a run that reads nothing says why.
$hookRead = @{ Container = 'not read'; Workspace = 'not read' }
function Get-HookLines {
  $errFile = Join-Path ([IO.Path]::GetTempPath()) "asks-err-$(New-Hex 8).txt"
  # az containerapp logs needs the containerapp extension, and accepts --tail 0 to 300 only.
  az extension add -n containerapp --upgrade --only-show-errors --yes 2>$null | Out-Null
  $lines = @(az containerapp logs show -n $hookApp -g $rg --container hook --type console --tail 300 --format text 2>$errFile)
  $hookRead.Container = if ($LASTEXITCODE -ne 0) { "failed: $(Protect-Text "$(Get-Content -Raw $errFile -ErrorAction SilentlyContinue)" 160)" } else { "$(@($lines | Where-Object { "$_" -match 'aghook ' }).Count) stand-in lines" }
  $wsId = Invoke-Az monitor log-analytics workspace show -g $rg -n $wsName --query customerId -o tsv
  $q = "union isfuzzy=true ContainerAppConsoleLogs_CL, ContainerAppConsoleLogs | where TimeGenerated > ago(6h) | extend Line = coalesce(tostring(column_ifexists('Log_s', '')), tostring(column_ifexists('Log', ''))) | where Line has 'aghook ' | project Line"
  $f = Join-Path ([IO.Path]::GetTempPath()) "asks-q-$(New-Hex 8).json"
  @{ query = $q } | ConvertTo-Json -Compress | Set-Content -Path $f -Encoding utf8NoBOM
  $r = az rest --method post --url "https://api.loganalytics.io/v1/workspaces/$wsId/query" --resource 'https://api.loganalytics.io' --body "@$f" -o json 2>$errFile | ConvertFrom-Json
  $hookRead.Workspace = if ($LASTEXITCODE -ne 0) { "failed: $(Protect-Text "$(Get-Content -Raw $errFile -ErrorAction SilentlyContinue)" 160)" } elseif ($r) { "$(@($r.tables[0].rows).Count) stand-in lines (last 6 hours)" } else { 'no answer' }
  Remove-Item -Path $f, $errFile -ErrorAction SilentlyContinue
  if ($r) { $lines += @($r.tables[0].rows | ForEach-Object { $_[0] }) }
  $seen = @{}
  @($lines | ForEach-Object { if ("$_" -match 'aghook (\{.*\})') { $Matches[1] } } | Where-Object { if ($seen[$_]) { $false } else { $seen[$_] = $true; $true } } |
    ForEach-Object { try { $_ | ConvertFrom-Json } catch { } } | Where-Object { $_.t -ge $runEpoch })
}

# ---- TC-70: model-call hook ----
Write-Host 'TC-70: model-call hook'
$hookCalls = @()
foreach ($v in @(@{ Id = 'TC-70a'; Part = 'hook-alias'; Alias = 'tcf-hook-alias'; Where = 'on the alias' }, @{ Id = 'TC-70b'; Part = 'hook-model'; Alias = 'tcf-hook-model'; Where = 'on the model' }, @{ Id = 'TC-70c'; Part = 'hook-model-mi'; Alias = 'tcf-hook-mi'; Where = 'on the model, managed identity' })) {
  if ($deploy[$v.Part].Skipped) { continue }
  if (-not $deploy[$v.Part].Ok) { Add-Row $v.Id "deploy the hook $($v.Where)" 'accepted' "refused: $($deploy[$v.Part].Detail)"; continue }
  Add-Row $v.Id "deploy the hook $($v.Where)" 'accepted' 'accepted'
  $w = Send-Call -Bearer $kA -Body (Get-Chat $v.Alias 'Say ready.' 200)
  Add-Row $v.Id 'warm-up call (the stand-in starts from zero)' 'any' "$($w.Status) $($w.Detail)"
  Start-Sleep -Seconds 20
  $n1 = "tcf-$(New-Hex 8)"; $n2 = "tcf-$(New-Hex 8)"
  $c1 = Send-Call -Bearer $kA -Body (Get-Chat $v.Alias "Reference $n1. Reply with the word ready." 300)
  Add-Row $v.Id 'ordinary prompt' '200, the stand-in sees it' "$($c1.Status) $($c1.Detail)"
  $c2 = Send-Call -Bearer $kA -Body (Get-Chat $v.Alias "Reference $n2. $blockMarker. Reply with the word ready." 300)
  Add-Row $v.Id 'prompt the stand-in denies' 'refused before the model' "$($c2.Status) $($c2.Detail)"
  $hookCalls += [pscustomobject]@{ Id = $v.Id; Ok = $c1.Status; Denied = $c2.Status; N1 = $n1; N2 = $n2 }
}

# ---- TC-73: MCP tool controls, with the tool hook control for TC-70 ----
Write-Host 'TC-73: MCP tool controls'
$toolNames = @{}
if ($deploy['tools'].Ok -and $Only -eq 'hook') {
  $toolNames.search = 'learn_microsoft_docs_search'
} elseif ($deploy['tools'].Ok) {
  $full = Invoke-Mcp 'tcf-tools-full' $kA 'tools/list'
  Add-Row 'TC-73' 'tools/list on the server with no lists' 'every tool' $(if ($full.Error) { "$($full.Status) $($full.Error)" } else { "$($full.Status): $($full.Tools -join ', ')" })
  $toolNames.search = @($full.Tools | Where-Object { $_ -like '*docs_search' }) | Select-Object -First 1
  $toolNames.fetch = @($full.Tools | Where-Object { $_ -like '*docs_fetch' }) | Select-Object -First 1
  $toolNames.sample = @($full.Tools | Where-Object { $_ -like '*code_sample*' }) | Select-Object -First 1
  if (-not $toolNames.search) { $toolNames.search = 'learn_microsoft_docs_search'; $toolNames.fetch = 'learn_microsoft_docs_fetch'; $toolNames.sample = 'learn_microsoft_code_sample_search' }
  $lim = Invoke-Mcp 'tcf-tools-limited' $kA 'tools/list'
  Add-Row 'TC-73' 'tools/list on the limited server (allow *_search, block *code_sample*)' 'search tools; a blocked tool stays listed (the allow list hides, the block list refuses the call)' $(if ($lim.Error) { "$($lim.Status) $($lim.Error)" } else { "$($lim.Status): $($lim.Tools -join ', ')" })
  $search = @{ name = $toolNames.search; arguments = @{ query = 'What is Azure Container Apps?' } }
  $r1 = Invoke-Mcp 'tcf-tools-limited' $kA 'tools/call' $search
  Add-Row 'TC-73' "call $($toolNames.search) (allowed)" 'result returned' "$($r1.Status) $(if ($r1.Error) { $r1.Error } elseif ($r1.IsError) { "isError: $($r1.Text)" } else { 'result returned' })"
  $r2 = Invoke-Mcp 'tcf-tools-limited' $kA 'tools/call' @{ name = $toolNames.sample; arguments = @{ query = 'Azure Functions Python' } }
  Add-Row 'TC-73' "call $($toolNames.sample) (blocked)" 'refused' "$($r2.Status) $(if ($r2.Error) { $r2.Error } elseif ($r2.IsError) { "isError: $($r2.Text)" } else { 'result returned' })"
  $r3 = Invoke-Mcp 'tcf-tools-limited' $kA 'tools/call' @{ name = $toolNames.fetch; arguments = @{ url = 'https://learn.microsoft.com/azure/container-apps/overview' } }
  Add-Row 'TC-73' "call $($toolNames.fetch) (not on the allow list)" 'refused' "$($r3.Status) $(if ($r3.Error) { $r3.Error } elseif ($r3.IsError) { "isError: $($r3.Text)" } else { 'result returned' })"
  # Microsoft, 16 Dec: blockList keeps a tool visible in tools/list and refuses the call; allowList hides the rest.
  $verdict['tools'] = ($lim.Tools.Count -gt 0) -and -not ($lim.Tools | Where-Object { $_ -like '*fetch*' }) -and -not $r1.Error -and -not $r1.IsError -and ($r2.Error -or $r2.IsError) -and ($r3.Error -or $r3.IsError)
}
if ($deploy['tools'].Ok) {
  # The control: lab 30's tool hook on the same stand-in.
  $n3 = "tcf-$(New-Hex 8)"; $n4 = "tcf-$(New-Hex 8)"
  $null = Invoke-Mcp 'tcf-tools-hooked' $kA 'tools/call' @{ name = $toolNames.search; arguments = @{ query = 'warm up' } }
  $h1 = Invoke-Mcp 'tcf-tools-hooked' $kA 'tools/call' @{ name = $toolNames.search; arguments = @{ query = "Azure Container Apps $n3" } }
  Add-Row 'TC-73' 'tool hook control: ordinary tool call' 'result returned, the stand-in sees it' "$($h1.Status) $(if ($h1.Error) { $h1.Error } elseif ($h1.IsError) { "isError: $($h1.Text)" } else { 'result returned' })"
  $h2 = Invoke-Mcp 'tcf-tools-hooked' $kA 'tools/call' @{ name = $toolNames.search; arguments = @{ query = "Azure Container Apps $n4 $blockMarker" } }
  Add-Row 'TC-73' 'tool hook control: call the stand-in denies' 'refused' "$($h2.Status) $(if ($h2.Error) { $h2.Error } elseif ($h2.IsError) { "isError: $($h2.Text)" } else { 'result returned' })"
  $hookCalls += [pscustomobject]@{ Id = 'TC-73 control'; Ok = $h1.Status; Denied = $h2.Status; N1 = $n3; N2 = $n4
    OkPassed = (-not $h1.Error -and -not $h1.IsError); DeniedRefused = [bool]($h2.Error -or $h2.IsError) }
} else { Add-Row 'TC-73' 'deploy the test tool servers' 'accepted' "refused: $($deploy['tools'].Detail)" }

# What the stand-in saw, per call. The replica is still up, so its own log answers first.
Write-Host 'Reading the stand-in log'
$hookLines = @()
for ($i = 1; $i -le 20; $i++) {
  $hookLines = @(Get-HookLines)
  $want = @($hookCalls | ForEach-Object { $_.N1 })
  if (@($want | Where-Object { $n = $_; $hookLines | Where-Object { $_.runs -contains $n } }).Count -ge $want.Count) { break }
  Start-Sleep -Seconds 30
}
$hookShape = ''
foreach ($hc in $hookCalls) {
  $l1 = @($hookLines | Where-Object { $_.runs -contains $hc.N1 })
  $l2 = @($hookLines | Where-Object { $_.runs -contains $hc.N2 })
  $p1 = (@($l1 | ForEach-Object { $_.point }) | Select-Object -Unique) -join ', '
  $p2 = (@($l2 | ForEach-Object { "$($_.point) $($_.decision)" }) | Select-Object -Unique) -join ', '
  Add-Row $hc.Id 'what the stand-in saw for the ordinary call' 'pre and post points' $(if ($l1) { "$($l1.Count) calls: $p1" } else { 'not in the log lines read back' })
  Add-Row $hc.Id 'what the stand-in saw for the denied call' 'pre point, deny' $(if ($l2) { "$($l2.Count) calls: $p2" } else { 'not in the log lines read back' })
  if ($hc.Id -like 'TC-70*' -and $l1 -and -not $hookShape) { $hookShape = "fields the gateway sends on a model call: $((@($l1)[0].keys) -join ', ')" }
}
Add-Row 'TC-70' 'stand-in log lines read back for this run' 'some' "$($hookLines.Count)"
Add-Row 'TC-70' 'where the stand-in log was read' 'lines from either source' "container log: $($hookRead.Container); Log Analytics: $($hookRead.Workspace)"
$rejected = @($hookLines | Where-Object { $_.auth -eq 'rejected' }).Count
if ($rejected) { Add-Row 'TC-70' 'stand-in calls with a wrong or missing secret' '0' "$rejected" }
$postNoMarker = @($hookLines | Where-Object { "$($_.point)" -match 'post_model' }).Count
$modelOk = @($hookCalls | Where-Object { $_.Id -like 'TC-70*' } | Where-Object {
  $hc = $_; $_.Ok -eq 200 -and $_.Denied -ne 200 -and @($hookLines | Where-Object { $_.runs -contains $hc.N1 -and "$($_.point)" -match 'model' }).Count -gt 0 })
$verdict['hook'] = $modelOk.Count -gt 0
$verdict['hookDeployed'] = $deploy['hook-alias'].Ok -or $deploy['hook-model'].Ok -or $deploy['hook-model-mi'].Ok
$ctl = $hookCalls | Where-Object Id -eq 'TC-73 control' | Select-Object -First 1
# Only the stand-in knows the block marker, so "ordinary call answered, marked call refused" shows it decided, even if
# its log lines can't be read back.
$verdict['hookControlSeen'] = [bool]($ctl -and @($hookLines | Where-Object { $_.runs -contains $ctl.N1 }).Count -gt 0)
$verdict['hookControl'] = [bool]($ctl -and ($verdict['hookControlSeen'] -or ($ctl.OkPassed -and $ctl.DeniedRefused)))
$controlText = if ($verdict['hookControlSeen']) { 'Works: the stand-in saw both tool calls and decided them.' } else { 'Works, shown by behaviour: the ordinary tool call returned and the marked one was refused ("blocked by a policy before execution"), which only the stand-in''s deny causes. Its log lines were not read back in this run.' }

if ($Only -eq 'all') {
# ---- TC-71: cheaper model when the budget runs out ----
function Invoke-StepDown([string] $id, [string] $alias, [string] $bearer, [string] $keyName) {
  $first = ''; $out = [pscustomobject]@{ Switched = $false; Saw403 = $false; Calls = 0; First = ''; Then = ''; Detail = '' }
  for ($i = 1; $i -le $MaxBudgetCalls; $i++) {
    $c = Send-Call -Bearer $bearer -Body (Get-Chat $alias 'Write about 200 words on why code review matters.' 800)
    $out.Calls = $i
    if ($c.Status -eq 200 -and -not $first) { $first = $c.Served; $out.First = $first }
    if ($c.Status -eq 403) { $out.Saw403 = $true; $out.Detail = $c.Detail; break }
    if ($c.Status -eq 200 -and $first -and $c.Served -ne $first) { $out.Switched = $true; $out.Then = $c.Served; break }
    if ($c.Status -ne 200) { $out.Detail = "$($c.Status) $($c.Detail)"; if ($i -ge 3 -and -not $first) { break } }
  }
  Add-Row $id "$keyName calls $alias until its budget on gpt-5-mini is spent" "moves to $cheap with no 403" ("$($out.Calls) calls; first served by $($out.First); " + $(if ($out.Switched) { "then served by $($out.Then), no 403" } elseif ($out.Saw403) { "then 403: $($out.Detail)" } else { "no switch and no 403 within $MaxBudgetCalls calls $($out.Detail)" }))
  $out
}
Write-Host 'TC-71: cheaper model when the budget runs out'
$s71a = $null; $s71b = $null
if ($deploy['step-alias'].Ok) {
  $s71a = Invoke-StepDown 'TC-71a' 'tcf-step-alias' $kA $keyA
  if ($s71a.Switched) {
    $o2 = Send-Call -Bearer $kB -Body (Get-Chat 'tcf-step-alias' 'Say ready.' 300)
    Add-Row 'TC-71a' "$keyB (budget not spent) calls tcf-step-alias right after" 'still gpt-5-mini' "$($o2.Status), served by $($o2.Served)"
    $verdict['stepSideEffect'] = $o2.Status -eq 200 -and $o2.Served -eq $s71a.Then
  }
} else { Add-Row 'TC-71a' 'deploy a budget on the model and a 403 rule on the alias' 'accepted' "refused: $($deploy['step-alias'].Detail)" }
if ($deploy['step-fallback'].Ok) { $s71b = Invoke-StepDown 'TC-71b' 'tcf-step-fallback' $kB $keyB }
else { Add-Row 'TC-71b' 'deploy a budget and a fallback policy on the model' 'accepted' "refused: $($deploy['step-fallback'].Detail)" }
$verdict['step'] = [bool](($s71a -and $s71a.Switched) -or ($s71b -and $s71b.Switched))

# ---- TC-76: shared team budget ----
Write-Host 'TC-76: shared team budget'
$verdict['team'] = $false
if ($deploy['team'].Ok) {
  $n = 0; $stop = $null
  for ($i = 1; $i -le 40; $i++) {
    $c = Send-Call -Bearer $kA -Body (Get-Chat 'tcf-team-platform' 'Write about 150 words on pair programming.' 600)
    $n = $i
    if ($c.Status -eq 403) { $stop = $c; break }
    if ($c.Status -ne 200 -and $i -ge 3) { $stop = $c; break }
  }
  Add-Row 'TC-76' "$keyA calls the team alias until the team budget is spent" '403 after a few calls' $(if ($stop) { "$n calls, then $($stop.Status) $($stop.Detail)" } else { "no stop within 40 calls" })
  $b1 = Send-Call -Bearer $kB -Body (Get-Chat 'tcf-team-platform' 'Say ready.' 300)
  Add-Row 'TC-76' "$keyB's first call to the team alias" '403: the budget is shared' "$($b1.Status) $($b1.Detail)"
  $b2 = Send-Call -Bearer $kB -Body (Get-Chat $cheap 'Say ready.' 300)
  Add-Row 'TC-76' "$keyB on $cheap (not the team alias)" '200' "$($b2.Status) $($b2.Detail)"
  $verdict['team'] = $stop -and $stop.Status -eq 403 -and $b1.Status -eq 403 -and $b2.Status -eq 200
} else { Add-Row 'TC-76' 'deploy a shared cost limit on an alias' 'accepted' "refused: $($deploy['team'].Detail)" }

# ---- TC-72: cost per product (calls now, logs read at the end) ----
Write-Host 'TC-72: cost per product'
$productSent = @{}
if ($deploy['products'].Ok) {
  foreach ($pr in @(@{ K = 'tcf-prod-alpha'; M = $cheap; N = 3 }, @{ K = 'tcf-prod-beta'; M = 'gpt-5-mini'; N = 2 })) {
    $sec = Invoke-Az rest --method post --url "https://management.azure.com$gwId/apiKeys/$($pr.K)/listSecrets?api-version=$api" --query primaryKey -o tsv
    $ok = 0
    for ($i = 1; $i -le $pr.N + 4 -and $ok -lt $pr.N; $i++) {
      $c = Send-Call -Bearer $sec -Body (Get-Chat $pr.M 'Write two sentences on test coverage.' 400)
      if ($c.Status -eq 200) { $ok++ } else { Start-Sleep -Seconds 15 }
    }
    $productSent[$pr.K] = $ok
    Add-Row 'TC-72' "$($pr.K) calls $($pr.M)" "$($pr.N) answered" "$ok answered"
  }
} else { Add-Row 'TC-72' 'deploy two product keys' 'accepted' "refused: $($deploy['products'].Detail)" }

# ---- TC-74 and TC-75: access by Entra sign-in ----
Write-Host 'TC-74 and TC-75: tool and model access by Entra sign-in'
$verdict['access'] = $false; $verdict['toolRights'] = $false
$oid = az ad signed-in-user show --query id -o tsv 2>$null
$token = az account get-access-token --scope 'https://ai.gateway.azure.com/Data.All' --query accessToken -o tsv 2>$null
if (-not $oid -or -not $token) {
  Add-Row 'TC-75' 'your Entra sign-in for the gateway' 'object ID and token' "$(if (-not $oid) { 'no object ID from az ad signed-in-user show' }) $(if (-not $token) { 'no token for the gateway scope' })"
} elseif (-not $deploy['access'].Ok) {
  Add-Row 'TC-75' 'deploy the two access aliases' 'accepted' "refused: $($deploy['access'].Detail)"
} else {
  # A broader runtime role would make the "no access" checks pass for the wrong reason, so it is reported.
  $runtimeRoles = @('AI Gateway User', 'AI Gateway Models User', 'AI Gateway Tools User')
  $broad = @(az role assignment list --assignee $oid --all --include-inherited --include-groups --query "[].{r:roleDefinitionName, s:scope}" -o json 2>$null | ConvertFrom-Json |
    Where-Object { $_.r -in $runtimeRoles -and ($gwId.StartsWith($_.s, [StringComparison]::OrdinalIgnoreCase) -or $_.s -ieq $wsPath) })
  Add-Row 'TC-75' 'runtime roles you already hold on the whole gateway or workspace' 'none' $(if ($broad) { (@($broad | ForEach-Object { $_.r }) -join ', ') + ': the no-access checks below are not conclusive' } else { 'none' })
  $principal = $oid; $ptype = 'User'
  $gid = az ad group list --display-name $groupName --query '[0].id' -o tsv 2>$null
  if (-not $gid) { $gerr = az ad group create --display-name $groupName --mail-nickname $groupName --query id -o tsv 2>&1; if ($LASTEXITCODE -eq 0) { $gid = "$gerr".Trim() } }
  if ($gid) {
    az ad group member add --group $gid --member-id $oid --output none 2>$null
    $principal = $gid; $ptype = 'Group'
    Add-Row 'TC-75' "create the Entra group $groupName with you as its member" 'created' 'created'
  } else { Add-Row 'TC-75' "create the Entra group $groupName" 'created' "refused, so the roles go to you directly: $(Get-AzError ($gerr | Out-String))" }
  function Grant([string] $pid_, [string] $type, [string] $role, [string] $scope) {
    $e = az role assignment create --assignee-object-id $pid_ --assignee-principal-type $type --role $role --scope $scope -o none 2>&1
    if ($LASTEXITCODE -ne 0) { return (Get-AzError ($e | Out-String)) } ''
  }
  $g1 = Grant $principal $ptype $roleModels "$wsPath/aliases/tcf-access-a"
  Add-Row 'TC-75' "AI Gateway Models User on tcf-access-a for the $($ptype.ToLower())" 'granted' $(if ($g1) { "refused: $g1" } else { 'granted' })
  if ($deploy['tools'].Ok) {
    $g2 = Grant $principal $ptype $roleTools "$wsPath/toolServers/tcf-tools-limited"
    Add-Row 'TC-74' "AI Gateway Tools User on tcf-tools-limited for the $($ptype.ToLower())" 'granted' $(if ($g2) { "refused: $g2" } else { 'granted' })
  }
  # Role assignments take a few minutes to apply. A group's new member may need a new sign-in for the token to carry
  # it, so if the group grant never applies, the run grants you directly and says so.
  function Wait-Access([string] $label) {
    $deadline = (Get-Date).AddMinutes($RoleWaitMinutes); $last = $null
    do {
      $script:token = az account get-access-token --scope 'https://ai.gateway.azure.com/Data.All' --query accessToken -o tsv 2>$null
      $last = Send-Call -Bearer $script:token -Body (Get-Chat 'tcf-access-a' 'Say ready.' 300)
      if ($last.Status -eq 200) { return $last }
      Start-Sleep -Seconds 30
    } while ((Get-Date) -lt $deadline)
    $last
  }
  $a1 = Wait-Access $ptype
  if ($a1.Status -ne 200 -and $ptype -eq 'Group') {
    Add-Row 'TC-75' "tcf-access-a with your sign-in, role on the group, after $RoleWaitMinutes minutes" '200' "$($a1.Status) $($a1.Detail); granting you directly instead"
    $null = Grant $oid 'User' $roleModels "$wsPath/aliases/tcf-access-a"
    if ($deploy['tools'].Ok) { $null = Grant $oid 'User' $roleTools "$wsPath/toolServers/tcf-tools-limited" }
    $ptype = 'User (after the group grant did not apply)'
    $a1 = Wait-Access 'User'
  }
  Add-Row 'TC-75' 'tcf-access-a with your sign-in (role granted)' '200' "$($a1.Status) $($a1.Detail)"
  $a2 = Send-Call -Bearer $token -Body (Get-Chat 'tcf-access-b' 'Say ready.' 300)
  Add-Row 'TC-75' 'tcf-access-b with your sign-in (no role)' '403' "$($a2.Status) $($a2.Detail)"
  $a3 = Send-Call -Bearer $kA -Body (Get-Chat 'tcf-access-b' 'Say ready.' 300)
  Add-Row 'TC-75' "tcf-access-b with the API key $keyA" 'shows whether keys follow the roles' "$($a3.Status) $($a3.Detail)"
  $verdict['access'] = $a1.Status -eq 200 -and $a2.Status -eq 403 -and -not $broad
  $verdict['accessKeyBypass'] = $a3.Status -eq 200
  $verdict['accessPrincipal'] = if ($ptype -eq 'Group') { 'a test Entra group with you as its member' } elseif ($ptype -eq 'User') { 'you directly (the tenant refused to create a group)' } else { 'you directly, after the grant on the test group did not apply' }
  if ($deploy['tools'].Ok) {
    $t1 = $null
    for ($i = 1; $i -le 10; $i++) { $t1 = Invoke-Mcp 'tcf-tools-limited' $token 'tools/list'; if (-not $t1.Error) { break }; Start-Sleep -Seconds 30 }
    Add-Row 'TC-74' 'tools/list on tcf-tools-limited with your sign-in (role granted)' 'search tools' $(if ($t1.Error) { "$($t1.Status) $($t1.Error)" } else { "$($t1.Status): $($t1.Tools -join ', ')" })
    $t2 = Invoke-Mcp 'tcf-tools-full' $token 'tools/list'
    Add-Row 'TC-74' 'tools/list on tcf-tools-full with your sign-in (no role)' '403' $(if ($t2.Error) { "$($t2.Status) $($t2.Error)" } else { "$($t2.Status): $($t2.Tools -join ', ')" })
    $verdict['toolRights'] = -not $t1.Error -and ($t2.Status -eq 403 -or $t2.Status -eq 401) -and -not $broad
  }
}

# ---- Logs: TC-72 spend per product, TC-77 archive ----
function Get-Rows([string] $q) {
  $wsId = Invoke-Az monitor log-analytics workspace show -g $rg -n $wsName --query customerId -o tsv
  $f = Join-Path ([IO.Path]::GetTempPath()) "asks-q-$(New-Hex 8).json"
  try {
    @{ query = $q } | ConvertTo-Json -Compress | Set-Content -Path $f -Encoding utf8NoBOM
    $r = az rest --method post --url "https://api.loganalytics.io/v1/workspaces/$wsId/query" --resource 'https://api.loganalytics.io' --body "@$f" -o json 2>$null | ConvertFrom-Json
  } finally { Remove-Item -Path $f -ErrorAction SilentlyContinue }
  if (-not $r) { return @() }
  $cols = @($r.tables[0].columns.name)
  foreach ($row in $r.tables[0].rows) { $h = [ordered]@{}; for ($i = 0; $i -lt $cols.Count; $i++) { $h[$cols[$i]] = $row[$i] }; [pscustomobject]$h }
}
# The product comes from the key's display name, the way the RUNBOOK query takes the team from the parameters file.
$productMap = @{}
foreach ($k in @('tcf-prod-alpha', 'tcf-prod-beta')) {
  $dn = az rest --method get --url "https://management.azure.com$gwId/apiKeys/$($k)?api-version=$api" --query properties.displayName -o tsv 2>$null
  if ("$dn" -match 'product=(\w+)') { $productMap[$k] = $Matches[1] }
}
$prodQ = @"
let products = datatable(key:string, product:string)[$((@($productMap.Keys | ForEach-Object { "'$_','$($productMap[$_])'" })) -join ',')];
OTelLogs
| where TimeGenerated >= datetime($($runStart.AddMinutes(-5).ToString('o')))
| where isnotempty(tostring(Attributes["gen_ai.request.model"]))
| extend key = tostring(split(tostring(Attributes["azure.ai_gateway.api_key_id"]), "/")[-1]),
         model = tostring(Attributes["gen_ai.request.model"]),
         usd = todouble(Attributes["azure.ai_gateway.client.token.cost"]),
         status = toint(Attributes["http.response.status_code"])
| where key startswith 'tcf-prod-' and status == 200
| lookup kind=leftouter products on key
| summarize Usd = round(sum(usd), 6), Calls = count() by product, key, model
| order by product asc
"@
function Get-Containers { @((az rest --method get --url "https://management.azure.com$($archive.id)/blobServices/default/containers?api-version=2023-05-01" -o json 2>$null | ConvertFrom-Json).value | ForEach-Object { $_.name } | Where-Object { $_ -like 'am-*' }) }
Write-Host "Waiting for the logs and the archive copy (up to $LogWaitMinutes minutes)"
$prodRows = @(); $containers = @()
$wantProd = ($productSent.Values | Measure-Object -Sum).Sum
$deadline = (Get-Date).ToUniversalTime().AddMinutes($LogWaitMinutes)
do {
  if ($deploy['products'].Ok) { $prodRows = @(Get-Rows $prodQ) }
  if ($deploy['archive'].Ok) { $containers = @(Get-Containers) }
  $prodDone = -not $deploy['products'].Ok -or (($prodRows | Measure-Object -Property Calls -Sum).Sum -ge $wantProd)
  $archDone = -not $deploy['archive'].Ok -or ($containers.Count -ge 2)
  if ($prodDone -and $archDone) { break }
  Start-Sleep -Seconds 60
} while ((Get-Date).ToUniversalTime() -lt $deadline)

if ($deploy['products'].Ok) {
  foreach ($r in $prodRows) { Add-Row 'TC-72' "spend for product $($r.product) ($($r.key), $($r.model))" "$($productSent[$r.key]) calls, cost above 0" "$($r.Calls) calls, USD $($r.Usd)" }
  if (-not $prodRows) { Add-Row 'TC-72' 'spend per product from the gateway logs' 'rows' "no rows within $LogWaitMinutes minutes" }
  $verdict['products'] = $prodRows.Count -gt 0 -and -not @($productSent.Keys | Where-Object { $k = $_; (($prodRows | Where-Object key -eq $k | Measure-Object -Property Calls -Sum).Sum) -ne $productSent[$k] }) -and -not @($prodRows | Where-Object { [double]$_.Usd -le 0 })
}
Add-Row 'TC-77' 'the archive account before the copy' 'protected append writes allowed' $archiveNote
if ($deploy['archive'].Ok) {
  $exp = az monitor log-analytics workspace data-export show -g $rg --workspace-name $wsName -n tcf-archive-copy -o json 2>$null | ConvertFrom-Json
  Add-Row 'TC-77' 'data export rule tcf-archive-copy' 'enabled, OTelLogs and OTelSpans' "enabled $($exp.enable), tables $(@($exp.tableNames) -join ', ')"
  Add-Row 'TC-77' 'containers the export wrote in the archive' 'am-otellogs, am-otelspans' $(if ($containers) { $containers -join ', ' } else { "none within $LogWaitMinutes minutes" })
  $verdict['archive'] = ($containers -contains 'am-otellogs')
} else { Add-Row 'TC-77' 'deploy the data export rule' 'accepted' "refused: $($deploy['archive'].Detail)" }

}
# ---- Write the results ----
function Get-Verdict([bool] $ok, [string] $yes, [string] $no, [string] $by = 'on the gateway') { if ($ok) { "Proven $by. $yes" } else { $no } }
$verdict['hookMi'] = $deploy['hook-model-mi'].Ok
$summary = if ($Only -eq 'hook') { @(
  ,@('Model-call hook, managed identity (TC-70c)', $(if ($verdict['hook']) { 'Proven on the gateway: the stand-in saw the model call and its deny stopped the call.' } elseif ($verdict['hookMi']) { 'The gateway accepted the hook but did not call it on model calls, or did not enforce its deny. See the rows.' } else { 'The gateway refused the model-call hook with managed identity too. See the deploy rows for its message.' }), $(if ($verdict['hook']) { 'No' } else { 'Yes, last resort: a LiteLLM guardrail on route 2, until the gateway supports it' }))
  ,@('Tool hook on the same stand-in, the control (TC-73)', $(if ($verdict['hookControl']) { $controlText } else { 'Did not reach the stand-in either: see the rows.' }), 'No')
) } else { @(
  ,@('Model-call hook for the prompt monitoring tool (TC-70)', $(if ($verdict['hook']) { 'Proven on the gateway: the stand-in saw the model call and its deny stopped the call.' } elseif ($verdict['hookDeployed']) { 'The gateway accepted the hook but did not call it on model calls, or did not enforce its deny. See the rows.' } else { 'The gateway refused the model-call hook. See the deploy rows for its message.' }), $(if ($verdict['hook']) { 'No' } else { 'Yes, last resort: a LiteLLM guardrail on route 2, until the gateway supports it' }))
  ,@('Tool hook on the same stand-in, the control (TC-73)', $(if ($verdict['hookControl']) { "$controlText The stand-in and the network path are fine." } else { 'Did not reach the stand-in either: the result for TC-70 may be the network path, not the gateway. See the rows.' }), 'No')
  ,@('Cheaper model when a budget runs out (TC-71)', $(if ($verdict['step']) { "Proven on the gateway: the alias moved to the cheaper model with no 403.$(if ($verdict['stepSideEffect']) { ' But the rule took the expensive model out for every caller for 5 minutes, not just the one whose budget was spent.' })" } else { 'Not automatic on the gateway: the caller gets the 403. The documented way (lab 25) is a budget on the expensive alias and the developer switches to the cheaper alias.' }), $(if ($verdict['step']) { 'No' } else { 'Only if the manual switch is not acceptable: LiteLLM deployment budgets on route 2' }))
  ,@('Cost per product (TC-72)', (Get-Verdict ([bool]$verdict['products']) 'One key per product; spend per product from the gateway logs.' 'Not proven yet. See the rows.'), 'No')
  ,@('MCP tool blocking (TC-73)', (Get-Verdict ([bool]$verdict['tools']) 'Allow and block lists hide and refuse tools.' 'Not proven yet. See the rows.'), 'No')
  ,@('Per-user tool rights (TC-74)', (Get-Verdict ([bool]$verdict['toolRights']) 'AI Gateway Tools User on one MCP server; another server answers 403.' 'Not proven yet. See the rows.'), 'No')
  ,@('Model access by developer group (TC-75)', (Get-Verdict ([bool]$verdict['access']) "AI Gateway Models User on one alias, granted to: $($verdict['accessPrincipal']).$(if ($verdict['accessKeyBypass']) { ' API keys still reach every alias, so this needs Entra sign-in.' })" 'Not proven yet. See the rows.'), 'No')
  ,@('Team budget (TC-76)', (Get-Verdict ([bool]$verdict['team']) 'One budget shared by every caller of the team alias.' 'Not proven yet. See the rows.'), 'No')
  ,@('Copy logs into the write-once archive (TC-77)', (Get-Verdict ([bool]$verdict['archive']) 'A data export rule writes the gateway tables to the archive. The gateway has no archive feature of its own.' 'Not proven yet. See the rows.' 'with Log Analytics'), 'No')
) }
$L = [System.Collections.Generic.List[string]]::new()
$L.Add("Run on $($runStart.ToString('d MMM yyyy HH:mm')) UTC in ``aigw-$EnvName``.")
$L.Add('')
$L.Add('| Ask | What the gateway did | LiteLLM needed |'); $L.Add('|---|---|---|')
foreach ($s in $summary) { $L.Add("| $($s[0]) | $($s[1]) | $($s[2]) |") }
$L.Add('')
$L.Add('**Deploying each part.** A refused part is a result: the message is the gateway''s own.')
$L.Add(''); $L.Add('| Part | Result |'); $L.Add('|---|---|')
foreach ($k in $deploy.Keys) { if ($deploy[$k].Skipped) { continue }; $L.Add("| $k | $(if ($deploy[$k].Ok) { 'accepted' } else { "refused: $($deploy[$k].Detail)" }) |") }
if ($hookShape) { $L.Add(''); $L.Add("**Model-call context.** $(Protect-Text $hookShape 400)") }
$L.Add('')
$L.Add('**Every case.**')
$L.Add(''); $L.Add('| Test | Case | Expected | Result |'); $L.Add('|---|---|---|---|')
foreach ($r in $rows) { $L.Add("| $($r.Test) | $(Protect-Text $r.Case 120) | $(Protect-Text $r.Expect 80) | $($r.Got) |") }

$doc = Get-Content -Raw -Path $evidence
$section = if ($Only -eq 'hook') { 'asks-hook' } else { 'asks' }
$start = "<!-- $($section):start -->"; $end = "<!-- $($section):end -->"
$i0 = $doc.IndexOf($start); $i1 = $doc.IndexOf($end)
if ($i0 -lt 0 -or $i1 -lt 0) { throw "docs/evidence-asks.md has no $start / $end markers." }
$doc = $doc.Substring(0, $i0 + $start.Length) + "`n" + ($L -join "`n") + "`n" + $doc.Substring($i1)
Set-Content -Path $evidence -Value $doc -NoNewline -Encoding utf8NoBOM
Write-Host ''
Write-Host 'Results written to docs/evidence-asks.md. The test pieces stay deployed; remove them with -Cleanup when you are done.'
