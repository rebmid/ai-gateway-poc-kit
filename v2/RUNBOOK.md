# AI Gateway v2 runbook: build it, then prove it

Same layout as the kit's `RUNBOOK.md` (screen layout, T-24h and T-1h checklists, one block per area with Say / Run /
What you should see, troubleshooting, reset, verify list). The difference: the kit's runbook walks through three demos.
This one walks through the v2 build and the tests that turn "built" into "works".

**Read this first.** Nothing in v2 has been deployed. `main.bicep` compiles with Bicep 0.50.24 and the provenance gate
passes its 10 local tests. Every "What you should see" below comes from the Bicep, the scripts or Microsoft's labs, not
from a run. Where Azure has to confirm something, the row says so and points to a number in
[Verify before the first deploy](#verify-before-the-first-deploy). Requirement numbers are the architect's rows in
[docs/GAP-MAP.md](docs/GAP-MAP.md). Test IDs are in [docs/TEST-PLAN.md](docs/TEST-PLAN.md).

| # | Block | What it proves | Rows | Time |
|---|---|---|---|---|
| 1 | Deploy the foundation and gateway | Foundry with no keys and no public access, gateway on managed identity, aliases with token limit, $ budget and content safety | 9, 14, 18, 19, 21, 30, 32, 35 | 30 min |
| 2 | Connect telemetry with prompt capture on | Calls reach Log Analytics with bodies and the caller's claims | 22, 26 | 20 min |
| 3 | Make calls and hit the limits | Entra call works, 429 on tokens, 403 on budget, 400 on content safety | 18, 19, 21, 30 | 25 min |
| 4 | Add Claude | The existing Claude deployments sit behind the same three controls | 1, 8 | 15 min |
| 5 | Lock down who reads prompts, set retention | Prompt reader role, 2,555-day retention, evidence archive | 22, 28, Section 5 | 15 min |
| 6 | Provenance gate | A commit with no trailer, or an unapproved model, fails the check | 24 | 20 min |

Names used below: environment `poc`, resource group `rg-poc-aigw`, gateway `aigw-poc`. Change them in one place, the
variables at the top of Block 1.

---

## Screen layout

| Screen | Content |
|---|---|
| PowerShell 1 (repo root) | Every command in this runbook. Font 18+. Run `az login` here first |
| Browser tab A | AI Gateway portal https://ai.gateway.azure.com → your gateway → **Models**, **Policies**, **Access**, **Monitoring** |
| Browser tab B | Azure portal → the Log Analytics workspace (`law-poc-…`) → Logs |
| Browser tab C | Azure portal → resource group `rg-poc-aigw` → Deployments (to watch Block 1 and 2) |
| Browser tab D | GitHub → the test repo → Actions (Block 6) |

---

## T-24h checklist

- [ ] `az login` in the browser as the person deploying. Not the device code option. `az account show` shows the right subscription.
- [ ] Owner, or Contributor plus User Access Administrator, on the subscription. Block 1 creates a resource group, a custom role and role assignments.
- [ ] `az bicep version` prints 0.50 or newer. Fix: `az bicep upgrade`.
- [ ] Region chosen where the AI Gateway and your Foundry models are both available (V1, V2). Pass it as `location` in Block 1.
- [ ] A budget contact email list, and the object ID of whoever (Legal, evidence owners) may read prompts. Get an object ID with `az ad user show --id <email> --query id -o tsv`.
- [ ] The address range `10.40.0.0/22` does not overlap anything the customer routes to (GAP-MAP: the AWS WorkSpaces collision). If it does, pass `vnetAddressPrefix` to `foundation.bicep` before deploying. Changing it later means a rebuild of the network.
- [ ] Python 3.11+ for the gate tests: `python --version`.
- [ ] `python -m unittest discover -s v2/provenance-gate/tests -v` prints `Ran 10 tests` and `OK`.
- [ ] `az bicep build -f v2/infra/main.bicep --stdout > $null` exits 0. Check with `$LASTEXITCODE`.
- [ ] For Block 4 only: the name of the Foundry account that already has the customer's Claude deployments, its resource group, and the deployment names. v2 does not create Claude (Marketplace attestation values belong to the customer).
- [ ] Read [Verify before the first deploy](#verify-before-the-first-deploy) so nothing in it surprises you.

## T-1h checklist

- [ ] `az account get-access-token --scope https://ai.gateway.azure.com/Data.All -o none` succeeds with no prompt.
- [ ] Block 1 finished, and `$gatewayUrl` (below) answers a Block 3 call.
- [ ] If you are using `budgetPeriod` of `hour` to demo the 403, nobody tested it in the same UTC hour (the counter is shared).
- [ ] Browser tabs A to D open. Terminal font 18+.

---

## Block 1: deploy the foundation and gateway (30 min)

**Goal:** one command builds the resource group, the network, private DNS, Foundry (no account keys, no public access),
Log Analytics, the evidence archive, Application Insights, the gateway with its aliases, the prompt reader role and an
Azure budget.

**Say:** "Three things in here close items on the architect's list. The Foundry account has local auth turned off, so there is
no account key to leak. Foundry has public access off and is reached only through a private endpoint. And the gateway
calls Foundry with its own managed identity. The gateway is the only door, and it has no password."

| Step | Say | Run (PowerShell 1, repo root) | What you should see |
|---|---|---|---|
| 1 | "Set the names once." | `$env_name = 'poc'; $region = '<region>'; $emails = '["you@company.com"]'` | No output |
| 2 | "Preview before we spend anything." | `az deployment sub what-if -l $region -f v2/infra/main.bicep -p environmentName=$env_name location=$region budgetContactEmails=$emails` | A list of resources to create. **`what-if` support for `Microsoft.ApiManagement/aigateways` is unverified (V3).** If it errors on that resource only, go on to step 3 |
| 3 | "Deploy." | `az deployment sub create -n aigw-poc -l $region -f v2/infra/main.bicep -p environmentName=$env_name location=$region budgetContactEmails=$emails` | Runs several minutes. Tab C shows `foundation`, `gateway`, `access`, `budget`. Ends with `"provisioningState": "Succeeded"` |
| 4 | "Read the outputs. We need them in every block." | `$o = az deployment sub show -n aigw-poc --query properties.outputs -o json \| ConvertFrom-Json; $rg = $o.resourceGroupName.value; $gw = $o.gatewayName.value; $gatewayUrl = $o.gatewayUrl.value; $gatewayUrl` | `https://<gateway host>/default/models/openai/v1` |
| 5 | "Show the aliases." | Tab A → **Models** | Alias `gpt-5-mini`, each with a token limit, a cost limit and content safety (Tab A → **Policies**) |
| 6 | "Show there is no account key path." | `az cognitiveservices account list -g $rg --query "[].{name:name, localAuthDisabled:properties.disableLocalAuth, publicAccess:properties.publicNetworkAccess}" -o table` | `localAuthDisabled True`, `publicAccess Disabled` |

**Pass:** step 3 succeeded and step 6 shows both values. This is TC-01 and TC-51 (the call itself is in Block 3).

**Troubleshooting**

| Symptom | Fix |
|---|---|
| `InvalidTemplate` mentioning the Bicep version | `az bicep upgrade`, then re-run. The new resource types need a current Bicep |
| Model deployment fails on quota or region | `az cognitiveservices model list -l $region -o table`, pick a region that has `gpt-5-mini`, or lower the `capacity` in `foundation.bicep` (it is 100) |
| `AuthorizationFailed` on the role definition or assignment | You need User Access Administrator or Owner. Ask for it, or have an owner run step 3 |
| Gateway name already taken | Pass `gatewayName=<other>` (24 characters or fewer) |
| Re-running step 3 | Safe. It is declarative. `budgetStartDate` defaults to the first of the current month |

---

## Block 2: connect telemetry with prompt capture on (20 min)

**Goal:** the gateway sends metrics, logs and traces to Application Insights, with request and response bodies captured,
and the caller's token claims (`tid`, `oid`, `appid`, `azp`) on every record.

**Say:** "The architect's doc asks for the full prompt and the full response on every call, because Legal's sign-off depends on
them. The kit turned this off. We turn it on, and in Block 5 we lock down who can read it. Bicep can't finish this part
alone. Azure creates the telemetry endpoints a few minutes after you turn on ingestion, and one role has to be granted by
a CLI command. The script waits, grants, then deploys."

| Step | Say | Run | What you should see |
|---|---|---|---|
| 1 | "The script waits for Azure, grants the role, deploys the exporter." | `./v2/scripts/connect-telemetry.ps1 -ResourceGroup $rg -GatewayName $gw -AppInsightsId $o.appInsightsId.value -GatewayPrincipalId $o.gatewayPrincipalId.value` | `Waiting for the OTLP endpoints…`, then `Data Collection Rule: …`, `The gateway can publish to the Data Collection Rule`, then `The gateway now sends metrics, logs and traces to appi-… (payload capture: True)`. Waits up to 10 minutes |
| 2 | "It is safe to run again." | Same command | Same lines. If it prints `The role assignment may still be propagating`, it retries every 30 seconds, up to 10 times |

**Pass:** the last line prints. The data itself shows up in Block 3.

**Troubleshooting**

| Symptom | Fix |
|---|---|
| `has no OTLP endpoints after 10 minutes` | Run it again. If it still fails, check `az provider show -n Microsoft.Monitor --query registrationState` is `Registered` |
| `The telemetry exporter deployment failed` | Wait five minutes for the role to propagate and run it again |

---

## Block 3: make calls and hit the limits (25 min)

**Goal:** an Entra-signed call works, then each control fires: 429 for tokens, 403 for budget, 400 for content safety.
Then the bodies appear in Log Analytics.

**Say:** "Every alias carries the same three controls, so nobody gets around a limit by changing models. The token limit
protects the model from a burst. The dollar budget protects the customer's money. Content safety screens the prompt. All three
fire at the gateway, so a blocked call never reaches a model."

| Step | Say | Run | What you should see |
|---|---|---|---|
| 1 | "Give yourself the runtime role. Deploying the gateway doesn't let you call it." | `$gwId = az resource show -g $rg -n $gw --resource-type Microsoft.ApiManagement/aigateways --query id -o tsv; az role assignment create --assignee (az ad signed-in-user show --query id -o tsv) --role "AI Gateway Models User" --scope "$gwId/workspaces/default"` | A role assignment JSON. **Role name and scope path come from the kit's runbook and lab 11 and are unverified here (V4).** Wait 5 to 10 minutes before step 3 |
| 2 | "Get a token for the gateway." | `$t = az account get-access-token --scope https://ai.gateway.azure.com/Data.All --query accessToken -o tsv` | No output. If it fails, see Troubleshooting |
| 3 | "One normal call." | `$b = '{"model":"gpt-5-mini","messages":[{"role":"user","content":"Say hello in five words."}]}'; Invoke-RestMethod -Method Post -Uri "$gatewayUrl/chat/completions" -Headers @{Authorization="Bearer $t"} -ContentType application/json -Body $b \| ConvertTo-Json -Depth 6` | A `choices` array with an answer and a `usage` block. This is **TC-01**: 200 with the Foundry account's keys off |
| 4 | "Now a call with no token." | `try { Invoke-RestMethod -Method Post -Uri "$gatewayUrl/chat/completions" -ContentType application/json -Body $b } catch { $_.Exception.Response.StatusCode.value__ }` | `401` |
| 5 | "Content safety." | Send a prompt that clearly breaches the hate or violence threshold (your own wording, not written in this repo). Use the step 3 command with that text | `400`. **TC-30.** Repeat on `/responses` to see whether the same body shape is covered |
| 6 | "Token limit." | First lower the limit: in `v2/infra/gateway.bicep` change `param tokensPerMinute int = 100000` to `1000`, then redeploy Block 1 step 3. Then loop step 3 fast: `1..40 \| % { try { (Invoke-WebRequest -Method Post -Uri "$gatewayUrl/chat/completions" -Headers @{Authorization="Bearer $t"} -ContentType application/json -Body $b).StatusCode } catch { $_.Exception.Response.StatusCode.value__ } }` | A run of `200`s, then `429`. Look for a `Retry-After` header on the 429. Change the value back to `100000` and redeploy afterwards |
| 7 | "Dollar budget." | Redeploy with a tiny budget: add `developerBudgetAmount=1 developerBudgetPeriod=hour` to the Block 1 step 3 command, then repeat step 3 until it stops | `403` with `LlmCostQuotaExceeded`. **TC-04** |
| 8 | "Is it one counter across models or one per alias?" | Needs a second alias. Add a second entry to `deployments` in `gateway.bicep`, redeploy, spend on both | **TC-10.** One counter, or two. Write down which. If two, the budget is per alias and the design changes |
| 9 | "The calls are in the logs." | Tab B → Logs → `OTelLogs \| where TimeGenerated > ago(30m) \| take 10` | Rows with the model, tokens, cost and the claims. Ingestion takes a few minutes (3 to 5 in the kit). Check which table holds the bodies, `OTelLogs` or `OTelSpans`. That answers Q4 and decides Block 5 |
| 10 | "Streamed and failed calls." | Repeat step 3 with `"stream":true`, and again with a bad model name | **TC-21.** For each: does a full prompt and response exist? Write down the ones that don't |
| 11 | "What does a session ID do?" | Send `x-session-id: test-123` and a `traceparent` header on step 3, then look for either in the row | **TC-20.** The kit says custom headers are not exported. Confirm with your own call |

**Reset after step 7:** redeploy Block 1 step 3 without the two budget parameters. The budget returns to $200 per month.
The counter is not cleared by a redeploy. Wait for the next hour, or use a different identity.

**Troubleshooting**

| Symptom | Fix |
|---|---|
| `403` straight after step 1 | Role propagation. Wait 10 minutes and repeat step 3 |
| `401` with a valid login | The token audience. Try `--scope https://ai.gateway.azure.com/.default` (V5) |
| `400` saying both api-key and Authorization | Send only the bearer header |
| No rows in Logs | Wait five more minutes. Then check Block 2 printed its last line |

---

## Block 4: add Claude (15 min)

**Goal:** the Claude deployments the customer already has appear as aliases with the same token limit, budget and content safety.

**Say:** "Seven of the customer's 22 models are Claude. v2 can't create those deployments, because creating them asks for
Marketplace attestation details that belong to the customer. So we point at the account that already has them. The script
imports them and puts the same three controls on each. It follows Microsoft's lab 25."

| Step | Say | Run | What you should see |
|---|---|---|---|
| 1 | "The script needs Microsoft's CLI extension." | `az extension add -n aigateway --upgrade; az extension show -n aigateway --query version -o tsv` | `1.0.0b30` or newer. The runbook author did **not** have it installed (V6) |
| 2 | "Import and publish." | `./v2/scripts/import-claude.ps1 -ResourceGroup $rg -GatewayName $gw -FoundryResourceGroup <rg> -FoundryAccount <account> -Deployments <deployment1>,<deployment2>` | `Importing the deployments of …`, the model names, then one `Alias <account>/<deployment> published` per deployment. **The script has never been run (V6, V7)** |
| 3 | "Claude Code through the gateway." | Follow Microsoft's lab 25 for the Claude Code settings. `import-claude.ps1` mentions `clients/claude-code.env.ps1`, which is **not built yet** | **TC-02.** Does extended thinking, tool streaming and `cache_control` pass through, and are cache reads metered? |

**Troubleshooting**

| Symptom | Fix |
|---|---|
| `az aigateway` is not a command | Step 1 |
| An alias step fails | `az aigateway model-alias set --help` and check the flag names against the script (V7) |

---

## Block 5: lock down who reads prompts, set retention (15 min)

**Goal:** only named people can read the tables that can hold prompt bodies. The data is kept 2,555 days.

**Say:** "Capturing every prompt is only acceptable if almost nobody can read them. Log Analytics can restrict by table. The
built-in Log Analytics Reader role can read every table, so it must not go to anyone who shouldn't see prompts. We made a
custom role that can read only the tables that hold bodies, and Block 1 assigns it to the object IDs you gave."

| Step | Say | Run | What you should see |
|---|---|---|---|
| 1 | "Who is in the reader role?" | `az role assignment list -g $rg --role "Gateway Prompt Reader ($rg)" -o table` | One row per object ID given as `promptReaderPrincipalIds`. Empty if you gave none |
| 2 | "Add them now if you left it empty." | Redeploy Block 1 step 3 with `promptReaderPrincipalIds='["<object id>"]'` | New assignment appears |
| 3 | "Try as someone who is not in it." | Sign in as that person, Tab B → Logs → `OTelLogs \| take 1` | Denied. **TC-22.** If the same table also holds the usage rows finance needs, record that the role can't separate bodies from usage |
| 4 | "Set the retention, after data exists." | `./v2/scripts/set-evidence-retention.ps1 -ResourceGroup $rg -WorkspaceName $o.workspaceName.value` | `OTelLogs keeps 90 days interactive and 2555 days in total`, same for `OTelSpans`. If a table doesn't exist yet it fails with `Could not update` (Block 3 step 9 creates them) |
| 5 | "Show the archive." | Tab C → the `stev…` storage account → Containers → `gateway-evidence` → Access policy | A time-based retention of 2,555 days, state **Unlocked** |

**Do not lock the archive** until the customer's Legal team decides. Locking is irreversible (GAP-MAP, section 5).
**TC-60** covers retention.

---

## Block 6: provenance gate (20 min)

**Goal:** a pull request fails when a commit has no `AI-Gateway-Key` trailer, no gateway calls in its time window, or was
served by a model that isn't on the approved list. "Could not check" also fails.

**Say:** "Wael's version always posted success and skipped commits with no trailer. The customer's requirement is the opposite:
fail closed. The join between a commit and the model calls is still the runtime key plus a time window, so it is
approximate. What changes is that missing evidence is a failure, not a pass."

| Step | Say | Run | What you should see |
|---|---|---|---|
| 1 | "The rules run locally first." | `python -m unittest discover -s v2/provenance-gate/tests -v` | `Ran 10 tests` and `OK`. This **was run** and passed |
| 2 | "Copy the gate into a test repo." | In the test repo: copy `v2/provenance-gate/gate.py` to `tools/ai-provenance/gate.py`, `approved-models.sample.json` to `approved-models.json`, and the workflow to `.github/workflows/ai-provenance-gate.yml`. Also copy `provenance_report.py` and its `kql/` folder from the kit's `demo3-code-provenance` into `tools/ai-provenance/`. Create `exempt-authors.json` containing `[]` | Files in place |
| 3 | "Give the workflow its settings." | Repository variables `AZURE_CLIENT_ID`, `AZURE_TENANT_ID`, `AZURE_SUBSCRIPTION_ID`, `LAW_WORKSPACE_ID`. The kit's `infra/setup-github-oidc.sh` sets them and the identity needs Log Analytics Reader | Variables listed in GitHub → Settings → Variables |
| 4 | "Three pull requests." | One with a commit missing the trailer, one with an unapproved model, one clean | **TC-40.** Fails, fails, passes |
| 5 | "Make it block merges." | GitHub → Settings → Branches → branch protection rule → Require status checks → `ai-provenance-gate` | Merge button is disabled on a failing PR |
| 6 | "Time the query." | Note the gap between a call and the row being queryable | **TC-41.** Compare with the workflow's 300 second wait |

**Troubleshooting**

| Symptom | Fix |
|---|---|
| Gate exits 2 | It couldn't read the gateway evidence. That is a failure by design. Check the OIDC variables and the identity's workspace role |
| Passes with no trailer | The author is in `exempt-authors.json` |

---

## Requirements discussion: where v2 stands

Use [docs/GAP-MAP.md](docs/GAP-MAP.md) for the full 40 rows. The five questions that come up first:

| Question | Answer | Where |
|---|---|---|
| Rolling $200 per 30 days? | **No.** Cost limits use fixed calendar periods (hour, day, week, month, year). v2 builds $200 per month. The customer needs to accept that or Microsoft needs to add rolling | Row 18, Q5 |
| Team budgets? | Not pooled. A per-team alias with a shared counter is a workaround and is unverified | Row 20, TC-12 |
| Session ID on every call? | Not today. Custom header values aren't exported, only claims. `traceparent` is the thing to test | Rows 23, 25, TC-20 |
| Prompt and response on every call? | Capture is on. Completeness for streamed and failed calls is not proved | Row 22, TC-21 |
| System-message injection, request cleanup? | Not in the gateway. Only APIM can do it, and whether APIM can sit in front is unanswered | Rows 12, 13, Q15 |

The 15 open questions for Microsoft are in [docs/QUESTIONS-FOR-MICROSOFT.md](docs/QUESTIONS-FOR-MICROSOFT.md).

---

## Reset steps

| When | Command |
|---|---|
| Budget back to normal after Block 3 step 7 | Redeploy Block 1 step 3 without `developerBudgetAmount` and `developerBudgetPeriod` |
| Redeploy everything | Block 1 step 3 again. It is declarative |
| Re-run telemetry | Block 2 step 1 again |
| Delete the environment | Only when you decide to. `az group delete -n $rg`. The Foundry account soft-deletes, so purge it if you reuse the name. The archive can't be deleted once locked |

---

## Verify before the first deploy

None of these could be confirmed from documentation or a deployment. Each has a way to check and a fallback.

| # | Item | Where | How to verify | Fallback |
|---|---|---|---|---|
| V1 | The AI Gateway and `gpt-5-mini` are available in your chosen region | Block 1 | `az cognitiveservices model list -l <region> -o table`, and the AI Gateway region list on Learn | Pick another region |
| V2 | Your subscription can create `Microsoft.ApiManagement/aigateways` | Block 1 | Step 3 | Ask Microsoft (Andrew, Wael) |
| V3 | `what-if` works for the new gateway resource types | Block 1 step 2 | Run it | Skip to step 3 |
| V4 | Role name `AI Gateway Models User` and scope `<gateway id>/workspaces/default` | Block 3 step 1 | Tab A → Access, add the role in the portal and read the scope it uses | Use the portal |
| V5 | Token scope `https://ai.gateway.azure.com/Data.All` for a signed-in user | Block 3 step 2 | Block 3 step 3 | Try `/.default` |
| V6 | `aigateway` CLI extension 1.0.0b30 or later installs and has the commands the script uses | Block 4 | `az aigateway model-provider import --help` | Portal import |
| V7 | `az aigateway model-alias set` flags match `import-claude.ps1` | Block 4 | `az aigateway model-alias set --help` | Portal alias editor |
| V8 | `costLimit` with `scope: workspace` keeps one counter across aliases | Block 3 step 8 | TC-10 | Per-alias budgets |
| V9 | Which table holds the bodies, and whether it also holds usage | Block 3 step 9 | Look | Second workspace or a data collection rule transform |
| V10 | Streamed calls carry full bodies | Block 3 step 10 | TC-21 | Record the gap |
| V11 | The key name or caller shows in telemetry for the gate's join | Block 6 | Query after a call | Map in a lookup table |
