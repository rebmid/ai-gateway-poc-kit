# Azure AI Gateway lab: results summary

Results as of 20 December 2026. All tests ran in a non-production Azure subscription (East US 2) built from this
repository. Each result links to its evidence file in [docs/](.).

**In short.** Azure AI Gateway at the edge, with your existing LiteLLM kept behind it, meets the requirements tested
here. The gateway gives one governed front door: a key per developer, a monthly dollar stop, token limits, private-only
access to Foundry and failover. LiteLLM behind it keeps what the gateway doesn't record today: the session ID, the
tags, and the full answer of streamed calls. Both parts were proven end to end.

Labels used below: **Proven** means a lab test showed it. **Documented** means Microsoft's documentation or the
gateway's API says it. **Inferred** means reasoning, not a test result.

## The architecture

Every call enters through Azure AI Gateway. After it, a call takes one of two routes.

![Every call enters through Azure AI Gateway. Route 1 goes straight to Foundry; route 2 goes through LiteLLM to Foundry.](images/architecture.png)

- **The gateway is on every call.** It checks the developer's gateway key, applies the token limit, fails over between deployments and logs the call.
- **Route 1, direct.** The gateway's monthly budget stops spend (403). The gateway's logs are the record.
- **Route 2, through LiteLLM.** LiteLLM checks the developer's own LiteLLM key, stops spend with its own budget (422) and records the session ID, tags and full transcript.

## Where it sits in your Azure estate

![The AI gateway gets its own subscription and spoke network under the Corp management group. Every other zone reaches it privately through the hub.](images/azure-placement.png)

What you've described: your corporate network sits on one side of a trust boundary. On the other side is one subscription
for the innovation team, which today holds the developer hosts (CDEs), LiteLLM, Langfuse, Foundry and the logs. You plan
to rebuild it for production with a corrected address range, a connection to the corporate network, and a separate zone
for applications whose AI calls still go through the zone. Your requirements list the current shared subscription, which
has no IT owner, as a P0 landing-zone gap. You haven't said which management groups you use, so the layout below is our
recommendation, not something you've stated.

- **Recommended: management groups.** Use the standard Azure landing zone layout: Platform, Landing zones (Corp and
  Online) and Sandbox under your own intermediate root. Microsoft's guidance is to add no AI-specific management group,
  and to place internal AI workloads under Corp. **Documented.**
- **Recommended: the AI gateway's own subscription and spoke, under Corp.** The gateway, Foundry, the logs and the
  write-once archive go in one subscription per environment (production and non-production), each with its own spoke
  network peered to the hub. Microsoft's AI gateway landing zone guidance offers the gateway in the hub or in a
  dedicated spoke, and recommends the spoke for large enterprises with strict network segmentation. **Documented.** This
  repository builds that subscription's contents.
- **Recommended: every other zone is a separate spoke that calls the gateway through the hub.** That covers the
  developer zone (CDE hosts, coding agents, CI runner) and the application zone, so no zone has its own path to a model.
  **Inferred**, from your requirement that all model use goes through one governed path.
- **Online stays empty for AI.** The gateway isn't internet-facing (requirement row 35). **Inferred.**
- **Not built here.** The hub, firewall, corporate connection and the Platform subscriptions are your platform team's
  work, already planned for the production rebuild. This repository adds none of them.

Sources: Microsoft Cloud Adoption Framework, [AI ready](https://learn.microsoft.com/en-us/azure/cloud-adoption-framework/ai/ready)
("Organizations generally don't need AI-specific management groups"; internal AI workloads "generally belong under the
internal ("Corp") management group"); Azure AI Landing Zones, [AI gateway landing zone](https://azure.github.io/AI-Landing-Zones/ai-gateway-landing-zone/)
(spoke placement "recommended ... for large enterprises with strict network segmentation requirements").

## What was built

Everything sits in one subscription and one resource group, deployed with Bicep using Azure Verified Modules where
one exists. AI Gateway has no verified module yet, so it uses plain Bicep resources, as Microsoft's own samples do.

| Piece | What it does | Rows |
|---|---|---|
| AI Gateway | The one address every developer and agent calls | §4, §5.8 |
| Developer keys | One revocable key per developer, with the team on the key | 14, 15 |
| Aliases | A stable model name per model (Responses, chat, embeddings, Claude), so the backend can change without developers changing settings | 8, 9 |
| Budget | One USD limit per developer per calendar month, across every model | 18, 21 |
| Token limit | Tokens per minute per developer on every alias | 19 |
| Foundry | Model deployments with keys and public access turned off, reached only by the gateway's managed identity over a private endpoint | 32, 35 |
| Logging | Log Analytics and Application Insights with prompt capture, a role that limits who can read prompts, seven-year retention (2,556 days), and a write-once archive | 22, 26, 28, §5 |
| Cost controls | A resource group budget with alerts, inherited tags, alerts on daily spend and on blocked calls | §5.2 |
| LiteLLM behind the gateway (test) | Stands in for your existing LiteLLM | 18, 22, 23, 25 |

## What the tests proved

| Test | Question | Result | Evidence |
|---|---|---|---|
| TC-20 | Does the gateway record a session ID and tag headers? | No. It logs the key, model, tokens, cost and prompt, but no custom header and no session ID | [evidence-tc20.md](evidence-tc20.md) |
| TC-21 | Does the gateway pass those headers to the backend? | Yes, all of them. It removes the developer's gateway key, so the backend needs its own way to know who called | [evidence-tc21.md](evidence-tc21.md) |
| TC-22 A, B | Can LiteLLM behind the gateway identify the developer? | Yes. Each developer also sends their own LiteLLM key in `x-litellm-api-key`. LiteLLM logged the developer, session and tags; bad keys got 401 | [evidence-tc22.md](evidence-tc22.md) |
| TC-22 C1 | Does the gateway's budget cover calls routed to LiteLLM? | No. The gateway recorded 72 such calls with no cost | [evidence-tc22.md](evidence-tc22.md) |
| TC-22 C2 | Does LiteLLM's own budget stop a developer on that route? | Yes. A USD 0.005 LiteLLM key was refused with 422 `budget_exceeded` after 5 calls | [evidence-tc22.md](evidence-tc22.md) |
| TC-22 stored prompts | Does LiteLLM keep the full prompt, answer and session ID, streamed too? | Yes. 3 of 3 calls, 2 of them streamed, stored the full prompt and answer, matching to the character, with the session ID | [evidence-tc22.md](evidence-tc22.md) |
| Codex budget | Does the gateway stop a real coding agent at its limit? | Yes. Codex on `gpt-5.3-codex` made 40 calls (USD 0.254) against a USD 0.25 limit, then got 403 "LLM cost quota is exceeded" | [evidence-codex-budget.md](evidence-codex-budget.md) |
| Batch: budget | Is it one budget across models, and when does it reset? | One counter across two models, then 403 on both. It renews on the 1st of the month at 00:00 UTC. Other developers were unaffected | [evidence-batch.md](evidence-batch.md) |
| Batch: prompts | What does the gateway keep? | Prompts on every forwarded call, up to 8,192 characters. Answers on non-streamed calls only. Rows are queryable 3 to 11 seconds after the call | [evidence-batch.md](evidence-batch.md) |
| Batch: headers | Does the gateway record `x-litellm-session-id`, `x-litellm-tags` or a `traceparent`? | No, in no table, in two runs | [evidence-batch.md](evidence-batch.md) |
| Batch: private access | Can Foundry be reached directly? | No. A direct call from the internet got 403 "Public access is disabled" | [evidence-batch.md](evidence-batch.md) |
| Batch: embeddings | Do embedding aliases work? | Yes, once the content safety policy is left off them. With it, they returned 500 | [evidence-batch.md](evidence-batch.md) |
| Batch: failover | Does an alias move to a backup when the main deployment is throttled? | Yes. 12 of 12 calls answered, 11 by the backup model | [evidence-batch.md](evidence-batch.md) |
| Batch: alert, retention | Does the blocked-call alert fire? Is seven-year retention set? | The alert fired 1 minute after a 403. Prompt tables keep data for 2,556 days | [evidence-batch.md](evidence-batch.md) |

## Who covers what

| Need | Gateway alone | Covered by | Basis |
|---|---|---|---|
| Key per developer, team on the key | Yes | | Proven |
| Dollar budget with a hard stop | Yes, on route 1, per calendar month | LiteLLM's per-key budget on route 2 | Proven |
| Rolling 30-day budget | No: budget periods are fixed calendar windows | Monthly instead | Documented (API schema) |
| Private access to Foundry, no keys | Yes | | Proven |
| Failover between deployments | Yes | | Proven |
| Spend by key, team and model | Yes, by the alias the caller sent | | Proven |
| Full prompt kept | Up to 8,192 characters | LiteLLM keeps it in full | Proven |
| Answer of streamed calls kept | No | LiteLLM | Proven |
| Session ID on every call | No: telemetry can record values from sign-in token claims only, not headers | LiteLLM, from `x-litellm-session-id` | Proven; documented |
| Engagement, purpose and tool tags | No, same reason | LiteLLM, from `x-litellm-tags` | Proven |
| Trace screen without a query language | No | Langfuse, which you already use | Not tested here |
| Content safety blocking | Saves the policy, doesn't enforce it yet | Foundry's own content filter (400) | Documented (Microsoft lab 08) |

## Budgets: two stops, one per route

| Route | What stops spend | What the developer sees |
|---|---|---|
| Developer → gateway → Foundry | The gateway's monthly USD budget per developer, across all models | 403 "LLM cost quota is exceeded. Try again in …" |
| Developer → gateway → LiteLLM → Foundry | LiteLLM's per-key budget | 422 `budget_exceeded` |

On both routes the call that crosses the limit completes, and the calls after it are refused.

## LiteLLM settings needed

For LiteLLM to keep full transcripts, two settings are needed. Both were proven in TC-22:

- `STORE_PROMPTS_IN_SPEND_LOGS=true` stores each call's request and answer in the spend log.
- `MAX_STRING_LENGTH_PROMPT_IN_DB` must be raised; the lab used `1000000`. By default LiteLLM cuts any stored text
  over 2,048 characters.

Each developer sends their own LiteLLM key in `x-litellm-api-key`, next to their gateway key. Inferred: nothing ties
the two keys together, so issue and revoke them together.

## Open items with Microsoft

| Item | Why it matters |
|---|---|
| Let gateway telemetry record values from request headers, such as `x-litellm-session-id` and `x-litellm-tags` | Session ID and tags on the gateway alone (rows 23, 25) |
| Keep the answer of streamed calls when prompt capture is on | Full transcripts on the gateway alone (row 22) |
| Confirm whether a client's W3C `traceparent` is kept, and where | Microsoft's lab 14 describes grouping calls by `traceparent`, but the lab found no trace IDs in any table |

Until these are answered, LiteLLM behind the gateway covers rows 22, 23 and 25.

## Suggested updates to the capability matrix

**Row 18, budget.** Lab-proven, 19 to 20 Dec 2026. AI Gateway enforces one USD budget per developer across all models,
with a hard stop: a developer over the limit gets 403 "LLM cost quota is exceeded". Codex on gpt-5.3-codex was
stopped at a USD 0.25 test limit, and one key was stopped on two models from one shared counter. The window is the
calendar month (it renews on the 1st at 00:00 UTC); a rolling 30 days isn't available in the gateway. The call that
crosses the limit completes, and later calls are refused. Calls the gateway routes to LiteLLM carry no cost in the
gateway, so on that route LiteLLM's own per-key budget applies: a LiteLLM key was refused with 422 budget_exceeded
once its limit was reached.

**Row 22, full prompt and response.** Lab-proven, 20 Dec 2026. The gateway alone keeps prompts (up to 8,192
characters) on every call it forwards, and answers on non-streamed calls, but not the answer of streamed calls. With
LiteLLM behind the gateway and two LiteLLM settings on (STORE_PROMPTS_IN_SPEND_LOGS=true, and
MAX_STRING_LENGTH_PROMPT_IN_DB raised above its 2,048-character default), LiteLLM's spend log kept the full prompt and
full answer of streamed and non-streamed calls, matching what was sent and received to the character. Streamed-answer
capture in the gateway is raised with Microsoft.

**Row 23, session ID.** Lab-proven, 19 to 20 Dec 2026. The gateway forwards x-litellm-session-id to LiteLLM but
doesn't record it: its telemetry can copy values from sign-in token claims only, not from headers. LiteLLM behind the
gateway stored the session ID from x-litellm-session-id on every call, streamed and non-streamed, on the same spend log
row as the full prompt and answer. Header-to-telemetry in the gateway is raised with Microsoft.

**Row 25, engagement, purpose and tool tags.** Lab-proven, 19 to 20 Dec 2026. Same as row 23: the gateway forwards
x-litellm-tags but doesn't record it, and LiteLLM behind the gateway stored the tags, streamed and non-streamed. The
lab used the value format engagement:…,purpose:…,tool:… because the matrix names the header but not the format.
Please confirm your format.

## Limits of this lab

- Claude couldn't be deployed in the lab subscription, so the Anthropic Messages protocol is untested.
- Calls through LiteLLM were tested on Chat Completions only, not Responses or Anthropic Messages.
- Langfuse was not part of the lab.
- One region. Failover was tested between two deployments in that region, not across regions.
- The evidence archive is write-once but unlocked, and nothing copies logs into it yet. Locking it can't be undone.

## Sources

- Requirements coverage, row by row: [requirements-coverage.md](requirements-coverage.md)
- Test plan: [test-plan.md](test-plan.md)
- Microsoft AI Gateway labs: <https://azure.github.io/aigateway/>
- LiteLLM source, v1.114.2: <https://github.com/BerriAI/litellm>
