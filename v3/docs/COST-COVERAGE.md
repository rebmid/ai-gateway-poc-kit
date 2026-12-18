# Cost coverage: every cost requirement, and what in v3 meets it

> **Read first: v3 is not the shape Acme asked for.** Acme's requirements (section 5.8) say "That is why Acme wants APIM at the edge", and question 2 asks about "LiteLLM-behind-APIM" as an interim. v3 does the reverse: LiteLLM at the edge, the Microsoft gateway behind it. Of the six reasons Acme gave for a Microsoft gateway at the edge, v3 closes one (the account-key path). It does not close the master-key problem, the stable hostname, the database single point of failure, the image supply chain or content safety. Acme also asked Microsoft to fill in the response column and answer section 6, not for a build. "Met" below means designed and compiled, not deployed or tested. Rows 18 to 22 are met by LiteLLM, which Acme already runs. Row 33 is not met, because v3 is single region and Acme's production must be multi-region.

Row numbers and section numbers are from Acme's requirements document. "Layer" says which of the three cost layers carries the control: **LiteLLM** (per developer and team), **AI Gateway** (per caller, backstop), **Azure** (resource group). "Test" points to [COST-TEST-PLAN.md](COST-TEST-PLAN.md).

Status: **Met** means built here and the mechanism is documented by the product. **Met, to prove** means built here but one behaviour still needs the named test. **Design** means a decision is recorded and nothing is deployed for it.

## Requirement rows

| Row | Requirement | Status | Layer | How v3 meets it | Where | Test |
|-|-|-|-|-|-|-|
| 4 | Embeddings | Met, to prove | LiteLLM, AI Gateway | Embeddings go through the gateway on `/openai/v1/embeddings`, so they count in the gateway backstop and in LiteLLM's per-developer budget (priced per input token). | `gateway.bicep` models, `config.yaml` | CT-14 |
| 5 | Image generation and edit with per-image cost | Met, to prove | LiteLLM, Azure | The gateway has no image route, so LiteLLM calls the media Foundry account directly. LiteLLM prices each image and charges it to the same USD 200 as text. The media account is a separate resource, so Cost Management shows image spend on its own line. | `foundation.bicep` media account, `config.yaml` | CT-03, CT-07 |
| 6 | Rerank | Met, to prove | LiteLLM, Azure | Same path as images, priced per query (USD 0.002 in LiteLLM's map for `cohere-rerank-v4.0-fast`). | `config.yaml` | CT-07 |
| 11 | Model allow-list per caller | Met | LiteLLM | `models` on each key and team. A key without access to a model gets 401 before any spend. | `new-team.sh`, `new-developer-key.sh` | CT-06 |
| 14 | Per-developer credential, individually revocable | Met | LiteLLM | One virtual key per developer, aliased to the person and stored in Key Vault as `dev-<upn>`. Developers never hold an AI Gateway key. | `new-developer-key.sh`, `litellm.bicep` Key Vault | |
| 15 | Team on the credential | Met | LiteLLM | Every key is minted with a `team_id`. | `new-developer-key.sh` | |
| 18 | Dollar budget per developer, rolling window, all vendors and modalities, hard stop | Met | LiteLLM, with AI Gateway backstop | `max_budget: 200`, `budget_duration: 30d` set explicitly on every key. `upperbound_key_generate_params` refuses any key above USD 1,000. `check-pricing.py` fails if any model has no price, so no model is free inside the budget. If LiteLLM's budgets ever fail, the gateway stops all LiteLLM traffic at USD 6,000 a month. | `config.yaml`, `new-developer-key.sh`, `check-pricing.py`, `gateway.bicep` | CT-01, CT-02, CT-16, CT-08 |
| 19 | Per-credential token or request rate limits | Met, to prove | LiteLLM, AI Gateway | `tpm_limit` and `rpm_limit` on every key. Counters are in Azure Managed Redis, so every replica enforces the same limit, and `fail_closed_rate_limit_enforcement` returns 503 rather than falling back to per-replica counting. The gateway adds a per-caller token limit as a burst guard. | `litellm.bicep` Redis, `config.yaml` | CT-04 |
| 20 | Team-level budget | Met | LiteLLM | `max_budget` and `budget_duration: 30d` on each team. Key spend also counts toward the team. | `new-team.sh` | CT-05 |
| 21 | Budget-exceeded behaviour visible to the developer | Met, to prove | LiteLLM, Azure | LiteLLM's budget error reaches the agent as today. `soft_budget` (80 %) warns before the stop. The `litellm-budget-hit` alert tells the platform team. If the gateway backstop trips, Claude Code shows the gateway's 403 as "Failed to authenticate… run /login", which is misleading; the `gateway-cost-blocked` alert fires within 15 minutes so operators can explain. | `new-developer-key.sh`, `finops.bicep` | CT-01, CT-08 |
| 22 | Cost stored with every call | Met | LiteLLM | `LiteLLM_SpendLogs` keeps spend, tokens, model, user, team and session ID on every row; Langfuse keeps the trace. | unchanged | |
| 26 | Cost attribution per credential, team and model, queryable | Met | LiteLLM, AI Gateway, Azure | LiteLLM's spend tables and UI, as today, plus `reconcile.py chargeback --month` for a CSV by developer, team and model. The gateway's OpenTelemetry gives spend per model and caller in Log Analytics. Tags inherited from the resource group put every Azure resource on Acme's cost centre. | `reconcile.py`, `finops.bicep` | CT-13 |
| 33 | Load balancing and failover, PTU priority | Not met (single region); PTU priority to prove | AI Gateway | An alias can list a PTU deployment at priority 0 and its pay-as-you-go twin at priority 1, with one retry per extra target. LiteLLM is set to `num_retries: 0` so a failed call is not retried through a second path and charged twice. Single region today. | `gateway.bicep` `aliasDefinitions`, `config.yaml` | CT-09 |
| 36 | Response or semantic caching | Not needed | | Acme rated it low priority; nothing deployed. | | |

## Section 5.2 gaps (budgets and limits)

| Gap | Priority | Status | How v3 closes it |
|-|-|-|-|
| Rate limits and router cooldown per replica, in memory, no Redis | P1 | Closed, to prove | Azure Managed Redis behind a private endpoint, used for rate-limit counters (REDIS_* settings) and router state (`router_settings`). CT-04. |
| Gateway never load-tested | P1 | Not in scope here | Not a cost control. The replica range stays 2 to 20 and scales on HTTP concurrency. |
| No Azure budgets, chargeback tags or forecasting | P2 | Closed | Two budgets on the resource group (actual at 50, 80, 100 %; forecast at 90, 100, 110 %) to an action group; tag inheritance for owner, costCenter and workload; an audit of anything missing costCenter; three log alerts. `main.bicep`, `finops.bicep`. |
| Model quota sized for one region | P1 | Not in scope here | A Foundry capacity question. PTU-first aliases (row 33) are ready when Acme buys provisioned throughput. |
| Multi-region budget consistency | Design | Design | LiteLLM's budgets live in one PostgreSQL database, so a second LiteLLM region pointing at the same database keeps one global writer and one budget per developer. Redis can be per region, because rate limits are short-window. The gateway backstop is per gateway: a second gateway gets its own LiteLLM key, and the backstops are split between them. |
| Per-developer budget set at mint time | Constraint | Handled | The key script always sets every limit explicitly. `set-all-budgets.sh` re-applies a new budget to every existing key with `/key/update`. |

## New cost lines this design adds

| Item | Why it is here | Cost signal |
|-|-|-|
| Azure AI Gateway | the only path to the text models | USD 500 per gateway per month from 1 January 2027, including 10 million requests (Microsoft's published pricing) |
| PostgreSQL, Managed Redis, Container Apps, NAT gateway, Key Vault | LiteLLM's existing stack, now on Azure Verified Modules | all inherit the resource group's cost tags and count in the resource group budget |

The resource group budget default (USD 7,000 a month) is 26 developers × USD 200 plus headroom for the platform. Set `monthlyBudget` to Acme's own figure.

## Requirements questions this changes

- **Q2, LiteLLM behind APIM as an interim.** Superseded. The recommendation is LiteLLM in front of Azure AI Gateway, and no APIM in the chain. No Microsoft reference design describes APIM in front of AI Gateway.
- **Q4, streaming token accuracy.** Answered by measurement rather than by documentation: `reconcile.py` compares LiteLLM's spend, the gateway's estimate and Cost Management every day, and flags any gap above 5 %. CT-12 measures streamed calls specifically.
