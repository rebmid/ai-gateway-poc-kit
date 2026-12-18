# Session 2 presenter runbook: Azure AI Gateway demos

**Presenter:** Wael Kdouh (Microsoft CSA) · **Audience:** the customer platform, security, FinOps and delivery
engineers (some joining for the first time) · **Follows:** 19 Nov session (APIM AI gateway policies, module 8)

The three demos map 1:1 to the agenda:

| # | Agenda item | Demo block | Time |
|---|---|---|---|
| 1 | Demo: one governed entry point | Agents + a workflow call Foundry models through one endpoint with Entra ID (keyless); alias swap; 401/403 | 11 min |
| 2 | Demo: policy and cost controls | Token limit (429 + Retry-After), per-developer $ budget (403 LlmCostQuotaExceeded), usage + chargeback in Azure Monitor (KQL + workbook), GitHub Copilot spend per developer next to the agents | 12 min |
| 3 | Demo: code provenance | GitHub Copilot agent mode in VS Code on the gateway model → commit trailers → GitHub Actions report (calls, tokens, $, model; approximate: key + time window) | 12 min |
| – | Requirements discussion | Per-developer budgets; GitHub Copilot in VS Code on the gateway | 10 min |

Rule from session 1 that still applies: **unbounded values (session IDs, prompt text) never become metric
dimensions.** In this kit, session IDs live only in logs, traces and commit trailers. Developer key names are bounded
by headcount.

Names used in the kit, the deck and this runbook: agents and workflows use **gpt-5-mini** (alias `chat`) with Entra ID
on `https://<gw>/default/models/openai/v1`; GitHub Copilot uses the alias **gpt-6.1-sol** with per-developer runtime
keys **copilot-dev-a**, **copilot-dev-b**, **copilot-lead-c**, and sends `x-ai-client: vscode-github-copilot`.

---

## Screen layout

| Screen | Content |
|---|---|
| Terminal 1 (`kit/`) | Demo 1 and demo 2 commands (font 18+, dark theme, `export PS1='$ '`) |
| VS Code (`~/demo/acme-support-tools`) | Demo 3: GitHub Copilot Chat panel (Agent mode, model **gpt-6.1-sol (Enterprise AI Gateway)**), Source Control, integrated terminal |
| Browser tab A | AI Gateway portal https://ai.gateway.azure.com → your gateway → **Models** (aliases), **Policies**, **Access** (API keys), **Monitoring** |
| Browser tab B | Azure portal → Log Analytics workspace → Logs, with queries 01–07 pasted in tabs (`python shared/kql_runner.py <file> --print`) |
| Browser tab C | Azure portal → Monitor → Workbooks → *AI Gateway usage, cost and chargeback* |
| Browser tab D | GitHub → `acme-support-tools` → Actions, and an open PR from the rehearsal |

Before each demo, `source` nothing. All scripts read `infra/.env`, `.env.generated` and `.secrets.env` themselves.
Activate the Python venv in the terminals: `source .venv/bin/activate`.

---

## T-24h checklist

- [ ] `az login` as the presenter in the demo tenant; `az account show` shows the right subscription.
- [ ] `./infra/deploy.sh` completed without `fail` lines. The smoke tests printed **HTTP 200 via alias chat** and
      **HTTP 200 via /responses, alias gpt-6.1-sol, key copilot-dev-a**.
- [ ] Telemetry exporter exists (portal **Monitoring** shows the dashboard tabs). Claims `tid, oid, appid, azp` are configured.
- [ ] `./demo2-policy-cost/workbook/deploy-workbook.sh` deployed the workbook.
- [ ] GitHub Copilot: the custom-models policy is enabled for the presenter's Copilot org (V12). VS Code and the
      GitHub Copilot extension are current (V13).
- [ ] `./vscode-github-copilot/render-vscode-config.sh --key copilot-dev-a`, then in VS Code: **Chat: Manage Language
      Models › Add Models › Custom Endpoint** with the printed URL, model `gpt-6.1-sol`, API Responses. Paste the
      `copilot-dev-a` secret when asked (it's `AIGW_KEY_COPILOT_DEV_A` in `infra/.secrets.env`; don't show that file).
      Add the `requestHeaders` block to `chatLanguageModels.json`. One Ask prompt returns an answer (V14, V15).
- [ ] Sample repo created: `demo3-code-provenance/sample-repo/setup-sample-repo.sh ~/demo/acme-support-tools <remote> --key copilot-dev-a`.
      Repo variables set (`./infra/setup-github-oidc.sh <org>/acme-support-tools`). One full rehearsal (agent mode,
      commit, push, PR) gave a green **ai-provenance** status. Keep that PR open as the backup for step 7.
- [ ] Full rehearsal of demos 1–3, then `./demo2-policy-cost/policies/reset-demo-counters.sh` and `alias_swap.sh restore`.
- [ ] **Record the fallback** (OBS or asciinema) for each demo, and screenshot: workbook, KQL 03 result (with Copilot
      rows), VS Code agent run, `git log -1` with trailers, job summary, PR comment, 429 and 403 terminal output.
      Keep the recordings on the desktop, not only in the cloud.
- [ ] Work through every item in [Verify before the session](#verify-before-the-session). Note what changed.

## T-1h checklist

- [ ] `az account get-access-token --scope https://ai.gateway.azure.com/Data.All -o none` succeeds (no MFA prompt mid-demo).
- [ ] `python demo1-governed-entry/negative_test.py`: all rows green (401, 403, 403, 200, 200).
- [ ] `./demo1-governed-entry/alias_swap.sh show`: `chat -> gpt-5-mini`.
- [ ] `./demo2-policy-cost/policies/reset-demo-counters.sh` was run **after** the last rehearsal. With `DEMO_COST_PERIOD=hour`,
      don't rehearse the budget within the same UTC hour as the live demo.
- [ ] `python demo2-policy-cost/seed_traffic.py` was run (warm data for the views, including the three Copilot keys;
      ingestion takes 3–5 min).
- [ ] `python shared/kql_runner.py demo2-policy-cost/kql/06-preflight-price-and-claims.kql`: rows with `WithOid > 0`,
      `WithCost > 0`, `PriceMissing = 0`, and `WithKey > 0` for the Copilot model (V16, V26).
- [ ] VS Code: model picker shows **gpt-6.1-sol (Enterprise AI Gateway)**; one Ask prompt answers; key `copilot-dev-a` is
      active (not suspended) and its daily budget isn't spent.
- [ ] Demo 3 repo clean: `git -C ~/demo/acme-support-tools status` is clean, the bug is present
      (`grep -n "weekday() < 6" src/ticket_sla.py`; reset: `git reset --hard <initial-commit>`), no active session
      (`ai-session status`), `git config ai.gatewayKeyName` prints `copilot-dev-a`.
- [ ] Close Teams/Outlook notifications. Set terminal and VS Code font size 18+. Open the browser tabs.

---

## Demo 1: one governed entry point (11 min)

**Goal:** agents and AI workflows reach Foundry models through **one endpoint** with **Entra ID only**, so there
are no keys in code or config. Models are chosen by **alias**, and access is decided by **RBAC per alias**.

**Story line:** "On 19 November we governed one API in APIM. The customer will have many agents, workflows and coding
assistants. Each would otherwise wire its own keys to its own deployments. Today every one of them talks to one
URL, proves who it is with Entra ID, and asks for a *capability* (an alias), not a deployment. GitHub Copilot in
VS Code uses the same URL with a per-developer key; that's demo 3."

| Step | Say | Run | Audience sees |
|---|---|---|---|
| 1 | "One URL, one OpenAI-compatible route for agents, workflows and GitHub Copilot." | Tab A → **Models**. Show aliases `chat`, `chat-premium`, `chat-demo-*` and `gpt-6.1-sol` (GitHub Copilot). | Aliases mapped to Foundry deployments |
| 2 | "There is no key in this repo. The agent uses my Entra identity." | `grep -rn "API_KEY" demo1-governed-entry shared \|\| echo "no API keys referenced"` then `python demo1-governed-entry/agent.py --ticket RS-48227` | `caller: <you> (oid …, aud …)`, tool calls `get_ticket`, `search_kb`, `check_entitlement`, then a triage answer citing **KB-SAP-2290**. Each turn shows `alias chat -> served by gpt-5-mini-…` |
| 3 | "A workflow is just more calls through the same door." | `python demo1-governed-entry/workflow.py --ticket RS-48213` | Table: summarize / classify / draft. All say `chat → gpt-5-mini`, with tokens and ms. JSON classification `Oracle / performance / P2`. Draft reply. |
| 4 | **Aha #1:** "Swap the model without touching code." | `./demo1-governed-entry/alias_swap.sh swap` then re-run step 3 | `chat now -> gpt-5.5`; workflow table shows **served by gpt-5.5** (same alias, same code) |
| 5 | "Canary is the same idea, 80/20." (optional) | `./demo1-governed-entry/alias_swap.sh canary` | Pool with weights 80/20 |
| 6 | **Aha #2:** "Identity decides who reaches which model." | `python demo1-governed-entry/negative_test.py` | `none → 401`, `norole → 403`, `devB chat-premium → 403`, `devB chat → 200`, `devA chat-premium → 200`. Point out: **the 401 and 403 calls never reached a model.** |
| 7 | "Access is granted like any Azure resource: to a group, on an alias." | Tab A → **Access** → Entra ID role assignments | `AI Gateway Models User` on workspace (dev A) vs on specific aliases (dev B, agent managed identity) |
| 8 | Reset | `./demo1-governed-entry/alias_swap.sh restore` | `chat -> gpt-5-mini` |

**Talking points:** runtime roles: **AI Gateway User** (models + tools), **AI Gateway Models User**,
**AI Gateway Tools User**. Scopes: all assets (`/workspaces/default`), one alias, or one MCP server. Control-plane
roles (AI Gateway Developer/Contributor) grant no runtime access. The agent's managed identity
(`id-acme-support-agent`) has the role on `chat` only, which is the hosted-agent pattern. Foundry hosted agents
get an Entra Agent ID (lab 16).

**Troubleshooting**

| Symptom | Fix |
|---|---|
| 403 for the presenter right after deploy | RBAC propagation (5–10 min). Re-run `negative_test.py`. |
| 401 with a valid login | Token audience/scope: user tokens use `https://ai.gateway.azure.com/Data.All` (the helper falls back automatically) |
| 400 "both api-key and Authorization" | Don't add an `api-key` header to the OpenAI client. The kit never does. |
| Alias swap not visible | Wait 10 s and run the workflow twice. `alias_swap.sh show` should list the new target. |
| Model name in output has a date suffix | Normal: `served by` is the model the provider reports. |

**Recorded fallback:** `fallback/demo1.mp4` (agent + workflow + swap + negative test), screenshot of the portal aliases.

---

## Demo 2: policy and cost controls (12 min)

**Goal:** limits and budgets **per developer** are enforced at the gateway (429 for tokens, 403 for dollars) before
the model is called. Usage and **chargeback** come straight from Azure Monitor.

**Story line:** "In session 1 we capped tokens with `llm-token-limit`: 500 TPM, 2,000 per day, counter key =
subscription + `x-demo-run`. Two things change today. The counter key is the **developer's Entra identity**, and
FinOps can give each developer a **dollar budget**, because 1,000 tokens on a premium model aren't 1,000 tokens on
a mini model."

| Step | Say | Run | Audience sees |
|---|---|---|---|
| 1 | "Two dedicated aliases keep the demo isolated (the old `x-demo-run` trick)." | Tab A → **Policies**, or `./demo2-policy-cost/policies/apply-policies.sh` (prints current policies) | `chat-demo-tpm`: tokenLimit 500/minute + 2000/day, counter `identity`. `chat-demo-budget`: costLimit $0.01/hour per identity, override for dev B $0.03 (claims `tid` + `oid`) |
| 2 | "Dev A bursts." | `python demo2-policy-cost/loadgen.py --scenario tpm --identity devA` | `#1 200 … #2 200 …` then **`429 Too Many Requests  Retry-After: NNs`** and "The backend was never called for the 429." |
| 3 | "Dev B isn't affected: separate counter." | `python demo2-policy-cost/loadgen.py --scenario tpm --identity devB --max-requests 1` | 200 |
| 4 | **Aha #1:** "Now dollars, not tokens." | `python demo2-policy-cost/loadgen.py --scenario budget --identity devA` | 3–5 × `200 … ~$0.003 (session ~$0.0…)`, then **`403 Forbidden … LLM cost quota is exceeded`** and "Budget exhausted: stopped BEFORE the model was called." |
| 5 | "Dev B's lead budget is bigger, same alias, same calls." | `python demo2-policy-cost/loadgen.py --scenario budget --identity devB --max-requests 4` | 4 × 200 (no 403) |
| 5b | (optional) "Same control for a GitHub Copilot developer key." | `python demo2-policy-cost/loadgen.py --scenario copilot-budget --key copilot-dev-b` (after a tiny override at T-1h: `new-developer-key.sh copilot-dev-b --daily-budget 0.02`) | Responses API calls with the key, then **403** for `copilot-dev-b` only |
| 6 | "Where does finance see it?" | Tab B → run **03-chargeback-per-developer-per-day** (or `python shared/kql_runner.py demo2-policy-cost/kql/03-chargeback-per-developer-per-day.kql`) | Rows per **Day × Developer × Team × Client**: GitHub Copilot (VS Code) rows for `copilot-dev-a`, `copilot-dev-b`, `copilot-lead-c` on gpt-6.1-sol next to the support triage agent and workflows on gpt-5-mini |
| 7 | **Aha #2:** "Same data, one view." | Tab C → workbook | Totals, cost by team, Copilot vs agents (pie), cost per developer over time, usage by developer/client/model, chargeback, Copilot usage by key, throttled/blocked, top sessions |
| 8 | "And if you stay on APIM?" | Show `demo2-policy-cost/apim-equivalent/policy.xml` | `llm-token-limit` keyed on the `oid` claim, `llm-emit-token-metric` with **bounded** dimensions, session ID in a `trace` policy (logs only) |

**Talking points:**
- Token limits: per minute/hour/day, counted per caller identity (runtime key or Entra `tid`+`oid`). Copilot keys
  get 400,000 tokens/minute each (lab 24 used 100,000; VS Code agent mode sent 50k+ tokens per request in rehearsal,
  and 100,000 gave 429s after two prompts). The response is
  429 + `Retry-After`, and the backend is never called.
- Cost limits: estimated USD from observed tokens × public pricing, in fixed UTC calendar windows
  (hour/day/week/month/year). The response is 403 `LlmCostQuotaExceeded`. Overrides go by API key or by token
  claims, and the first match wins. A claim override gives **each** matching identity that amount; it doesn't
  pool a team budget. It's a guardrail, not an invoice: concurrent calls can overshoot slightly, and missing
  prices fail open.
- Scopes: gateway (all models, including future ones), model, or alias. Every applicable policy is checked.
- Chargeback callers: an Entra object ID (agents, workflows) or `api-key:copilot-<developer>` (GitHub Copilot).
  `infra/developers.csv` maps both to a developer and team; the key name is the attribution value.
- Telemetry: OpenTelemetry to App Insights (`OTelLogs`, `OTelSpans`; metrics in Azure Monitor workspace). Claims
  `tid`/`oid` can be metric dimensions because they're bounded by headcount. The session ID is not.

**Troubleshooting**

| Symptom | Fix |
|---|---|
| No 429 | The limit counts output tokens mostly (cached input barely counts). Raise `max_completion_tokens` or lower `DEMO_TPM`; wait 60 s between runs. |
| 429 on the very first call | Counter still full from a rehearsal: wait 60 s, or run `reset-demo-counters.sh`. |
| No 403 within 12 calls | Run KQL 06: `PriceMissing > 0` means cost limits fail open for that model. Use the recording. Check dev A has no override. |
| 403 on the first budget call | The budget was spent in this UTC hour during rehearsal: run `reset-demo-counters.sh` (new policy ID) or switch to `--identity presenter`. |
| KQL returns no rows | Ingestion takes 2–5 min. Show the seeded data (T-1h) and the workbook, and come back at the end. |

**Recorded fallback:** `fallback/demo2.mp4` + screenshots of 429/403 output, KQL 03 table and the workbook.

---

## Demo 3: code provenance with GitHub Copilot in VS Code (12 min)

**Goal:** a developer uses GitHub Copilot **agent mode in VS Code** on the gateway model to fix a bug and add a test.
Every model call goes through Azure AI Gateway on the developer's own key. The commit carries provenance trailers,
and CI turns them into "AI provenance: N calls, X tokens, $Y, model", labelled **approximate: key + time window**.

**Story line:** "The customer's developers already live in VS Code with GitHub Copilot. The customer asked: can that traffic go
through the same governed door, with a budget per developer, and when code lands in a customer fix, can we see which
AI activity produced it and what it cost? Copilot lets us bring our own model endpoint, so we point it at the
gateway. No prompt text is stored."

| Step | Say | Do (VS Code in `~/demo/acme-support-tools`, terminal in the same folder) | Audience sees |
|---|---|---|---|
| 1 | "Copilot, pointed at our gateway." | Command Palette › **Chat: Manage Language Models**. Show the **Enterprise AI Gateway** group (added at T-24h; walk through Add Models › Custom Endpoint fields without saving). Open `chatLanguageModels.json`. | URL `https://<gw>/default/models/openai/v1/responses`, model `gpt-6.1-sol`, API Responses, `"apiKey": "${input:chat.lm.secret…}"` (VS Code holds the key, the file doesn't), `requestHeaders: x-ai-client: vscode-github-copilot` |
| 2 | "Pick the model like any other." | Chat panel → model picker → **gpt-6.1-sol (Enterprise AI Gateway)** → **Agent** mode. Show `.vscode/settings.json`. | The gateway model in Copilot's picker; `"git.addAICoAuthor": "chatAndAgent"` (pilot repo only) |
| 3 | "A real bug in our support-ticket SLA helper." | `cat src/ticket_sla.py` and `python -m pytest -q` in the terminal | `weekday() < 6`; 3 tests pass, the weekend case isn't tested |
| 4 | "Mark the start of AI-assisted work (optional)." | `<kit>/demo3-code-provenance/bin/ai-session start` | Session ID, start time, **key copilot-dev-a** (the name, never the secret) |
| 5 | **Aha #1:** "Agent mode, through the gateway." | Agent prompt: *"A P2 ticket opened on Friday shows as breached on Saturday. Fix the bug in src/ticket_sla.py and add a pytest test for a ticket opened on Friday."* Approve the edit and the test run. | Copilot reads the file, changes `< 6` to `< 5`, adds a Friday test, runs pytest: all pass. Tab A **Monitoring**: requests under key `copilot-dev-a` |
| 6 | "Commit as usual. The hook stamps provenance." | Source Control → message `fix(sla): skip weekends when adding business days` → Commit. Then `git log -1` in the terminal. | `Co-authored-by: Copilot <copilot@github.com>` (from VS Code) plus **`AI-Session-Id`**, `AI-Client: vscode-github-copilot`, `AI-Gateway`, **`AI-Gateway-Key: copilot-dev-a`**, `AI-Window-Start`, `AI-Window-End` |
| 7 | "CI does it on every push." | `git switch -c fix/sla-weekends && git push -u origin fix/sla-weekends && gh pr create --fill` | Tab D: **AI provenance** workflow → job summary: calls, tokens in/out (**n/a** for VS Code: streamed calls are logged with cost only; say so), estimated $, model `gpt-6.1-sol`, client breakdown, **"Join: approximate: key + time window"**; commit status; PR comment. Ingestion takes 2–5 min: show the rehearsal PR meanwhile. |
| 8 | **Aha #2:** "And the other way: from the gateway to the commit." | `python tools/ai-provenance/provenance_report.py --reverse --key copilot-dev-a --lookback 2h` (or Tab B: `demo3-code-provenance/kql/key-activity.kql`, then KQL 07) | 10-minute bins of `copilot-dev-a` activity with calls, tokens, $ and the commit whose window covers each bin |
| 9 | "Finance sees it too." | Tab B: KQL 03 (or the workbook chargeback tile) | Copilot spend per developer (`copilot-dev-a/b`, `copilot-lead-c`) next to the support triage agent |
| 10 | "What did we store?" | Tab B: `OTelLogs \| where TimeGenerated > ago(1h) \| take 1 \| project Attributes` | Model, tokens, cost, key/identity. **No prompt or code** (payload capture off). |

**Fallback (VS Code, custom-models policy or network not ready):** replace step 5 with
`python <kit>/demo3-code-provenance/copilot_traffic_simulator.py` (four Responses API calls with the `copilot-dev-a`
key, `x-ai-client: vscode-github-copilot` and Copilot-sized prompts, then a known-good patch), and step 6 with
`git add -A && git commit -F .git/ai-suggested-commit-msg.txt && git log -1`. Everything after step 6 is identical.

**Talking points:**
- BYOK sends Copilot **chat, agent mode and their utility tasks** to the gateway. **Inline suggestions/completions,
  semantic search and embeddings still use GitHub's service**, governed by GitHub Copilot Business/Enterprise
  policies and usage metrics. Say it before anyone asks.
- Copilot never sees a Foundry credential: the gateway calls Foundry with its managed identity. The developer has a
  key that the platform team can suspend, with a token limit (400k TPM) and a daily budget per key.
- The join is **approximate (key + time window)**, and we say so on the summary. The gateway's telemetry attributes
  are claims/identity-based; a custom header value isn't logged as an attribute (the gateway reads
  `x-ai-session-id` only for session affinity), and VS Code can't send a per-session header anyway. One key per
  developer (and per tool if needed) keeps it tight.
- Exact session joins remain available where the customer controls the client: SDK-built agents and workflows (demos 1–2)
  send `x-ai-session-id` and record response IDs. APIM can log a request header directly if the customer needs exact joins
  for Copilot too.
- `Co-authored-by: Copilot` is VS Code's own, opt-in signal (`git.addAICoAuthor`, default off since 1.119). Useful,
  not proof; the exact text may change (V18).
- The GitHub workflow uses OIDC with **Log Analytics Reader** only. There are no secrets in the repo; trailers
  carry the key **name**, never the key.

**Troubleshooting**

| Symptom | Fix |
|---|---|
| Model not offered / Custom Endpoint missing | Custom-models policy not enabled for the Copilot org (V12) or old VS Code/Copilot (V13). Use the simulator fallback. |
| 404 from the endpoint | The URL must be the full `…/default/models/openai/v1/responses`; the model must be exactly `gpt-6.1-sol` (the gateway has no `GET /models`, so type it) |
| 401 | Wrong or suspended key (`new-developer-key.sh copilot-dev-a --resume`); never send both `api-key` and `Authorization` |
| 429 | Per-key token limit (VS Code agent requests can be 50k+ tokens): wait for Retry-After or raise `COPILOT_TPM_PER_KEY` and re-run `new-developer-key.sh --policies-only` |
| 403 LlmCostQuotaExceeded | The key's daily budget is spent: `new-developer-key.sh copilot-dev-a --daily-budget 10` (resets at 00:00 UTC) |
| No trailers on the commit | Hooks not installed (`<kit>/demo3-code-provenance/bin/install-hooks.sh .`), a global `core.hooksPath` overrides `.git/hooks`, or no AI signal (no session and no `Co-authored-by: Copilot`) |
| Trailers but no `AI-Gateway-Key` | `git config ai.gatewayKeyName copilot-dev-a` |
| Report: "no gateway calls found yet" | Ingestion delay: re-run in 2 min (the CI job waits up to 5 min). Check the key attribute in OTelLogs (V16). |
| CI: `AADSTS700213` / login fails | Federated credential subject must match the subject GitHub sends (shown in the failed log). Newer repos use immutable IDs: `repo:<owner>@<owner-id>/<repo>@<repo-id>:pull_request`, older ones `repo:<owner>/<repo>:pull_request`. Re-run `./infra/setup-github-oidc.sh <owner>/<repo>`: it reads the repo's prefix from GitHub and updates both credentials |
| CI: query 403 | The OIDC app needs **Log Analytics Reader** on the workspace; `LAW_WORKSPACE_ID` must be the workspace **GUID** |

**Recorded fallback:** `fallback/demo3.mp4` + screenshots of the VS Code agent run, `git log -1`, job summary, PR comment.

---

## Requirements discussion (10 min): prompts and where the kit answers them

Agenda line: **Per-developer budgets; GitHub Copilot in VS Code on the gateway**

| Customer question | Answer to give | Show |
|---|---|---|
| Per-developer budgets? | Yes: cost limit at **gateway scope** with Identity counting gives one budget per developer across all models. Overrides go per developer (tid+oid), per app (`appid`) or per runtime key; each Copilot key (`copilot-<developer>`) has its own daily budget and token limit. Team **pooled** budgets aren't native: use a team key or a per-team alias, and report team totals in KQL. | `production-per-developer-budget.json`, `new-developer-key.sh`, KQL 02/03/07 |
| Can our VS Code Copilot use the gateway? | Yes, documented in Azure AI Gateway lab 24: Copilot BYOK **Custom Endpoint**, Responses API, URL `…/default/models/openai/v1/responses`, model `gpt-6.1-sol`, one runtime key per developer. Chat and agent mode work. On Copilot Business/Enterprise an admin must allow custom models first. Copilot never sees a Foundry credential. | `vscode-github-copilot/README.md`, demo 3 |
| What about inline completions? | They don't go through the gateway: inline suggestions/completions, semantic search and embeddings still use GitHub's service. They stay governed by GitHub Copilot Business/Enterprise policies and usage metrics. The gateway governs chat and agent traffic, where the large prompts and most of the cost are. | `vscode-github-copilot/README.md` (scope table) |
| Per-developer or central config? | **Per-developer keys** (this kit): attribution, budgets, suspend one developer, commit provenance per developer; 5-minute setup per developer. **Enterprise BYOK** (GitHub enterprise › AI controls › Copilot › Custom models, OpenAI Compatible provider; public preview): central rollout, but one key per organization, so attribution and budgets are org-level. Reference implementation: microsoft/GitHub-Copilot-BYOK-with-APIM. Recommendation: per-developer keys for the PoC, revisit enterprise BYOK at GA. | `vscode-github-copilot/README.md` (decision table) |
| Can we get exact session-level joins? | Not for VS Code today: the commit-to-calls join is **approximate (key + time window)**, because the gateway's telemetry attributes are claims/identity-based and VS Code can't send a per-session header. Exact joins exist for SDK-built agents/workflows (session header + response ID, KQL 04). If the customer needs exact joins for Copilot, APIM can log a request header directly; we'll also raise a feature request for header-sourced attributes (OI-09). | demo 3 README, `apim-equivalent/` |
| Do we need APIM too? | Keep APIM for the API estate. Use Azure AI Gateway for model and MCP traffic, including Copilot chat/agent ($ budgets, aliases, MCP federation, OTel). Note the AIGateway-SKU migration deadline of 15 Jan 2027. | `docs/APIM-vs-AI-Gateway.md` |
| Private networking? | Inbound private endpoint + outbound VNet integration to private Foundry (lab 18). PoC week 3. | PoC TC-22 |

Close with `poc/POC-TEST-PLAN.md` (3 weeks, 24 test cases; success criteria include Copilot traffic on each pilot
developer's own key, a per-developer 403, chargeback by developer, at least one linked commit per pilot developer,
and the completions scope gap acknowledged) and fill owners and dates live in `poc/open-items-tracker.csv`.

---

## Reset steps

| When | Command |
|---|---|
| Between rehearsal and live | `./demo1-governed-entry/alias_swap.sh restore` · `./demo2-policy-cost/policies/reset-demo-counters.sh` · if you shrank a Copilot budget: `./vscode-github-copilot/new-developer-key.sh copilot-dev-b --daily-budget 10` · in the sample repo: `git reset --hard <initial-commit> && git clean -fd && rm -f .git/ai-session.json` |
| After the session | Keep the environment for the PoC, or `./infra/teardown.sh` (deletes RG incl. gateway keys, demo SPs, GitHub OIDC app, local secrets; purges Foundry). Remove the custom endpoint from VS Code (Manage Language Models). |

---

## Verify before the session

These items couldn't be confirmed from public documentation on 10 Dec 2026. They're marked `# VERIFY` (or `VERIFY`)
in the code. Each has a fallback, so none blocks the demo.

| # | Item | Where | How to verify | Fallback if it fails |
|---|---|---|---|---|
| V1 | `az aigateway model-alias set` accepts `-n`, `--routing-name`, `--backend-model resource-id=… priority=… weight=…` and replaces the pool; repeated `--backend-model` for a weighted canary | `deploy.sh`, `alias_swap.sh` | `az aigateway model-alias set --help` | Use `model-alias create` / `update`, or the portal alias editor |
| V2 | ARM path `…/aigateways/<gw>/workspaces/default/aliases/<alias>` for `az rest` GET/PATCH of `properties.policies` (role scope uses this path, per lab 11) | `lib.sh`, `apply-policies.sh`, `new-developer-key.sh` | `az rest --method get --url "$(…alias_arm_url chat)"` | `az aigateway model policy set-token-limit / set-cost-limit` on the model, or the portal policy wizard |
| V3 | Two `tokenLimit` entries (minute + day) on one alias | `apply-policies.sh` | Read back policies after apply | Put the daily quota on the model (`--token-period day`) |
| V4 | A new cost-limit policy ID starts a fresh counter | `reset-demo-counters.sh` | Exhaust, reset, call again | Wait for the next UTC hour, or demo with another identity |
| V5 | `az aigateway model-provider sync` apply semantics | `deploy.sh` (re-runs only) | `--help`; run with `--dry-run` first | Skip; provider import is one-time |
| V6 | Gateway model registration names match Foundry deployment names (incl. `gpt-6.1-sol`) | `deploy.sh` `model_id_for` | `az aigateway model list … -o table` | Set `MODEL_1_ID` / `MODEL_2_ID` / `COPILOT_MODEL_ID` manually in `.env.generated` |
| V7 | CLI exporter creation (`--kind OpenTelemetry --open-telemetry @otlp.json --application-insights @link.json`), OTLP endpoint/DCR discovery, and the exporter type property name used for discovery | `deploy.sh` step 8 | `az aigateway telemetry-exporter create --help`; `telemetry-exporter list -o json` | Use the portal **Configure telemetry** wizard (recommended), then re-run deploy for claims |
| V8 | Gateway continues an incoming W3C `traceparent` (OTelLogs.TraceId = session UUID without dashes), for SDK-built agents | `aigw.traceparent_for`, KQL 04 | After a demo 1 run: `OTelLogs \| where TraceId == "<uuid-no-dashes>"` | response-id matching (already in KQL 04) |
| V9 | Inference records = OTelLogs rows with `gen_ai.request.model`; usage keys `azure.ai_gateway.client.usage.prompt_tokens/completion_tokens`, and which names the gateway writes for Responses API calls (`input_tokens/output_tokens` fallback in the KQL). **Checked 15 Dec 2026:** streamed calls (every VS Code Copilot call) carry `azure.ai_gateway.client.token.cost` but no usage attributes, in OTelLogs and OTelSpans | `_gateway_calls.kql`, demo 3 KQL | `OTelLogs \| where Attributes["gen_ai.request.model"] == "gpt-6.1-sol" \| take 5 \| project Attributes` | The KQL flags such calls (`TokensReported`); reports show tokens as **n/a** (or ≥ when partial) with a `TokenNote`. Cost and call counts are complete: present Copilot spend in dollars |
| V10 | Response header names for remaining tokens, remaining budget and per-call estimated cost | `loadgen.py` prints whatever is returned | Look at a 200 / 429 / 403 in `loadgen.py` output | None needed (script doesn't assume names) |
| V11 | Entra scope for a signed-in user via `DefaultAzureCredential` (`/Data.All` first, then `/.default`) and that the token is accepted | `shared/aigw.py` | Run `agent.py` as presenter | Set `AIGW_TOKEN_SCOPE` in `infra/.env` to force a scope |
| V12 | Custom models are allowed for the customer's (and the presenter's) Copilot org/enterprise: the **Bring Your Own Language Model Key in VS Code** policy | GitHub org/enterprise settings | Custom Endpoint appears under Manage Language Models › Add Models | Simulator fallback for the demo; OI-05 for the PoC |
| V13 | VS Code + GitHub Copilot version on the presenter and pilot laptops (lab 24 tested 1.143) supports Custom Endpoint with `apiType: responses`, and a pasted `chatLanguageModels.json` entry with a `${input:chat.lm.secret…}` reference prompts for the key | `vscode-github-copilot/` | Help › About; add the model through the UI | Add the model through the UI only (VS Code writes the JSON) |
| V14 | The full `/responses` URL works from VS Code (chat and agent mode, streaming, tool calls) with model `gpt-6.1-sol` typed by hand | `chatLanguageModels.template.json` | One Ask and one Agent prompt | Simulator fallback; check the URL ends in `/responses` |
| V15 | `requestHeaders` (`x-ai-client: vscode-github-copilot`) is sent by VS Code, and whether the gateway records it anywhere (expected: not as a telemetry attribute) | `chatLanguageModels.template.json`, KQL `Client` column | Point the endpoint at a request inspector once, or check OTelSpans attributes | Client is derived from the key name (`copilot-*`), which the KQL already does |
| V16 | The runtime key name is visible in gateway telemetry (`azure.ai_gateway.api_key_id` = key name or a resource ID ending in it) | `_gateway_calls.kql`, `session-provenance.kql`, `key-activity.kql` | KQL 06 `WithKey > 0`; `OTelLogs \| take 5 \| project Attributes` after a Copilot call | Map the logged key ID to names in `infra/developers.csv`; Monitoring › usage by key in the portal |
| V17 | Copilot agent prompt sizes vs the per-key token limit (now 400k TPM; 100k gave 429s on 15 Dec) and the `maxInputTokens`/`maxOutputTokens` values in the template | `.env` `COPILOT_TPM_PER_KEY`, `COPILOT_MODEL_CAPACITY`, template | KQL 07 `Throttled429` after real use (token counts are n/a for streamed calls, see V9) | Raise the limit and re-run `new-developer-key.sh --policies-only`; remove the max token fields |
| V18 | `git.addAICoAuthor` trailer text (`Co-authored-by: Copilot <copilot@github.com>`) and the planned consent prompt / possible "Assisted-by" trailer | hook, report | Commit an agent-mode change with `chatAndAgent` | The hook also accepts `Assisted-by: … Copilot`; provenance doesn't depend on this trailer |
| V19 | VS Code's built-in **Azure** model provider with Entra ID against the gateway (scope `https://ai.gateway.azure.com/Data.All`) | PoC stretch goal | Add an Azure provider model pointing at the gateway | Per-developer runtime keys (the confirmed path) |
| V20 | Model availability in the region: `gpt-6.1-sol` version `2026-09-29` (Copilot, 400k TPM GlobalStandard) and `gpt-5.5` (second model) | `.env`, `deploy.sh` | `az cognitiveservices model list -l eastus2 -o table` | Set `COPILOT_MODEL_NAME` to any GPT-5-class model with tool calling and streaming; pick another `MODEL_2_NAME` |
| V21 | `az aigateway api-key create/list-secrets/update` flags (the kit relies on `-g --gateway-name -n`; secret property `primaryKey`; `--state Suspended/Active`), the cost-limit override shape `apiKeyResourceId`, and that `tokenLimit` has no per-key override | `new-developer-key.sh` | `az aigateway api-key create --help`, `update --help`; read back policies | Portal: Access › API keys (create, copy, suspend); Policies wizard for overrides |
| V22 | `az cognitiveservices account create --allow-project-management` flag | `deploy.sh` | `--help` | Drop the flag |
| V23 | Bicep schema for `Microsoft.ApiManagement/aigateways@2026-11-01` (azd path) | `infra/resources.bicep` | `az bicep build -f infra/main.bicep` | Use `deploy.sh` (CLI path) |
| V24 | Microsoft Agent Framework import names and `default_headers` | `agent_maf.py` | `python agent_maf.py` | Use `agent.py` (OpenAI SDK) |
| V25 | Client-side records land in `AppTraces` with `Properties["ai.session.id"]` / `["gen_ai.response.id"]` (SDK agents) | `aigw.record_call` | `AppTraces \| where Message == "ai.gateway.call" \| take 5` | Local ledger in `.git/ai-sessions/*.jsonl` |
| V26 | Pricing present for the demo models, including `gpt-6.1-sol` (`azure.ai_gateway.price_missing` = false); otherwise cost limits fail open | KQL 06 | Run KQL 06 at T-1h | Use the recording for the 403 steps |
| V27 | APIM: `ApiManagementGatewayLlmLog.CorrelationId` = `context.RequestId`; logged-header property name in AppRequests | `apim-equivalent/README.md` | Query an APIM test call | Use the `trace` policy path |
