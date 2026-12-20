# Requirements coverage

What this repository covers against Acme's AI Gateway Requirements and Capability Matrix (10 November 2026), and what it does not. Row numbers are the matrix's.

**How to read the status**
- **BUILT**: in this repository. It compiles with Bicep 0.50.24. Deployed in non-production on 19 Dec 2026; where a lab test proved it, the row says so and links the evidence.
- **SUPPORTED**: Microsoft's docs or labs say the product does it. Not built here yet, or not tried with Acme's tools.
- **PARTIAL**: it works, but not the way the requirement is worded.
- **GAP**: the current Microsoft docs say the gateway does not do it.
- **UNKNOWN**: not answered in Microsoft's documentation. Raised with Microsoft.
- **NOT GATEWAY**: a landing-zone, security or process item. No gateway choice fixes it.
- **COVERED BY LITELLM**: the gateway alone doesn't do it, and LiteLLM behind the gateway does, proven in the lab. LiteLLM is a test piece here (`infra/test/`), standing in for the LiteLLM Acme already runs.

## Rows 1 to 40

| Row | Acme requirement | Status | What the evidence says |
|---|---|---|---|
| 1 | Anthropic Messages in, with streaming, tools, extended thinking, cache_control | SUPPORTED | Lab 25 serves Claude Code on the gateway's Anthropic route. `scripts/import-claude.ps1` follows it. Whether thinking, tool streaming and cache headers pass through unchanged is not documented. Test it. |
| 2 | OpenAI Responses in | SUPPORTED | Models are registered with the `/openai/v1/responses` endpoint (lab 02). Codex itself is untested. |
| 3 | Chat Completions in, with image and PDF input | SUPPORTED | Same registration. OpenCode is untested. Image and PDF input is not documented. |
| 4 | Embeddings | BUILT | Three embedding aliases (text-embedding-3-large, text-embedding-3-small, text-embedding-ada-002), matching Acme's three. **Lab, 20 Dec:** with the content safety policy every embedding alias answered 500 "The managed input content-safety service is not configured correctly on this gateway", while chat and Responses aliases with the same policy answered 200. The template now leaves content safety off embedding aliases; a re-run tests the same model without it and applies the fix to the live aliases if that confirms the cause. The developer budget does cover embeddings: a key over its budget was refused with 403 on an embedding alias. Whether embedding calls carry a cost is still open, because none succeeded ([batch](evidence-batch.md)). |
| 5 | Image generation and edit, with per-image cost | UNKNOWN | The schema's example API list has no image API. Nothing found on per-image cost. |
| 6 | Rerank (Cohere) | UNKNOWN | A `Custom` provider type exists. Nothing found on rerank. |
| 7 | Protocol translation | NOT NEEDED | Acme does not use it today. |
| 8 | One catalogue, 22 aliases | PARTIAL | 18 of Acme's 22 aliases are mirrored on one host: 2 Responses (Codex models), 7 chat, 3 embeddings, and 6 Claude added by `scripts/import-claude.ps1` (every current Azure-hosted Claude model that isn't retiring soon). The 3 image aliases and Cohere rerank can't be published because the gateway has no route for them (rows 5, 6). Alias names are in the parameters files, so Acme's exact names can be swapped in. |
| 9 | Stable alias, backend can change | BUILT | Aliases in `infra/modules/gateway.bicep`. |
| 10 | Declarative lifecycle and drift detection | PARTIAL | Bicep is the declaration. A scheduled `what-if` is the likely drift check. Not built, and `what-if` support for the new resource type is unverified. |
| 11 | Model allow-list per caller | SUPPORTED | Runtime roles can be granted on one alias (lab 11). Not built here. |
| 12 | Request normalisation (drop unsupported parameters) | GAP | No body or header transformation is documented. Agent hooks allow or deny only ("transforms ... aren't supported", lab 30). APIM can do it. Whether APIM in front of the gateway is supported is unknown. |
| 13 | System-message injection (anti-infringement) | GAP | Same reason as row 12. |
| 14 | Per-developer credential, revocable | BUILT | One runtime API key per developer from the `developers` parameter. Suspend and resume are in RUNBOOK.md. |
| 15 | Team or group on the credential | BUILT | Each key's team comes from the `developers` parameter and is shown on the key (`<key> \| team=<team>`). Policies still count per key, not per team. |
| 16 | Entra ID for callers, no shared secret | PARTIAL | Entra runtime roles work for apps and agents. Claude Code takes a bearer token from an environment variable (lab 25). A token shim would be needed for Entra. GitHub Copilot custom endpoints take a key, per the Dec 15 recap. |
| 17 | Admin console with SSO | SUPPORTED | Azure portal and the AI Gateway portal with Entra RBAC. Not checked in detail. |
| 18 | $200 per 30 days, rolling, all modalities, hard stop | PARTIAL | Built as $200 per **month**. Cost-limit periods are hour, day, week, month or year, all fixed calendar windows, so **a rolling 30 days is not possible per the schema**. The budget is one gateway-scope cost limit per developer, which Microsoft documents as one counter across all models, including models added later (lab 07). **Proven, 20 Dec:** one key spent on `gpt-5-mini` and `gpt-5.4-nano` against one USD 0.02 budget and was refused with 403 on both once the total passed it; the 403 named 1 January 00:00 UTC as the renewal, so the window is the calendar month ([batch](evidence-batch.md)). **Proven, 19 to 20 Dec:** on the direct Foundry route, Codex on gpt-5.3-codex was stopped with 403 at a USD 0.25 test limit. The call that crosses the limit goes through, and later calls are refused ([evidence](evidence-codex-budget.md)). **Not covered by the gateway:** calls through a custom provider, such as LiteLLM behind the gateway, carry no cost in the gateway (61 calls, none with a cost), so on that route LiteLLM's own per-key budgets must stop spend. **Proven, 20 Dec:** a LiteLLM key with a USD 0.005 budget was refused by LiteLLM with 422 `budget_exceeded` after 5 calls (about USD 0.0055), behind the gateway ([TC-22](evidence-tc22.md)). Claude and image cost metering are unverified. |
| 19 | Per-credential token and rate limits | BUILT | `tokenLimit` per identity on every alias. Counters across instances or regions are unknown. Lab 25 notes cached tokens barely count toward the limit. |
| 20 | Team-level budget | GAP | Not used by Acme today ("available, not used"). Overrides do not pool across callers. Not built. |
| 21 | Budget-exceeded visible to the developer | BUILT | 403 `LlmCostQuotaExceeded`. **Proven, 19 and 20 Dec:** Codex showed "LLM cost quota is exceeded. Try again in 11 days, …" ([evidence](evidence-codex-budget.md)), and another developer's key answered 200 straight after one key was stopped ([batch](evidence-batch.md)). Lab 25 shows how Claude Code reports it. On the LiteLLM route the stop is LiteLLM's 422 `budget_exceeded` ([TC-22](evidence-tc22.md)). |
| 22 | Full prompt and response bodies on every call | COVERED BY LITELLM | `payloadCapture: true` is a property of the telemetry exporter (`telemetry.bicep`). **Lab, 20 Dec:** the prompt is in `OTelLogs` (`gen_ai.input.messages`) for streamed and non-streamed Chat Completions and Responses calls and for calls the model rejected with 400. A 64 KB prompt was cut to 8,192 characters. The answer was found for non-streamed calls but not for streamed ones (a re-run lists those rows' answer fields). Calls the gateway refused itself (401, 403) have no prompt stored. Anthropic Messages not tested ([batch](evidence-batch.md)). No gateway setting keeps streamed answers: `payloadCapture` is one on/off switch (ask M2 below). **Closed with LiteLLM, 20 Dec:** with `STORE_PROMPTS_IN_SPEND_LOGS=true` and `MAX_STRING_LENGTH_PROMPT_IN_DB` raised to 1,000,000 (LiteLLM's default cuts stored text over 2,048 characters), LiteLLM's spend log kept the full prompt and answer of one non-streamed and two streamed chat calls through the gateway, the same length to the character as what was sent and received, including a 2,376-character prompt and a 2,991-character streamed answer, with nothing cut ([TC-22](evidence-tc22.md)). Responses and Anthropic Messages through LiteLLM not tested. |
| 23 | Session ID accepted and stored on every call, all protocols | COVERED BY LITELLM | Lab 14 says custom header values are not exported. Only claims are. `traceparent` groups requests. Feature request OI-09 is open. Lab, 19 Dec: the gateway logs no session ID or custom header ([TC-20](evidence-tc20.md)). It does forward `x-session-id` and the tag headers to the backend, such as LiteLLM, but not the developer's key, and it passes no trusted caller identity ([TC-21](evidence-tc21.md)). With LiteLLM behind the gateway and each developer's own LiteLLM key in a second header, LiteLLM's spend log recorded the developer, the session ID and all four tags (TC-22, 20 Dec, one non-streamed chat call; [evidence](evidence-tc22.md)). **With Acme's own header names, 20 Dec:** the gateway recorded neither `x-litellm-session-id` nor a client `traceparent` trace ID in any table, on streamed or non-streamed Chat Completions and Responses calls. Through LiteLLM behind the gateway, LiteLLM's spend log has the session ID from `x-litellm-session-id` on streamed and non-streamed chat calls ([batch](evidence-batch.md)). **20 Dec:** the session ID was stored on the same spend log row as the full prompt and answer, for all three calls of the stored-prompts test ([TC-22](evidence-tc22.md)). Gateway alone: still no session ID (asks M1 and M3 below). Responses and Anthropic Messages through LiteLLM not tested. |
| 24 | Session to commit join, fail closed | PARTIAL | The commit hook and CI gate are Acme's and do not change. The gateway side is the Log Analytics workspace CI can query. Because the session ID is not recorded (row 23), the join is key plus time window. **Lab, 20 Dec:** gateway rows could be queried 3 to 9 seconds after the call (median 5 s, 7 calls; [batch](evidence-batch.md)). How long Acme's CI gate waits is Acme question 10. |
| 25 | Engagement, purpose and tool tags on the session | COVERED BY LITELLM | Same header limit as row 23. Lab, 19 Dec: the tag headers reach the backend but not the gateway's logs, and the backend can't trust who sent them ([TC-20](evidence-tc20.md), [TC-21](evidence-tc21.md)). LiteLLM behind the gateway recorded all four tags per developer (TC-22, same limits as row 23; [evidence](evidence-tc22.md)). With Acme's own header `x-litellm-tags`, 20 Dec: not in the gateway's logs; in LiteLLM's spend log as tags, streamed and not. Acme's document doesn't give the format of the tag values, so the test used `engagement:…,purpose:…,tool:…` ([batch](evidence-batch.md)). Gateway alone: still no tags (ask M1 below). |
| 26 | Cost attribution by credential, team and model | BUILT | OpenTelemetry to Log Analytics with the key and model on every row. The spend query in RUNBOOK.md adds the team from the `developers` parameter. Figures are estimates (tokens × public price). **Lab, 20 Dec:** the query matched the calls made for each test key, team and model. The gateway logs the alias the caller sent, so when an alias has more than one backend (failover), spend is per alias, not per answering model ([batch](evidence-batch.md)). |
| 27 | Export to SIEM | SUPPORTED | The data lands in Log Analytics. Sentinel is not enabled here. |
| 28 | Trace UI for Legal and audit, no KQL | GAP | Prompt bodies are in Log Analytics behind a restricted reader role. A reader without KQL is not built; which tool to use is open (Acme question 9). |
| 29 | Guardrails attachable per credential | PARTIAL | Policies attach per alias, not per credential. An alias per guardrail profile plus alias-scoped roles gives the same effect. Not built. |
| 30 | Content safety and prompt-injection screening | PARTIAL | `contentSafety` on every alias covers hate, self-harm, sexual and violence (lab 08), on chat and Responses aliases. Not on embedding aliases: there it made every call fail with 500 in the lab (row 4). Lab 08 says AI Gateway currently saves this policy but does not block with it yet, so today the blocking (400 `content_filter`) comes from each Foundry deployment's default content filter. Prompt injection is not in the policy schema. Dec 16: the consolidated policy "is still forthcoming". Whether it applies to Anthropic and Responses bodies is unverified. |
| 31 | Secret and PII detection on prompts | GAP for model calls | Agent hooks can deny secrets and emails in **MCP tool** calls (lab 30). Model-call hooks appear in the management API schema (`preModelCall`, `postModelCall`) but nothing documents their behaviour. Unknown. |
| 32 | Managed identity to Foundry, including Anthropic | BUILT | Foundry User role for the gateway identity, local auth off on the account. Lab 25 says Claude is called the same way. |
| 33 | Load balancing and failover across deployments and regions | SUPPORTED | Alias backend `priority`, `weight`, `failures` rules and a `fallback` policy are in the schema. This template has one account in one region. **Lab, 20 Dec: not proven yet.** The first test's primary and backup were the same model, so the response header couldn't show which answered; a re-run uses a different backup model ([batch](evidence-batch.md)). |
| 34 | Horizontal scaling, streaming connection limits | UNKNOWN | The SKU has a capacity field. Streaming connection limits are not documented. |
| 35 | Private networking | PARTIAL | Built: outbound subnet and a Foundry private endpoint with public access off. **Inbound private endpoint is preview and needs subscription access** (lab 18). **Proven, 20 Dec:** a call straight to Foundry from the internet was refused with 403 "Public access is disabled", while calls through the gateway answered 200 ([batch](evidence-batch.md)). |
| 36 | Semantic caching | NOT NEEDED | Low priority for coding agents. Not documented for this gateway. |
| 37 | Infrastructure as code | PARTIAL | Bicep, with AVM modules for the surrounding resources. **There is no AVM module for `Microsoft.ApiManagement/aigateways`** (checked on the module registry). The gateway uses raw resources, as Microsoft's own samples do. Needs a current Bicep version. |
| 38 | Image supply chain | NOT GATEWAY | PaaS, Microsoft-patched. |
| 39 | Vendor support | SUPPORTED | GA product. Some features are preview (agent hooks, auto model selection, private networking). |
| 40 | Speed of support for new models and parameters | UNKNOWN | |

## Section 5 gaps the architect listed

| Gap | Status |
|---|---|
| Gateway uses the Foundry account key (P0) | **BUILT.** `disableLocalAuth: true`, public access off, managed identity. |
| Keys not tied to Entra, no joiner-mover-leaver (P1) | PARTIAL. See row 16. |
| No Azure budgets, tags or forecasts (P2) | BUILT. A resource group budget with 50/80/100% alerts, tags inherited from the resource group, a report of resources missing `costCenter`, and alerts on daily gateway spend and on blocked calls. **Lab, 20 Dec:** the blocked-call alert started about five minutes after the Codex test's 403s; two resources that Application Insights creates itself have no tags yet, because the inherit policy tags only new or updated resources ([batch](evidence-batch.md)). |
| Capture completeness not proved (P1) | PARTIAL. Lab, 20 Dec: the gateway keeps prompts on every call it forwards but no answer on streamed calls; LiteLLM behind it keeps both, with the session ID. See row 22 ([batch](evidence-batch.md), [TC-22](evidence-tc22.md)). |
| Retention: Log Analytics 30 days against a seven-year position (P1) | PARTIAL. Total retention of seven years: 2,556 days, because beyond two years Log Analytics accepts only whole years (2,555 is refused). The archive template now uses 2,556 too; the deployed archive keeps 2,555 until the next deployment of the main template. The archive is write-once but **Unlocked** until Legal decides. Locking is irreversible. **Lab, 20 Dec:** the tables were still at 90 days because `set-evidence-retention.ps1` had not been run, and nothing writes to the archive yet: no data export to it is built ([batch](evidence-batch.md)). |
| No diagnostics on Foundry, no Activity Log export (P1) | NOT BUILT. An AVM diagnostic-setting module exists. |
| No SIEM (P1) | NOT BUILT. See row 27. |
| No DLP or injection guardrail (P1) | PARTIAL. See rows 30 and 31. |
| Anti-infringement metaprompt not proved (P1) | GAP. See row 13. |
| All deployments GlobalStandard, no DataZone for India, Brazil, Japan, Australia (P1) | **Cannot be fixed for Claude.** Learn: all Claude models are Global Standard, and only some Hosted-on-Azure versions have Data Zone Standard (US). Legal decision. |
| No restricted-contract control (nothing refuses Claude on some engagements) (P1) | PARTIAL. Alias-scoped roles can withhold Claude from a key. Per-call enforcement needs the tag in row 25. |
| Session purpose or client tag not mandatory (P1) | GAP. LiteLLM records the tags when they are sent (row 25), but nothing refuses a call without them yet. |
| Single region, gateway, account, database (P0) | PARTIAL. No customer database any more. This template builds one region. |
| Never load-tested (P1) | NOT BUILT. Azure Load Testing is the Microsoft option. |
| No monitoring, alerts or on-call | PARTIAL. Budget, daily spend and blocked-call alerts. No on-call rota. |
| Release gate for Legal has no required reviewer (P0) | NOT GATEWAY. A GitHub rule (required reviewers or code owners). Not built. |
| PIM, standing admins, Key Vault settings, firewall egress, laptop path, address collision with AWS WorkSpaces (P0 and P1) | **NOT GATEWAY.** The network here uses 10.40.0.0/22. Check it against the range that already collides. |

## Asks to Microsoft

Until these are answered, LiteLLM behind the gateway covers rows 22, 23 and 25 ([TC-22](evidence-tc22.md)).

| # | Ask | Why | Evidence |
|---|---|---|---|
| M1 | Let gateway telemetry record values from request headers, such as `x-litellm-session-id` and `x-litellm-tags` (feature request OI-09) | Rows 23 and 25. In `aigateways@2026-11-01` a telemetry attribute's source kind is only `claims` ("Only claims is currently supported"), so JWT claims can be logged but headers can't | [TC-20](evidence-tc20.md), [batch](evidence-batch.md) |
| M2 | Keep the answer of streamed calls when `payloadCapture` is on | Row 22. Streamed Chat Completions and Responses rows have the prompt but no answer; non-streamed rows have both | [batch](evidence-batch.md) |
| M3 | Say whether a client's W3C `traceparent` is kept, and where | Rows 23 and 25. Lab 14 says calls that share a client trace are grouped through `traceparent`, but the trace IDs sent were found in no table, in two runs | [batch](evidence-batch.md) |

## Out of scope
- Shadow AI discovery, DLP labelling, Defender, Agent 365 inventory, the Copilot Studio kill switch, 17-agent chargeback, evaluations and a Foundry baseline scan (Oct 9). These are priorities 1, 2, 4 and 5. This repository covers priority 3 only, plus part of 4 through traces.
- **AccuKnox:** The vendor said on Oct 27 that its prompt firewall "has to hook into the Azure API management interface". The standalone AI Gateway is not APIM. Whether AccuKnox can sit on the AI Gateway is unknown, and it could require APIM alongside the gateway.
- **SKU:** Microsoft's own reference sample uses the Premium SKU. Lab 01's template omits the SKU (default Standard), and so does this template. Which SKU Acme needs for private networking and multi-region is not answered in anything I read.

## What was checked, and how
- Resource schemas: Microsoft Learn, 2026-11-01 reference for `aigateways`, `aliases`, `modelProviders`, `models`.
- Patterns: Microsoft's labs 02, 07, 08, 11, 13, 14, 18, 25, 30 and the Azure-Samples reference sample.
- Retention: Learn "Manage data retention in a Log Analytics workspace" and the local CLI help.
- Claude requirements and regions: Learn "Deploy and use Claude models in Microsoft Foundry".
- AVM availability: the Microsoft Artifact Registry tag list.
- Nothing has been deployed yet, so `import-claude.ps1` is untested.
