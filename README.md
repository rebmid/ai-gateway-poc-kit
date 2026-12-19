# Acme – Session 2 demo kit: Azure AI Gateway

> Based on the AI Gateway demo kit by Wael Kdouh (Microsoft). The `v2/` folder is the rebuild: see [v2/RUNBOOK.md](v2/RUNBOOK.md). `v4/` is the shape Acme asked for, AI Gateway at the edge with LiteLLM behind it: see [v4/README.md](v4/README.md) and its gaps list. `v3/` is the reverse (LiteLLM in front), kept for comparison.

This is a deployable, presenter-ready kit for session 2 of the Acme AI gateway engagement. It follows
session 1 (19 Nov, APIM `llm-*` policies). There are three demos, each mapped to an agenda item, plus the GitHub
Copilot in VS Code setup and a 3-week PoC plan.

| Agenda item | Demo | Folder |
|---|---|---|
| Demo: one governed entry point | Agents + an AI workflow call Foundry models through **one endpoint** with **Entra ID (keyless)**; alias swap without code change; 401/403 by identity | `demo1-governed-entry/` |
| Demo: policy and cost controls | Token limit per developer (429 + Retry-After), **per-developer $ budget** with overrides (403 LlmCostQuotaExceeded), usage + chargeback in Azure Monitor (KQL + workbook) with GitHub Copilot spend per developer next to the agents; APIM equivalent | `demo2-policy-cost/` |
| Demo: code provenance | GitHub Copilot agent mode in VS Code on the gateway model (per-developer key) → commit trailers → GitHub Actions report: *AI provenance: N calls, X tokens, $Y, model* (approximate: key + time window) | `demo3-code-provenance/` |
| Requirements discussion | Per-developer budgets; GitHub Copilot in VS Code on the gateway | `vscode-github-copilot/`, `poc/` |

**New to the kit? Start with [STEP-BY-STEP.md](STEP-BY-STEP.md)**: an ordered walkthrough from an empty Azure
subscription to running all three demos, resetting and tearing down.

The presenter script, preflight checklists and the **Verify before the session** list are in **[RUNBOOK.md](RUNBOOK.md)**.

## Architecture

```mermaid
flowchart LR
  subgraph Clients["Callers"]
    A["Support triage agent<br/>(OpenAI SDK / Agent Framework)<br/>Entra ID, managed identity in prod"]
    W["Ticket workflow<br/>summarize → classify → draft<br/>Entra ID"]
    C["GitHub Copilot in VS Code<br/>chat + agent mode (BYOK)<br/>key copilot-&lt;developer&gt;<br/>x-ai-client: vscode-github-copilot"]
    S["Copilot traffic simulator<br/>(fallback)"]
  end
  subgraph GW["Azure AI Gateway (Microsoft.ApiManagement/aigateways)"]
    E["One endpoint<br/>/default/models/openai/v1<br/>(/chat/completions, /responses)"]
    P["Policies: tokenLimit (429)<br/>costLimit per developer / per key (403)<br/>RBAC per alias (401/403)"]
    R["Aliases: chat · chat-premium<br/>chat-demo-tpm · chat-demo-budget<br/>gpt-6.1-sol (Copilot)"]
  end
  subgraph Foundry["Microsoft Foundry (gateway managed identity)"]
    M1["gpt-5-mini"]
    M2["gpt-5.5 (or 2nd model)"]
    M3["gpt-6.1-sol"]
  end
  subgraph Mon["Azure Monitor"]
    L["Log Analytics: OTelLogs · OTelSpans<br/>AppTraces (SDK client provenance)"]
    WB["KQL + workbook<br/>usage · cost by team · chargeback by developer"]
  end
  GH["GitHub Actions (OIDC, read-only)<br/>job summary · commit status · PR comment"]
  A & W & C & S --> E --> P --> R
  R --> M1 & M2 & M3
  GW -- "OpenTelemetry: tokens, est. cost,<br/>claims tid/oid/appid/azp, key" --> L --> WB
  C -. "AI-Gateway-Key + AI-Window-* trailers" .-> GH
  GH -- "KQL by key + time window" --> L
```

```
 agents / workflow --(Entra token + x-ai-session-id)--------------------\
 GitHub Copilot in VS Code --(runtime key copilot-<dev> + x-ai-client)---> https://<gw>/default/models/openai/v1
        AI Gateway: authenticate -> RBAC (alias) -> tokenLimit -> costLimit -> alias routing -> Foundry (managed identity)
              \--> OpenTelemetry --> Log Analytics (OTelLogs/OTelSpans) --> KQL / workbook / GitHub provenance report
```

Scope: with Copilot BYOK, chat, agent mode and their utility tasks go through the gateway. Inline
suggestions/completions, semantic search and embeddings still use GitHub's service (governed by GitHub Copilot
Business/Enterprise policies and usage metrics).

## Prerequisites

- An Azure subscription in a region with Azure AI Gateway and the models (East US 2 or Sweden Central). You need
  **Owner** (or Contributor + Role Based Access Control Administrator) on it, and permission to create app
  registrations in Entra ID for the demo service principals.
- Azure CLI 2.75+, the `aigateway` extension (`curl -fsSL https://aka.ms/aigateway-cli-install | sh`), `jq`, `git`,
  Python 3.11+, bash 4+ (macOS: bash 3.2 works for the scripts; zsh users run them with `bash`).
- VS Code with the GitHub Copilot extension for demo 3 (Copilot Business/Enterprise: an admin must allow custom
  models). Optional: `gh` CLI and a GitHub repo for demo 3 CI; the GitHub Copilot CLI; `azd` for the Bicep path.
- Pricing: the gateway is free up to 10,000 requests/month per subscription until 31 Dec 2026. From 1 Jan 2027 it
  costs $500/month per gateway (10M requests included). Model tokens and Log Analytics are billed separately.

## 15-minute setup

```bash
# 0. if scripts lost their execute bit when copied (e.g. via Windows): chmod +x infra/*.sh */*.sh */*/*.sh demo3-code-provenance/bin/* demo3-code-provenance/hooks/*
# 1. configure (2 min)
cp infra/.env.sample infra/.env && $EDITOR infra/.env      # subscription, tenant, region, names
python3 -m venv .venv && source .venv/bin/activate && pip install -r requirements.txt
az login && az account set -s <subscription>

# 2. deploy everything (8-10 min): RG, Foundry + 2 models + the Copilot model (gpt-6.1-sol), AI Gateway, provider import,
#    aliases, Log Analytics + App Insights, agent managed identity, demo SPs (dev A, dev B, no-role), RBAC, demo policies,
#    Copilot developer keys copilot-dev-a / copilot-dev-b / copilot-lead-c with per-key budgets
./infra/deploy.sh
#    Telemetry exporter: if deploy prints the portal steps, do them once (Monitoring > Configure), then:
./infra/deploy.sh --post-provision --skip-identities --skip-policies    # adds the token-claim attributes

# 3. demo helpers (3 min)
./demo2-policy-cost/workbook/deploy-workbook.sh
./vscode-github-copilot/render-vscode-config.sh --key copilot-dev-a    # then add the model in VS Code (printed steps)
./demo3-code-provenance/sample-repo/setup-sample-repo.sh ~/demo/acme-support-tools git@github.com:<org>/acme-support-tools.git --key copilot-dev-a
./infra/setup-github-oidc.sh <org>/acme-support-tools                   # prints gh variable set commands

# 4. smoke test
python demo1-governed-entry/negative_test.py
```

Alternative: `azd up` provisions `infra/main.bicep` and runs the same configuration as a post-provision hook.
Check the Bicep compiles first (RUNBOOK V23).

## Demo order and timing

| Block | Minutes | Commands (details in RUNBOOK) |
|---|---|---|
| Demo 1: one governed entry point | 11 | `agent.py` → `workflow.py` → `alias_swap.sh swap` → `workflow.py` → `negative_test.py` → `alias_swap.sh restore` |
| Demo 2: policy and cost controls | 12 | `apply-policies.sh` (show) → `loadgen.py --scenario tpm` → `--scenario budget` (dev A, then dev B) → KQL 03 → workbook → APIM equivalent |
| Demo 3: code provenance | 12 | VS Code: model `gpt-6.1-sol (Acme AI Gateway)` → `ai-session start` → agent mode fixes the SLA bug + adds a test → commit (trailers) → push / PR → Actions summary → `provenance_report.py --reverse` (fallback: `copilot_traffic_simulator.py`) |
| Requirements discussion | 10 | `vscode-github-copilot/README.md`, `production-per-developer-budget.json`, `poc/POC-TEST-PLAN.md` |

## Endpoints, keys, headers and trailers

| What | Value |
|---|---|
| OpenAI-compatible endpoint (agents, workflow, GitHub Copilot) | `https://<gateway-host>/default/models/openai/v1` (VS Code: the full URL ending in `/responses`) |
| Agents and workflows | Alias `chat` → gpt-5-mini, Microsoft Entra ID (no keys), session header `x-ai-session-id: <uuid>` + W3C `traceparent` |
| GitHub Copilot in VS Code | Alias `gpt-6.1-sol` (`COPILOT_MODEL_NAME`), Responses API, per-developer runtime key `copilot-<developer>` as `Authorization: Bearer`, static header `x-ai-client: vscode-github-copilot` |
| Commit trailers (hook) | `AI-Session-Id`, `AI-Client`, `AI-Gateway`, `AI-Gateway-Key` (key name), `AI-Window-Start`, `AI-Window-End`; VS Code may add `Co-authored-by: Copilot` (`git.addAICoAuthor`) |
| Where IDs are stored | Logs, traces and commit trailers only. Never a metric dimension. Key secrets never leave VS Code / `infra/.secrets.env`. |

The gateway's telemetry attributes are claims/identity-based, so a custom header value isn't logged. For SDK-built
agents the kit joins sessions exactly (response IDs); for GitHub Copilot in VS Code the commit-to-calls join is
**approximate: key + time window**. Demo 3 explains both, and how APIM could log a header for exact joins.

## File map

```
README.md                      this file
STEP-BY-STEP.md                ordered setup and run guide: tools, config, Azure deploy, one-time setup, demos 1-3, reset, teardown
RUNBOOK.md                     presenter script, T-24h/T-1h checklists, troubleshooting, reset, Verify-before-session list
requirements.txt               Python deps (OpenAI SDK, azure-identity, azure-monitor-query, azure-monitor-opentelemetry, httpx)
requirements-optional.txt      Microsoft Agent Framework (agent_maf.py)
azure.yaml                     azd template (Bicep + post-provision hook)
infra/
  .env.sample                  all parameters (names, models, Copilot model + keys, aliases, demo limits, telemetry)
  lib.sh                       shared bash helpers (env, naming, idempotent RBAC, alias policy merge)
  deploy.sh                    end-to-end CLI deployment (idempotent)
  main.bicep, resources.bicep, main.parameters.json, azd-postprovision.sh   azd path
  setup-github-oidc.sh         read-only OIDC identity for the provenance workflow
  teardown.sh                  delete everything (RG, SPs, OIDC app, local secrets; purge Foundry)
shared/
  aigw.py                      keyless client helper, identities, developer-key client, session headers, provenance ledger
  kql_runner.py                run/print the kit's KQL against Log Analytics
demo1-governed-entry/          agent.py, agent_maf.py, workflow.py, alias_swap.sh, negative_test.py, curl_smoke.sh, data/
demo2-policy-cost/             policies/, loadgen.py, seed_traffic.py, kql/, workbook/, apim-equivalent/
demo3-code-provenance/         bin/ai-session (start/stop marker), hooks/ (prepare-commit-msg, post-commit),
                               copilot_traffic_simulator.py, provenance_report.py, kql/ (session-provenance, key-activity),
                               github-workflow/ai-provenance.yml, sample-repo/ (acme-support-tools)
vscode-github-copilot/         chatLanguageModels.template.json, render-vscode-config.sh, mcp.template.json,
                               pilot-repo/.vscode/settings.json, new-developer-key.sh, copilot-cli.env.sample, README.md
poc/                           POC-TEST-PLAN.md (3 weeks, 24 test cases), open-items-tracker.csv
docs/APIM-vs-AI-Gateway.md     decision guide (incl. GitHub Copilot BYOK on AI Gateway vs APIM)
```

## Sources

- AI Gateway documentation: https://ai.gateway.azure.com/docs, including the policies (cost limit, CEL
  expressions), telemetry reference, observability, FinOps and CLI pages.
- AI Gateway labs: https://azure.github.io/aigateway/labs/. Labs 06, 07, 11, 13, 14, 15, 25 and 27 shaped this kit.
- CLI command reference: https://github.com/Azure/aigateway/blob/main/cli/command-reference.md
- ARM/Bicep reference for `aigateways/workspaces/telemetryExporters` (2026-11-01).
- Azure AI Gateway lab 24, GitHub Copilot BYOK: https://azure.github.io/aigateway/labs/24-github-copilot-byok/
- VS Code model providers (Custom Endpoint, `chatLanguageModels.json`, BYOK scope):
  https://code.visualstudio.com/docs/agent-customization/model-providers
- GitHub Docs: enable custom models for your enterprise; Copilot CLI BYOK provider variables; enterprise BYOK
  reference implementation https://github.com/microsoft/GitHub-Copilot-BYOK-with-APIM
- Azure Monitor table references: OTelLogs, OTelSpans.
