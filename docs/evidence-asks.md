# Evidence: the asks from Acme's calls, tried on the AI Gateway first

These are the items raised on Acme's calls, or listed in Acme's requirements, that the lab hadn't built yet. The
rule for each one: try it on the AI Gateway first and record what the gateway does, whether it accepts or refuses.
LiteLLM is a last resort, used only for an item the gateway fails in this lab.

| Test | Ask | Where it came from | How the gateway is tried |
|---|---|---|---|
| TC-70 | A hook on model calls, so Acme's prompt monitoring tool can inspect prompts | Two calls (Oct 27, Dec 16) | `agentHooks` with `preModelCall` and `postModelCall`, on an alias (70a) and on a model (70b). The schema lists both points and says hooks are "supported on models and tool servers". Microsoft's labs document only the tool-call points, and model-call hooks were described as on the roadmap on Dec 16, so a refusal is a likely and useful result |
| TC-71 | Drop to a cheaper model when a budget runs out | Oct 27 call | A budget on the gpt-5-mini model, then gpt-5.4-nano: through an alias failure rule on 403 (71a), and through the model's own `fallback` policy (71b). The documented way, lab 25, is manual: a budget on the expensive alias, and the developer switches |
| TC-72 | Cost per product | Oct 27 call | One gateway key per product, named in the key's display name, and spend per product from the gateway logs |
| TC-73 | MCP tool blocking (A9) | Requirements A9 | A tool server's `allowList` and `blockList` (lab 05) |
| TC-74 | Per-user tool rights (A9) | Requirements A9 | The runtime role AI Gateway Tools User on one MCP server only (lab 11), called with an Entra sign-in |
| TC-75 | Model access by developer group | Requirements row 11 | The runtime role AI Gateway Models User on one alias only (lab 11), granted to a test group, or to the tester if the tenant refuses to create a group |
| TC-76 | Team budgets | Requirements row 20 | A cost limit on a team alias with `counterKey: []`, one counter for every caller (lab 07) |
| TC-77 | Copy the gateway logs into the write-once archive | Requirements section 5 | A Log Analytics data export rule from the gateway tables to the archive account |

**The stand-in for Acme's prompt monitoring tool.** Acme's own tool isn't available to the lab, so a small decision
service plays its part: one Container App in the existing TC-22 environment, reachable only through the virtual
network, scaled to zero when idle. It follows the Agent Hooks contract from Microsoft's lab 30, answers allow, or
deny when the prompt carries a test marker, and logs which hook point called it. The gateway authenticates to it
with a secret header, so no Entra app registration is needed. As a control, the same stand-in is also put behind
lab 30's documented tool hook (TC-73): if the tool hook reaches it and the model hook doesn't, the gap is the model
hook, not the stand-in or the network.

**Test tool servers.** The MCP tests use Microsoft Learn's public MCP server, the one Microsoft's labs 04, 05 and 30
use. It is free and needs no deployment. Acme's own MCP servers would take its place.

Run it with `./infra/test/asks-tests.ps1 -Plan` (what-if only), then `./infra/test/asks-tests.ps1`. Remove the test
pieces with `-Cleanup`. The stand-in runs in the TC-22 environment, so run `-Cleanup` here before removing TC-22.

## Results

<!-- asks:start -->
Run on 20 Dec 2026 04:47 UTC in `aigw-nonprod`.

| Ask | What the gateway did | LiteLLM needed |
|---|---|---|
| Model-call hook for the prompt monitoring tool (TC-70) | Refused on an alias: agent hooks aren't allowed there. On a model the gateway refused only the key-style sign-in, which is "supported only on ToolServers", so the model hook is retried with managed identity (TC-70c, below). | Only if TC-70c is refused too |
| Tool hook on the same stand-in, the control (TC-73) | Works: the ordinary tool call was answered and the call carrying the block marker was refused, and only the stand-in knows the marker. Its log lines weren't read back in time. | No |
| Cheaper model when a budget runs out (TC-71) | Not automatic on the gateway: the caller gets the 403. The documented way (lab 25) is a budget on the expensive alias and the developer switches to the cheaper alias. | Only if the manual switch is not acceptable: LiteLLM deployment budgets on route 2 |
| Cost per product (TC-72) | Proven on the gateway. One key per product; spend per product from the gateway logs. | No |
| MCP tool blocking (TC-73) | Proven on the gateway. The allow list hid the tool not on it (calling it: "Unknown tool"). The blocked tool stays listed, and calling it is refused: "blocked by the gateway. Do not retry this tool." Microsoft described this behaviour on Dec 16: the block list refuses the call, the allow list hides. | No |
| Per-user tool rights (TC-74) | Proven on the gateway. AI Gateway Tools User on one MCP server; another server answers 403. | No |
| Model access by developer group (TC-75) | Proven on the gateway. AI Gateway Models User on one alias, granted to: a test Entra group with you as its member. API keys still reach every alias, so this needs Entra sign-in. | No |
| Team budget (TC-76) | Proven on the gateway. One budget shared by every caller of the team alias. | No |
| Copy logs into the write-once archive (TC-77) | Proven with Log Analytics. A data export rule writes the gateway tables to the archive. The gateway has no archive feature of its own. | No |

**Deploying each part.** A refused part is a result: the message is the gateway's own.

| Part | Result |
|---|---|
| base | accepted |
| archive | accepted |
| hook-alias | refused: DeploymentFailed, ValidationError: One or more fields contain incorrect values: / Policy type 'agentHooks' is not allowed on Alias. |
| hook-model | refused: DeploymentFailed, ValidationError: One or more fields contain incorrect values: / API-key Agent Hooks authorization is supported only on ToolServers. |
| step-alias | accepted |
| step-fallback | accepted |
| products | accepted |
| tools | accepted |
| access | accepted |
| team | accepted |

**Every case.**

| Test | Case | Expected | Result |
|---|---|---|---|
| TC-70a | deploy the hook on the alias | accepted | refused: DeploymentFailed, ValidationError: One or more fields contain incorrect values: / Policy type 'agentHooks' is not allowed on Alias. |
| TC-70b | deploy the hook on the model | accepted | refused: DeploymentFailed, ValidationError: One or more fields contain incorrect values: / API-key Agent Hooks authorization is supported only on ToolServers. |
| TC-73 | tools/list on the server with no lists | every tool | 200: learn_microsoft_docs_search, learn_microsoft_docs_fetch, learn_microsoft_code_sample_search |
| TC-73 | tools/list on the limited server (allow *_search, block *code_sample*) | search tools only | 200: learn_microsoft_docs_search, learn_microsoft_code_sample_search |
| TC-73 | call learn_microsoft_docs_search (allowed) | result returned | 200 result returned |
| TC-73 | call learn_microsoft_code_sample_search (blocked) | refused | 200 isError: Tool 'learn_microsoft_code_sample_search' is blocked by the gateway. Do not retry this tool. |
| TC-73 | call learn_microsoft_docs_fetch (not on the allow list) | refused | 400 -32602 Unknown tool. |
| TC-73 | tool hook control: ordinary tool call | result returned, the stand-in sees it | 200 result returned |
| TC-73 | tool hook control: call the stand-in denies | refused | 200 isError: Tool call blocked by a policy before execution |
| TC-73 control | what the stand-in saw for the ordinary call | pre and post points | nothing |
| TC-73 control | what the stand-in saw for the denied call | pre point, deny | nothing |
| TC-71a | tcb-dev-a calls tcf-step-alias until its budget on gpt-5-mini is spent | moves to gpt-5.4-nano with no 403 | 6 calls; first served by gpt-5-mini-2025-08-07; then 403: LLM cost quota is exceeded. Try again in 11 days, 18 hours, 56 minutes, and 49 seconds. |
| TC-71b | tcb-dev-b calls tcf-step-fallback until its budget on gpt-5-mini is spent | moves to gpt-5.4-nano with no 403 | 5 calls; first served by gpt-5-mini-2025-08-07; then 403: LLM cost quota is exceeded. Try again in 11 days, 18 hours, 56 minutes, and 36 seconds. |
| TC-76 | tcb-dev-a calls the team alias until the team budget is spent | 403 after a few calls | 11 calls, then 403 LLM cost quota is exceeded. Try again in 11 days, 18 hours, 56 minutes, and 14 seconds. |
| TC-76 | tcb-dev-b's first call to the team alias | 403: the budget is shared | 403 LLM cost quota is exceeded. Try again in 11 days, 18 hours, 56 minutes, and 14 seconds. |
| TC-76 | tcb-dev-b on gpt-5.4-nano (not the team alias) | 200 | 200 |
| TC-72 | tcf-prod-alpha calls gpt-5.4-nano | 3 answered | 3 answered |
| TC-72 | tcf-prod-beta calls gpt-5-mini | 2 answered | 2 answered |
| TC-75 | runtime roles you already hold on the whole gateway or workspace | none | none |
| TC-75 | create the Entra group aigw-lab-model-access with you as its member | created | created |
| TC-75 | AI Gateway Models User on tcf-access-a for the group | granted | granted |
| TC-74 | AI Gateway Tools User on tcf-tools-limited for the group | granted | granted |
| TC-75 | tcf-access-a with your sign-in (role granted) | 200 | 200 |
| TC-75 | tcf-access-b with your sign-in (no role) | 403 | 403 Access denied. You do not have permission to access the requested resource. Ask an administrator to grant the required Azure role. |
| TC-75 | tcf-access-b with the API key tcb-dev-a | shows whether keys follow the roles | 200 |
| TC-74 | tools/list on tcf-tools-limited with your sign-in (role granted) | search tools | 200: learn_microsoft_docs_search, learn_microsoft_code_sample_search |
| TC-74 | tools/list on tcf-tools-full with your sign-in (no role) | 403 | 403 initialize: { "statusCode": 403, "message": "Access denied. You do not have permission to access the requested resource. Ask an administrator to grant the required Azure role.", "activityId": "<id>" } |
| TC-72 | spend for product alpha (tcf-prod-alpha, gpt-5.4-nano) | 3 calls, cost above 0 | 3 calls, USD 0.000208 |
| TC-72 | spend for product beta (tcf-prod-beta, gpt-5-mini) | 2 calls, cost above 0 | 2 calls, USD 0.000547 |
| TC-77 | the archive account before the copy | protected append writes allowed | immutability policy Unlocked, 2555 days; protected append writes before the run: False; public network access , default action Deny, bypass AzureServices; shared key access False; the run allowed protected append writes |
| TC-77 | data export rule tcf-archive-copy | enabled, OTelLogs and OTelSpans | enabled True, tables OTelLogs, OTelSpans |
| TC-77 | containers the export wrote in the archive | am-otellogs, am-otelspans | am-otellogs, am-otelspans |

Reviewed by hand on 20 Dec: three summary lines above were corrected (tool blocking, the tool hook control, and the
model-call hook), because the run script judged them too strictly. The script now judges them this way. The rows of
every case are as the run wrote them.
<!-- asks:end -->

## Model-call hook with managed identity (TC-70c)

On 20 Dec the gateway refused the hook on an alias ("Policy type 'agentHooks' is not allowed on Alias"). On a model it
refused only the way the hook signed in ("API-key Agent Hooks authorization is supported only on ToolServers"), so the
model hook itself was still untried. TC-70c tries it on a model again, signed in with the gateway's managed identity as
in lab 30. Run with `./infra/test/asks-tests.ps1 -Only hook`.

<!-- asks-hook:start -->
Run on 20 Dec 2026 05:54 UTC in `aigw-nonprod`.

| Ask | What the gateway did | LiteLLM needed |
|---|---|---|
| Model-call hook, managed identity (TC-70c) | The gateway refused the model-call hook with managed identity too. See the deploy rows for its message. | Yes, last resort: a LiteLLM guardrail on route 2, until the gateway supports it |
| Tool hook on the same stand-in, the control (TC-73) | Works, shown by behaviour: the ordinary tool call returned and the marked one was refused ("blocked by a policy before execution"), which only the stand-in's deny causes. Its log lines were not read back in this run. | No |

**Deploying each part.** A refused part is a result: the message is the gateway's own.

| Part | Result |
|---|---|
| base | accepted |
| hook-model-mi | refused: DeploymentFailed, ValidationError: One or more fields contain incorrect values: / AI Gateway Agent Hooks authoring is not enabled for this service. |
| tools | accepted |

**Every case.**

| Test | Case | Expected | Result |
|---|---|---|---|
| TC-70c | deploy the hook on the model, managed identity | accepted | refused: DeploymentFailed, ValidationError: One or more fields contain incorrect values: / AI Gateway Agent Hooks authoring is not enabled for this service. |
| TC-73 | tool hook control: ordinary tool call | result returned, the stand-in sees it | 200 result returned |
| TC-73 | tool hook control: call the stand-in denies | refused | 200 isError: Tool call blocked by a policy before execution |
| TC-73 control | what the stand-in saw for the ordinary call | pre and post points | not in the log lines read back |
| TC-73 control | what the stand-in saw for the denied call | pre point, deny | not in the log lines read back |
| TC-70 | stand-in log lines read back for this run | some | 0 |
<!-- asks-hook:end -->

## LiteLLM fallbacks (L70, L71)

LiteLLM is the last resort, for the asks the gateway failed. Two did on 20 Dec: the cheaper model when a budget runs
out (TC-71, neither the alias failure rule nor the model's fallback policy moved the caller off the 403), and the hook
on model calls (TC-70, unless TC-70c above works). Both are tried on the LiteLLM that is already deployed behind the
gateway for TC-22, so nothing new is added beside it.

- **L70, hook on model calls.** A LiteLLM guardrail (`generic_guardrail_api`) sends each prompt before the call, and
  each answer after it, to the same stand-in the gateway test uses, and stops the call when the stand-in answers
  BLOCKED. If the stand-in can't be reached, the call is refused. Acme's prompt monitoring tool would take the
  stand-in's place. Only needed if TC-70c fails; the run does both tests together.
- **L71, cheaper model when a budget runs out.** A LiteLLM model group with two deployments: gpt-5-mini with a small
  budget (USD 0.003 by default) tried first, and gpt-5.4-nano. Once the budget is spent, LiteLLM's budget filter
  leaves only gpt-5.4-nano, so the same alias, `tc22-stepdown` on the gateway, keeps answering with no error.

Run with `./infra/test/tc22-litellm.ps1 -AsksTest -Plan` (what-if only), then `./infra/test/tc22-litellm.ps1
-AsksTest`. Run `./infra/test/asks-tests.ps1 -Only hook` first: it deploys the stand-in, and this run reads the
stand-in's address and secret from it. LiteLLM restarts with an empty database.

<!-- asks-litellm:start -->
Run with `tc22-litellm.ps1 -AsksTest` on 20 Dec 2026 16:35 UTC in `aigw-nonprod`. LiteLLM v1.114.2 behind the gateway's custom-provider route, guardrail `standin-monitor` (generic guardrail API, before and after each call, refuse if the stand-in can't be reached), step-down group with a USD 0.003 budget on gpt-5-mini.

| Test | Case | Expected | Got |
|---|---|---|---|
| L70 | Ordinary call on tc22-litellm | 200, answer has text | 200 , answer 132 characters |
| L70 | Call with the block marker TCF-BLOCK-ME | refused by the guardrail (400) | 400 400 invalid_request_error (guardrail) |
| L70 | Answer that carries the block marker (the prompt does not) | refused by the guardrail on the answer | 400 400 invalid_request_error (guardrail) |
| L70 | Stand-in log: the ordinary prompt checked before the call | one line, allow | 1 line(s), decision allow, auth key |
| L70 | Stand-in log: the marked prompt checked before the call | one line, deny | 1 line(s), decision deny, auth key |
| L70 | Stand-in log: the ordinary answer checked after the call | one line, allow | 1 line(s), decision allow |
| L70 | Stand-in log: the marked answer checked after the call | one line, deny | 1 line(s), decision deny |
| L70 | Where the stand-in log was read | lines from either source | container log: 7 stand-in lines; Log Analytics: 0 stand-in lines (last 6 hours) |
| L71 | tc22-stepdown until the gpt-5-mini budget is spent | served by gpt-5-mini, then gpt-5.4-nano, no error | 5 calls; first served by gpt-5-mini-2025-08-07; from call 5 served by gpt-5.4-nano-2026-03-17; no errors |
| L71 | Next call on the same alias | still gpt-5.4-nano | 200, served by gpt-5.4-nano-2026-03-17 |

- **Hook on model calls, LiteLLM fallback (L70):** Works on LiteLLM before the call. The stand-in saw each prompt and decided; the marked call was refused.
- **Check on the answer after the call, LiteLLM fallback (L70):** Works on LiteLLM. The stand-in saw the answers and decided; the answer carrying the marker was refused.
- **Cheaper model when the budget runs out, LiteLLM fallback (L71):** Works on LiteLLM. The alias moved from gpt-5-mini-2025-08-07 to gpt-5.4-nano-2026-03-17 with no error to the caller.
- The guardrail and the step-down group stay on ca-tc22-litellm until the next run without -AsksTest, or -Cleanup.
<!-- asks-litellm:end -->
