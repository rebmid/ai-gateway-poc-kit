# Test plan: what has to be proved in a real subscription

Nothing in v2 has been deployed. These are the tests that turn "built" into "works". Each says what to do and what a pass looks like.

| ID | Row | Test | Pass looks like |
|---|---|---|---|
| TC-01 | 32 | Call a model through the gateway with the Foundry account's keys off | 200, and no key anywhere in the path |
| TC-02 | 1 | Run Claude Code through `/default/models/anthropic` with a prompt that uses extended thinking, tool calls and prompt caching | Behaviour matches a direct Foundry call. Cache reads and thinking are metered |
| TC-03 | 2, 3 | Run Codex (Responses) and OpenCode (Chat Completions) the same way | Both complete with streaming and tools |
| TC-04 | 21 | Spend past the budget as one developer | 403 `LlmCostQuotaExceeded`. Other developers are unaffected. The error is readable in the agent |
| TC-10 | 18 | Spend on **two aliases** with one developer key | One counter across both. If it is two counters, the budget is per alias and the design changes |
| TC-11 | 18 | Check the window | Confirm it is a calendar month, not 30 rolling days, and tell the customer |
| TC-12 | 20 | Pooled team budget with a shared per-team alias | Members share one counter, or the gap is recorded |
| TC-20 | 23 | Send a client session header and a `traceparent` on all three protocols | Find out whether either is recorded, on streamed and failed calls too |
| TC-21 | 22 | With payload capture on, make streamed, non-streamed and failed calls on all three protocols | Every call has a full prompt and response, or the incomplete cases are listed. Record the table and the size cap |
| TC-22 | 22 | Try to read a prompt body as someone who is not in the prompt reader role | Denied. If the same table also holds usage rows, record that the role cannot separate them |
| TC-30 | 30 | Send a prompt over the content safety threshold on OpenAI, Anthropic and Responses bodies | 400 on each, or the uncovered ones are listed |
| TC-31 | 31 | Put a fake secret in a model prompt and in an MCP tool call | Tool call is denied by the hook (lab 30). Model prompt: record whether anything stops it |
| TC-40 | 24 | Run the gate on a pull request with one commit missing a trailer, one with an unapproved model, and one clean | Fails, fails, passes. Also stop the log query and confirm the job fails |
| TC-41 | 24 | Time the log query after a call | Record the delay between the call and the row being queryable. Compare with the PR wait (300 seconds in the workflow) |
| TC-50 | 33 | Add a second account in a second region behind one alias, throttle the first | Requests move to the second with no client change |
| TC-51 | 35 | Turn off public access to Foundry, then call through the gateway | Works from the gateway, fails from the internet |
| TC-52 | 35 | Inbound private endpoint (needs subscription access) | Works from the network, public access returns 403 |
| TC-60 | Section 5 | Retention | Confirm the table keeps 2,555 days total and the archive blocks deletes |
