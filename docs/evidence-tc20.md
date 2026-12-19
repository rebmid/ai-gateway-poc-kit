# TC-20: does the gateway record a client session ID and tags?

Run on 19 Dec 2026 at 22:04 UTC in the non-production environment (`aigw-nonprod`, eastus2), against the Log
Analytics workspace `law-acmenonprod-iryzqw`. Rows 23 and 25 of [requirements-coverage.md](requirements-coverage.md).

## Question

When a developer's tool sends a session ID and tags as request headers, does the AI Gateway record them in its own
logs, so the session-to-commit join (row 24) and the engagement, purpose and tool tags (row 25) can be read from the
gateway?

## How it was tested

A chat completion went through the gateway with the `dev-example-two` key and these headers added:

| Header sent | Value |
|---|---|
| x-session-id | lab-test-001 |
| x-client-engagement | tailspin (a made-up engagement name) |
| x-purpose | build |
| x-tool | codex |

After ingestion, the telemetry tables in the workspace were searched for the call and for each header value.

## Result: the call is logged, the headers are not

| What | Recorded? | Where |
|---|---|---|
| API key ID, model, tokens, cost | Yes | `OTelLogs` attributes |
| Prompt and response bodies | Yes | `OTelLogs` (payload capture is on) |
| x-session-id, x-client-engagement, x-purpose, x-tool | **No**, in no table | Not in `OTelLogs` or `OTelSpans` |
| Session ID | **No** | `SessionId` in `OTelSpans` is empty |

## Finding

In a lab test on 19 Dec 2026, AI Gateway logged who called (the key), the model, tokens, cost and the prompt and
response, but none of the four custom headers, and no session ID. Rows 23 and 25 stay gaps on the gateway alone.
TC-21 ([evidence-tc21.md](evidence-tc21.md)) then showed the gateway does forward these headers to a backend, which
is what the LiteLLM test (TC-22) builds on.

## Limits

- One non-streamed chat call on the Foundry route. Streamed calls, the Responses and Anthropic protocols, and
  `traceparent` were not covered here.
- Header names that are not `x-` prefixed were not tested.
