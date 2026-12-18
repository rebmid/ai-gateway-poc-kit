# Gap map: what v2 closes, and what it still does not

Compared against the customer architect's AI Gateway Requirements and Capability Matrix (Nov 10, 2026), the Oct 9 and Oct 27 call transcripts, and the Dec 15 and Dec 16 recaps the customer forwarded. Row numbers are the architect's.

**How to read the status**
- **BUILT**: in this folder. It compiles with Bicep 0.50.24. Nothing has been deployed, so none of it has been tested against Azure.
- **SUPPORTED**: Microsoft's docs or labs say the product does it. Not built here yet, or not tried with the customer's tools.
- **PARTIAL**: it works, but not the way the requirement is worded.
- **GAP**: the current Microsoft docs say the gateway does not do it.
- **UNKNOWN**: I could not find the answer in the docs. It is a question for Microsoft (see QUESTIONS-FOR-MICROSOFT.md).
- **NOT GATEWAY**: a landing-zone, security or process item. No gateway choice fixes it.

## Rows 1 to 40

| Row | Customer requirement | v2 status | What the evidence says |
|---|---|---|---|
| 1 | Anthropic Messages in, with streaming, tools, extended thinking, cache_control | SUPPORTED | Lab 25 serves Claude Code on the gateway's Anthropic route. `scripts/import-claude.ps1` follows it. Whether thinking, tool streaming and cache headers pass through unchanged is not documented. Test it. |
| 2 | OpenAI Responses in | SUPPORTED | Models are registered with the `/openai/v1/responses` endpoint (lab 02). Codex itself is untested. |
| 3 | Chat Completions in, with image and PDF input | SUPPORTED | Same registration. OpenCode is untested. Image and PDF input is not documented. |
| 4 | Embeddings | SUPPORTED | The model schema lists `v1/embeddings`. No embedding deployment in v2 yet. Whether embedding tokens count toward budgets is unknown. |
| 5 | Image generation and edit, with per-image cost | UNKNOWN | The schema's example API list has no image API. Nothing found on per-image cost. |
| 6 | Rerank (Cohere) | UNKNOWN | A `Custom` provider type exists. Nothing found on rerank. |
| 7 | Protocol translation | NOT NEEDED | The customer does not use it today. |
| 8 | One catalogue, 22 aliases | PARTIAL | One host and many aliases work. v2 publishes OpenAI-family models plus an import step for Claude. The 22 are not recreated. |
| 9 | Stable alias, backend can change | BUILT | `gateway.bicep` aliases. |
| 10 | Declarative lifecycle and drift detection | PARTIAL | Bicep is the declaration. A scheduled `what-if` is the likely drift check. Not built, and `what-if` support for the new resource type is unverified. |
| 11 | Model allow-list per caller | SUPPORTED | Runtime roles can be granted on one alias (lab 11, `role-assignment.bicep`). Not in v2 yet. |
| 12 | Request normalisation (drop unsupported parameters) | GAP | No body or header transformation is documented. Agent hooks allow or deny only ("transforms ... aren't supported", lab 30). APIM can do it. Whether APIM in front of the gateway is supported is unknown. |
| 13 | System-message injection (anti-infringement) | GAP | Same reason as row 12. |
| 14 | Per-developer credential, revocable | BUILT | Runtime API keys in Bicep, one per developer. Suspend and resume are CLI actions in the labs. A per-developer issuing script is not built. |
| 15 | Team or group on the credential | PARTIAL | Counters partition by identity only. A mapping table is needed (the kit's `developers.csv`). |
| 16 | Entra ID for callers, no shared secret | PARTIAL | Entra runtime roles work for apps and agents. Claude Code takes a bearer token from an environment variable (lab 25). A token shim would be needed for Entra. GitHub Copilot custom endpoints take a key, per the Dec 15 recap. |
| 17 | Admin console with SSO | SUPPORTED | Azure portal and the AI Gateway portal with Entra RBAC. Not checked in detail. |
| 18 | $200 per 30 days, rolling, all modalities, hard stop | PARTIAL | Built as $200 per **month**. Cost-limit periods are hour, day, week, month or year, all fixed calendar windows. **Rolling 30 days is not possible per the schema.** One counter across all models is **unverified** (TC-10). Claude and image cost metering is unverified. |
| 19 | Per-credential token and rate limits | BUILT | `tokenLimit` per identity on every alias. Counters across instances or regions are unknown. Lab 25 notes cached tokens barely count toward the limit. |
| 20 | Team-level budget | GAP | Overrides do not pool across callers. Workaround is a per-team alias with a shared counter, unverified. |
| 21 | Budget-exceeded visible to the developer | BUILT | 403 `LlmCostQuotaExceeded`. Lab 25 shows how Claude Code reports it. |
| 22 | Full prompt and response bodies on every call | PARTIAL | `payloadCapture: true` is a property of the telemetry exporter (`telemetry.bicep`). Completeness for streamed and failed calls, size caps and which table holds the bodies are unknown (TC-21). |
| 23 | Session ID accepted and stored on every call, all protocols | GAP | The kit and lab 14 say custom header values are not exported. Only claims are. `traceparent` groups requests. Feature request OI-09 is open. |
| 24 | Session to commit join, fail closed | PARTIAL | The gate is built and tested locally (10 tests, 4 CLI cases). The join stays key plus time window, so it is approximate. CI query latency is unknown (architect Q10). |
| 25 | Engagement, purpose and tool tags on the session | GAP | Same header limit as row 23. |
| 26 | Cost attribution by credential, team and model | BUILT | OpenTelemetry to Log Analytics and the kit's workbook. Figures are estimates (tokens × public price). |
| 27 | Export to SIEM | SUPPORTED | The data lands in Log Analytics. Sentinel is not enabled in v2. |
| 28 | Trace UI for Legal and audit, no KQL | GAP | The kit's workbook shows cost. A reader for prompt bodies is not built, and which tool the customer should use is an open question (Microsoft's recommended store, architect Q9). |
| 29 | Guardrails attachable per credential | PARTIAL | Policies attach per alias, not per credential. An alias per guardrail profile plus alias-scoped roles gives the same effect. Not built. |
| 30 | Content safety and prompt-injection screening | PARTIAL | `contentSafety` covers hate, self-harm, sexual and violence, 400 on block (lab 08). Prompt injection is not in the policy schema. Dec 16: the consolidated policy "is still forthcoming". Whether it applies to Anthropic and Responses bodies is unverified. |
| 31 | Secret and PII detection on prompts | GAP for model calls | Agent hooks can deny secrets and emails in **MCP tool** calls (lab 30). Model-call hooks appear in the management API schema (`preModelCall`, `postModelCall`) but nothing documents their behaviour. Unknown. |
| 32 | Managed identity to Foundry, including Anthropic | BUILT | Foundry User role for the gateway identity, local auth off on the account. Lab 25 says Claude is called the same way. |
| 33 | Load balancing and failover across deployments and regions | SUPPORTED | Alias backend `priority`, `weight`, `failures` rules and a `fallback` policy are in the schema. v2 has one account in one region. |
| 34 | Horizontal scaling, streaming connection limits | UNKNOWN | The SKU has a capacity field. Streaming connection limits are not documented. |
| 35 | Private networking | PARTIAL | Built: outbound subnet and a Foundry private endpoint with public access off. **Inbound private endpoint is preview and needs subscription access** (lab 18). |
| 36 | Semantic caching | NOT NEEDED | Low priority for coding agents. Not documented for this gateway. |
| 37 | Infrastructure as code | PARTIAL | Bicep, with AVM modules for the surrounding resources. **There is no AVM module for `Microsoft.ApiManagement/aigateways`** (checked on the module registry). The gateway uses raw resources, as Microsoft's own samples do. Needs a current Bicep version. |
| 38 | Image supply chain | NOT GATEWAY | PaaS, Microsoft-patched. |
| 39 | Vendor support | SUPPORTED | GA product. Some features are preview (agent hooks, auto model selection, private networking). |
| 40 | Speed of support for new models and parameters | UNKNOWN | |

## Section 5 gaps the architect listed

| Gap | v2 status |
|---|---|
| Gateway uses the Foundry account key (P0) | **BUILT.** `disableLocalAuth: true`, public access off, managed identity. |
| Keys not tied to Entra, no joiner-mover-leaver (P1) | PARTIAL. See row 16. |
| No Azure budgets, tags or forecasts (P2) | PARTIAL. An Azure budget with 50/80/100% alerts is built. Required-tags policy is not. |
| Capture completeness not proved (P1) | TEST. TC-21. |
| Retention: Log Analytics 30 days against a seven-year position (P1) | PARTIAL. Total retention to 2,555 days fits the CLI limit (max 2,556). The archive is write-once but **Unlocked** until Legal decides. Locking is irreversible. |
| No diagnostics on Foundry, no Activity Log export (P1) | NOT BUILT. An AVM diagnostic-setting module exists. |
| No SIEM (P1) | NOT BUILT. See row 27. |
| No DLP or injection guardrail (P1) | PARTIAL. See rows 30 and 31. |
| Anti-infringement metaprompt not proved (P1) | GAP. See row 13. |
| All deployments GlobalStandard, no DataZone for India, Brazil, Japan, Australia (P1) | **Cannot be fixed for Claude.** Learn: all Claude models are Global Standard, and only some Hosted-on-Azure versions have Data Zone Standard (US). Legal decision. |
| No restricted-contract control (nothing refuses Claude on some engagements) (P1) | PARTIAL. Alias-scoped roles can withhold Claude from a key. Per-call enforcement needs the tag in row 25. |
| Session purpose or client tag not mandatory (P1) | GAP. Row 25. |
| Single region, gateway, account, database (P0) | PARTIAL. No customer database any more. One region is still what v2 builds. |
| Never load-tested (P1) | NOT BUILT. Azure Load Testing is the Microsoft option. |
| No monitoring, alerts or on-call | PARTIAL. Budget alerts only. No alert rules built. |
| Release gate for Legal has no required reviewer (P0) | NOT GATEWAY. A GitHub rule (required reviewers or code owners). Not built. |
| PIM, standing admins, Key Vault settings, firewall egress, laptop path, address collision with AWS WorkSpaces (P0 and P1) | **NOT GATEWAY.** v2's network uses 10.40.0.0/22. Check it against the range that already collides. |

## Things the customer said that v2 does not touch
- Shadow AI discovery, DLP labelling, Defender, Agent 365 inventory, the Copilot Studio kill switch, 17-agent chargeback, evaluations and a Foundry baseline scan (Oct 9). These are TrustForge priorities 1, 2, 4 and 5. v2 covers priority 3 only, plus part of 4 through traces.
- **AccuKnox:** The vendor said on Oct 27 that its prompt firewall "has to hook into the Azure API management interface". The standalone AI Gateway is not APIM. Whether AccuKnox can sit on the AI Gateway is unknown, and it could force the hybrid design Andrew and Matt are documenting.
- **SKU:** Microsoft's own reference sample uses the Premium SKU. Lab 01's template omits the SKU (default Standard). v2 omits it. Which SKU the customer needs for private networking and multi-region is not answered in anything I read.

## What was checked, and how
- Resource schemas: Microsoft Learn, 2026-11-01 reference for `aigateways`, `aliases`, `modelProviders`, `models`.
- Patterns: Microsoft's labs 02, 07, 08, 11, 13, 14, 18, 25, 30 and the Azure-Samples reference sample.
- Retention: Learn "Manage data retention in a Log Analytics workspace" and the local CLI help.
- Claude requirements and regions: Learn "Deploy and use Claude models in Microsoft Foundry".
- AVM availability: the Microsoft Artifact Registry tag list.
- Nothing has been deployed, and the `aigateway` CLI extension is not installed here, so `import-claude.ps1` is untested.
