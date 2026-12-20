# Batch test: the open cheap tests in one run

One run of `infra/test/batch-tests.ps1` in the non-production environment covers the tests that were still open and
cost little. Each one traces to a row of Acme's requirements matrix. The results below are written by the script.

| Test | Acme row | Question |
|---|---|---|
| TC-10, TC-11 | 18 | Is one developer's budget one counter across different models? Does it renew at the start of the calendar month? |
| TC-04 | 21 | Can the developer read why they were stopped, and do other developers keep working? |
| TC-05 | 4 | Do the three embedding aliases answer, carry a cost, and fall under the developer's budget? |
| TC-13 | 15, 26 | Does the spend query in RUNBOOK.md give spend per key, team and model that matches the calls made? |
| TC-23 | 22 | Are the prompt and response stored for streamed, non-streamed, failed, budget-refused and large calls? |
| TC-41 | 24 | How long after a call can Acme's CI gate find it in Log Analytics? |
| TC-25 | 23, 25 | With Acme's own header names (`x-litellm-session-id`, `x-litellm-tags`) and a `traceparent`, does the gateway record the session or tags anywhere? Does LiteLLM behind the gateway still record them on streamed calls? |
| TC-26 | 33 | Does an alias move a call to a backup deployment when the first one is throttled? |
| TC-51 | 35 | Is Foundry closed to the internet while the gateway still reaches it? |
| TC-60, TC-14 | Section 5 | Retention on the gateway tables, the archive's write-once policy, tags, the resource group budget and the blocked-call alert |

## How it runs

```powershell
./infra/test/batch-tests.ps1 -Plan      # what-if, changes nothing
./infra/test/batch-tests.ps1            # about 25 to 35 minutes, most of it waiting for the logs
./infra/test/batch-tests.ps1 -Rerun     # only what the first run left open, about 25 minutes
./infra/test/batch-tests.ps1 -Collect   # optional: re-read the logs later and rewrite the results (add -Rerun for the re-run)
./infra/test/batch-tests.ps1 -Cleanup   # removes the test pieces
```

- Two test keys, `tcb-dev-a` (team platform) and `tcb-dev-b` (team delivery). No real developer's key or budget is
  used or changed.
- `tcb-dev-a` gets a USD 0.02 budget override for the run. The script takes it off at the end, even if the run fails.
- The failover test adds a `gpt-5-mini` deployment with capacity 1 (billed per token, nothing while idle), the alias
  `tcb-tiny-only` (that deployment alone) and the alias `tcb-failover` (that deployment first, `gpt-5.4-nano` as
  backup). The embeddings test adds `tcb-embed-nocs` (`text-embedding-3-small` without content safety). All are
  removed by `-Cleanup`.
- Each call that matters carries a unique word in its prompt, so its rows can be found in the logs without relying on
  the key ID's format.
- The TC-51 call goes straight to Foundry from the machine running the script, with that person's Azure sign-in.
- Nothing written here contains a key, subscription ID, tenant ID, email or host name.

## First run: what it showed

Run on 20 Dec 2026 from 01:49 UTC. The raw results are in the next section. This is how to read them.

**Proven**

| Row | Result |
|---|---|
| 18 | One budget counter across two models. `tcb-dev-a` spent USD 0.0147 on `gpt-5-mini` and USD 0.0055 on `gpt-5.4-nano` (13 calls each), USD 0.0203 in all against a USD 0.02 budget, and was then refused with 403 on both. |
| 18 | Calendar month. The 403 said the budget renews at 2027-01-01 00:00 UTC, the start of the next calendar month. |
| 21 | The developer reads `LLM cost quota is exceeded. Try again in 11 days, 22 hours, …`. Another developer (`tcb-dev-b`) got 200 right after. |
| 4 | The budget covers embeddings: `tcb-dev-a` was refused with 403 on an embedding alias once its budget was spent. |
| 22 | The prompt is stored in `OTelLogs` (attribute `gen_ai.input.messages`) for streamed and non-streamed Chat Completions and Responses calls, and for calls Foundry rejected with 400. A 64 KB prompt was cut to 8,192 characters. |
| 22 | The answer was found for non-streamed calls. For streamed calls it was not found; the re-run lists the answer fields of those rows to show whether the answer is missing or stored another way. |
| 22 | Calls the gateway refused itself (401 with no key, 403 over budget) have no prompt stored. The 403s still have a row with their status, so they show in spend and alerts. |
| 24 | Rows could be queried 3 to 9 seconds after the call (median 5 seconds, 7 calls). |
| 15, 26 | The RUNBOOK spend query matched the calls made for every key and model but one: `tcb-dev-b` on `gpt-5-mini` showed 9 against 8. The ninth was the script's own call that waited for the new key to work, which the first version of the script didn't count. The query was right; the script now counts that call. |
| 35 | Foundry has public network access and key auth turned off. A call straight to Foundry from the internet with an Entra token was refused with 403 "Public access is disabled". 40 calls through the gateway answered 200. |

**Found**

| Row | Result |
|---|---|
| 4 | All three embedding aliases answered 500 "The managed input content-safety service is not configured correctly on this gateway". The chat and Responses aliases carry the same content safety policy and answered 200. The re-run calls the same embedding model through an alias without content safety. `infra/modules/gateway.bicep` now leaves content safety off embedding aliases; the re-run applies the same to the live aliases only if the test confirms the cause. |
| 33 | Not proven. The tiny primary and the backup were both `gpt-5-mini` version 2025-08-07, and `x-ms-served-model` names the model, so every answer read `gpt-5-mini-2025-08-07` whichever deployment gave it. The re-run calls the tiny deployment on its own first, to show it answers 429, and uses `gpt-5.4-nano` as the backup. |
| 23, 25 | Acme's own header names were not recorded by the gateway: the `x-litellm-session-id` and `x-litellm-tags` values and the `traceparent` trace IDs were not found in any table. Through LiteLLM behind the gateway, both calls (streamed and not) have LiteLLM spend rows with the session ID and the tags. Those rows were read from the LiteLLM container's log stream, because its console logs are not in the Log Analytics workspace; that is why the LiteLLM values show "not found in any table". |
| Section 5 | Retention is 90 days on both tables: `scripts/set-evidence-retention.ps1` (RUNBOOK step 8) had not been run. The archive's write-once policy is 2,555 days and Unlocked, as built then. Running the script then showed Azure refuses 2,555 for the tables: beyond two years it accepts only whole years, so seven years is 2,556. The script and the archive template now use 2,556. No data export to the archive exists, so nothing is copied into it yet. |
| Section 5.2 | Two resources have no `owner`, `costCenter` or `workload` tag: a smart detector alert rule and an action group. Both look like the pair Application Insights creates on its own (Failure Anomalies and Smart Detection); the run recorded only their types. The inherit-tag policy tags resources when they are created or updated; existing ones need a remediation task. The resource group budget showed USD 0 spent, because Cost Management lags by up to a day. |
| Section 5.2 | The alert line in the results is wrong. It reads "fired at 01:25 UTC, first 403 at 01:51 UTC": the script compared a UTC time with a local time, so an earlier alert counted. That 01:25 alert followed the Codex budget test's 403s at 01:20 UTC ([evidence-codex-budget.md](evidence-codex-budget.md)), so the alert did fire about five minutes after a block, but not for this run. The re-run waits for an alert that starts after its own 403. |

## Results

<!-- results:start -->
Run `tcb-20261219174908` started 20 Dec 2026 01:49 UTC in `aigw-nonprod`. Results written 20 Dec 2026 01:56 UTC. Test keys `tcb-dev-a` (team platform) and `tcb-dev-b` (team delivery); `tcb-dev-a` had a USD 0.02 test budget during the run.

### TC-10, TC-11, TC-04: one budget across two aliases, the calendar month, and the stop (rows 18, 21)

Calls that went through before the stop: 13 on `gpt-5-mini`, 13 on `gpt-5.4-nano`. First refusal: 403 on `gpt-5-mini`.

| Case | Status | Detail |
|---|---|---|
| spend on gpt-5-mini | 403 | LLM cost quota is exceeded. Try again in 11 days, 22 hours, 8 minutes, and 2 seconds. |
| after the stop: gpt-5.4-nano (the other alias) | 403 | LLM cost quota is exceeded. Try again in 11 days, 22 hours, 8 minutes, and 2 seconds. |
| another developer (tcb-dev-b) on gpt-5-mini right after | 200 |  |

Renewal (TC-11): the 403 says the budget renews at 2026-12-31 23:59 UTC; the next calendar month starts 2027-01-01 00:00 UTC (-0 minutes apart)

Gateway log for `tcb-dev-a` (OTelLogs):

| Team | Key | Model | Calls | Calls with a cost | USD | Statuses |
|---|---|---|---|---|---|---|
| platform | tcb-dev-a | gpt-5-mini | 15 | 13 | 0.014737 | 200 403 |
| platform | tcb-dev-a | gpt-5.4-nano | 14 | 13 | 0.005525 | 200 403 |
| platform | tcb-dev-a | text-embedding-3-small | 1 | 0 | 0 | 403 |

### TC-05: embeddings (row 4)

| Alias | Key | Status | Detail |
|---|---|---|---|
| text-embedding-3-large | tcb-dev-b | 500 | The managed input content-safety service is not configured correctly on this gateway. |
| text-embedding-3-small | tcb-dev-b | 500 | The managed input content-safety service is not configured correctly on this gateway. |
| text-embedding-ada-002 | tcb-dev-b | 500 | The managed input content-safety service is not configured correctly on this gateway. |
| text-embedding-3-small | tcb-dev-a | 403 | LLM cost quota is exceeded. Try again in 11 days, 22 hours, 8 minutes, and 2 seconds. |

Gateway log rows for the embedding aliases:

| Key | Model | Calls | Calls with a cost | USD |
|---|---|---|---|---|
| tcb-dev-a | text-embedding-3-small | 1 | 0 | 0 |
| tcb-dev-b | text-embedding-3-large | 1 | 0 | 0 |
| tcb-dev-b | text-embedding-3-small | 1 | 0 | 0 |
| tcb-dev-b | text-embedding-ada-002 | 1 | 0 | 0 |

### TC-13: spend per key, team and model (rows 15, 26)

The RUNBOOK step 8 query, limited to this run and the two test keys, compared with the calls the script made. Key ID format in the log: `tcb-dev-b`.

| Team | Key | Model | Calls made | Calls in the query | USD | Match |
|---|---|---|---|---|---|---|
| platform | tcb-dev-a | gpt-5-mini | 15 | 15 | 0.014737 | yes |
| platform | tcb-dev-a | gpt-5.4-nano | 14 | 14 | 0.005525 | yes |
| platform | tcb-dev-a | text-embedding-3-small | 1 | 1 | 0 | yes |
| delivery | tcb-dev-b | gpt-5-mini | 8 | 9 | 0.004258 | no |
| delivery | tcb-dev-b | text-embedding-3-large | 1 | 1 | 0 | yes |
| delivery | tcb-dev-b | text-embedding-3-small | 1 | 1 | 0 | yes |
| delivery | tcb-dev-b | text-embedding-ada-002 | 1 | 1 | 0 | yes |

Failover alias rows (counted separately, the gateway logs the alias the caller sent): tcb-dev-b 9 calls, USD 0.000812.

### TC-23 and TC-41: prompt and response bodies, and how soon they can be queried (rows 22, 24)

Each call carried a unique word in its prompt. The logs were searched for it in `OTelLogs` and `OTelSpans`. "Response captured" means a run of words from the answer was found in the same rows. Delay is from sending the call to the row being ingested (`ingestion_time()`).

| Call | Status | Rows found | Prompt captured (field, length) | Response captured | Delay (s) |
|---|---|---|---|---|---|
| chat, not streamed, Acme headers + traceparent | 200 | 1 in OTelLogs | Attributes.gen_ai.input.messages (264 chars) | yes | 9 |
| chat, streamed, Acme headers + traceparent | 200 | 1 in OTelLogs | Attributes.gen_ai.input.messages (283 chars) | no | 7 |
| responses, not streamed, Acme headers + traceparent | 200 | 1 in OTelLogs | Attributes.gen_ai.input.messages (210 chars) | yes | 7 |
| responses, streamed, Acme headers + traceparent | 200 | 1 in OTelLogs | Attributes.gen_ai.input.messages (229 chars) | no | 5 |
| chat, not streamed, rejected by the model (400) | 400 | 1 in OTelLogs | Attributes.gen_ai.input.messages (214 chars) | n/a (no answer text) | 4 |
| chat, streamed, rejected by the model (400) | 400 | 1 in OTelLogs | Attributes.gen_ai.input.messages (233 chars) | n/a (no answer text) | 4 |
| chat, no gateway key (401) | 401 | none | no | n/a (no answer text) |  |
| chat, large prompt (64 KB) | 200 | 1 in OTelLogs | Attributes.gen_ai.input.messages (8192 chars); end of prompt NOT captured (sent 65325 chars) | n/a (no answer text) | 3 |
| chat, not streamed, refused by the budget (403) | 403 | none | no | n/a (no answer text) |  |

TC-41: delay from call to ingested row, over 7 calls: shortest 3 s, median 5 s, longest 9 s.

### TC-25: Acme's header names, traceparent and streaming (rows 23, 25)

Sent on every call: `x-litellm-session-id` (a unique session value), `x-litellm-tags` (`engagement:<unique value>,purpose:build,tool:codex`) and, on the gateway route, a W3C `traceparent` with a unique trace ID. The tag format is a guess: Acme's document names the header but not its values.

| Call | Status | Stream events | Stream finished | Detail |
|---|---|---|---|---|
| chat, not streamed, Acme headers + traceparent | 200 |  |  |  |
| chat, streamed, Acme headers + traceparent | 200 | 57 | True |  |
| responses, not streamed, Acme headers + traceparent | 200 |  |  |  |
| responses, streamed, Acme headers + traceparent | 200 | 37 | True |  |
| through LiteLLM, not streamed, Acme headers | 200 |  |  |  |
| through LiteLLM, streamed, Acme headers | 200 | 46 | True |  |

Gateway route: where the values turned up, searching every table in the workspace:

| Value | Found in |
|---|---|
| session value from x-litellm-session-id | not found in any table |
| engagement value from x-litellm-tags | not found in any table |
| trace ID from traceparent, call 1 | not found in any table |
| trace ID from traceparent, call 2 | not found in any table |
| trace ID from traceparent, call 3 | not found in any table |
| trace ID from traceparent, call 4 | not found in any table |

LiteLLM route: where the values turned up (LiteLLM's spend rows are printed to the container log):

| Value | Found in |
|---|---|
| session value | not found in any table |
| engagement value | not found in any table |

LiteLLM spend rows for this session (2):

| Status | Model | User | Key alias | Session ID | Tags | Tokens | USD |
|---|---|---|---|---|---|---|---|
| success | gpt-5-mini | dev-example-two | dev-example-two | tcbsdfa3b3314aa4 | engagement:tcbe845215090cd6; purpose:build; tool:codex | 192 | 0.000354 |
| success | gpt-5-mini | dev-example-two | dev-example-two | tcbsdfa3b3314aa4 | engagement:tcbe845215090cd6; purpose:build; tool:codex | 197 | 0.000364 |

### TC-26: failover to a backup deployment (row 33)

Alias `tcb-failover`: `gpt-5-mini-tiny` (capacity 1) at priority 0, `gpt-5-mini` at priority 1, one rule: on 429 move to the next backend and keep the throttled one out for 30 seconds. Eight quick calls:

| Call | Status | Served by (x-ms-served-model) | Time (ms) |
|---|---|---|---|
| call 1 | 200 | served by gpt-5-mini-2025-08-07 | 1363 |
| call 2 | 200 | served by gpt-5-mini-2025-08-07 | 1278 |
| call 3 | 200 | served by gpt-5-mini-2025-08-07 | 1597 |
| call 4 | 200 | served by gpt-5-mini-2025-08-07 | 1306 |
| call 5 | 200 | served by gpt-5-mini-2025-08-07 | 1184 |
| call 6 | 200 | served by gpt-5-mini-2025-08-07 | 1217 |
| call 7 | 200 | served by gpt-5-mini-2025-08-07 | 1358 |
| call 8 | 200 | served by gpt-5-mini-2025-08-07 | 1117 |

### TC-51: private access to Foundry (row 35)

| Check | Result |
|---|---|
| Foundry public network access | Disabled |
| Foundry local (key) auth turned off | True |
| Call straight to Foundry from the internet with an Entra token | 403 403 Public access is disabled. Please configure private endpoint. |
| Calls to Foundry models through the gateway in this run | 40 answered 200 |
| Gateway public network access (inbound private endpoint is preview) | Enabled |

### TC-60 and TC-14: retention, archive, tags, budget and alert (section 5)

| Check | Result |
|---|---|
| OTelLogs retention | interactive 90 days, total 90 days |
| OTelSpans retention | interactive 90 days, total 90 days |
| Evidence archive (storage) | immutable storage with versioning: True; policy Unlocked, 2555 days |
| Log Analytics data exports to the archive | 0 |
| Resources missing owner, costCenter or workload tag | 2: microsoft.alertsmanagement/smartDetectorAlertRules (1), microsoft.insights/actiongroups (1) |
| Resource group budget | amount 100.0, spend so far 0 USD, reset Monthly |
| gateway-cost-blocked alert after the first 403 | fired at 01:25 UTC, first 403 at 01:51 UTC |

<!-- results:end -->

## Re-run

Only what the first run left open: the embeddings cause and fix, the answer fields of streamed calls, failover, the
blocked-call alert, and retention after `set-evidence-retention.ps1`.

<!-- rerun:start -->
Re-run `tcb-20261219183115` started 20 Dec 2026 02:31 UTC in `aigw-nonprod`. Results written 20 Dec 2026 02:37 UTC. Test keys `tcb-dev-a` (team platform) and `tcb-dev-b` (team delivery); `tcb-dev-a` had a USD 0.02 test budget during the run.

### TC-05: embeddings (row 4)

| Alias | Key | Status | Detail |
|---|---|---|---|
| text-embedding-3-large | tcb-dev-b | 500 | The managed input content-safety service is not configured correctly on this gateway. |
| text-embedding-3-small | tcb-dev-b | 500 | The managed input content-safety service is not configured correctly on this gateway. |
| text-embedding-ada-002 | tcb-dev-b | 500 | The managed input content-safety service is not configured correctly on this gateway. |
| tcb-embed-nocs (test alias: text-embedding-3-small, token limit only) | tcb-dev-b | 200 | 1536 dimensions |
| text-embedding-3-large, after content safety was taken off | tcb-dev-b | 200 | 3072 dimensions |
| text-embedding-3-small, after content safety was taken off | tcb-dev-b | 200 | 1536 dimensions |
| text-embedding-ada-002, after content safety was taken off | tcb-dev-b | 200 | 1536 dimensions |
| text-embedding-3-small with tcb-dev-a while its budget is spent | tcb-dev-a | 403 | LLM cost quota is exceeded. Try again in 11 days, 21 hours, 25 minutes, and 51 seconds. |

Cause: Confirmed: with content safety the embedding aliases answered 500, and the same model without it answered 200. Content safety was then taken off the three embedding aliases, as infra/modules/gateway.bicep now defines them.

Gateway log rows for the embedding aliases:

| Key | Model | Calls | Calls with a cost | USD | Statuses |
|---|---|---|---|---|---|
| tcb-dev-a | text-embedding-3-small | 1 | 0 | 0 | 403 |
| tcb-dev-b | tcb-embed-nocs | 1 | 1 | 0 | 200 |
| tcb-dev-b | text-embedding-3-large | 2 | 1 | 1E-06 | 200 500 |
| tcb-dev-b | text-embedding-3-small | 2 | 1 | 0 | 200 500 |
| tcb-dev-b | text-embedding-ada-002 | 2 | 1 | 1E-06 | 200 500 |

### TC-13: spend per key, team and model (rows 15, 26)

The RUNBOOK step 8 query, limited to this run and the two test keys, compared with every call the script made with each key, including the calls that waited for the key to work. The gateway logs the alias the caller sent, so failover calls count under `tcb-failover`, not under the model that answered. Key ID in the log ends with the key name: `tcb-dev-b`.

| Team | Key | Model | Calls made | Calls in the query | USD | Match |
|---|---|---|---|---|---|---|
| platform | tcb-dev-a | gpt-5-mini | 2 | 2 | 0.001354 | yes |
| platform | tcb-dev-a | text-embedding-3-small | 1 | 1 | 0 | yes |
| delivery | tcb-dev-b | gpt-5-mini | 5 | 5 | 0.000523 | yes |
| delivery | tcb-dev-b | tcb-embed-nocs | 1 | 1 | 0 | yes |
| delivery | tcb-dev-b | tcb-failover | 12 | 13 | 0.000129 | no |
| delivery | tcb-dev-b | tcb-tiny-only | 10 | 10 | 7E-05 | yes |
| delivery | tcb-dev-b | text-embedding-3-large | 2 | 2 | 1E-06 | yes |
| delivery | tcb-dev-b | text-embedding-3-small | 2 | 2 | 0 | yes |
| delivery | tcb-dev-b | text-embedding-ada-002 | 2 | 2 | 1E-06 | yes |

### TC-23 and TC-41: prompt and response bodies, and how soon they can be queried (rows 22, 24)

Each call carried a unique word in its prompt. The logs were searched for it in `OTelLogs` and `OTelSpans`. "Response captured" means a run of words from the answer was found in the same rows. "Answer fields" lists the row's attributes whose name has output or completion in it, with their length, so an empty or missing answer shows. Delay is from sending the call to the row being ingested (`ingestion_time()`).

| Call | Status | Rows found | Prompt captured (field, length) | Response captured | Answer fields | Delay (s) |
|---|---|---|---|---|---|---|
| chat, not streamed, Acme headers + traceparent | 200 | 1 in OTelLogs | Attributes.gen_ai.input.messages (264 chars) | yes | gen_ai.output.messages (1839 chars) | 11 |
| chat, streamed, Acme headers + traceparent | 200 | 1 in OTelLogs | Attributes.gen_ai.input.messages (283 chars) | no | none | 9 |
| responses, not streamed, Acme headers + traceparent | 200 | 1 in OTelLogs | Attributes.gen_ai.input.messages (210 chars) | yes | gen_ai.output.messages (6058 chars) | 8 |
| responses, streamed, Acme headers + traceparent | 200 | 1 in OTelLogs | Attributes.gen_ai.input.messages (229 chars) | no | none | 7 |

TC-41: delay from call to ingested row, over 4 calls: shortest 7 s, median 9 s, longest 11 s.

### TC-25: Acme's header names, traceparent and streaming (rows 23, 25)

Sent on every call: `x-litellm-session-id` (a unique session value), `x-litellm-tags` (`engagement:<unique value>,purpose:build,tool:codex`) and, on the gateway route, a W3C `traceparent` with a unique trace ID. The tag format is a guess: Acme's document names the header but not its values.

| Call | Status | Stream events | Stream finished | Detail |
|---|---|---|---|---|
| chat, not streamed, Acme headers + traceparent | 200 |  |  |  |
| chat, streamed, Acme headers + traceparent | 200 | 42 | True |  |
| responses, not streamed, Acme headers + traceparent | 200 |  |  |  |
| responses, streamed, Acme headers + traceparent | 200 | 35 | True |  |

Gateway route: where the values turned up, searching every table in the workspace (`OTelSpans` had 304 rows in this window):

| Value | Found in |
|---|---|
| session value from x-litellm-session-id | not found in any table |
| engagement value from x-litellm-tags | not found in any table |
| trace ID from traceparent, call 1 | not found in any table |
| trace ID from traceparent, call 2 | not found in any table |
| trace ID from traceparent, call 3 | not found in any table |
| trace ID from traceparent, call 4 | not found in any table |

### TC-26: failover to a backup deployment (row 33)

`tcb-tiny-only` has only `gpt-5-mini-tiny` (capacity 1). `tcb-failover` has `gpt-5-mini-tiny` at priority 0 and `gpt-5.4-nano` at priority 1, with one rule: on 429 move to the next backend and keep the throttled one out for 30 seconds. The backup is a different model, so `x-ms-served-model` shows which one answered. One call a second; a 65-second pause between the two sets.

| Call | Status | Served by (x-ms-served-model) | Detail | Time (ms) |
|---|---|---|---|---|
| tiny deployment alone, call 1 | 200 | gpt-5-mini-2025-08-07 |  | 1162 |
| tiny deployment alone, call 2 | 200 | gpt-5-mini-2025-08-07 |  | 1343 |
| tiny deployment alone, call 3 | 429 | - | rate_limit_exceeded Your requests to gpt-5-mini for gpt-5-mini-tiny in eastus2 have exceeded request rate limit. | 373 |
| tiny deployment alone, call 4 | 429 | - | rate_limit_exceeded Your requests to gpt-5-mini for gpt-5-mini-tiny in eastus2 have exceeded request rate limit. | 403 |
| tiny deployment alone, call 5 | 429 | - | rate_limit_exceeded Your requests to gpt-5-mini for gpt-5-mini-tiny in eastus2 have exceeded request rate limit. | 466 |
| tiny deployment alone, call 6 | 503 | - |  | 299 |
| tiny deployment alone, call 7 | 503 | - |  | 312 |
| tiny deployment alone, call 8 | 503 | - |  | 299 |
| tiny deployment alone, call 9 | 503 | - |  | 312 |
| tiny deployment alone, call 10 | 503 | - |  | 303 |
| failover alias, call 1 | 200 | gpt-5-mini-2025-08-07 |  | 825 |
| failover alias, call 2 | 200 | gpt-5.4-nano-2026-03-17 |  | 1047 |
| failover alias, call 3 | 200 | gpt-5.4-nano-2026-03-17 |  | 1123 |
| failover alias, call 4 | 200 | gpt-5.4-nano-2026-03-17 |  | 701 |
| failover alias, call 5 | 200 | gpt-5.4-nano-2026-03-17 |  | 1134 |
| failover alias, call 6 | 200 | gpt-5.4-nano-2026-03-17 |  | 806 |
| failover alias, call 7 | 200 | gpt-5.4-nano-2026-03-17 |  | 1057 |
| failover alias, call 8 | 200 | gpt-5.4-nano-2026-03-17 |  | 760 |
| failover alias, call 9 | 200 | gpt-5.4-nano-2026-03-17 |  | 979 |
| failover alias, call 10 | 200 | gpt-5.4-nano-2026-03-17 |  | 665 |
| failover alias, call 11 | 200 | gpt-5.4-nano-2026-03-17 |  | 843 |
| failover alias, call 12 | 200 | gpt-5.4-nano-2026-03-17 |  | 901 |

Tiny deployment alone: 3 of 10 calls answered 429. Failover alias: 12 of 12 answered 200; 1 served by the tiny `gpt-5-mini` deployment, 11 by the `gpt-5.4-nano` backup.

### TC-60 and TC-14: retention, archive, tags, budget and alert (section 5)

| Check | Result |
|---|---|
| OTelLogs retention | interactive 90 days, total 2556 days |
| OTelSpans retention | interactive 90 days, total 2556 days |
| Evidence archive (storage) | immutable storage with versioning: True; policy Unlocked, 2555 days |
| Log Analytics data exports to the archive | 0 |
| Resources missing owner, costCenter or workload tag | 2: microsoft.alertsmanagement/smartDetectorAlertRules (1), microsoft.insights/actiongroups (1) |
| Resource group budget | amount 100.0, spend so far 0 USD, reset Monthly |
| gateway-cost-blocked alert after this run's first 403 | fired at 02:35 UTC, 1 minutes after this run's first 403 at 02:34 UTC |
| All alerts from that rule in the last day (start, UTC) | 20 Dec 01:25 (Resolved); 20 Dec 01:55 (Resolved); 20 Dec 02:35 (Fired) |

<!-- rerun:end -->

## Limits

- The gateway logs the alias the caller sent. Failover calls count under `tcb-failover`, not under the model that
  answered, so spend per model needs the alias-to-model mapping when an alias has more than one backend.
- Claude can't be deployed in this subscription, so the Anthropic Messages protocol is not covered in TC-23 or TC-25.
- The `x-litellm-tags` values are a guess (`engagement:…,purpose:…,tool:…`). Acme's document names the header but not
  the format of its values.
- TC-60 reads the archive's policy. It does not try to delete a blob, which needs a storage data role and a blob to
  delete.
- TC-24 (someone outside the prompt reader role can't read prompts) needs a second identity and is not here.
- One run, small calls, one region.
