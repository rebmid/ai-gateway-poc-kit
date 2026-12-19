# v4 gaps: what AI Gateway at the edge, with LiteLLM behind it, does not cover

v4 follows the shape in Acme's requirements: "That is why Acme wants APIM at the edge" (section 5.8), with LiteLLM behind it as an interim (question 2). This is what remains open. Facts come from the AI Gateway 2026-11-01 schema and Microsoft's AI Gateway labs. Items marked **untested** are not documented either way; [EDGE-TEST-PLAN.md](EDGE-TEST-PLAN.md) settles them.

## Cost gaps

| ID | Gap | Rows | Why | What v4 does about it |
|-|-|-|-|-|
| G1 | The developer budget resets on the 1st of the month, not on a rolling 30 days | 18 | The gateway's cost limit periods are hour, day, week, month and year, all fixed calendar windows | USD 200 per calendar month per key. **Accepted (19 December 2026): a calendar month is fine; no rolling 30-day window is needed.** |
| G2 | Images and rerank are outside the gateway, so the USD 200 is not "across all modalities" | 5, 6, 18 | The gateway's model routes are v1/chat/completions, v1/responses, v1/messages and v1/embeddings only | Developers keep a LiteLLM key for images and rerank only, with its own rolling 30-day budget (USD 50 by default). Two budgets per person, not one. |
| G3 | The gateway may not price models it reaches through LiteLLM (**untested**) | 18, 26 | Gateway models have no price field; the gateway estimates cost from provider-reported tokens and public pricing, and nothing says that works for a custom provider | Model names match public names so a lookup can work. If ET-01 fails, set `routeVia=foundry`: the gateway calls Foundry directly and prices it, and LiteLLM drops out of the text path (see G8). |
| G4 | Whether Claude calls are counted against the budget (**untested**) | 18 | Not stated in the labs or release notes | ET-02 |
| G5 | Per-developer model allow-lists | 11 | The gateway has no per-key model list; only routing rules on the key name, which return 503 rather than 401 | Not built. Every key reaches every alias. |
| G6 | Team budgets are a report, not a stop | 15, 20 | Claims overrides do not pool callers; a pooled budget needs one alias per team | `scripts/team-spend.py` reports month-to-date spend per team from gateway telemetry and exits 1 when a team is over. The team lives in the key's display name and in the `developers` parameter. |
| G7 | The budget-exceeded error misleads | 21 | The gateway returns 403 `LlmCostQuotaExceeded`; Claude Code shows it as "Failed to authenticate… run /login" | Now every developer who reaches USD 200 sees it. The `gateway-cost-blocked` alert tells the platform team; developers need to be told what the message means. |
| G8 | Per-developer spend in LiteLLM is gone for text | 26 | LiteLLM sees one caller, the gateway | Per-developer chargeback comes from gateway telemetry (OTelLogs by key). LiteLLM's spend tables only show image and rerank per developer. |
| G9 | Streaming cost accuracy | 19, 26 (Q4) | Streamed calls observed on 15 Dec carried an estimated cost but no token counts | ET-05 compares gateway estimates with Cost Management. |
| G10 | One budget across regions | 19, 33 (Q3) | Not documented for the gateway | Single region. |

## Other gaps

| ID | Gap | Rows | What v4 does about it |
|-|-|-|-|
| G11 | Provenance depends on the gateway passing the session ID header through to LiteLLM (**untested**) | 23 to 25 | Gateway telemetry does not record custom headers. If ET-03 fails, the commit-to-session chain breaks, which Acme says cannot be weakened during a migration. |
| G12 | LiteLLM's own findings remain while it is in the path: master key, single database, image patching, self-supported software | 5.1, 5.6, 5.7, row 39 | They are off the public path (LiteLLM is internal only), not gone. They close when LiteLLM is retired. |
| G13 | Content safety does not block | 30 | The gateway's policy saves but does not block yet. LiteLLM guardrails are not configured. |
| G14 | No system-message injection at the gateway | 13 | LiteLLM still injects it, but only with `routeVia=litellm`. |
| G15 | Inbound private endpoints for the gateway are preview | 5.5 | The gateway stays public, restricted by `ipFilter` to Acme's egress ranges. |

## What this shape closes

- **The Foundry key bypass (P0).** No Foundry account key exists; the gateway (or LiteLLM, internally) calls Foundry with a managed identity, and Foundry has no public access.
- **A Microsoft-supported front door with a stable hostname.** Developers connect to the gateway, not to LiteLLM.
- **A per-person dollar stop in the Microsoft layer,** with the caveats in G1 to G4. This partly answers question 2.
- **Per-key token and request rate limits** at the gateway (row 19), subject to G10.
- **Azure budgets, tags and forecasting** (section 5.2), carried over from v3.

## How to close each gap

Researched on 19 December 2026 against the AI Gateway 2026-11-01 schema, Microsoft's AI Gateway labs (github.com/Azure/aigateway, last updated 15 December 2026), Microsoft Learn, and the LiteLLM and Claude Code docs. The full write-up with sources is in the shared v4 doc. **Exists** means a documented feature does it today. **Untested** means the schema allows it but no Microsoft doc or lab shows it.

**Biggest single move:** make `routeVia=foundry` the default for text. The gateway then prices and budgets Foundry models, Claude included (labs 07 and 25). LiteLLM shrinks to images and rerank. That closes G3, G4 and G8 and makes G11, G12 and G14 smaller. It departs from Acme's question 2 (LiteLLM behind APIM as an interim), so it is Acme's call.

| Gap | Exists? | Action |
|-|-|-|
| G3 | No | `routeVia=foundry`; ET-01 only if LiteLLM must stay in the text path |
| G4 | Yes, Foundry path (lab 25) | Closed with `routeVia=foundry`; ET-02 confirms |
| G11 | Yes, in Claude Code OpenTelemetry (`session.id`, `user.email`, `cost_usd`, `request_id`), enforceable by managed settings | Send Claude Code telemetry to the same App Insights; provenance no longer depends on header passthrough |
| G9 | Mostly (lab 23: streamed usage recorded without `include_usage`; Anthropic streaming fixed) | Keep ET-05 |
| G1 | No (fixed calendar windows, lab 07) | **Accepted:** calendar month is fine. The daily cap stays optional (ET-12). |
| G2 | No route (Microsoft's lab 17 also leaves images on APIM) | Sync job: lower each gateway override by the developer's LiteLLM spend |
| G6 | Partly (keys can be `suspended`, lab 10) | `team-spend.py --enforce`: suspend an over-budget team's keys, reactivate on the 1st |
| G5 | Yes (alias `when` on `authorization.key.resource.name`, lab 27) | Key names by tier plus conditions on Opus backends |
| G7 | No | 80% warning per key by email; tell developers what the message means |
| G8 | Yes (telemetry by API key, labs 13 and 14) | Closed |
| G10 | Partly (alias failover across backends, lab 29; gateway is regional) | Foundry backends in two regions; ask Microsoft (Q3) about one budget across gateways |
| G12 | Partly (cosign-signed images, non-root from v1.111.0) | Verify the signature, pin the digest; smaller role with `routeVia=foundry` |
| G13 | No at the gateway (lab 08); Foundry has no built-in filter for Claude | ET-11: `preModelCall` hook to Azure AI Content Safety (untested); else LiteLLM Azure guardrails for Claude |
| G14 | No at the gateway (hooks only allow or deny) | Managed `CLAUDE.md` for Claude Code; LiteLLM for other clients |
| G15 | Preview, needs subscription enablement (lab 18) | Ask Microsoft to enable it now; keep `ipFilter` |
## Audit against Acme's requirements (19 December 2026, after the gap fixes)

Each row of Acme's requirements document, checked against v4 as built now. **Built** means designed and compiled, not deployed or tested. Nothing has been deployed. Where the two routing modes differ, both are given.

| Area | Rows | Status | What is left |
|-|-|-|-|
| Protocols: Messages, Responses, Chat Completions | 1 to 3, constraint 1 | **Untested** | No test yet proves extended thinking, `cache_control`, tool streaming, or image and PDF inputs survive the gateway (and LiteLLM). Added ET-17 with Claude Code, Codex and OpenCode, which is also Acme's ask 4 in section 1.1. |
| Embeddings | 4 | Built | Gateway route and cost. |
| Images and rerank | 5, 6 | Partly | Served and priced by LiteLLM on the private network, not through the Microsoft layer. Now inside the same USD cap through the budget sync, up to 15 minutes behind. |
| One hostname, one credential | 8 | Partly | Two endpoints and two keys per developer: the gateway, and LiteLLM for images and rerank. |
| Stable aliases | 9 | Built | |
| Declarative lifecycle, drift detection | 10 | Partly | Models and aliases are in Bicep, but with `routeVia=foundry` Claude is published by a CLI script, and nothing detects drift. |
| Model allow-list per caller | 11 | Built (tiers) | Premium models for premium-tier keys only. Not a free-form list per key, and not yet the restricted-contract rule (deny Claude per engagement, section 5.4), though the same condition can express it. |
| Request normalisation | 12 | Partly | `drop_params` on in LiteLLM (added today). With `routeVia=foundry` nothing normalises. |
| System message | 13 | Partly | With `routeVia=litellm`, LiteLLM injects it. Otherwise only Claude Code gets it, through the managed CLAUDE.md, which is an instruction file, not a per-request system message. Codex and OpenCode don't. |
| Per-developer credential, team on credential | 14, 15 | Built | Gateway key per developer in Key Vault; team in the display name. |
| Entra for callers, admin SSO | 16, 17 | Partly / Built | Apps use Entra. Coding agents still use keys, as Acme expected. |
| USD per developer across models and modalities, hard stop | 18, constraint 3 | **Partly** | Hard stop and per-person dollars: built. Across modalities: built through the sync, with lag. Calendar month instead of rolling 30 days: **accepted** (19 December 2026). Overshoot possible under concurrency (lab 07). |
| Rate limits | 19 | Built | Per key at the gateway. One quota across regions is still question 3. |
| Team budget | 20 | Built | Hard stop by suspending keys, up to 15 minutes behind. |
| Budget error visible to the developer | 21 | **Not met** | Claude Code still shows the 403 as a sign-in error. The platform team now gets an alert at 80 percent and 100 percent; developers aren't emailed. |
| Full bodies for every call | 22 | Partly | Gateway payload capture (and Langfuse with `routeVia=litellm`). Completeness for streamed calls unproved (ET-05, section 5.3). |
| Session ID on every call, on all three protocols | 23, 25 | **Partly** | Claude Code: Acme's launcher session ID and tags ride on Claude Code's own telemetry (client pack, ET-13). Codex and OpenCode: only with `routeVia=litellm` and only if ET-03 passes. |
| Session-to-commit join, fail closed | 24, constraint 4 | **At risk** | Claude Code calls join by `AI-Session`. Prompt bodies still join to the session only by key and time window unless ET-03 passes. Acme said this chain can't be weakened. |
| Cost per credential, team, model | 26 | Built | Gateway telemetry plus the team map. |
| Observability export | 27 | Built | OpenTelemetry to Application Insights, plus the Claude Code collector. |
| Trace UI for non-engineers | 28 | Partly | Langfuse only with `routeVia=litellm`; otherwise KQL or workbooks (question 9). |
| Guardrails per credential | 29 | **Not met** | Untested agent hook (ET-11), or LiteLLM guardrails. |
| Content safety and prompt injection | 30 | **Not met** | Gateway policy doesn't block yet; Foundry doesn't filter Claude. ET-11. |
| Secret and PII detection | 31 | **Not met** | Same hook could do it; not built. |
| Managed identity to Foundry, no keys | 32 | Built | Foundry local auth off. LiteLLM to Claude with managed identity is ET-06. |
| Failover across regions | 33, section 2.1 | **Not met** | Single region. Aliases can fail over (lab 29), but no second region is built, and one budget across gateways is unanswered (question 3). |
| Scaling | 34 | Built | Gateway is PaaS; LiteLLM scales 2 to 20 where still used. |
| Private networking | 35 | Partly | Gateway stays public behind `ipFilter`; its private endpoint is preview and needs Microsoft to enable the subscription. |
| Caching | 36 | Not built | Low priority for Acme. |
| IaC on AVM | 37 | Built | AVM everywhere except the gateway, App Insights and one custom role, each for a stated reason. |
| Image supply chain | 38 | Partly | LiteLLM must be digest-pinned and cosign-verified (added today). The Azure CLI and collector images are pinned by tag only. |
| Vendor support | 39 | Partly | Gateway is Microsoft-supported; LiteLLM stays self-supported while it is in the path. |

**Section 5.8, the reasons Acme wants Microsoft at the edge:** account-key path closed; stable hostname closed; master key, database single point of failure and image supply chain reduced but present while LiteLLM is in the path (much smaller with `routeVia=foundry`); content safety **not closed**.

**New risks the fixes introduce:** the sync runs every 15 minutes, so a developer can overshoot between runs; a Bicep redeploy resets the overrides until the next run; the job's identity is Contributor on the gateway and can read OTelLogs, which may hold prompts; the collector has no authentication of its own (private network and IP rules only).

**The gaps that remain, in order of risk to Acme**

1. **Provenance (rows 23 and 24, constraint 4).** Only Claude Code is covered end to end. Codex and OpenCode depend on ET-03 with LiteLLM in the path. This is the one Acme called non-negotiable.
2. **Content safety and guardrails (rows 29 to 31).** Nothing blocks Claude prompts today. ET-11 decides whether a gateway hook can.
3. **Multi-region (row 33, section 2.1).** Not built, and the budget-across-gateways answer has to come from Microsoft.
4. **Protocol fidelity (rows 1 to 3).** Plausible but unproved. ET-17.
5. **Budget behaviour (rows 18 and 21).** Misleading error for Claude Code; up to 15 minutes of lag across modalities. (Calendar month is accepted.)
6. **Second door for images and rerank (rows 5, 6, 8).** Works, but it isn't the Microsoft layer and needs a second key.
