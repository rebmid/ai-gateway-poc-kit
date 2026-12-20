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
Not run yet.
<!-- asks:end -->
