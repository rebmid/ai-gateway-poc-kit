# APIM or Azure AI Gateway? (one-slide decision guide for the "APIM and the new Azure AI Gateway" agenda item)

| | **Azure AI Gateway** (GA 17 Nov 2026) | **Azure API Management** AI gateway capabilities | **AI gateway in Microsoft Foundry** |
|---|---|---|---|
| What it is | Standalone, fully managed gateway for model and MCP traffic (`Microsoft.ApiManagement/aigateways`). Formerly the AI Gateway tier of APIM. | `llm-*` policies on a full API Management instance (`Microsoft.ApiManagement/service`) | A Foundry integration that puts an APIM-backed gateway in front of a Foundry project's models |
| Best when | AI traffic is the product: Foundry, Azure OpenAI, OpenAI and other OpenAI-compatible model endpoints behind aliases, MCP federation, GitHub Copilot BYOK traffic, $ budgets | You already run APIM for REST/SOAP APIs and want one policy engine, developer portal and products for AI and non-AI APIs | Foundry-centric teams that want governance from the Foundry portal |
| Identity | Entra ID (runtime roles on workspace / alias / MCP server) or gateway runtime keys (gateway-wide) | Subscription keys, `validate-azure-ad-token` / `validate-jwt` | Foundry project identity |
| Token limits / quotas | `tokenLimit` per caller (minute/hour/day), 429 + Retry-After | `llm-token-limit` (TPM + quota, custom counter keys) | via APIM |
| $ budgets | **`costLimit` per identity or per key, with overrides** (403 LlmCostQuotaExceeded) | No native $ budget (token quotas as a proxy) | via APIM |
| Routing | Aliases with priority/weight, CEL conditions, session affinity, failover, auto model selection | Backend pools, circuit breakers, policy expressions (C#) | via APIM |
| Telemetry | OpenTelemetry (App Insights, Datadog, Splunk, Grafana, any OTLP); estimated cost metrics; Entra claims as attributes; usage by key | App Insights + `llm-emit-token-metric`, GatewayLlmLogs | Foundry + APIM |
| Custom header -> logs | Not available today (exporter attributes are claims/identity-based); correlate by key/identity + time window instead (demo 3) | Yes: `trace` policy metadata or App Insights "headers to log" | via APIM |
| GitHub Copilot in VS Code (BYOK) | Documented end to end (lab 24): OpenAI-compatible `/default/models/openai/v1`, Responses API, one runtime key per developer, token limit + budget per key, usage by key, suspend a key | Reference implementation for enterprise BYOK: https://github.com/microsoft/GitHub-Copilot-BYOK-with-APIM (exact header logging possible) | n/a |
| Price | 10,000 free requests/month per subscription; from 1 Jan 2027: $500/month per gateway incl. 10M requests, then $20 per additional million | APIM tier pricing | APIM tier pricing |

Notes for the customer
- Gateways created on the earlier APIM **AIGateway SKU** (`Microsoft.ApiManagement/service`) should move to
  `Microsoft.ApiManagement/aigateways`; the Microsoft Learn CLI quickstart asks to complete that migration before
  15 Jan 2027. Plan the move of model APIs and MCP servers from API Management with the AI Gateway migration guidance.
- Classic APIM AI gateway policies remain supported. A valid design is APIM for the API estate plus Azure AI Gateway for
  AI traffic (agents, workflows, GitHub Copilot chat and agent mode), with the same Entra identities and Log Analytics
  workspace.
- GitHub Copilot scope: with BYOK, chat, agent mode and their utility tasks go through the gateway. Inline
  suggestions/completions, semantic search and embeddings stay on GitHub's service and are governed by GitHub Copilot
  Business/Enterprise policies and usage metrics.
- If the customer needs exact per-session joins for Copilot (not key + time window), APIM can log a request header directly;
  Azure AI Gateway gives per-developer attribution by key today.

Sources: Azure AI Gateway GA announcement and docs (https://ai.gateway.azure.com/docs), Microsoft Learn
"AI Gateway vs API Management", Azure AI Gateway lab 24 (https://azure.github.io/aigateway/labs/24-github-copilot-byok/),
VS Code model providers (https://code.visualstudio.com/docs/agent-customization/model-providers).
