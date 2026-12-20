# Codex budget test: the gateway stops a developer at the dollar limit

Run on 19 Dec 2026 in the non-production environment (eastus2). Times are UTC. The numbers come from the gateway's own
log (`OTelLogs` in Log Analytics), queried after the test.

## What I did

One developer key (`dev-example-two`) was used from the Codex command-line coding agent on a normal laptop-style
setup: Codex pointed at the gateway with `wire_api = "responses"` and the model `gpt-5.3-codex`. Codex ran a real task
(an ISO 8601 date parser with tests) and I kept asking for changes until it stopped.

To get to the stop quickly I lowered that key's monthly budget from USD 5 to **USD 0.25** before the test. The budget
is the gateway-scope `costLimit` (one counter per developer across all models). After the test I set it back to USD 5
and checked the live policy: `dev-example-two` is 5 again.

## Result: the gateway stopped the developer

Codex stopped with this error. The gateway host is replaced with `<gateway-host>`:

```
unexpected status 403 Forbidden: { "statusCode": 403, "message": "LLM cost quota is exceeded. Try again in 11 days, 22 hours, 39 minutes, and 51 seconds." }, url: https://<gateway-host>/default/models/openai/v1/responses
```

The gateway log agrees. For `gpt-5.3-codex` on this key:

| Status | Calls | First | Last | USD recorded |
|---|---|---|---|---|
| 200 | 40 | 23:27:59 | 01:19:52 (20 Dec) | 0.254 |
| 403 | 6 | 01:20:00 | 01:20:09 | 0 |

The six refused calls came in the nine seconds after the last successful one. Total spend counted for the key this
month is USD 0.2554, just over the USD 0.25 limit. The call that crosses the limit goes through, and calls after it
are refused. The "try again in 11 days, 22 hours" text matches the end of the calendar month, which is what the
budget is set to (fixed month windows, not a rolling 30 days).

## Spend this month by key, model and status

| Key | Model | Status | Calls | USD |
|---|---|---|---|---|
| dev-example-two | gpt-5.3-codex | 200 | 40 | 0.254 |
| dev-example-two | gpt-5.3-codex | 403 | 6 | 0 |
| dev-example-two | gpt-5-mini | 200 | 3 | 0.0014 |
| dev-example-two | demo-echo | 200 | 1 | 0 |
| tc22-test | tc22-litellm | 200 | 44 | 0 |
| tc22-test | tc22-litellm | 401 | 5 | 0 |
| tc22-test | tc22-litellm | no status recorded | 10 | 0 |
| no key recognised | gpt-5-mini | 401 | 1 | 0 |
| no key recognised | tc22-litellm | 401 | 2 | 0 |

Totals by key: `dev-example-two` 50 calls, USD 0.2554. `tc22-test` 59 calls with no cost recorded. Three calls
had no recognised key and were refused with 401.

## Limits of this result

- The USD 0.25 limit was used for speed. I did not run up to USD 5. The stop works the same way at any amount, but I
  only saw it at USD 0.25.
- Only the model Codex calls in Foundry directly was tested here. In TC-22 the gateway recorded no cost on calls to
  the custom provider `tc22-litellm`, so its dollar budget does not cover that route (see `evidence-tc22.md`).
- The token attribute shows only 18 tokens in total for the 40 `gpt-5.3-codex` calls, so token counts for Responses
  API calls in this log are not reliable. The cost values are recorded and are what the budget uses.
- I did not check in this test whether the `gateway-cost-blocked` alert fired, or the Cost Management views.
- One key and one model. Other developers' keys were not used while this key was blocked, so I did not re-test that
  they keep working.
