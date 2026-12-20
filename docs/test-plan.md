# Test plan

What has to be proved in a real subscription, non-production first. These are the tests that turn "built" into "works". Each says what to do and what a pass looks like.

The tests marked **batch** run together with `infra/test/batch-tests.ps1` (`-Plan` first, then the run, then `-Cleanup`). It uses two test keys, `tcb-dev-a` and `tcb-dev-b`, so no real developer's key or budget is touched, and writes [evidence-batch.md](evidence-batch.md). First run 20 Dec; `-Rerun` repeats only what it left open (embeddings, streamed answers in the logs, failover, the blocked-call alert, retention).

| ID | Row | Test | Pass looks like |
|---|---|---|---|
| TC-01 | 32 | Call a model through the gateway with the Foundry account's keys off | 200, and no key anywhere in the path |
| TC-02 | 1 | Run Claude Code through `/default/models/anthropic` with a prompt that uses extended thinking, tool calls and prompt caching | Behaviour matches a direct Foundry call. Cache reads and thinking are metered |
| TC-03 | 2, 3 | Run Codex (Responses) and OpenCode (Chat Completions) the same way | Both complete with streaming and tools |
| TC-04 | 21 | Spend past the budget as one developer | 403 `LlmCostQuotaExceeded`. Other developers are unaffected. The error is readable in the agent. **Batch.** |
| TC-05 | 4 | Call each embedding alias, then check the spend query | 200 with vectors. Record whether embedding cost counts against the developer's budget. **Batch.** |
| TC-10 | 18 | Spend on **two aliases** with one developer key | One counter across both, because the budget is set at gateway scope (`set-gateway-policies.ps1`). The spend query shows both aliases against one budget. **Batch.** |
| TC-11 | 18 | Check the window | Confirm it is a calendar month, not 30 rolling days, and tell Acme. **Batch.** |
| TC-13 | 15, 26 | Run the spend query in RUNBOOK.md after calls from two developers in different teams | Spend per key, team and model, matching the calls. **Batch.** |
| TC-14 | 5.2 | Check the resource group budget, inherited tags and the two log alerts after a blocked call | Tags on every resource, the blocked-call alert fires, the budget shows actual spend. **Batch.** |
| TC-20 | 23, 25 | Send a client session header and tags through the gateway, then search every table | Done 19 Dec: not recorded anywhere, `SessionId` empty. [evidence-tc20.md](evidence-tc20.md). Streamed, Responses and Anthropic calls and `traceparent` still to check |
| TC-21 | 23, 25 | Send the same headers to an echo backend behind the gateway | Done 19 Dec: all four forwarded, the developer key is not. [evidence-tc21.md](evidence-tc21.md) |
| TC-22 | 23, 25, 26 | LiteLLM behind the gateway (`infra/test/tc22-litellm.ps1`): a developer LiteLLM key in `x-litellm-api-key`, a missing or made-up key, then spend past a tiny gateway budget (C1) and a tiny LiteLLM budget (C2) | Done 20 Dec: 200 with the developer, session and tags in LiteLLM's spend log; 401 for the bad keys; C1 no stop, because the gateway puts no cost on custom-provider calls; C2 422 `budget_exceeded` from LiteLLM after 5 calls. `-StoreTest` (row 22), passed 20 Dec: LiteLLM's spend log kept the full prompt, answer and session ID of 3 of 3 calls, 2 of them streamed, nothing cut. [evidence-tc22.md](evidence-tc22.md) |
| TC-25 | 23, 25 | Send Acme's own header names (`x-litellm-session-id`, `x-litellm-tags`) and a `traceparent`, streamed and not, on Chat Completions and Responses; then the same headers through LiteLLM behind the gateway | Gateway route: record whether any value lands in any table (TC-20 found none for `x-` headers). LiteLLM route: the session and tags in LiteLLM's spend log for streamed calls too. **Batch.** |
| TC-26 | 33 | An alias with a tiny primary deployment (capacity 1) and a backup of a different model (`gpt-5.4-nano`), with one failure rule on 429 (lab 29). First call the tiny deployment alone, then the failover alias | The tiny deployment alone answers 429; every failover call answers 200, and `x-ms-served-model` shows the backup answering. 20 Dec: first try inconclusive (backup was the same model). **Batch, re-run.** |
| TC-23 | 22 | With payload capture on, make streamed, non-streamed and failed calls on all three protocols | Every call has a full prompt and response, or the incomplete cases are listed. Record the table and the size cap. **Batch.** |
| TC-24 | 22 | Try to read a prompt body as someone who is not in the prompt reader role | Denied. If the same table also holds usage rows, record that the role cannot separate them |
| TC-30 | 30 | Send a prompt over the content safety threshold on OpenAI, Anthropic and Responses bodies | 400 on each, or the uncovered ones are listed |
| TC-31 | 31 | Put a fake secret in a model prompt and in an MCP tool call | Tool call is denied by the hook (lab 30). Model prompt: record whether anything stops it |
| TC-41 | 24 | Time the log query after a call | Record the delay between the call and the row being queryable, and compare it with how long Acme's CI gate waits. **Batch.** |
| TC-51 | 35 | Turn off public access to Foundry, then call through the gateway | Works from the gateway, fails from the internet. **Batch.** |
| TC-60 | Section 5 | Retention | Confirm the tables keep 2,556 days (seven years) total and the archive blocks deletes. **Batch.** |
| TC-70 | Calls | A model-call hook for Acme's prompt monitoring tool: `agentHooks` with `preModelCall` and `postModelCall` on an alias, on a model, and on a model with managed identity (70c, `-Only hook`), calling a stand-in decision service. If the gateway refuses, L70: a LiteLLM guardrail to the same stand-in (`tc22-litellm.ps1 -AsksTest`) | The stand-in sees each model call and its deny stops the call, or the gateway's refusal is recorded. **Asks test** ([evidence-asks.md](evidence-asks.md)) |
| TC-71 | Calls | Drop to a cheaper model when a budget runs out: a budget on gpt-5-mini, then gpt-5.4-nano, through an alias rule on 403 and through the model's fallback policy. The gateway couldn't, so L71: a LiteLLM model group with a budget on gpt-5-mini, then gpt-5.4-nano, as alias `tc22-stepdown` (`tc22-litellm.ps1 -AsksTest`) | The caller is moved to gpt-5.4-nano with no 403, or the 403 is recorded. **Asks test** |
| TC-72 | Calls | Cost per product: one key per product | Spend per product from the gateway logs matches the calls made. **Asks test** |
| TC-73 | A9 | MCP tool blocking: allow and block lists on a tool server | Only allowed tools are listed, and blocked tools are refused. **Asks test** |
| TC-74 | A9 | Per-user tool rights: AI Gateway Tools User on one MCP server only | That server answers with an Entra sign-in; another answers 403. **Asks test** |
| TC-75 | 11 | Model access by developer group: AI Gateway Models User on one alias only | That alias answers with an Entra sign-in; another answers 403. **Asks test** |
| TC-76 | 20 | Team budget: a cost limit counted for every caller of a team alias | One developer spends the team budget and the next developer's first call gets 403. **Asks test** |
| TC-77 | Section 5 | Copy the gateway tables into the write-once archive with a data export rule | The archive gets `am-otellogs` and `am-otelspans`. **Asks test** |
