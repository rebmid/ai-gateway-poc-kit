# APIM equivalent (for teams that stay on Azure API Management)

Azure API Management's AI gateway policies remain supported on `Microsoft.ApiManagement/service`. `policy.xml` maps
the session 2 demos onto the session 1 (module 8) building blocks:

| Session 2 capability | Azure AI Gateway (this kit) | APIM equivalent |
|---|---|---|
| Keyless access | Entra token + AI Gateway runtime roles on workspace/alias | `validate-azure-ad-token` (+ subscription keys if needed) |
| Token limit per developer | `tokenLimit` policy, counter = caller identity (tid+oid) | `llm-token-limit` with `counter-key` = `oid` claim |
| Daily quota | `tokenLimit` with `period: day` | `token-quota` + `token-quota-period="Daily"` (403 when exhausted) |
| $ budget per developer | `costLimit` + overrides (403 LlmCostQuotaExceeded) | No native $ budget; approximate with token quotas per tier, or custom logic |
| Metering | OTel token + cost metrics, claims as dimensions | `llm-emit-token-metric` with **bounded** dimensions only |
| Session ID provenance | Header `x-ai-session-id` + log correlation (see demo 3) | `trace` policy metadata (AppTraces) and App Insights "headers to log" (AppRequests) |

## Enable the logging the KQL below relies on

1. API > Settings > Diagnostics logs > Application Insights: enable, verbosity **Information** (needed for `trace`),
   sampling 100% for the PoC, and add `x-ai-session-id` under **Frontend request > Headers to log**.
2. Azure Monitor diagnostic setting on the APIM instance: send `GatewayLlmLogs` and `GatewayLogs` to Log Analytics
   (resource-specific tables `ApiManagementGatewayLlmLog`, `ApiManagementGatewayLogs`).
3. Never put the session ID in `llm-emit-token-metric`. It belongs in logs and traces.

## KQL (APIM)

```kusto
// All calls of one AI session with tokens (APIM)
let sid = "<session-id>";
let calls = AppTraces
  | where Properties["ai.session.id"] == sid
  | project TimeGenerated, OperationId, Developer = tostring(Properties["developer.oid"]),
            ApimRequestId = tostring(Properties["apim.request.id"]);
calls
| join kind=leftouter (ApiManagementGatewayLlmLog
    | project CorrelationId, ModelName, PromptTokens, CompletionTokens, TotalTokens) on $left.ApimRequestId == $right.CorrelationId   // VERIFY: CorrelationId == context.RequestId
| summarize Calls = count(), Tokens = sum(TotalTokens), Models = make_set(ModelName) by Developer
```

```kusto
// Alternative without the trace policy: the header captured on the request record
AppRequests
| where tostring(Properties["Request-x-ai-session-id"]) == "<session-id>"   // VERIFY: property naming for logged headers
| summarize Calls = count(), FirstCall = min(TimeGenerated), LastCall = max(TimeGenerated)
```
