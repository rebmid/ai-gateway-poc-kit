# TC-21: does the gateway pass custom request headers to a backend?

Run on 19 Dec 2026 in the non-production environment (`aigw-nonprod`, eastus2). One request, one backend.

## Question

When a developer's tool sends extra headers (session, engagement, purpose, tool), does the AI Gateway pass them on to the model backend? If it does, whatever sits behind the gateway can record them. If it strips them, it can't.

## How it was tested

1. A small echo app (`demo-echo`, image `mendhak/http-https-echo`, Azure Container Apps, external HTTPS on port 8080) returns every header it receives.
2. Checked on its own first: called directly with `x-session-id` and `x-tool`, it reported both back. So the app does show headers it receives.
3. The echo app was added to the gateway as a custom provider with one alias, `demo-echo`, using the same alias policies as the other aliases (token limit and content safety). The definition is `infra/test/demo-echo.bicep`.
4. One request went through the gateway to the `demo-echo` alias with the `dev-example-two` key, at 22:49:48 UTC, with these headers added:

| Header sent | Value |
|---|---|
| x-session-id | lab-test-003 |
| x-client-engagement | tailspin |
| x-purpose | build |
| x-tool | codex |

## Result: all four headers reached the backend

HTTP 200. The echo app reported all four with the values sent. The echo app's own container log for the same request shows the same four headers, so the response and the log agree.

| Header | Reached the echo app |
|---|---|
| x-session-id | Yes, `lab-test-003` |
| x-client-engagement | Yes, `tailspin` |
| x-purpose | Yes, `build` |
| x-tool | Yes, `codex` |

## Credentials: what reached the backend

Names are listed here; no credential values are recorded.

| Check | Result |
|---|---|
| `authorization` header (the developer key) | Did not arrive. The gateway removed it. |
| `api-key` or similar key headers | Did not arrive. |
| The developer key anywhere in the echo app's response or log | No (checked without printing it). |
| `x-demo-backend-key` | Arrived. This is the backend header configured on the provider in the test file (a throwaway value). The gateway requires a custom provider to have an outbound authentication setting, so it was added. It shows the gateway sends its own configured backend credential, not the developer's. |

Other headers the gateway added: `traceparent`, `request-id`, `x-original-host`, `x-forwarded-for` (the gateway's address chain), plus the Container Apps platform's own `x-envoy-*`, `x-k8se-*`, `x-ms-containerapp-*` and `x-request-id`.

## Limits of this result

- One request and one alias. The path tested is the gateway's custom-provider route, not the Foundry route used by the OpenAI aliases. The Foundry route was not tested.
- The echo app's reply is not an OpenAI-style answer, and the gateway still returned it with status 200. Token counting and cost for this alias were not checked.
- These headers do not appear in the gateway's own logs (Log Analytics `OTelLogs` and `OTelSpans`), tested earlier with `lab-test-001`. They reach the backend, but the gateway's logs do not record them.
- Header names that are not `x-` prefixed were not tested.
- The test used a made-up engagement name for the `x-client-engagement` value.

## Finding

In a lab test on 19 Dec 2026 (one non-streamed request on a custom-provider route), custom request headers were forwarded to the backend, but were not recorded in AI Gateway telemetry. The developer's API key was not forwarded and no gateway-supplied caller identity reached the backend, so a backend such as LiteLLM cannot trust who the caller is. Request: (1) capture named headers as telemetry attributes; (2) an option to pass the caller's key ID to the backend.
