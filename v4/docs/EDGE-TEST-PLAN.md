# v4 gating tests

Run ET-01 to ET-04 first. They decide whether `routeVia` can stay `litellm`. If ET-01 or ET-03 fails, redeploy with `routeVia=foundry` and accept G8, G11 and G14 in [GAPS.md](GAPS.md).

| ID | Settles | Steps | Pass when |
|-|-|-|-|
| ET-01 | G3: pricing through LiteLLM | With `routeVia=litellm`, send 20 chat calls and 20 Responses calls with one developer key. | OTelLogs rows carry `azure.ai_gateway.client.token.cost` above zero and no `azure.ai_gateway.price_missing`. The key's month-to-date spend rises. |
| ET-02 | G4: Claude counted | Run Claude Code against the gateway's Anthropic URL (lab 25 settings) with a developer key whose override is USD 1. | Calls stop with 403 `LlmCostQuotaExceeded` near USD 1. |
| ET-03 | G11: session header reaches LiteLLM | Run the Acme launcher, which sends `x-litellm-session-id` and `x-litellm-tags`, through the gateway. | The LiteLLM spend row and the Langfuse trace carry the session ID and tags, on streamed and failed calls too. |
| ET-04 | Gateway reaches internal LiteLLM | Any call through an alias. | 200. If it fails, the gateway's custom provider is not using the backend subnet; check private DNS for the Container Apps domain. |
| ET-05 | G9: streaming accuracy | 100 streamed and 100 non-streamed calls with the same prompts, then compare gateway estimates with Cost Management two days later. | Within 5 %. Record the gap either way. |
| ET-06 | LiteLLM to Claude with managed identity | A Claude call through the gateway with `routeVia=litellm`. | 200 with no Foundry key. If not, use a service principal secret in Key Vault. |
| ET-07 | G2: image and rerank door | From the private network, generate an image with a developer's LiteLLM key; try a chat model with the same key. | Image succeeds and is charged to that key; the chat call gets 401. From the internet, LiteLLM does not resolve. |
| ET-08 | IP filter | Call the gateway from an address outside `gatewayAllowedCidrs`. | 403. |
| ET-09 | Rate limits | A key sends 200 requests in a minute. | About 120 succeed, the rest get 429. |
| ET-10 | G6: team report | Run `team-spend.py` after a day of pilot traffic. | Totals per team match the sum of their keys in the gateway portal (Monitoring › Models). |
