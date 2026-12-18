# Cost test plan for v3

Run these in a pilot environment before any developer moves. Each test names the requirement row it proves. Use a test team and test keys with small budgets, so a test costs cents.

Setup: deploy with `scripts/deploy.ps1`, run `scripts/check-pricing.py`, create a team `cost-tests` with `scripts/new-team.sh`, then mint test keys with `scripts/new-developer-key.sh`.

| ID | Proves | Steps | Pass when |
|-|-|-|-|
| CT-01 | Row 18, 21: hard stop, visible to the developer | Mint a key with budget 0.50. Use it from Claude Code, Codex and OpenCode until it stops. | Each agent shows LiteLLM's budget error, not a generic failure. `/key/info` shows spend at or just over 0.50. The `litellm-budget-hit` alert fires. |
| CT-02 | Row 18: rolling 30 days | Read `/key/info` for a new key. | `budget_reset_at` is 30 days after the key was minted, not the first of a month. |
| CT-03 | Row 5: images count against the same budget | Generate one image and one edit with a text-and-image key. | Key spend rises by LiteLLM's priced amount for each image. The media account shows the call in its metrics. |
| CT-04 | Row 19, gap 5.2: shared rate limits | Scale LiteLLM to 3 replicas. Mint a key with `rpm_limit` 10. Send 30 requests in one minute. Then block Redis (remove the private endpoint's DNS record) and send one more. | About 10 succeed and the rest get 429, whichever replica served them. With Redis gone, the call gets 503 (fail closed), not 200. |
| CT-05 | Row 20: team budget | Create a team with budget 1.00 and two keys with budget 5.00 each. Spend from both. | Both keys stop when the team reaches 1.00. |
| CT-06 | Row 11: allow-list | Mint a key with `models: gpt-5-mini`. Call a Claude model with it. | 401 from LiteLLM, and no spend row. |
| CT-07 | Rows 5, 6 and the bypass finding | Call image generation and rerank through LiteLLM. Then, from a LiteLLM replica's console, request a token for the LiteLLM identity and call the core Foundry account directly. | Image and rerank succeed with no key on the media account. The direct call to the core account fails (403 or no network path). If rerank fails with managed identity, record it: the fallback is a media-account key in Key Vault. |
| CT-08 | Row 18 backstop, row 21 | In the pilot, redeploy with `litellmMonthlyBackstopUsd=1`. Spend past 1 USD through LiteLLM. | The gateway returns 403 `LlmCostQuotaExceeded`; LiteLLM passes an error to the agent; the `gateway-cost-blocked` alert fires. Record exactly what each agent shows. Reset the backstop after. |
| CT-09 | Row 33: PTU first | Define an alias with two targets (priority 0 and 1). Drive the priority-0 deployment into 429 (lower its capacity). | Calls succeed through the priority-1 target, and the gateway logs show which target served each call. |
| CT-10 | Row 18 backstop | Spend through two different aliases with one key. | The gateway's cost counter for that key includes both (one counter per caller across the workspace). Carries over v2 TC-10. |
| CT-11 | Rows 1, 18: Claude through two hops | Use Claude Code through LiteLLM with extended thinking on and a long cached prompt. | 200 through both hops (LiteLLM sends `api-key`, which the gateway accepts). Thinking blocks and `cache_control` survive. LiteLLM's spend row has cache read and write tokens priced. |
| CT-12 | Q4: streaming accuracy | Run 100 streamed and 100 non-streamed calls with the same prompts. | LiteLLM spend and the gateway estimate agree within 5 % for both sets. Record the gap. |
| CT-13 | Row 26, gap 5.3: reconciliation | After two days of pilot traffic, run `reconcile.py reconcile`. Run `reconcile.py chargeback --month`. | No FLAG lines, or each FLAG explained. The CSV has one row per developer, team and model, and its total matches LiteLLM's UI. |
| CT-14 | Row 4: embeddings | Send embeddings through LiteLLM. | Spend row priced per input token; the gateway logs the call with a cost. |
| CT-15 | Developers cannot skip LiteLLM | From a laptop, call the gateway with the upstream key. | 403 from the IP filter. |
| CT-16 | Row 18: no free models | Run `check-pricing.py`. Add a model with an unknown name and run it again. | First run passes; second run fails and names the model. |
| CT-17 | Gap 5.2: Azure budgets | Lower `monthlyBudget` in the pilot to just above current spend. | Forecast and actual alerts reach the action group's email (Cost Management evaluates budgets about once a day). |
