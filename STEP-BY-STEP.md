# Step-by-step: from an empty Azure subscription to running all three demos

This guide is the "do this, then this" version of the kit. Do the parts in order. [RUNBOOK.md](RUNBOOK.md) is
still the presenter script (what to say, troubleshooting, verify list); this file tells you how to get there.

| Part | What you do | Time | How often |
|---|---|---|---|
| [A](#part-a-install-tools-on-your-mac) | Install tools | 10 min | Once |
| [B](#part-b-configure-the-kit) | Configure the kit | 5 min | Once |
| [C](#part-c-create-the-azure-resources) | Create the Azure resources | 15–20 min | Once |
| [D](#part-d-finish-the-one-time-setup) | Telemetry, workbook, VS Code, sample repo, GitHub | 20 min | Once |
| [E](#part-e-check-everything-works) | Check everything works | 10 min | Before every rehearsal |
| [F](#part-f-run-demo-1-one-governed-entry-point) | Run demo 1 | 11 min | Each run |
| [G](#part-g-run-demo-2-policy-and-cost-controls) | Run demo 2 | 12 min | Each run |
| [H](#part-h-run-demo-3-code-provenance) | Run demo 3 | 12 min | Each run |
| [I](#part-i-reset-between-runs) | Reset between runs | 2 min | After each rehearsal |
| [J](#part-j-delete-everything) | Delete everything | 10 min | When you're done |

> **In every new terminal, run this before the kit commands:**
>
> ```bash
> cd "$HOME/Desktop/Contoso Session 2/contoso-ai-gateway-demo-kit" && source .venv/bin/activate
> ```
>
> The `.venv` folder is created in Part A step 5. Before that, run only the `cd` part.

---

## Part A: install tools on your Mac

Do this once.

1. Install the command-line tools:

   ```bash
   brew install azure-cli jq python@3.12 gh git
   ```

2. Install the Azure AI Gateway CLI extension, then check it:

   ```bash
   curl -fsSL https://aka.ms/aigateway-cli-install | sh
   az aigateway version
   ```

3. Install VS Code and the GitHub Copilot extension (demo 3 only). Update both to the latest version.

4. Make sure the scripts are executable (needed if the kit was copied, zipped or synced):

   ```bash
   chmod +x infra/*.sh */*.sh */*/*.sh demo3-code-provenance/bin/* demo3-code-provenance/hooks/*
   ```

5. Create the Python environment:

   ```bash
   "$(brew --prefix)/bin/python3.12" -m venv .venv     # not plain python3: macOS ships Python 3.9
   source .venv/bin/activate
   pip install -r requirements.txt pytest
   ```

   In every new terminal, run this before the kit commands:

   ```bash
   cd "$HOME/Desktop/Contoso Session 2/contoso-ai-gateway-demo-kit" && source .venv/bin/activate
   ```

**Permissions you need:** **Owner** on the subscription (or Contributor + Role Based Access Control Administrator),
and the right to create app registrations in Entra ID. Without these, the role and service principal steps fail.

---

## Part B: configure the kit

Do this once.

1. Sign in and pick the subscription:

   ```bash
   az login
   az account list -o table                 # find your subscription
   az account set -s "<subscription-id>"
   az account show --query "{sub:id, tenant:tenantId, user:user.name}" -o table
   ```

2. Create your config file from the sample:

   ```bash
   cp infra/.env.sample infra/.env
   code infra/.env
   ```

3. In `infra/.env`, change **only these lines** (leave everything else at the defaults):

   | Setting | Set it to |
   |---|---|
   | `AZURE_SUBSCRIPTION_ID` | The `sub` value from step 1 |
   | `AZURE_TENANT_ID` | The `tenant` value from step 1 |
   | `LOCATION` | `eastus2` (or `swedencentral`) |
   | `RESOURCE_GROUP` | Keep `rg-contoso-aigw-demo` unless it already exists |

   Resource names (gateway, Foundry, Log Analytics) are derived automatically and are unique per subscription.

4. Check the models are available in your region. You need `gpt-5-mini`, `gpt-5.5` and `gpt-6.1-sol`:

   ```bash
   az cognitiveservices model list -l eastus2 \
     --query "[?model.name=='gpt-5-mini' || model.name=='gpt-5.5' || model.name=='gpt-6.1-sol'].{name:model.name, version:model.version}" -o table
   ```

   - If `gpt-5.5` is missing: set `MODEL_2_NAME` in `infra/.env` to another chat model from the list.
   - If `gpt-6.1-sol` is missing: set `COPILOT_MODEL_NAME` and `COPILOT_MODEL_VERSION` to another GPT-5-class model.
   - Also check you have enough GlobalStandard quota for 100k + 50k + 400k TPM in that region.

---

## Part C: create the Azure resources

Do this once. One script creates everything.

1. Run the deployment (8–15 minutes):

   ```bash
   ./infra/deploy.sh
   ```

   It creates, in order: resource group → Foundry account with the 3 model deployments → AI Gateway → Log Analytics
   and Application Insights → the support agent's managed identity → imports the models into the gateway →
   aliases (`chat`, `chat-premium`, `chat-demo-tpm`, `chat-demo-budget`, `gpt-6.1-sol`) → demo service principals
   (dev A, dev B, no-role) and their roles → demo policies → Copilot developer keys (`copilot-dev-a`,
   `copilot-dev-b`, `copilot-lead-c`) → two smoke tests.

2. Read the end of the output:

   | You see | Meaning |
   |---|---|
   | `ok HTTP 200 via alias chat -> gpt-5-mini…` | Keyless path works |
   | `ok HTTP 200 via /responses, alias gpt-6.1-sol, key copilot-dev-a` | Copilot path works |
   | `warn HTTP 403 …` on the first smoke test | Roles still propagating. Wait 10 minutes; Part E re-checks. |
   | `warn No OpenTelemetry exporter yet` with 4 portal steps | Expected. Do [Part D step 1](#part-d-finish-the-one-time-setup). |
   | Any `fail` line | Fix it and re-run `./infra/deploy.sh`. It's safe to re-run: it skips what exists. |

3. The script wrote three files you'll never edit by hand: `infra/.env.generated` (URLs and IDs),
   `infra/.secrets.env` (demo secrets, don't open it on screen) and `infra/developers.csv` (who is who for chargeback).

---

## Part D: finish the one-time setup

### D1. Turn on telemetry (needed for demo 2 KQL/workbook and demo 3 reports)

1. Open https://ai.gateway.azure.com, select your gateway (name is `GATEWAY_NAME` in `infra/.env.generated`).
2. **Monitoring → Configure**.
3. Destination: **Existing Azure Application Insights resource** → pick the `contoso-appi-…` resource.
4. Authentication: **System-assigned managed identity**. Keep **Include recommended token claims** selected.
5. On **Review and apply**, check: destination `contoso-appi-…`, system-assigned identity, and 4 token claims
   (`tid`, `oid`, `appid`, `azp`). Click **Apply**. Current versions of the wizard have no payload capture step;
   it's off by default (if your version shows the option, leave it **OFF**).
6. Back in the terminal, add the identity claims to the exporter:

   ```bash
   ./infra/deploy.sh --post-provision --skip-identities --skip-policies
   ```

   Look for `ok token-claim attributes set (tid, oid, appid, azp)`.

### D2. Deploy the Azure Monitor workbook (demo 2)

```bash
./demo2-policy-cost/workbook/deploy-workbook.sh
```

### D3. Point GitHub Copilot in VS Code at the gateway (demo 3)

> Copilot Business/Enterprise: an org admin must first allow custom models (policy **Bring Your Own Language Model
> Key in VS Code**). If **Custom Endpoint** doesn't show up below, that's why. You can still run demo 3 with the
> simulator fallback.

1. Generate the config and print the exact values:

   ```bash
   ./vscode-github-copilot/render-vscode-config.sh --key copilot-dev-a
   ```

2. Get the `copilot-dev-a` key into your clipboard without showing it:

   ```bash
   grep '^AIGW_KEY_COPILOT_DEV_A=' infra/.secrets.env | cut -d'"' -f2 | pbcopy
   ```

3. In VS Code: Command Palette → **Chat: Manage Language Models** → **Add Models** → **Custom Endpoint**, and fill
   in what step 1 printed:
   - Group: `Contoso AI Gateway`
   - API: `Responses`
   - URL: `https://<gateway-host>/default/models/openai/v1/responses` (the full URL, ending in `/responses`)
   - Model ID: `gpt-6.1-sol` (type it; the gateway has no model list)
   - API key: paste (Cmd+V)
4. In the same dialog click **Open JSON** and add this inside the model entry (compare with
   `vscode-github-copilot/out/chatLanguageModels.json`):

   ```json
   "requestHeaders": { "x-ai-client": "vscode-github-copilot" }
   ```

5. Open the Chat panel, pick **gpt-6.1-sol (Contoso AI Gateway)**, Ask mode, and send "say hi". You should get an answer.

### D4. Create the demo 3 GitHub repo and sample code

1. Sign in to GitHub and create an empty repo (replace `<org>` with your GitHub org or username):

   ```bash
   gh auth login
   gh repo create <org>/contoso-support-tools --private
   ```

2. Create the local sample repo (buggy code, tests, hooks, workflow):

   ```bash
   ./demo3-code-provenance/sample-repo/setup-sample-repo.sh ~/demo/contoso-support-tools \
     git@github.com:<org>/contoso-support-tools.git --key copilot-dev-a
   ```

3. Give GitHub Actions read-only access to Log Analytics (OIDC, no secrets) and set the 4 repo variables:

   ```bash
   APPLY_GH_VARIABLES=true ./infra/setup-github-oidc.sh <org>/contoso-support-tools
   ```

4. Push the initial commit and note its hash (you reset to it between rehearsals):

   ```bash
   git -C ~/demo/contoso-support-tools push -u origin main
   git -C ~/demo/contoso-support-tools rev-parse --short HEAD     # write this down as <initial-commit>
   ```

5. Install pytest for the sample repo's tests (once):

   ```bash
   pip install pytest
   ```

---

## Part E: check everything works

Run this before every rehearsal and again one hour before the session.

```bash
cd "$HOME/Desktop/Contoso Session 2/contoso-ai-gateway-demo-kit" && source .venv/bin/activate

az account get-access-token --scope https://ai.gateway.azure.com/Data.All -o none   # no error = signed in
python demo1-governed-entry/negative_test.py      # expect 401, 403, 403, 200, 200 (all green)
./demo1-governed-entry/alias_swap.sh show         # expect: chat -> gpt-5-mini
./demo2-policy-cost/policies/reset-demo-counters.sh
python demo2-policy-cost/seed_traffic.py          # warm data for KQL/workbook; wait 3-5 min after this
python shared/kql_runner.py demo2-policy-cost/kql/06-preflight-price-and-claims.kql
```

KQL 06 is good when `WithOid > 0`, `WithCost > 0`, `PriceMissing = 0`, and `WithKey > 0` for `gpt-6.1-sol`.
If it returns no rows, telemetry (D1) isn't flowing yet: wait 5 minutes and run it again.

Demo 3 checks:

```bash
cd ~/demo/contoso-support-tools
git status                                         # clean
grep -n "weekday() < 6" src/ticket_sla.py          # the bug is present
"$HOME/Desktop/Contoso Session 2/contoso-ai-gateway-demo-kit/demo3-code-provenance/bin/ai-session" status   # no active session
git config ai.gatewayKeyName                       # copilot-dev-a
```

**Do a full rehearsal of F, G and H once, then do Part I.** On the first rehearsal of H, keep the PR open: it's
your backup if CI is slow during the live session.

---

## Part F: run demo 1 (one governed entry point)

Terminal in the kit folder, venv active (see the command at the top). Browser tab on https://ai.gateway.azure.com → your gateway.

| # | Do | Expect |
|---|---|---|
| 1 | Portal → **Models**. Show the aliases. | `chat`, `chat-premium`, `chat-demo-*`, `gpt-6.1-sol` |
| 2 | `grep -rn "API_KEY" demo1-governed-entry shared \|\| echo "no API keys referenced"` | `no API keys referenced` |
| 3 | `python demo1-governed-entry/agent.py --ticket RS-48227` | Your identity, tool calls, an answer citing **KB-SAP-2290**, `alias chat -> served by gpt-5-mini…` |
| 4 | `python demo1-governed-entry/workflow.py --ticket RS-48213` | Table: summarize / classify / draft, all on gpt-5-mini |
| 5 | `./demo1-governed-entry/alias_swap.sh swap` | `chat now -> gpt-5.5` |
| 6 | `python demo1-governed-entry/workflow.py --ticket RS-48213` (same command) | Now **served by gpt-5.5**. Same code. |
| 7 | (optional) `./demo1-governed-entry/alias_swap.sh canary` | 80/20 split |
| 8 | `python demo1-governed-entry/negative_test.py` | `401, 403, 403, 200, 200` |
| 9 | Portal → **Access** → role assignments | Dev A on the workspace, dev B on specific aliases |
| 10 | `./demo1-governed-entry/alias_swap.sh restore` | `chat -> gpt-5-mini` |

---

## Part G: run demo 2 (policy and cost controls)

Terminal in the kit folder, venv active (see the command at the top). Browser tabs: Azure portal → Log Analytics workspace → **Logs**, and Azure portal → **Monitor
→ Workbooks → Contoso - AI Gateway usage, cost and chargeback**.

| # | Do | Expect |
|---|---|---|
| 1 | `./demo2-policy-cost/policies/apply-policies.sh` (or portal → **Policies**) | Token limit on `chat-demo-tpm`, cost limit on `chat-demo-budget` |
| 2 | `python demo2-policy-cost/loadgen.py --scenario tpm --identity devA` | A few 200s, then **429** + `Retry-After` |
| 3 | `python demo2-policy-cost/loadgen.py --scenario tpm --identity devB --max-requests 1` | 200 (separate counter) |
| 4 | `python demo2-policy-cost/loadgen.py --scenario budget --identity devA` | 3–5 × 200, then **403 … cost quota exceeded** |
| 5 | `python demo2-policy-cost/loadgen.py --scenario budget --identity devB --max-requests 4` | 4 × 200 (bigger budget) |
| 6 | Run KQL 03 in the portal, or `python shared/kql_runner.py demo2-policy-cost/kql/03-chargeback-per-developer-per-day.kql` | Rows per day × developer × team × client, Copilot keys next to the agents |
| 7 | Open the workbook tab | Totals, cost by team, Copilot vs agents, chargeback |
| 8 | `code demo2-policy-cost/apim-equivalent/policy.xml` | The APIM version of the same controls |

To paste a query into the portal instead of running it in the terminal, print it with
`python shared/kql_runner.py demo2-policy-cost/kql/03-chargeback-per-developer-per-day.kql --print | pbcopy`.

Optional step 5b (Copilot key budget): one hour before, run
`./vscode-github-copilot/new-developer-key.sh copilot-dev-b --daily-budget 0.02`, then live run
`python demo2-policy-cost/loadgen.py --scenario copilot-budget --key copilot-dev-b`. Restore it afterwards (Part I).

---

## Part H: run demo 3 (code provenance)

Open the sample repo in VS Code and use its integrated terminal:

```bash
code ~/demo/contoso-support-tools
```

In the VS Code terminal, set these once per terminal:

```bash
export KIT="$HOME/Desktop/Contoso Session 2/contoso-ai-gateway-demo-kit"
source "$KIT/.venv/bin/activate"
export LAW_WORKSPACE_ID="$(grep '^LAW_CUSTOMER_ID=' "$KIT/infra/.env.generated" | cut -d'"' -f2)"
```

| # | Do | Expect |
|---|---|---|
| 1 | Command Palette → **Chat: Manage Language Models**. Show the **Contoso AI Gateway** group and `chatLanguageModels.json`. | URL ending `/responses`, model `gpt-6.1-sol`, key held by VS Code (not in the file) |
| 2 | Chat panel → model picker → **gpt-6.1-sol (Contoso AI Gateway)** → **Agent** mode. Show `.vscode/settings.json`. | `"git.addAICoAuthor": "chatAndAgent"` |
| 3 | `cat src/ticket_sla.py && python -m pytest -q` | `weekday() < 6`, 3 tests pass |
| 4 | `"$KIT/demo3-code-provenance/bin/ai-session" start` | Session ID, start time, key `copilot-dev-a` |
| 5 | Agent prompt: *A P2 ticket opened on Friday shows as breached on Saturday. Fix the bug in src/ticket_sla.py and add a pytest test for a ticket opened on Friday.* Approve the edit and the test run. | `< 6` becomes `< 5`, a Friday test is added, pytest passes |
| 6 | Source Control → message `fix(sla): skip weekends when adding business days` → **Commit**. Then `git log -1` | Trailers `AI-Session-Id`, `AI-Client`, `AI-Gateway`, `AI-Gateway-Key: copilot-dev-a`, `AI-Window-Start/End` |
| 7 | `git switch -c fix/sla-weekends && git push -u origin fix/sla-weekends && gh pr create --fill` | GitHub → Actions → **AI provenance**: calls, $, model (tokens show **n/a**: VS Code streams, and streamed calls are logged with cost only). Takes 2–5 min: show the rehearsal PR meanwhile. |
| 8 | `python tools/ai-provenance/provenance_report.py --reverse --key copilot-dev-a --lookback 2h` | 10-minute bins of activity linked to the commit |
| 9 | KQL 03 or the workbook (tabs from demo 2) | Copilot spend per developer |
| 10 | In Log Analytics: `OTelLogs \| where TimeGenerated > ago(1h) \| take 1 \| project Attributes` | Model, tokens, cost, key. **No prompt or code.** |

**Fallback if Copilot in VS Code doesn't work** (custom models not allowed, network): replace steps 5 and 6 with

```bash
python "$KIT/demo3-code-provenance/copilot_traffic_simulator.py"
git add -A && git commit -F .git/ai-suggested-commit-msg.txt && git log -1
```

Steps 7–10 are the same.

---

## Part I: reset between runs

Run after every rehearsal so the live run starts clean.

```bash
cd "$HOME/Desktop/Contoso Session 2/contoso-ai-gateway-demo-kit" && source .venv/bin/activate
./demo1-governed-entry/alias_swap.sh restore
./demo2-policy-cost/policies/reset-demo-counters.sh
./vscode-github-copilot/new-developer-key.sh copilot-dev-b --daily-budget 10   # only if you did demo 2 step 5b

cd ~/demo/contoso-support-tools
git switch main
git reset --hard <initial-commit> && git clean -fd && rm -f .git/ai-session.json
git branch -D fix/sla-weekends 2>/dev/null; git push origin --delete fix/sla-weekends 2>/dev/null
```

Skip the last line if you want to keep the rehearsal PR open as the demo 3 backup. In that case, use a different
branch name live (for example `fix/sla-weekends-live`).

The demo 2 budget uses hourly UTC windows: don't rehearse the budget steps in the same UTC hour as the live demo.

---

## Part J: delete everything

When the session (or the PoC) is over:

```bash
cd "$HOME/Desktop/Contoso Session 2/contoso-ai-gateway-demo-kit" && source .venv/bin/activate
./infra/teardown.sh
```

This deletes the resource group (gateway, Foundry, monitoring, identity), the demo service principals, the GitHub
OIDC app and the local secret files. Then remove the custom endpoint in VS Code (**Chat: Manage Language Models**)
and, if you want, the GitHub repo: `gh repo delete <org>/contoso-support-tools`.

---

## If something goes wrong

| Problem | Fix |
|---|---|
| `missing tool: …` | Install it (Part A) |
| `az aigateway extension missing` | Part A step 2 |
| `infra/.env not found` | Part B step 2 |
| 403 everywhere right after deploy | Roles take 5–10 minutes. Re-run `python demo1-governed-entry/negative_test.py`. |
| `role assignment failed` during deploy | You don't have Owner / RBAC Administrator. Get it, then re-run `./infra/deploy.sh`. |
| A model was skipped during deploy | Not available in your region. Pick another in `infra/.env` (Part B step 4) and re-run. |
| KQL/workbook empty | Telemetry not set up (D1), or ingestion delay (wait 5 minutes) |
| `provenance_report.py`: missing workspace | Run the `export LAW_WORKSPACE_ID=…` line in Part H |
| Anything demo-specific | See the **Troubleshooting** table under that demo in [RUNBOOK.md](RUNBOOK.md) |
