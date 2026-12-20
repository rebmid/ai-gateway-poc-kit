# TC-22: can LiteLLM behind the gateway know who is calling?

Rows 23, 25 and 26 of [requirements-coverage.md](requirements-coverage.md). Follows TC-20 and TC-21.

## Why

TC-20 ([evidence-tc20.md](evidence-tc20.md)) showed the gateway logs no session ID and none of the client tags.
TC-21 ([evidence-tc21.md](evidence-tc21.md)) showed it does forward those headers to a backend, but not the
developer's key, and it adds no trusted caller identity. So LiteLLM, which Acme already runs, could record the session
and tags but could not tell who sent them.

## The fix under test

Keep Acme's design: the gateway at the edge, LiteLLM behind it. Each developer sends two credentials:

| Header | Checked by | Gives |
|---|---|---|
| `Authorization: Bearer <gateway key>` | The gateway | Gateway budget, token limit, gateway logs |
| `x-litellm-api-key: Bearer <the developer's LiteLLM key>` | LiteLLM (`litellm_key_header_name`) | Who the developer is in LiteLLM's spend log |
| `x-session-id`, `x-client-engagement`, `x-purpose`, `x-tool` | LiteLLM (`extra_spend_tag_headers`) | Session and tags on each spend row |

```
developer ──both keys + session and tags──▶ AI Gateway (alias tc22-litellm, USD budget)
          ──private network──▶ LiteLLM v1.114.2 (internal Container App) ──managed identity──▶ Foundry gpt-5-mini
```

LiteLLM is reachable only inside the virtual network, so calls reach it only through the gateway. The gateway's own
backend header is not a LiteLLM key, so a call with no developer key gets nothing from LiteLLM.

Template: [`infra/test/tc22-litellm.bicep`](../infra/test/tc22-litellm.bicep). Run: [`infra/test/tc22-litellm.ps1`](../infra/test/tc22-litellm.ps1).

## What passes

| Id | Case | Pass if |
|---|---|---|
| A1, A2 | Gateway key + the developer's LiteLLM key + session and tags | 200, and LiteLLM's spend rows show user `dev-example-two`, the session ID and all four tags |
| B1 | Gateway key, no LiteLLM key | 401 from LiteLLM |
| B2 | Gateway key + a made-up LiteLLM key | 401 from LiteLLM |
| B3 | LiteLLM key, no gateway key | 401 from the gateway |
| C1 | Keep calling with a USD 0.02 gateway budget on the test key | 403 `LlmCostQuotaExceeded` from the gateway |
| C2 | Keep calling with a second LiteLLM key that has a LiteLLM `max_budget` of USD 0.005 (`-LiteLLMBudget`) | Refused by LiteLLM once the key's spend passes its budget (LiteLLM 1.114.2 answers 422 `budget_exceeded`) |

If C1 runs out of calls with no stop, the gateway doesn't price calls to a custom provider, and the budget has to
come from LiteLLM's own per-key budgets for this route.

## Finding: the gateway's dollar budget doesn't cover this route

First full run, 20 Dec 2026: 40 budget calls through the `tc22-litellm` alias with a USD 0.02 budget on the test key,
and no 403. The gateway's own telemetry for the test key showed 42 successful calls and 24,532 tokens, and none of
the calls carries a cost value. The gateway doesn't price calls to a custom provider, so its `costLimit` can't stop
spend that goes through LiteLLM. On this route the dollar budget has to come from LiteLLM's own per-key budgets,
which Acme already runs today. The gateway's token limit still applies.

## Results

`./infra/test/tc22-litellm.ps1 -Collect` re-runs A and B on the deployed test, reads LiteLLM's spend rows and the
gateway's logs, and rewrites this section. It doesn't redeploy or re-run the budget loop.

<!-- results:start -->
Run with -LiteLLMBudget (A, B and C2; C1 not re-run) on 20 Dec 2026 01:32 UTC in `aigw-nonprod`. Session `tc22-20261219173032`. Test budget USD 0.02 on `tc22-test`.

| Id | Case | Expected | Got |
|---|---|---|---|
| A1 | Gateway key + valid LiteLLM key + session and tags | 200 | 200  |
| A2 | Same, second call in the session | 200 | 200  |
| B1 | Gateway key, no LiteLLM key | 401 from LiteLLM | 401 401 auth_error |
| B2 | Gateway key + made-up LiteLLM key | 401 from LiteLLM | 401 401 token_not_found_in_db |
| B3 | Valid LiteLLM key, no gateway key | 401 from the gateway | 401 Unauthorized. Missing or invalid Entra ID token, or missing Data.All scope. |
| C2 | LiteLLM key with max_budget USD 0.005: keep calling (stopped after 5 successful calls) | refused by LiteLLM (budget exceeded) | 422 422 budget_exceeded (budget) |
| C1 | Gateway budget stop (not re-run: the first run made 40 calls with no stop) | 403 LlmCostQuotaExceeded | no stop (72 calls to tc22-litellm in the gateway logs, 0 with a cost; price_missing: ) |

LiteLLM spend log rows for this session (7):

| Status | Model | User | Key alias | Session ID | Tags | Tokens | USD |
|---|---|---|---|---|---|---|---|
| success | gpt-5-mini | dev-example-two | dev-example-two | tc22-20261219173032 | User-Agent: Mozilla; User-Agent: Mozilla/5.0 (Windows NT 10.0; Microsoft Windows 10.0.26300; en-US) PowerShell/7.6.11; x-session-id: tc22-20261219173032; x-client-engagement: tailspin; x-purpose: build; x-tool: codex | 284 | 0.000547 |
| success | gpt-5-mini | dev-example-two | dev-example-two | tc22-20261219173032 | User-Agent: Mozilla; User-Agent: Mozilla/5.0 (Windows NT 10.0; Microsoft Windows 10.0.26300; en-US) PowerShell/7.6.11; x-session-id: tc22-20261219173032; x-client-engagement: tailspin; x-purpose: build; x-tool: codex | 348 | 0.000675 |
| success | gpt-5-mini | dev-budget-test | dev-budget-test | tc22-20261219173032 | User-Agent: Mozilla; User-Agent: Mozilla/5.0 (Windows NT 10.0; Microsoft Windows 10.0.26300; en-US) PowerShell/7.6.11; x-session-id: tc22-20261219173032; x-client-engagement: tailspin; x-purpose: build; x-tool: codex | 647 | 0.001264 |
| success | gpt-5-mini | dev-budget-test | dev-budget-test | tc22-20261219173032 | User-Agent: Mozilla; User-Agent: Mozilla/5.0 (Windows NT 10.0; Microsoft Windows 10.0.26300; en-US) PowerShell/7.6.11; x-session-id: tc22-20261219173032; x-client-engagement: tailspin; x-purpose: build; x-tool: codex | 542 | 0.001054 |
| success | gpt-5-mini | dev-budget-test | dev-budget-test | tc22-20261219173032 | User-Agent: Mozilla; User-Agent: Mozilla/5.0 (Windows NT 10.0; Microsoft Windows 10.0.26300; en-US) PowerShell/7.6.11; x-session-id: tc22-20261219173032; x-client-engagement: tailspin; x-purpose: build; x-tool: codex | 563 | 0.001096 |
| success | gpt-5-mini | dev-budget-test | dev-budget-test | tc22-20261219173032 | User-Agent: Mozilla; User-Agent: Mozilla/5.0 (Windows NT 10.0; Microsoft Windows 10.0.26300; en-US) PowerShell/7.6.11; x-session-id: tc22-20261219173032; x-client-engagement: tailspin; x-purpose: build; x-tool: codex | 566 | 0.001102 |
| success | gpt-5-mini | dev-budget-test | dev-budget-test | tc22-20261219173032 | User-Agent: Mozilla; User-Agent: Mozilla/5.0 (Windows NT 10.0; Microsoft Windows 10.0.26300; en-US) PowerShell/7.6.11; x-session-id: tc22-20261219173032; x-client-engagement: tailspin; x-purpose: build; x-tool: codex | 571 | 0.001112 |

Gateway log rows (OTelLogs) for the `tc22-litellm` alias, last 24 hours:

| Alias | Calls | Calls with a cost | USD | price_missing |
|---|---|---|---|---|
| tc22-litellm | 72 | 0 | 0 |  |
<!-- results:end -->

## Stored prompts and answers (row 22, and rows 23 and 25 on streamed calls)

The gateway keeps the prompt of a streamed call but not its answer ([batch](evidence-batch.md)), and it keeps no
session ID or tags. This test checks whether LiteLLM, already behind the gateway in Acme's set-up, keeps both.

- **Setting.** LiteLLM's `store_prompts_in_spend_logs`, turned on with the environment variable
  `STORE_PROMPTS_IN_SPEND_LOGS=true` in `ca-tc22-litellm` only. LiteLLM then stores the request body (with the
  prompt) and the answer in each spend log row. By default it cuts any stored text over 2,048 characters, so the test
  raises that limit (`MAX_STRING_LENGTH_PROMPT_IN_DB`) to 1,000,000. Both are read from LiteLLM v1.114.2's source,
  `proxy/spend_tracking`; neither has been seen working yet.
- **Calls.** Three chat calls through the gateway to `tc22-litellm`, with Acme's header names `x-litellm-session-id`
  and `x-litellm-tags`: one not streamed, one streamed, and one streamed with a prompt over 2,048 characters and a
  long answer.
- **Pass.** Every call has a spend log row with the session ID, and the stored prompt and answer are the same length
  as what was sent and received, with nothing cut.
- **Run.** `./infra/test/tc22-litellm.ps1 -StoreTest -Plan`, then `./infra/test/tc22-litellm.ps1 -StoreTest`. It
  redeploys the TC-22 pieces, so LiteLLM restarts with an empty database and new keys, and it adds no budget
  override. Storing stays on until the next run without `-StoreTest`, or `-Cleanup`.

<!-- store:start -->
Run with -StoreTest on 20 Dec 2026 03:09 UTC in `aigw-nonprod`. LiteLLM setting `store_prompts_in_spend_logs` on, stored text limit raised to 1,000,000 characters. Session `tc22-store-20261219190818` sent in `x-litellm-session-id`; tags in `x-litellm-tags`. Spend log rows found for the session: 3 of 3.

| Id | Case | Status | Prompt sent / stored (characters) | Answer received / stored (characters) | Session ID stored | Cut by LiteLLM | Stored answer starts |
|---|---|---|---|---|---|---|---|
| S1 | Chat, not streamed, short prompt | 200 | 61 / 61 | 266 / 266 | yes | no | Code review catches bugs, security issues, and design proble |
| S2 | Chat, streamed, short prompt | 200 | 59 / 59 | 273 / 273 | yes | no | Unit tests matter because they catch bugs early and make it  |
| S3 | Chat, streamed, prompt over 2,048 characters, long answer | 200 | 2376 / 2376 | 2991 / 2991 | yes | no | The repeated guidance can be condensed to three clear, inter |
<!-- store:end -->

**Result, 20 Dec: passed.** All three calls, two of them streamed, have a spend log row with the session ID and
the full prompt and answer, the same length as what was sent and received, with nothing cut. Acme's LiteLLM needs the
same two settings: `STORE_PROMPTS_IN_SPEND_LOGS=true` and a raised `MAX_STRING_LENGTH_PROMPT_IN_DB`.

## Limits

- The developer's two keys aren't tied together. A developer holding someone else's LiteLLM key could send it with
  their own gateway key. Tying them needs the gateway to pass the caller's key ID to the backend (the request in
  TC-21).
- Anything inside the virtual network can call LiteLLM directly with a LiteLLM key, skipping the gateway budget.
  Production needs LiteLLM to check the gateway's header, or a network rule that allows only the gateway's subnet.
- LiteLLM's keys and spend log live in a Postgres sidecar with no disk: a restart loses them. Fine for a test only.
- One protocol, Chat Completions: non-streamed for A to C, streamed and non-streamed for S. Responses and Anthropic
  Messages through LiteLLM are not tested.
- TC-21 reached a public backend. This is the first test of a custom provider over the gateway's private backend
  subnet. If A1 never answers 200, check that first.

## Remove the test

`./infra/test/tc22-litellm.ps1 -Cleanup` removes every test piece and puts the gateway budget back as the main
deployment defines it. Run it before redeploying `infra/main.bicep`, because the main template's virtual network
removes the test subnet and the redeploy fails while the subnet is in use.
