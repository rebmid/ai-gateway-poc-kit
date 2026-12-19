# v4 architecture: AI Gateway at the edge, LiteLLM behind it

```mermaid
flowchart TB
  Devs["Developers (26)<br/>Claude Code, Codex, OpenCode"]
  Apps["Entra apps and agents"]
  AIGW["Azure AI Gateway (edge)<br/>key per developer<br/>USD 200 per calendar month<br/>token and request limits, IP filter"]
  subgraph VNet["Acme virtual network"]
    LL["LiteLLM, internal only<br/>session ID, Langfuse, system message<br/>image and rerank keys, own budget"]
    FC["Foundry core<br/>text, Claude, embeddings<br/>no keys, private"]
    FM["Foundry media<br/>images, rerank<br/>no keys, private"]
    JOB["Budget sync job, every 15 min<br/>one cap across gateway and LiteLLM<br/>team stop, premium models, warnings"]
    OTC["OpenTelemetry collector<br/>Claude Code session telemetry"]
  end
  AZ["Azure cost layer<br/>RG budgets on actual and forecast<br/>cost tags, spend alerts, team spend report"]

  Devs -- "gateway key: chat, Responses, Messages, embeddings" --> AIGW
  Apps -- "Entra token" --> AIGW
  AIGW -- "routeVia=litellm: one LiteLLM key" --> LL
  AIGW -. "routeVia=foundry: managed identity" .-> FC
  LL -- "managed identity" --> FC
  Devs -- "private network: images and rerank only" --> LL
  LL -- "managed identity" --> FM
  AIGW -- "OpenTelemetry: cost per key" --> AZ
  JOB -- "overrides, key state, alias conditions" --> AIGW
  JOB -- "key budgets, block" --> LL
  Devs -- "Claude Code OTLP, private network" --> OTC
  OTC --> AZ
```

| File | What it deploys |
|-|-|
| `infra/main.bicep` | Resource group, two Azure budgets, and the modules below |
| `../v3/infra/foundation.bicep` | VNet, NAT, private DNS, Log Analytics, App Insights, Foundry core and media, evidence storage (shared with v3) |
| `infra/litellm-behind.bicep` | LiteLLM on an internal Container Apps environment with private DNS, PostgreSQL, Managed Redis, Key Vault, managed identity |
| `infra/gateway-edge.bicep` | AI Gateway, LiteLLM or Foundry as backend, developer keys, alias policies |
| `../v3/infra/finops.bicep` | Action group, tag policies, spend alerts (shared with v3) |
| `litellm/config.yaml` | LiteLLM models (managed identity to Foundry), Langfuse, image and rerank key defaults |
| `scripts/deploy.ps1` | Generates secrets, deploys, registers the gateway's key in LiteLLM, connects telemetry |
| `scripts/new-developer.ps1` | Stores a developer's gateway key in Key Vault and mints their image and rerank key |
| `scripts/team-spend.py` | Month-to-date spend per team against team budgets (a report; the budget sync does the stop) |
| `infra/ops-behind.bicep` | Budget sync Container Apps job and its identity and roles, the budget warning alert, the Claude Code OpenTelemetry collector |
| `scripts/budget_sync.py` | What the job runs: one cap across gateway and LiteLLM, team hard stop, 80 percent lines, premium-model condition |
| `client/` | Claude Code managed settings (gateway URL, telemetry) and organization CLAUDE.md |
