#!/usr/bin/env bash
# The whole "one governed entry point" story in two curl calls (useful as a fallback if Python misbehaves).
set -euo pipefail
source "$(cd "$(dirname "$0")/../infra" && pwd)/lib.sh"
require az curl jq
load_env

TOKEN="$(az account get-access-token --scope https://ai.gateway.azure.com/Data.All --query accessToken -o tsv)"
log "OpenAI-compatible route, alias $ALIAS_CHAT, Entra token (no key anywhere)"
curl -sS "$AI_GATEWAY_URL/default/models/openai/v1/chat/completions" \
  -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" \
  -H "x-ai-session-id: curl-smoke-$(date +%s)" \
  -d "{\"model\":\"$ALIAS_CHAT\",\"messages\":[{\"role\":\"user\",\"content\":\"In one sentence: what does third-party support for SAP mean?\"}],\"max_completion_tokens\":400}" \
  | jq '{served_by: .model, id: .id, usage: .usage, answer: .choices[0].message.content}'

log "Same endpoint without a credential -> expect 401"
curl -sS -o /dev/null -w 'HTTP %{http_code}\n' "$AI_GATEWAY_URL/default/models/openai/v1/chat/completions" \
  -H "Content-Type: application/json" -d "{\"model\":\"$ALIAS_CHAT\",\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}"
