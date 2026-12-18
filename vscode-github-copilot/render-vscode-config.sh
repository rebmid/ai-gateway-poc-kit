#!/usr/bin/env bash
# Fill the gateway host, Copilot model alias and client header into the VS Code templates -> vscode-github-copilot/out/
# and print where each file goes. Never writes a secret: VS Code stores the runtime key in its own secret storage.
#
#   ./vscode-github-copilot/render-vscode-config.sh [--key copilot-dev-a]
set -euo pipefail
source "$(cd "$(dirname "$0")/../infra" && pwd)/lib.sh"
load_env
KEY_NAME="copilot-<developer>"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --key) KEY_NAME="$2"; shift 2 ;;
    -h|--help) sed -n '2,6p' "$0"; exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done
SRC="$(cd "$(dirname "$0")" && pwd)"; OUT="$SRC/out"; mkdir -p "$OUT"
: "${AI_GATEWAY_URL:?AI_GATEWAY_URL not set (run infra/deploy.sh first)}"
MODEL="${COPILOT_MODEL_NAME:-gpt-6.1-sol}"
CLIENT="${COPILOT_CLIENT_HEADER:-vscode-github-copilot}"
MCP="${COPILOT_MCP_SERVER:-learn}"

python3 - "$SRC" "$OUT" "${AI_GATEWAY_URL%/}" "$MODEL" "$CLIENT" "$MCP" <<'PY'
import json, pathlib, sys
src, out, gw, model, client, mcp = sys.argv[1:7]
src, out = pathlib.Path(src), pathlib.Path(out)

models = json.loads((src / "chatLanguageModels.template.json").read_text())
for group in models:
    if "apiKey" in group and not str(group["apiKey"]).startswith("${input:"):
        raise SystemExit("refusing to render: apiKey must stay a ${input:...} reference, never a secret")
    for m in group["models"]:
        m["id"] = model
        m["name"] = f"{model} (Enterprise AI Gateway)"
        m["url"] = f"{gw}/default/models/openai/v1/responses"
        m.setdefault("requestHeaders", {})["x-ai-client"] = client
(out / "chatLanguageModels.json").write_text(json.dumps(models, indent=2) + "\n")

mcpcfg = json.loads((src / "mcp.template.json").read_text())
for server in mcpcfg["servers"].values():
    server["url"] = f"{gw}/default/toolservers/{mcp}/mcp"
    server.setdefault("headers", {})["x-ai-client"] = client
(out / "mcp.json").write_text(json.dumps(mcpcfg, indent=2) + "\n")

cli = (src / "copilot-cli.env.sample").read_text()
cli = cli.replace("https://<gateway-host>", gw).replace('COPILOT_MODEL="gpt-6.1-sol"', f'COPILOT_MODEL="{model}"')
(out / "copilot-cli.env").write_text(cli)
PY
cp "$SRC/pilot-repo/.vscode/settings.json" "$OUT/pilot-repo.vscode-settings.json"
ok "rendered VS Code configuration in $OUT (no secrets)"

cat <<EOT

VS Code: GitHub Copilot on Azure AI Gateway (model $MODEL, key $KEY_NAME)
  1. Command Palette > "Chat: Manage Language Models" > Add Models > Custom Endpoint.
     Group: Enterprise AI Gateway   API: Responses   URL: ${AI_GATEWAY_URL%/}/default/models/openai/v1/responses
     Model ID: $MODEL           API key: your $KEY_NAME runtime key (VS Code stores it; never paste it into a file)
  2. Open chatLanguageModels.json (the same dialog has "Open JSON") and compare it with
     $OUT/chatLanguageModels.json; add the requestHeaders block (x-ai-client: $CLIENT). VERIFY item.
     The file lives in your VS Code user folder:
       Windows : %APPDATA%\\Code\\User\\chatLanguageModels.json
       macOS   : ~/Library/Application Support/Code/User/chatLanguageModels.json
       Linux   : ~/.config/Code/User/chatLanguageModels.json
     (VS Code Insiders: "Code - Insiders" instead of "Code".)
  3. Pick "$MODEL (Enterprise AI Gateway)" in the Chat model picker; use Ask or Agent mode.
  4. Optional tools: copy $OUT/mcp.json to <repo>/.vscode/mcp.json (VS Code prompts for the key, masked).
  5. Pilot repo: copy $OUT/pilot-repo.vscode-settings.json to <repo>/.vscode/settings.json
     (git.addAICoAuthor = chatAndAgent; opt-in, explained in vscode-github-copilot/README.md).
     Optional, experimental: "chat.agentHost.byokModels.enabled": true for BYOK in the Agents window.
  6. Tell git which key you use, once per repo, for the provenance trailers:
       git config ai.gatewayKeyName $KEY_NAME

Copilot CLI (optional): source $OUT/copilot-cli.env, then read -rs COPILOT_PROVIDER_API_KEY && export COPILOT_PROVIDER_API_KEY
Scope reminder: inline suggestions/completions, semantic search and embeddings still use GitHub's service, not the gateway.
EOT
