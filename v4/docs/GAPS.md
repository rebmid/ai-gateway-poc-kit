# v4 gaps: what AI Gateway at the edge, with LiteLLM behind it, does not cover

v4 follows the shape in Acme's requirements: "That is why Acme wants APIM at the edge" (section 5.8), with LiteLLM behind it as an interim (question 2). This is what remains open. Facts come from the AI Gateway 2026-11-01 schema and Microsoft's AI Gateway labs. Items marked **untested** are not documented either way; [EDGE-TEST-PLAN.md](EDGE-TEST-PLAN.md) settles them.

## Cost gaps

| ID | Gap | Rows | Why | What v4 does about it |
|-|-|-|-|-|
| G1 | The developer budget resets on the 1st of the month, not on a rolling 30 days | 18 | The gateway's cost limit periods are hour, day, week, month and year, all fixed calendar windows | USD 200 per calendar month per key. Acme decides whether a calendar month is acceptable. |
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
| G1 | No (fixed calendar windows, lab 07) | Accept; add a daily cap beside the monthly one (ET-12) |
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
