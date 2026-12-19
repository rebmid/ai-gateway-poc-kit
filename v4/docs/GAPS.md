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
