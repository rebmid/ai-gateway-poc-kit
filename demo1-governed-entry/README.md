# Demo 1: one governed entry point

Agents and AI workflows call Foundry models through **one endpoint** with **Microsoft Entra ID**, so no key
appears anywhere. They pick models by **alias**, so a model swap needs no code change.

| File | What it shows |
|---|---|
| `agent.py` | Tool-calling support agent (ticket, KB, entitlement tools) through `/default/models/openai/v1`, keyless |
| `agent_maf.py` | Same agent with Microsoft Agent Framework (optional; `requirements-optional.txt`) |
| `workflow.py` | Summarize → classify → draft reply; prints alias sent vs model served for each step |
| `alias_swap.sh` | `swap`, `restore` or `canary` on the `chat` alias with no client change |
| `negative_test.py` | 401 (no credential), 403 (no role), 403 (role on other aliases only), 200 |
| `curl_smoke.sh` | The same story in two curl calls (fallback) |
| `data/` | Sample support tickets (Oracle EBS, SAP ECC, Oracle DB), KB articles, entitlements (fictional) |

The presenter script is in `../RUNBOOK.md` (Demo 1).
