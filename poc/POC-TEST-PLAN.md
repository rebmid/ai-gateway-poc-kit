# Customer × Microsoft: Azure AI Gateway proof of concept (3 weeks)

**Goal:** prove that the customer's delivery and engineering teams can route agents, AI workflows and **GitHub Copilot in
VS Code** (chat and agent mode) through one governed gateway. Each developer gets a budget, finance gets chargeback
by developer, and every AI-assisted commit links back to its gateway activity.

**Environment:** one Azure AI Gateway (East US 2 or Sweden Central), one Foundry account with gpt-5-mini (agents and
workflows), a premium OpenAI model, and `gpt-6.1-sol` for GitHub Copilot (or another GPT-5-class model with tool
calling and streaming if it isn't available in the region), Log Analytics + Application Insights, 5–10 pilot
developers in an Entra group, each with a runtime key `copilot-<developer>`, VS Code with GitHub Copilot, and one pilot
GitHub repository. Deploy with `infra/deploy.sh` (or `azd up`) from this kit.

**Prerequisite on the GitHub side:** The customer's Copilot Business/Enterprise admin allows custom models (the
**Bring Your Own Language Model Key in VS Code** policy) for the pilot developers.

**Cost note:** the AI Gateway is free up to 10,000 requests/month per subscription until 31 Dec 2026. From 1 Jan 2027
it costs $500/month per gateway, including 10M requests. Model inference and Log Analytics ingestion are billed
separately. Copilot agent requests are large (14,000–38,000 input tokens each in lab 24 testing): size budgets from
week 1 usage.

## Timeline

| Week | Focus | Exit criteria |
|---|---|---|
| 1 (setup + identity) | Deploy, Entra group → runtime roles, aliases, telemetry + claims, Copilot model + per-developer keys, custom-models policy, VS Code setup on 3 laptops | TC-01…TC-06 and TC-12 pass; every pilot dev makes a keyless agent call and a Copilot chat call through the gateway |
| 2 (controls + daily use) | Per-developer token limits and $ budgets (Entra and keys), overrides, Copilot chat/agent daily use, chargeback workbook | TC-07…TC-17 pass; one week of real usage in the workbook |
| 3 (provenance + hardening) | Commit trailers → GitHub Actions report, private networking, failover, readout | TC-18…TC-24 pass; go/no-go readout with costs |

## Success criteria

| # | Requirement (the customer) | Measure | Target |
|---|---|---|---|
| S1 | One governed entry point | Share of pilot AI traffic (agents, workflows, Copilot chat/agent) through the gateway | 100% of pilot chat/agent traffic |
| S2 | Identity | Agents and workflows authenticate with Entra ID (no keys); each Copilot developer uses **their own** runtime key | 100% of agents keyless; 0 shared Copilot keys |
| S3 | Per-developer budgets | A developer over budget is stopped (403) and others are not affected: Entra identities and Copilot keys | 100% of tests |
| S4 | GitHub Copilot in VS Code | Each pilot developer's Copilot chat and agent traffic goes through the gateway on their own key | every pilot developer, visible in KQL 07 |
| S5 | Chargeback by developer | Per-developer/day/client/model report (Copilot next to agents) reconciles with Azure Cost Management | within ±10% for the period |
| S6 | Provenance | At least one commit per pilot developer with trailers and a populated GitHub report (approximate: key + time window) | ≥ 1 per developer; ≥ 95% of AI-assisted pilot commits carry `AI-Gateway-Key` |
| S7 | Scope clarity | Inline completions, semantic search and embeddings stay on GitHub's service: gap acknowledged and governed by GitHub Copilot policies and metrics | Documented and accepted by the customer |
| S8 | Privacy | Prompts/completions absent from telemetry (payload capture off); trailers carry key names only, never secrets | verified by query and repo scan |
| S9 | Private networking | Gateway inbound private endpoint + private Foundry backend; public access off | calls succeed from VNet, fail from internet |
| S10 | Overhead | Added gateway latency p95 vs direct Foundry | ≤ 100 ms (measure, then agree) |

## Test cases

| ID | Area | Requirement | Test | Expected result | Kit asset |
|---|---|---|---|---|---|
| TC-01 | Identity | Keyless access | Pilot dev calls alias with `DefaultAzureCredential` | 200, `oid` claim in OTelLogs | demo1 `agent.py` |
| TC-02 | Identity | Least privilege per alias | Grant **Models User** on one alias only; call another alias | 403 | demo1 `negative_test.py` |
| TC-03 | Identity | No anonymous access | Call without credential | 401 | `curl_smoke.sh` |
| TC-04 | Identity | Group-based access | Grant role to an Entra group; add/remove a member | Access follows membership after RBAC propagation | portal / `az role assignment` |
| TC-05 | Identity | Workload identity | Agent with user-assigned MI (Container Apps or Foundry hosted agent, Entra Agent ID) | 200 on its alias, 403 elsewhere | `AGENT_MI_*` + lab 16 |
| TC-06 | Routing | Alias abstraction | Swap/canary `chat` between two models | No client change; served model changes in logs | `alias_swap.sh` |
| TC-07 | Budgets | Per-developer token limit | Burst as dev A | 429 + Retry-After for dev A only | demo2 `loadgen.py --scenario tpm` |
| TC-08 | Budgets | Per-developer $ budget (Entra) | Exceed default budget as dev A | 403 LlmCostQuotaExceeded before backend call | `loadgen.py --scenario budget` |
| TC-09 | Budgets | Override for a lead | Same as TC-08 as dev B (override) | dev B continues until its larger budget | `apply-policies.sh` |
| TC-10 | Budgets | Gateway-wide budget across models | Gateway-scope cost limit; spend on two aliases | One counter per developer across models | `production-per-developer-budget.json` |
| TC-11 | Budgets | Team budget (pooled) | Try claim-based override for a team | Each member gets the amount individually (no pooling). Record gap; workaround = team API key or per-team alias | docs |
| TC-12 | GitHub Copilot | VS Code on the gateway | Each pilot dev adds the custom endpoint (`/responses`, `gpt-6.1-sol`, own key), runs Ask and Agent mode on the sample repo | Completes; calls visible under the developer's key; no Foundry credential on the laptop | `vscode-github-copilot/` |
| TC-13 | GitHub Copilot | Per-developer Copilot budget | Give one key a tiny override, use Copilot until blocked | 403 for that key only; other keys unaffected | `new-developer-key.sh`, `loadgen.py --scenario copilot-budget` |
| TC-14 | GitHub Copilot | Token limit vs agent prompt sizes | Watch 429s per key in normal agent use; compare with `COPILOT_TPM_PER_KEY` (token counts are n/a for streamed calls) | No 429 in normal agent use; size the limit from data | KQL 07 (`Throttled429`, `EstCostUsd`) |
| TC-15 | GitHub Copilot | Suspend a developer | Suspend a key during a session | Next Copilot call fails; resume restores access | `new-developer-key.sh --suspend/--resume` |
| TC-16 | Chargeback | Per-developer/day report | Run KQL 03 + workbook after one week | Rows per developer/day/client/model; Copilot next to agents; unattributed < 2% | demo2 `kql/`, workbook |
| TC-17 | Chargeback | Reconciliation | Compare estimated cost with Cost Management for Foundry | Within ±10%; price_missing = 0 (incl. the Copilot model) | KQL 06 |
| TC-18 | Provenance | Trailer stamping | Commit after a Copilot session in the pilot repo | `AI-Session-Id`, `AI-Client`, `AI-Gateway`, `AI-Gateway-Key`, `AI-Window-Start`, `AI-Window-End`; `Co-authored-by: Copilot` kept if VS Code added it | demo3 hooks |
| TC-19 | Provenance | CI report | Push / open PR | Job summary + commit status + PR comment with calls/tokens/$/model, labelled "approximate: key + time window" | `ai-provenance.yml` |
| TC-20 | Provenance | Join quality | Compare report totals with KQL 07 for the same key and window; run two VS Code windows on one key | Totals match; over-count documented when the key is shared across tools | `session-provenance.kql`, `key-activity.kql` |
| TC-21 | Privacy | No prompt logging, no secrets | Search OTelLogs/OTelSpans for prompt text; scan repo history for key secrets | Not present (payload capture off; trailers carry key names only) | KQL, secret scanning |
| TC-22 | Networking | Private inbound + private backend | Lab 18 pattern | Works from VNet; public access disabled | lab 18 |
| TC-23 | Resilience | Failover | Tiny deployment + backup behind one alias | Requests succeed during throttling | lab 29 |
| TC-24 | Ops | IaC + CI/CD | Promote config dev → prod with GitHub Actions OIDC | Repeatable deployment, smoke test passes (incl. the Copilot `/responses` path) | lab 21 |

**Stretch goals (week 3, if time allows):** VS Code's built-in **Azure** model provider with Entra ID against the
gateway (scope `https://ai.gateway.azure.com/Data.All`) instead of keys; GitHub Copilot CLI with a separate
`copilot-<developer>-cli` key; the gateway's Microsoft Learn MCP server in VS Code (`mcp.template.json`); enterprise
BYOK (central custom model, public preview) compared with per-developer keys.

## Roles

| Role | Customer | Microsoft |
|---|---|---|
| Exec sponsor | TBD | Account team |
| PoC lead / platform | TBD | Wael Kdouh (CSA) |
| Security / identity | TBD | CSA |
| GitHub Copilot admin (custom-models policy) | TBD | CSA |
| FinOps | TBD | CSA |
| Pilot developers (5–10) | TBD | — |

Track open items in `open-items-tracker.csv`.
