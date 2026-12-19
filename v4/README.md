# v4: Azure AI Gateway at the edge, LiteLLM behind it

This is the shape Acme described: a Microsoft gateway at the edge ("That is why Acme wants APIM at the edge", requirements section 5.8), with LiteLLM behind it as an interim (question 2). Developers connect to Azure AI Gateway with their own key, and the gateway enforces their dollar budget. LiteLLM moves inside the VNet, where it keeps the session ID, Langfuse and the system message, and it still serves images and rerank, which the gateway cannot route.

- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md): diagram and files
- [docs/GAPS.md](docs/GAPS.md): what this shape does not cover (read this before presenting it)
- [docs/EDGE-TEST-PLAN.md](docs/EDGE-TEST-PLAN.md): the tests that decide whether LiteLLM can stay in the text path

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
4. For each developer: `./new-developer.ps1 ...`, then point Claude Code at the gateway's Anthropic URL and Codex and OpenCode at its OpenAI URL.

The Bicep compiles against the published Azure Verified Modules and the AI Gateway 2026-11-01 schema. Nothing has been deployed from this folder yet.

## Where AVM is and isn't used

Every resource is deployed through an Azure Verified Module except these three, each for a stated reason:

| Raw resource | Why there is no AVM module here |
|-|-|
| AI Gateway (`Microsoft.ApiManagement/aigateways` and its keys, providers, models and aliases) | No AVM module exists for the standalone AI Gateway. |
| Application Insights (`v3/infra/foundation.bicep`) | `avm/res/insights/component` 0.8.0 has no parameter for `AzureMonitorWorkspaceIngestionMode`, which OTLP export needs. |
| Prompt-reader custom role (`v2/infra/access.bicep`) | `avm/ptn/authorization/role-definition` deploys only at management group scope; this role is scoped to the resource group. |

The resource group, role assignments and Key Vault secrets all go through AVM (`resources/resource-group`, `ptn/authorization/resource-role-assignment`, and the vault module's `secrets`).
