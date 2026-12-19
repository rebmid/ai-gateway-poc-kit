# v4: Azure AI Gateway at the edge, LiteLLM behind it

This is the shape Acme described: a Microsoft gateway at the edge ("That is why Acme wants APIM at the edge", requirements section 5.8), with LiteLLM behind it as an interim (question 2). Developers connect to Azure AI Gateway with their own key, and the gateway enforces their dollar budget. LiteLLM moves inside the VNet, where it keeps the session ID, Langfuse and the system message, and it still serves images and rerank, which the gateway cannot route.

- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md): diagram and files
- [docs/GAPS.md](docs/GAPS.md): what this shape does not cover (read this before presenting it)
- [docs/EDGE-TEST-PLAN.md](docs/EDGE-TEST-PLAN.md): the tests that decide whether LiteLLM can stay in the text path
- [client/](client/README.md): Claude Code managed settings and organization CLAUDE.md (telemetry for provenance, the system message)

Controls added on 19 December 2026 to close gaps (docs/GAPS.md, "How to close each gap"):

| Control | Where | Gap |
|-|-|-|
| Premium models only for premium-tier keys (alias backend condition on the key name) | `infra/gateway-edge.bicep`, re-applied by the budget sync | G5 |
| Optional daily cap beside the monthly one | `developerDailyUsd` | G1 |
| Budget sync job every 15 minutes: one cap across gateway and LiteLLM, team hard stop, 80 percent lines | `infra/ops-behind.bicep`, `scripts/budget_sync.py` | G2, G6, G7 |
| Alert to the platform team on 80 percent, over-cap, team stop or a failed sync | `infra/ops-behind.bicep` | G7 |
| OpenTelemetry collector for Claude Code's own telemetry, plus the client pack | `infra/ops-behind.bicep`, `client/` | G11, G14 |
| LiteLLM image must be pinned by digest and pass cosign verification | `scripts/deploy.ps1` | G12 |

## Deploy

1. Copy `infra/main.sample.parameters.json`, fill in Acme's egress ranges and one entry per developer in `developers`.
2. From a machine on Acme's private network (LiteLLM is internal):

```powershell
cd v4/scripts
./deploy.ps1 -EnvironmentName acme-pilot -Location swedencentral `
  -LitellmImage ghcr.io/berriai/litellm-database@sha256:<digest> -LitellmVersion <version> `
  -CostAlertEmails finops@acme.example -ParametersFile <your parameters file>
```

3. Run ET-01 to ET-04. If ET-01 or ET-03 fails, redeploy with `-RouteVia foundry` and pass the Claude account to publish Claude straight from Foundry.
4. For each developer: `./new-developer.ps1 ...`. Deploy `client/managed-settings.json` and `client/CLAUDE.md` to developer machines; each developer sets `ANTHROPIC_AUTH_TOKEN` to their gateway key. Point Codex and OpenCode at the gateway's OpenAI URL.

The Bicep compiles against the published Azure Verified Modules and the AI Gateway 2026-11-01 schema. Nothing has been deployed from this folder yet.

## Where AVM is and isn't used

Every resource is deployed through an Azure Verified Module except these three, each for a stated reason:

| Raw resource | Why there is no AVM module here |
|-|-|
| AI Gateway (`Microsoft.ApiManagement/aigateways` and its keys, providers, models and aliases) | No AVM module is published yet. One is in progress: module proposal Azure/Azure-Verified-Modules#3097 and pull request Azure/bicep-registry-modules#7576 (`avm/res/api-management/aigateway` 0.1.0, open and unmerged as of 2026-12-19). The draft targets `2025-09-01-preview` rather than GA `2026-11-01`, and its sealed policy types have no `costLimit` `overrides`, no `requestRateLimit`, and require a non-empty `counterKey`. v4 needs all three, so swap to it once it is published with those. |
| Application Insights (`v3/infra/foundation.bicep`) | `avm/res/insights/component` 0.8.0 has no parameter for `AzureMonitorWorkspaceIngestionMode`, which OTLP export needs. No open issue or pull request adds it (checked 2026-12-19). |
| Prompt-reader custom role (`v2/infra/access.bicep`) | `avm/ptn/authorization/role-definition` deploys only at management group scope; this role is scoped to the resource group. No open proposal adds a resource-group-scope version (checked 2026-12-19). |

The resource group, role assignments and Key Vault secrets all go through AVM (`resources/resource-group`, `ptn/authorization/resource-role-assignment`, and the vault module's `secrets`).
