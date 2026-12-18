# v3: LiteLLM in front, Azure AI Gateway as the only path to Foundry

> **Not the shape Acme asked for.** Acme wants a Microsoft gateway at the edge with LiteLLM behind it as an interim (requirements section 5.8 and question 2). This folder does the reverse. See the note at the top of [docs/COST-COVERAGE.md](docs/COST-COVERAGE.md).

This is the architecture recommended by the gap analysis. Acme keeps LiteLLM where its 26 developers connect, so Claude Code, Codex and OpenCode, the session ID header, the tags and the USD 200 per rolling 30 days all stay as they are. Behind LiteLLM, Azure AI Gateway becomes the only way to reach the text models, Foundry loses its keys and its public endpoint, and Azure gets the budgets, tags and alerts it does not have today.

- **Architecture and diagrams:** [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)
- **Every cost requirement and what meets it:** [docs/COST-COVERAGE.md](docs/COST-COVERAGE.md)
- **Tests to run before developers move:** [docs/COST-TEST-PLAN.md](docs/COST-TEST-PLAN.md)

## Layout

| Path | What it is |
|-|-|
| `infra/main.bicep` | Subscription-scope entry point: resource group, budgets, and the modules below |
| `infra/foundation.bicep` | VNet, NAT, private DNS, Log Analytics, App Insights, Foundry core and media accounts, evidence storage |
| `infra/gateway.bicep` | AI Gateway, models, PTU-first aliases, the cost backstop, the IP filter, the LiteLLM key |
| `infra/litellm.bicep` | LiteLLM on Container Apps with PostgreSQL, Azure Managed Redis, Key Vault and a managed identity |
| `infra/finops.bicep` | Action group, tag inheritance policies, cost log alerts |
| `infra/modules/cognitive-role.bicep` | Foundry User role for one identity on one account |
| `infra/main.sample.parameters.json` | Non-secret parameters to copy and fill in |
| `litellm/config.yaml` | LiteLLM model list, budgets, Redis and Langfuse settings, mounted into the container |
| `scripts/deploy.ps1` | Generates secrets, deploys, imports Claude, connects telemetry |
| `scripts/import-claude.ps1` | Publishes Claude deployments with the same policies as the Bicep aliases |
| `scripts/new-team.sh`, `scripts/new-developer-key.sh` | Mint teams and keys with every budget field set explicitly |
| `scripts/set-all-budgets.sh` | Re-applies a changed budget to every existing key |
| `scripts/check-pricing.py` | Fails if any model has no price |
| `scripts/reconcile.py` | Daily LiteLLM vs gateway vs Cost Management check, and the monthly chargeback CSV |

## Deploy

Prerequisites: Azure CLI with the `aigateway` extension 1.0.0b30 or later, PowerShell 7, Owner on the subscription (the deployment assigns roles and policies), and a LiteLLM image pinned by digest.

```powershell
cd v3/scripts
./deploy.ps1 -EnvironmentName acme-pilot -Location swedencentral `
  -LitellmImage ghcr.io/berriai/litellm-database@sha256:<digest> -LitellmVersion <version> `
  -CostAlertEmails finops@acme.example `
  -ParametersFile ../infra/main.sample.parameters.json `
  -ClaudeFoundryResourceGroup <rg> -ClaudeFoundryAccount <account> `
  -ClaudeDeployments claude-opus-5-5,claude-sonnet-5-5,claude-haiku-5-5
```

Then:

```bash
export LITELLM_URL=<litellmUrl output>
LITELLM_MASTER_KEY=$(az keyvault secret show --vault-name <kv> -n litellm-master-key --query value -o tsv) \
  python3 check-pricing.py
./new-team.sh <kv> platform 2000
./new-developer-key.sh <kv> dev1@acme.example <team_id>
```

## Cutover notes

- **The Claude account.** `import-claude.ps1` points the gateway at the account that already has Acme's Claude deployments, and gives the gateway's identity a role on it. The key-bypass finding is closed only once local auth is turned off on that account too, after LiteLLM's direct Claude entries are removed.
- **Existing virtual keys.** Keys, teams and spend history move with LiteLLM's database (keys are stored hashed). If you move the database, set `LITELLM_SALT_KEY` to the current salt key before the first `deploy.ps1`, because LiteLLM encrypts stored credentials with it.
- **Agent settings do not change.** Developers keep LiteLLM's URL and their own key. Only the platform team sees the new upstream.

## What is not proved yet

The design rests on six behaviours that need the pilot to confirm (listed at the end of [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)). The Bicep compiles against the published AVM modules and the 2026-11-01 AI Gateway schema; it has not been deployed from this repository yet.
