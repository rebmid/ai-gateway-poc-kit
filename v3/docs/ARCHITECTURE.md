# v3 architecture: LiteLLM in front, AI Gateway to Foundry

This is the design recommended in the gap analysis: keep LiteLLM where developers connect, and make Azure AI Gateway the only path from LiteLLM to the text models. Developers keep their base URL, their virtual key, their session ID and tags. Foundry loses its keys and its public endpoint.

## Request paths

```mermaid
flowchart LR
  subgraph Devs["Acme developers (26)"]
    CC["Claude Code"]
    CX["Codex"]
    OC["OpenCode"]
  end
  Apps["Entra apps and agents"]

  subgraph VNet["Acme virtual network"]
    subgraph CAE["Container Apps (snet-litellm, NAT egress IP)"]
      LL["LiteLLM<br/>2 to 20 replicas<br/>per-developer USD 200 / 30 days<br/>team budgets, allow-lists, TPM/RPM"]
    end
    PG[("PostgreSQL<br/>keys, budgets, spend rows")]
    RD[("Azure Managed Redis<br/>shared counters")]
    KV[("Key Vault<br/>master key, upstream key,<br/>developer keys")]
    subgraph PE["Private endpoints"]
      FC["Foundry core<br/>text, Claude, embeddings<br/>local auth off"]
      FM["Foundry media<br/>images, rerank<br/>local auth off"]
    end
  end

  AIGW["Azure AI Gateway<br/>ip filter: NAT IP + app ranges<br/>costLimit backstop per caller<br/>token limit, PTU-first aliases"]
  LF["Langfuse<br/>(canonical trace store)"]
  subgraph Mon["Azure Monitor and Cost Management"]
    AI["App Insights / Log Analytics<br/>OTelLogs with token.cost"]
    BUD["RG budgets: actual + forecast"]
    ALR["Log alerts -> action group"]
  end

  CC & CX & OC -- "virtual key<br/>x-litellm-session-id, tags" --> LL
  LL -- "one key: litellm-upstream<br/>chat, Responses, embeddings, Claude" --> AIGW
  Apps -- "Entra token" --> AIGW
  AIGW -- "managed identity" --> FC
  LL -- "managed identity<br/>images, rerank" --> FM
  LL --- PG
  LL --- RD
  LL -. "secrets" .- KV
  LL -- "traces" --> LF
  AIGW -- "OpenTelemetry" --> AI
  AI --> ALR
  BUD --> ALR
```

Who can reach what:

| Identity | Has a role on | Cannot reach |
|-|-|-|
| AI Gateway (system-assigned) | Foundry core, Foundry User | Foundry media |
| LiteLLM (user-assigned) | Foundry media, Foundry User; Key Vault, Secrets User | Foundry core (no role, and local auth is off) |
| Developers | LiteLLM only, with a virtual key | AI Gateway (no key, and the IP filter allows only LiteLLM's NAT IP and app ranges) |

## The three cost layers

```mermaid
flowchart TB
  subgraph L1["1  LiteLLM: per developer and per team (authoritative for chargeback)"]
    K["Virtual key: max_budget 200, budget_duration 30d, soft_budget 160,<br/>team_id, models, tpm_limit, rpm_limit"]
    T["Team: max_budget, budget_duration 30d, models"]
    P["Price map check (check-pricing.py)"]
  end
  subgraph L2["2  AI Gateway: per caller, monthly (backstop)"]
    B1["litellm-upstream key: USD 6,000 / month"]
    B2["each Entra app: USD 200 / month, or a claims override"]
    TL["token limit per caller per minute"]
    PTU["alias targets: PTU priority 0, pay-as-you-go priority 1"]
  end
  subgraph L3["3  Azure: per resource group (what Acme pays)"]
    RB["Budget on actual spend: 50 / 80 / 100 %"]
    FB["Budget on forecast: 90 / 100 / 110 %"]
    TG["Tags inherited from the RG: owner, costCenter, workload"]
    LA["Log alerts: daily gateway spend, gateway 403, LiteLLM budget hit"]
    RC["reconcile.py: LiteLLM vs gateway estimate vs Cost Management"]
  end
  L1 --> L2 --> L3
```

Why the budgets sit where they do:

- **The per-developer budget stays in LiteLLM.** The AI Gateway's costLimit runs on fixed calendar windows (hour, day, week, month, year), not a rolling 30 days, and it cannot see images or rerank, which have no gateway route. LiteLLM already enforces USD 200 per rolling 30 days across every modality with a hard stop, which is row 18 as written.
- **The AI Gateway budget is a backstop, not a second meter.** All developer traffic arrives at the gateway as one caller (the LiteLLM key), so the gateway cannot tell developers apart. Its budget on that key is set above the sum of developer budgets (26 × 200 = 5,200, so 6,000 by default). It only trips if LiteLLM's own budgets fail, for example a key minted without a budget or a model LiteLLM cannot price.
- **Entra apps get their own per-caller budget at the gateway.** Apps and agents that call the gateway directly with an Entra token are counted per identity (USD 200 a month by default, or a claims override).
- **Azure budgets catch everything else.** That includes the platform itself (PostgreSQL, Redis, Container Apps, NAT, the AI Gateway's own fee) and anything outside both gateways.

## What deploys where

| File | Deploys | AVM modules |
|-|-|-|
| `infra/main.bicep` | resource group, the modules below, two consumption budgets | consumption/budget 0.3.8 |
| `infra/foundation.bicep` | VNet with 3 subnets, NAT gateway and IP, 6 private DNS zones, Log Analytics, App Insights (OTLP), Foundry core and media, evidence storage | network/virtual-network 0.11.0, network/nat-gateway 2.1.1, network/public-ip-address 0.9.1, network/private-dns-zone 0.8.1, operational-insights/workspace 0.16.2, cognitive-services/account 0.19.3, storage/storage-account 0.33.4 |
| `infra/gateway.bicep` | AI Gateway, Foundry provider, models, aliases with policies, the LiteLLM key | none exists for AI Gateway (ARM type `Microsoft.ApiManagement/aigateways@2026-11-01`) |
| `infra/litellm.bicep` | identity, Key Vault, PostgreSQL, Managed Redis, Container Apps environment, LiteLLM | managed-identity/user-assigned-identity 0.6.0, key-vault/vault 0.15.0, db-for-postgre-sql/flexible-server 0.16.2, cache/redis-enterprise 0.6.0, app/managed-environment 0.17.1, app/container-app 0.23.1 |
| `infra/finops.bicep` | action group, tag policies, log alerts | insights/action-group 0.8.0, authorization/policy-assignment/rg-scope 0.1.0, insights/scheduled-query-rule 0.6.1 |
| `../v2/infra/access.bicep` | prompt reader role on the payload tables | unchanged from v2 |
| `../v2/infra/telemetry.bicep` | gateway OpenTelemetry exporter | unchanged from v2, deployed by `connect-telemetry.ps1` |

Azure Managed Redis is used rather than Azure Cache for Redis, because Azure Cache for Redis Basic, Standard and Premium retire on 30 September 2028 (Learn: Azure Cache for Redis retirement FAQ).

## Things this design depends on that are not proved yet

Each has a test in [COST-TEST-PLAN.md](COST-TEST-PLAN.md).

- LiteLLM reaches the gateway's Anthropic route with `azure_ai/` (sends `api-key`), and Claude thinking and `cache_control` survive two hops (CT-11).
- One costLimit counter per caller runs across all aliases with `scope: workspace` (CT-10, carried over from v2 TC-10).
- Priority routing spills from a PTU deployment to pay-as-you-go on 429 (CT-09).
- LiteLLM's managed identity works for image generation and rerank on the media account (CT-07).
- LiteLLM's rate-limit counters work on Managed Redis with `EnterpriseCluster` clustering (CT-04).
- Streamed calls are priced the same by LiteLLM and by the gateway (CT-12).
