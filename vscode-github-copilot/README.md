# GitHub Copilot in VS Code on Azure AI Gateway

The customer's developers already use VS Code with GitHub Copilot. With Copilot's *bring your own key* (BYOK) support,
VS Code sends every chat and agent request to an OpenAI-compatible endpoint with a key. Point that endpoint at
Azure AI Gateway and Copilot traffic gets the same controls as the customer's apps: a key that can be suspended, a token
limit per caller, a daily budget, and usage in Azure Monitor. Copilot never sees a Foundry credential, because the
gateway calls Foundry with its managed identity (Azure AI Gateway lab 24).

| File | Purpose |
|---|---|
| `chatLanguageModels.template.json` | VS Code custom endpoint: group **Enterprise AI Gateway**, Responses API, model `gpt-6.1-sol`, URL `…/default/models/openai/v1/responses`, `toolCalling: true`, header `x-ai-client: vscode-github-copilot` |
| `render-vscode-config.sh` | Fills the gateway host, model and header from `infra/.env` into `out/` and prints where each file goes (Windows, macOS, Linux). Writes no secret. |
| `mcp.template.json` | Optional: the gateway's Microsoft Learn MCP tool server (`/default/toolservers/learn/mcp`) for `.vscode/mcp.json`, same key (masked prompt) |
| `pilot-repo/.vscode/settings.json` | Pilot repo only: `"git.addAICoAuthor": "chatAndAgent"` (opt-in, see below) |
| `pilot-repo/settings.optional-experimental.json` | Optional, experimental: `"chat.agentHost.byokModels.enabled": true` (BYOK models in the Agents window) |
| `new-developer-key.sh` | Admin: creates the runtime key `copilot-<developer>` with a per-key daily budget and the per-key token limit; suspends or resumes it |
| `copilot-cli.env.sample` | Optional secondary surface: GitHub Copilot CLI with provider environment variables |

## Names used everywhere (kit, deck, runbook)

| What | Value |
|---|---|
| Copilot model alias | `gpt-6.1-sol` (`COPILOT_MODEL_NAME` in `infra/.env`). Using the model's well-known name means Copilot applies the prompts and token sizes it knows for that model. Fallback: any available GPT-5-class model with tool calling and streaming. |
| Endpoint | `https://<gateway-host>/default/models/openai/v1` (VS Code wants the full URL ending in `/responses`) |
| API | Responses (recommended for GPT-5 and later; the gateway also serves `/chat/completions`) |
| Per-developer runtime keys | `copilot-dev-a`, `copilot-dev-b`, `copilot-lead-c`. The **key name** is the attribution value; the secret never goes in a commit or a log. |
| Static request header | `x-ai-client: vscode-github-copilot` (VS Code `requestHeaders`; whether the gateway records it is a verify item) |
| Agents and workflows (demos 1–2) | Unchanged: gpt-5-mini behind the `chat` aliases, Entra ID, `https://<gw>/default/models/openai/v1` |

## Admin setup (once per organization, then once per developer)

1. **Allow custom models in Copilot.** On Copilot Business or Enterprise an administrator must allow custom models
   before VS Code offers them: GitHub organization or enterprise settings, Copilot policies, the **Bring Your Own
   Language Model Key in VS Code** policy (see *Enable custom models for your enterprise* in GitHub Docs).
2. **Deploy the model and alias.** `infra/deploy.sh` deploys `gpt-6.1-sol` (version `2026-09-29`, 400k TPM) when
   `DEPLOY_COPILOT_MODEL=true`, publishes the alias with the same name and creates the three demo keys.
3. **One key per developer.** `./vscode-github-copilot/new-developer-key.sh copilot-<developer> --daily-budget 10`
   - Policies on the alias: `copilot-tpm` (400,000 tokens/minute per key; lab 24 used 100,000, which VS Code agent mode exceeded) and
     `copilot-daily-budget` (default `COPILOT_DAILY_BUDGET_USD` per UTC day per key, with per-key overrides).
     Over budget, the gateway answers **403** before calling the model; over the token limit, **429** with Retry-After.
   - Adds `api-key:copilot-<developer>` to `infra/developers.csv` for chargeback.
   - Hand the secret over once through the customer's password manager or Key Vault (`az aigateway api-key list-secrets`).
4. **Cut off access** with `new-developer-key.sh copilot-<developer> --suspend` (or the portal: Access › API keys).

Note: runtime keys are **gateway-wide** (CLI reference). A key can call every alias and MCP server on the gateway;
per-alias rights need Entra ID tokens. For Copilot, budgets and token limits on the Copilot alias are the control.

## Developer setup (5 minutes in VS Code)

1. Get your `copilot-<developer>` key from the admin (never by chat or email).
2. Command Palette › **Chat: Manage Language Models** › **Add Models** › **Custom Endpoint**:
   group `Enterprise AI Gateway`, API **Responses**, URL `https://<gateway-host>/default/models/openai/v1/responses`,
   model `gpt-6.1-sol`, tool calling on, and paste the key when asked. VS Code keeps the key in its secret storage
   and writes `chatLanguageModels.json` with `"apiKey": "${input:chat.lm.secret.<id>}"`, never the key itself.
   The gateway doesn't serve `GET /models`, so you type the model name yourself.
3. Open the JSON (`render-vscode-config.sh` prints the path for Windows, macOS and Linux) and add the
   `requestHeaders` block from `out/chatLanguageModels.json`: `"x-ai-client": "vscode-github-copilot"`.
4. Pick **gpt-6.1-sol (Enterprise AI Gateway)** in the Chat model picker. Ask and Agent mode now run through the gateway.
5. In the pilot repo: `git config ai.gatewayKeyName copilot-<developer>` (used by the provenance trailers; the
   name only) and keep the repo's `.vscode/settings.json` (`git.addAICoAuthor`).
6. Optional: copy `out/mcp.json` to `.vscode/mcp.json` to get the gateway's Microsoft Learn tools with the same key.

`maxInputTokens`/`maxOutputTokens` in the template are conservative placeholders. Copilot applies its own sizes for a
well-known model name; confirm the values for `gpt-6.1-sol` in the PoC.

## Scope: what goes through the gateway and what doesn't

| Copilot feature | Through Azure AI Gateway with BYOK? | Governed by |
|---|---|---|
| Chat (Ask), Agent mode, utility tasks for those (titles, summaries) | **Yes** | Gateway key, token limit, budget, Azure Monitor |
| Inline suggestions / code completions | **No**: still GitHub's service | GitHub Copilot Business/Enterprise policies and Copilot usage metrics |
| Semantic code search, embeddings | **No**: still GitHub's service | GitHub Copilot policies |

Say this plainly to the customer: the gateway governs chat and agent traffic, which is where most tokens and cost are,
but completions stay under GitHub Copilot's own licensing and policy controls.

## Decision for the customer: per-developer keys or central enterprise BYOK?

| | Per-developer runtime keys (this kit) | Enterprise BYOK (GitHub enterprise › AI controls › Copilot › Configure allowed models › Custom models, OpenAI Compatible provider; public preview) |
|---|---|---|
| Rollout | Each developer adds the custom endpoint once (5 minutes) | Central: the model appears for everyone the policy covers |
| Attribution | **Per developer** (key name in gateway telemetry; verify item) | Org level: one key per organization, so the gateway sees one caller |
| Budgets and token limits | Per developer (403 / 429 per key) | One shared counter unless the gateway can tell users apart |
| Commit provenance | Key + time window per developer | Not attributable to a developer from gateway logs |
| Key handling | One secret per developer, suspend individually | One secret, managed by the admin |
| Reference | Azure AI Gateway lab 24 | https://github.com/microsoft/GitHub-Copilot-BYOK-with-APIM |

Recommendation for the PoC: per-developer keys (attribution and budgets are the customer's stated requirements), and
re-evaluate enterprise BYOK when it is generally available.

## git.addAICoAuthor (VS Code's own AI trailer)

VS Code can add `Co-authored-by: Copilot <copilot@github.com>` to a commit when committed code came from chat or agent
mode. Setting values: `off` | `chatAndAgent` | `all`; the default is `off` again since VS Code 1.119. The VS Code
team plans a consent prompt and may move to an "Assisted-by"-style trailer, so the exact text is a verify item.
The kit sets `chatAndAgent` **only in the pilot repo's** `.vscode/settings.json`, as an opt-in signal: the
provenance hook keeps that line and treats it as "AI was involved". It isn't proof of authorship and it doesn't
cover code typed after accepting an inline suggestion.

## Entra ID instead of keys (stretch goal)

VS Code's built-in **Azure** model provider supports Entra ID sign-in for Azure OpenAI endpoints. Whether it works
against Azure AI Gateway (token scope `https://ai.gateway.azure.com/Data.All`) is untested; it is a PoC stretch goal
and a verify item. The confirmed path is per-developer runtime keys.

## Copilot CLI (optional)

```bash
cp vscode-github-copilot/out/copilot-cli.env ~/copilot-cli.env   # rendered; outside the repo
source ~/copilot-cli.env && read -rs COPILOT_PROVIDER_API_KEY && export COPILOT_PROVIDER_API_KEY
copilot
```

Variables: `COPILOT_PROVIDER_BASE_URL`, `COPILOT_PROVIDER_TYPE=openai`, `COPILOT_PROVIDER_API_KEY`, `COPILOT_MODEL`,
`COPILOT_PROVIDER_WIRE_API=responses`. Alternative: `~/.copilot/providers.json` with `"wireApi": "responses"`.

## Sources

- Azure AI Gateway lab 24, *Use your gateway's models and tools in GitHub Copilot*:
  https://azure.github.io/aigateway/labs/24-github-copilot-byok/ (settings, `/responses`, no `GET /models`,
  14,000–38,000 input tokens per agent request, 100,000 TPM per caller, one key per developer, VS Code with
  GitHub Copilot 1.143 tested, custom-models policy, Learn MCP server, usage by key, suspend the key).
- VS Code, *Model providers*: https://code.visualstudio.com/docs/agent-customization/model-providers
  (Custom Endpoint, `chatLanguageModels.json`, `requestHeaders`, BYOK scope, `chat.agentHost.byokModels.enabled`,
  built-in Azure provider).
- Azure AI Gateway CLI reference (`az aigateway api-key …`; keys are gateway-wide):
  https://github.com/Azure/aigateway/blob/main/cli/command-reference.md
- GitHub Docs, *Enable custom models for your enterprise* and Copilot CLI BYOK provider variables.
- Enterprise BYOK reference implementation: https://github.com/microsoft/GitHub-Copilot-BYOK-with-APIM
- VS Code setting `git.addAICoAuthor` (VS Code release notes, 1.119 default change).
