# Runbook

PowerShell 7 and Azure CLI 2.70 or later. Run from the repository root. Deploy to non-production first.

## 1. Prepare

```powershell
$envName = 'nonprod'                                   # or prod
$params = "infra/parameters/$envName.local.json"
Copy-Item "infra/parameters/$envName.parameters.json" $params   # then fill in location, emails, developers
az login
az account set --subscription '<subscription name or ID>'
az account show -o table
```

Register the resource providers once per subscription:

```powershell
'Microsoft.ApiManagement','Microsoft.CognitiveServices','Microsoft.Network','Microsoft.OperationalInsights',
'Microsoft.Insights','Microsoft.Monitor','Microsoft.Storage','Microsoft.Consumption','Microsoft.PolicyInsights' |
  ForEach-Object { az provider register -n $_ --wait }
```

Check every model in the parameters file is offered in the region and is not deprecated or retiring within 90
days (Foundry also needs GlobalStandard quota for each):

```powershell
$region = (Get-Content $params | ConvertFrom-Json).parameters.location.value
$cutoff = (Get-Date).AddDays(90)
$catalog = az cognitiveservices model list -l $region -o json | ConvertFrom-Json
(Get-Content $params | ConvertFrom-Json).parameters.models.value | ForEach-Object {
  $m = $_
  $hit = $catalog | Where-Object { $_.model.name -eq $m.model -and $_.model.version -eq $m.version } | Select-Object -First 1
  $retire = $hit.model.deprecation.inference
  $state = if (-not $hit) { "NOT OFFERED in $region" }
    elseif ($hit.model.lifecycleStatus -match 'Deprecat') { "DEPRECATED ($($hit.model.lifecycleStatus), $retire)" }
    elseif ($retire -and [datetime]$retire -lt $cutoff) { "RETIRING $retire" }
    else { 'ok' }
  '{0,-26} {1}' -f $m.name, $state
}
```

Every line must say `ok`. Otherwise replace that model with the one Microsoft names on the
[model retirement schedule](https://learn.microsoft.com/azure/foundry/openai/concepts/model-retirement-schedule),
or remove it from the parameters file.

## 2. Deploy

```powershell
$name = "aigw-$envName"
az deployment sub what-if -n $name -l $region -f infra/main.bicep -p "@$params"
az deployment sub create  -n $name -l $region -f infra/main.bicep -p "@$params"
$o = az deployment sub show -n $name --query properties.outputs -o json | ConvertFrom-Json
$rg = $o.resourceGroupName.value; $gw = $o.gatewayName.value
```

`what-if` support for the AI Gateway resource type is unverified. If it errors on that resource only, continue.

Then turn on the per-developer dollar budget. It is a gateway-scope policy, one counter per developer across every
model (Claude included once it is added), and Bicep can't set it: the gateway's default workspace accepts only
PATCH. The script reads the current policies, updates the budget in place (same id, so spend so far is kept) and
writes them back. Safe to re-run.

```powershell
./scripts/set-gateway-policies.ps1 -ResourceGroup $rg -GatewayName $gw `
  -PoliciesJson ($o.gatewayPolicies.value | ConvertTo-Json -Depth 10 -Compress -AsArray)
```

## 3. Connect telemetry

Bicep can't finish this step: Azure creates the OTLP endpoints a few minutes after ingestion is turned on, and the
gateway needs a role on the data collection rule. The script waits, grants and deploys the exporter. Safe to re-run.

```powershell
./scripts/connect-telemetry.ps1 -ResourceGroup $rg -GatewayName $gw `
  -AppInsightsId $o.appInsightsId.value -GatewayPrincipalId $o.gatewayPrincipalId.value
```

## 4. Hand out developer keys

Keys come from the `developers` parameter. Add a developer there and redeploy (step 2) to create a key.

```powershell
$gwId = az resource show -g $rg -n $gw --resource-type Microsoft.ApiManagement/aigateways --query id -o tsv
$key = az rest --method post --url "https://management.azure.com$gwId/apiKeys/<key name>/listSecrets?api-version=2026-11-01" --query primaryKey -o tsv
```

Give the value to the developer through a secure channel. Don't print it in shared sessions.

| Tool | Setting |
|---|---|
| Claude Code | `ANTHROPIC_BASE_URL` = the `anthropicBaseUrl` output, `ANTHROPIC_AUTH_TOKEN` = the key |
| Codex, OpenCode | base URL = the `gatewayUrl` output, key as `Authorization: Bearer <key>` |

## 5. Verify

```powershell
$b = '{"model":"gpt-5-mini","messages":[{"role":"user","content":"Say hello in five words."}]}'
Invoke-RestMethod -Method Post -Uri "$($o.gatewayUrl.value)/chat/completions" `
  -Headers @{ Authorization = "Bearer $key" } -ContentType application/json -Body $b
```

A `choices` array with an answer means the gateway reached Foundry with its managed identity (TC-01). Then run the
rest of [docs/test-plan.md](docs/test-plan.md). In non-production, `dev-example-two` has a USD 5 budget, so TC-04
(403 when the budget is reached) is quick to show.

## 6. Add Claude

Claude deployments need Marketplace terms that belong to Acme, so the template doesn't create them. The simplest
path: in the Foundry portal, open the account this template created (`$o.foundryName.value`), deploy these six
Claude models (Global Standard) and accept the terms: claude-opus-5-5, claude-sonnet-5-5, claude-haiku-5-5,
claude-opus-5, claude-sonnet-5, claude-opus-4-8. They are every Azure-hosted Claude model that is GA and not
retiring soon (claude-haiku-4-5 retires 2027-02-22, claude-opus-5-5-fast 2027-01-15). Acme has seven Claude aliases;
use Acme's own names when they share them. The gateway's identity already has access to that account. Then publish them with
the same token limit and content safety. The gateway-scope budget from step 2 already covers them:

```powershell
az extension add -n aigateway --upgrade
./scripts/import-claude.ps1 -ResourceGroup $rg -GatewayName $gw `
  -FoundryResourceGroup $rg -FoundryAccount $o.foundryName.value `
  -Deployments 'claude-opus-5-5','claude-sonnet-5-5','claude-haiku-5-5','claude-opus-5','claude-sonnet-5','claude-opus-4-8' `
  -PoliciesJson ($o.aliasPolicies.value | ConvertTo-Json -Depth 6 -Compress)
```

## 7. Run it end to end with a coding agent

This is what an Acme developer does every day (rows 1 to 3, 14, 18, 21, 22, 26). Use the non-production
environment and the key for `dev-example-two`: its USD 5 budget runs out during the session, so you see the stop.

**a. Set up the agent** in the same PowerShell session, so `$o` and `$key` (from step 4) are still set.

| Agent | Setup |
|---|---|
| Claude Code (needs step 6) | `$env:ANTHROPIC_BASE_URL = $o.anthropicBaseUrl.value`<br>`$env:ANTHROPIC_AUTH_TOKEN = $key`<br>`$env:ANTHROPIC_MODEL = 'claude-sonnet-5-5'`<br>`$env:ANTHROPIC_DEFAULT_HAIKU_MODEL = 'claude-haiku-5-5'` (or another alias you published)<br>then run `claude` |
| Codex | `$env:ACME_GATEWAY_KEY = $key`, then add the block below to `~/.codex/config.toml` and run `codex` |
| OpenCode | `$env:ACME_GATEWAY_KEY = $key`, then put the JSON below in `opencode.json` in the project folder and run `opencode` |

```toml
# ~/.codex/config.toml (Responses API, row 2)
model = "gpt-5.3-codex"
model_provider = "acme-gateway"

[model_providers.acme-gateway]
name = "Acme AI Gateway"
base_url = "https://<gateway host>/default/models/openai/v1"
env_key = "ACME_GATEWAY_KEY"
wire_api = "responses"
```

```json
{
  "$schema": "https://opencode.ai/config.json",
  "provider": {
    "acme-gateway": {
      "npm": "@ai-sdk/openai-compatible",
      "name": "Acme AI Gateway",
      "options": { "baseURL": "https://<gateway host>/default/models/openai/v1", "apiKey": "{env:ACME_GATEWAY_KEY}" },
      "models": { "gpt-5.4-mini": {} }
    }
  },
  "model": "acme-gateway/gpt-5.4-mini"
}
```

`<gateway host>` is in the `gatewayUrl` output. The Codex and OpenCode settings follow each tool's documented custom
provider format and haven't been run against the gateway yet (TC-03).

**b. Give it a real task** in a scratch repository, for example: *"Create a small Python module that parses ISO 8601
dates, add unit tests, and run the tests."* Then keep asking for changes (add time zones, add a CLI) until the
agent reports an error.

**c. See each result in Azure**

| What | Where | What you should see |
|---|---|---|
| The calls worked | The agent itself | Code written and tests run, with no Foundry key anywhere |
| Prompts and responses | Log Analytics workspace → Logs → `OTelLogs \| where TimeGenerated > ago(30m)` | One row per call with the model, tokens, cost and the prompt and response bodies. Allow 3 to 5 minutes |
| Cost by key, team and model | Log Analytics → the spend query in step 8 | `dev-example-two`, team `delivery`, the models it used and USD spent |
| Budget stop | The agent, once spend reaches USD 5 | 403 `LlmCostQuotaExceeded`. Other developers' keys still work (TC-04) |
| Alert | Azure portal → Monitor → Alerts | `gateway-cost-blocked` fires within about 15 minutes of the 403 |
| Tags | Resource group → Tags, and Cost Management → Cost analysis grouped by `costCenter` | Every resource carries `owner`, `costCenter`, `workload`. Cost Management lags by up to a day |
| Azure budget | Cost Management → Budgets → `budget-<environment>-aigw` | Actual spend against the monthly amount |

To try again after the stop, raise `monthlyUsd` for `dev-example-two` in the parameters file and redeploy, or use
another developer's key. The counter resets at the start of the next calendar month.

## 8. Operate

**Spend per key, team and model this month** (Log Analytics → Logs). The team comes from the parameters file:

```powershell
$devs = (Get-Content $params | ConvertFrom-Json).parameters.developers.value
$rows = ($devs | ForEach-Object { "'$($_.key)','$($_.team)'" }) -join ','
@"
let teams = datatable(key:string, team:string)[$rows];
OTelLogs
| where TimeGenerated >= startofmonth(now())
| where isnotempty(tostring(Attributes["gen_ai.request.model"]))
| extend key = tostring(split(tostring(Attributes["azure.ai_gateway.api_key_id"]), "/")[-1]),
         model = tostring(Attributes["gen_ai.request.model"]),
         usd = todouble(Attributes["azure.ai_gateway.client.token.cost"])
| lookup kind=leftouter teams on key
| summarize Usd = round(sum(usd), 2), Calls = count() by team, key, model
| order by Usd desc
"@
```

**Change a developer's budget:** set `monthlyUsd` on that developer in the parameters file, redeploy (step 2), then
run `set-gateway-policies.ps1` again. The default is `developerBudgetAmount`. Budgets are calendar months, not
rolling 30 days. Re-run the script after any redeploy that adds or removes developers, too.

**Suspend or resume a key:**

```powershell
az rest --method patch --url "https://management.azure.com$gwId/apiKeys/<key name>?api-version=2026-11-01" `
  --body '{"properties":{"state":"suspended"}}'     # "active" to resume
```

**Remove a developer:** delete them from the parameters file, redeploy, run `set-gateway-policies.ps1`, then delete
the key:
`az rest --method delete --url "https://management.azure.com$gwId/apiKeys/<key name>?api-version=2026-11-01"`.

**Who can read prompts:** put Entra object IDs in `promptReaderPrincipalIds` and redeploy. Nobody else should get
Log Analytics Reader on the workspace, because it reads every table.

**Retention:** after the first calls have created the tables, run
`./scripts/set-evidence-retention.ps1 -ResourceGroup $rg -WorkspaceName $o.workspaceName.value`. It keeps prompt
tables for 2,556 days (seven years; beyond two years Azure accepts only whole years). Don't lock the evidence archive until Legal decides: locking is irreversible.

## Troubleshooting

| Symptom | Fix |
|---|---|
| Model deployment fails on quota or region | Run the model check in step 1, lower `defaultModelCapacity` or a model's `capacity`, or remove that model from the parameters file |
| `connect-telemetry.ps1` says no OTLP endpoints after 10 minutes | Run it again. Check `Microsoft.Monitor` is registered |
| 401 with a key | Send only `Authorization: Bearer <key>`, not `x-api-key` as well |
| No rows in Logs | Ingestion takes 3 to 5 minutes. Check step 3 finished |
| The Foundry portal can't open the account | Public access to Foundry is off by design. Deploy the Claude models from the Azure portal instead: the Foundry resource, then Model deployments |
| A user with no budget override can spend past USD 200, or every call gets 403 | Run `set-gateway-policies.ps1` again and check its table shows one `costLimit` with scope `workspace` |
| A deployment is denied by policy | Read the policy name in the error and ask the platform team. Don't work around it |

## Appendix: remove an environment

```powershell
az group delete -n $rg --yes
az consumption budget delete --budget-name "budget-$((Get-Content $params | ConvertFrom-Json).parameters.environmentName.value)-aigw"
az deployment sub delete -n $name
```

The budget lives on the subscription, so it needs its own delete.
