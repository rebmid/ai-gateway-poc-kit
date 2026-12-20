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
./infra/test/batch-tests.ps1 -Collect   # optional: re-read the logs later and rewrite the results
./infra/test/batch-tests.ps1 -Cleanup   # removes the test pieces
```

- Two test keys, `tcb-dev-a` (team platform) and `tcb-dev-b` (team delivery). No real developer's key or budget is
  used or changed.
- `tcb-dev-a` gets a USD 0.02 budget override for the run. The script takes it off at the end, even if the run fails.
- The failover test adds a `gpt-5-mini` deployment with capacity 1 (billed per token, nothing while idle) and the alias
  `tcb-failover`. Both are removed by `-Cleanup`.
- Each call that matters carries a unique word in its prompt, so its rows can be found in the logs without relying on
  the key ID's format.
- The TC-51 call goes straight to Foundry from the machine running the script, with that person's Azure sign-in.
- Nothing written here contains a key, subscription ID, tenant ID, email or host name.

## Results

<!-- results:start -->
Not run yet.
<!-- results:end -->

## Limits

- Claude can't be deployed in this subscription, so the Anthropic Messages protocol is not covered in TC-23 or TC-25.
- The `x-litellm-tags` values are a guess (`engagement:…,purpose:…,tool:…`). Acme's document names the header but not
  the format of its values.
- TC-60 reads the archive's policy. It does not try to delete a blob, which needs a storage data role and a blob to
  delete.
- TC-24 (someone outside the prompt reader role can't read prompts) needs a second identity and is not here.
- One run, small calls, one region.
