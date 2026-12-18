# Demo 2: policy and cost controls

| File | What it shows |
|---|---|
| `policies/apply-policies.sh` | Token limits on `chat-demo-tpm` (500 TPM + 2,000/day per identity) and a per-developer $ budget on `chat-demo-budget` with a dev B override (tid+oid claims) |
| `policies/reset-demo-counters.sh` | New policy IDs between rehearsal and live run |
| `policies/production-per-developer-budget.json` | Gateway-scope per-developer monthly budget spec with overrides (lead, CI app, Copilot key), plus the Copilot alias policies |
| `../vscode-github-copilot/new-developer-key.sh` | GitHub Copilot: one runtime key per developer (`copilot-dev-a`, `copilot-dev-b`, `copilot-lead-c`) with a daily budget and a token limit on `gpt-6.1-sol` |
| `loadgen.py` | Triggers 429 + Retry-After and 403 LlmCostQuotaExceeded; `--scenario copilot-budget --key copilot-dev-b` does the same for a Copilot developer key |
| `seed_traffic.py` | Warm-up traffic so dashboards have data (run at T-1h): the support triage agent and workflows (Entra ID, gpt-5-mini) plus VS Code Copilot traffic on the three developer keys (gpt-6.1-sol) |
| `kql/*.kql` | Usage by caller/client/model, cost by team, chargeback per developer per day (Copilot next to agents), top sessions (SDK agents), throttled/blocked, preflight, Copilot usage by key |
| `workbook/` | Azure Monitor workbook generated from the same KQL (`deploy-workbook.sh`) |
| `apim-equivalent/` | APIM `llm-token-limit` / `llm-emit-token-metric` (bounded dimensions) + session ID to logs only |

Callers in the KQL are either an Entra object ID (agents, workflows) or `api-key:<key name>` (GitHub Copilot keys).
`infra/developers.csv` maps both to a developer and team. The `Client` column separates *GitHub Copilot (VS Code)*
from *Agents and workflows (Entra ID)*.

Run a query: `python shared/kql_runner.py demo2-policy-cost/kql/03-chargeback-per-developer-per-day.kql`
(add `--print` to paste it into Log Analytics).
