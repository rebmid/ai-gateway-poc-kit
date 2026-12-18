#!/usr/bin/env bash
# Creates a LiteLLM team with a dollar budget (row 20) and a model allow-list (row 11).
# Every developer key belongs to a team, so spend rolls up per team (rows 15, 26).
#
# Usage: new-team.sh <key-vault> <team-alias> <max-budget-usd> [models, comma-separated, default: all]
#   LITELLM_URL must be set (the litellmUrl deployment output).
# Example: new-team.sh kv-acme-pilot-abc123 platform 2000 gpt-5-mini,claude-sonnet-5-5
set -euo pipefail
kv="$1"; team="$2"; budget="$3"; models="${4:-}"
: "${LITELLM_URL:?Set LITELLM_URL to the litellmUrl deployment output}"

master="$(az keyvault secret show --vault-name "$kv" -n litellm-master-key --query value -o tsv)"

body="$(python3 -I - "$team" "$budget" "$models" <<'PY'
import json, sys
team, budget, models = sys.argv[1], float(sys.argv[2]), sys.argv[3]
print(json.dumps({
    "team_alias": team,
    "max_budget": budget,
    "budget_duration": "30d",          # same rolling window as developer keys
    "models": [m for m in models.split(",") if m] or [],   # [] means every model
    "metadata": {"cost_center": team},
}))
PY
)"

curl -sS --fail-with-body -X POST "$LITELLM_URL/team/new" \
  -H "Authorization: Bearer $master" -H "Content-Type: application/json" \
  --data-binary "$body" | python3 -I -c 'import json,sys; d=json.load(sys.stdin); print("team_id:", d["team_id"])'
