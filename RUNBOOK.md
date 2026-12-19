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

Check the region has the model and the AI Gateway:

```powershell
$region = (Get-Content $params | ConvertFrom-Json).parameters.location.value
az cognitiveservices model list -l $region --query "[?model.name=='gpt-5-mini'].model.version" -o tsv
```

Empty output means pick another region.

## 2. Deploy

```powershell
$name = "aigw-$envName"
az deployment sub what-if -n $name -l $region -f infra/main.bicep -p "@$params"
az deployment sub create  -n $name -l $region -f infra/main.bicep -p "@$params"
$o = az deployment sub show -n $name --query properties.outputs -o json | ConvertFrom-Json
$rg = $o.resourceGroupName.value; $gw = $o.gatewayName.value
```

`what-if` support for the AI Gateway resource type is unverified. If it errors on that resource only, continue.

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

Claude deployments need Marketplace terms that belong to Acme, so the template doesn't create them. Publish Acme's
existing Claude deployments with the same budget, token limit and content safety:

```powershell
az extension add -n aigateway --upgrade
./scripts/import-claude.ps1 -ResourceGroup $rg -GatewayName $gw `
  -FoundryResourceGroup '<rg of the Claude account>' -FoundryAccount '<account>' `
  -Deployments 'claude-sonnet-5-5','claude-opus-5-5' `
  -PoliciesJson ($o.aliasPolicies.value | ConvertTo-Json -Depth 6 -Compress)
```

## 7. Operate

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

**Change a developer's budget:** set `monthlyUsd` on that developer in the parameters file and redeploy. The default
is `developerBudgetAmount`. Budgets are calendar months, not rolling 30 days.

**Suspend or resume a key:**

```powershell
az rest --method patch --url "https://management.azure.com$gwId/apiKeys/<key name>?api-version=2026-11-01" `
  --body '{"properties":{"state":"suspended"}}'     # "active" to resume
```

**Remove a developer:** delete them from the parameters file, redeploy, then delete the key:
`az rest --method delete --url "https://management.azure.com$gwId/apiKeys/<key name>?api-version=2026-11-01"`.

**Who can read prompts:** put Entra object IDs in `promptReaderPrincipalIds` and redeploy. Nobody else should get
Log Analytics Reader on the workspace, because it reads every table.

**Retention:** after the first calls have created the tables, run
`./scripts/set-evidence-retention.ps1 -ResourceGroup $rg -WorkspaceName $o.workspaceName.value`. It keeps prompt
tables for 2,555 days. Don't lock the evidence archive until Legal decides: locking is irreversible.

## Troubleshooting

| Symptom | Fix |
|---|---|
| Model deployment fails on quota or region | Pick a region with `gpt-5-mini`, or lower `capacity` in `infra/modules/network-foundry.bicep` |
| `connect-telemetry.ps1` says no OTLP endpoints after 10 minutes | Run it again. Check `Microsoft.Monitor` is registered |
| 401 with a key | Send only `Authorization: Bearer <key>`, not `x-api-key` as well |
| No rows in Logs | Ingestion takes 3 to 5 minutes. Check step 3 finished |
| A deployment is denied by policy | Read the policy name in the error and ask the platform team. Don't work around it |

## Tear down

```powershell
az group delete -n $rg --yes
az consumption budget delete --budget-name "budget-$((Get-Content $params | ConvertFrom-Json).parameters.environmentName.value)-aigw"
az deployment sub delete -n $name
```

The budget lives on the subscription, so it needs its own delete. From 1 January 2027 a gateway costs USD 500 a
month, so delete non-production environments you're not using.
