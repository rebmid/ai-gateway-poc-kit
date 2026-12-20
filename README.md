# Acme AI Gateway

Azure AI Gateway in front of Microsoft Foundry for Acme's developers and coding agents (Claude Code, Codex,
OpenCode). One subscription, one resource group, deployed with Bicep on Azure Verified Modules.

```
developer or agent ──key──▶ Azure AI Gateway ──managed identity, private endpoint──▶ Foundry (keys off, no public access)
                              │  per-developer USD budget, token limit, content safety
                              └─ OpenTelemetry (prompts, responses, cost) ──▶ Application Insights / Log Analytics
```

Where this sits in Acme's Azure estate (management groups, subscriptions and spokes): [the placement diagram](docs/lab-results-summary.md#where-it-sits-in-your-azure-estate). It is our recommendation, since Acme hasn't stated its management groups. This repository builds the AI gateway subscription's contents only, with no hub, firewall or other platform pieces.

## What it deploys

| Area | Resources | Acme rows |
|---|---|---|
| Gateway | AI Gateway, Foundry provider, one alias per model, one key per developer with the team on the key | 8, 9, 14, 15 |
| Model catalogue | Mirrors Acme's mix: 2 Responses aliases (Codex models), 7 chat, 3 embeddings, plus 6 Claude added after deployment. Names live in the parameters files. Images and rerank have no gateway route yet | 1 to 8 |
| Controls | One USD budget per developer per calendar month across all models, set at gateway scope (403 when reached); on every alias, a token limit per developer (429); on chat and Responses aliases, content safety (saved on the gateway; Foundry's content filter blocks with 400 until the gateway enforces it). Embedding aliases have no content safety: in the lab it made every embedding call fail with 500 | 18, 19, 21, 30 |
| Foundry | One account with local auth off and public access off, reached through a private endpoint by the gateway's managed identity | 32, 35 |
| Network | VNet with the gateway's outbound subnet and the private endpoint subnet, private DNS zones | 35 |
| Logging | Log Analytics, Application Insights with OTLP, prompt and response capture, a custom role that limits who can read prompt bodies, a write-once evidence archive | 22, 26, 28 |
| Cost | Resource group budget (50/80/100%), tags inherited from the resource group, a report of untagged resources, alerts on daily spend and on blocked calls | section 5.2 |

What it does not cover yet, and why, is in [docs/requirements-coverage.md](docs/requirements-coverage.md).
The lab results, written for the customer team, are in [docs/lab-results-summary.md](docs/lab-results-summary.md).

## Why LiteLLM can stay behind the gateway

Acme runs LiteLLM in front of Foundry today. Their requirements document puts the gateway at the edge (§4, §5.8) and
asks whether "LiteLLM-behind-APIM [is] a supportable interim" (§6). It does not say LiteLLM goes away. Their §4 lists
what LiteLLM does that the gateway doesn't, today:

- per-person dollar budgets across vendors and modalities with a hard stop (row 18)
- three inbound protocols passed through natively, including Anthropic Messages (row 1)
- full-body prompt storage with a trace UI for non-engineers (rows 22, 28)
- same-day support for new model parameters (row 40)

Rows 23 and 25 add the session ID and tags on every call, which LiteLLM stores today. The lab showed the gateway
doesn't record them ([TC-20](docs/evidence-tc20.md)), but LiteLLM behind it still does ([TC-22](docs/evidence-tc22.md)).

The gateway also keeps no answer for streamed calls (row 22). LiteLLM behind the gateway closes both gaps, and the lab
proved it on 20 Dec: its spend log kept the full prompt, the full answer and the session ID of streamed and
non-streamed calls, with nothing cut ([TC-22](docs/evidence-tc22.md)). Acme's LiteLLM needs two settings for this:

- `STORE_PROMPTS_IN_SPEND_LOGS=true`: store each call's request and answer in the spend log.
- `MAX_STRING_LENGTH_PROMPT_IN_DB` raised (the lab used `1000000`): by default LiteLLM cuts any stored text over
  2,048 characters.

What is still asked of Microsoft (headers in the gateway's telemetry, streamed answers, `traceparent`) is listed in
[requirements coverage](docs/requirements-coverage.md#asks-to-microsoft).

## Budgets: what stops a developer's spend

Which part enforces the dollar budget depends on the route a call takes.

| Route | What stops spend | Tested |
|---|---|---|
| Developer → gateway → Foundry (the aliases this kit deploys) | The gateway: one USD budget per developer per calendar month, 403 `LlmCostQuotaExceeded` when reached | Yes. Codex on `gpt-5.3-codex` was stopped at a USD 0.25 test limit ([evidence](docs/evidence-codex-budget.md)) |
| Developer → gateway → LiteLLM → Foundry (if Acme keeps LiteLLM behind the gateway) | LiteLLM's own per-key budgets, 422 `budget_exceeded` when reached. The gateway records no cost for calls to a custom provider, so its budget never stops them | Yes. A LiteLLM key with a USD 0.005 budget was refused with 422 after 5 calls (about USD 0.0055), and the gateway recorded 72 calls to LiteLLM, none with a cost ([TC-22](docs/evidence-tc22.md)) |

- On both routes, the call that crosses the limit still goes through. The calls after it are refused.
- The two stops look different to the developer: 403 from the gateway, 422 from LiteLLM.
- Budgets reset at the start of each calendar month (UTC), not on a rolling 30 days.
- On the LiteLLM route, LiteLLM still knows who the developer is: each developer sends their own LiteLLM key in
  `x-litellm-api-key` next to their gateway key, and LiteLLM's spend log recorded the developer, session ID and tags
  ([TC-22](docs/evidence-tc22.md)).

## Layout

```
infra/
  main.bicep                  entry point (subscription scope)
  modules/                    network-foundry, gateway, telemetry, prompt-access, finops
  parameters/                 nonprod.parameters.json, prod.parameters.json (templates, no real IDs)
scripts/
  connect-telemetry.ps1       connects the gateway to Application Insights (Bicep can't do this step alone)
  set-gateway-policies.ps1    sets the per-developer USD budget at gateway scope (Bicep can't write it)
  import-claude.ps1           publishes Acme's existing Claude deployments with the same controls
  set-evidence-retention.ps1  sets seven-year (2,556-day) retention on the prompt tables
docs/
  requirements-coverage.md    every Acme row: built, partial or gap
  test-plan.md                what to prove in non-production before production
RUNBOOK.md                    deploy, verify, operate
```

## Deploy

Follow [RUNBOOK.md](RUNBOOK.md). Deploy to non-production first and run [docs/test-plan.md](docs/test-plan.md) there.

Copy a parameters template to `infra/parameters/<env>.local.json` and fill in the real values. Files ending in
`.local.json` are git-ignored, so subscription details and emails never reach the repository.

## Cost

| Item | Monthly |
|---|---|
| AI Gateway | Free up to 10,000 requests a month until 31 Dec 2026. From 1 Jan 2027: USD 500 per gateway, including 10M requests |
| Foundry private endpoint | about USD 7 |
| Private DNS zones (3) | about USD 1.50 |
| Log Analytics and Application Insights | per GB ingested |
| Log alerts (2), evidence storage | a few dollars |
| Model calls | per token |

One environment costs roughly USD 15 to 25 a month plus tokens until 31 December 2026, and about USD 525 a month plus tokens from 1 January 2027, when gateway billing starts.
