#!/usr/bin/env bash
# Re-applies a budget to every existing developer key (section 5.2: a changed default does not reach existing keys).
#
# Usage: set-all-budgets.sh <key-vault> <max-budget-usd> [budget-duration, default 30d]
#   LITELLM_URL must be set. Only keys whose metadata says they were minted by new-developer-key.sh are changed.
set -euo pipefail
kv="$1"; budget="$2"; duration="${3:-30d}"
: "${LITELLM_URL:?Set LITELLM_URL to the litellmUrl deployment output}"
master="$(az keyvault secret show --vault-name "$kv" -n litellm-master-key --query value -o tsv)"

page=1
while :; do
  resp="$(curl -sS --fail-with-body "$LITELLM_URL/key/list?return_full_object=true&page=$page&size=100" \
    -H "Authorization: Bearer $master")"
  tokens="$(python3 -I -c '
import json, sys
d = json.load(sys.stdin)
for k in d.get("keys", []):
    if isinstance(k, dict) and (k.get("metadata") or {}).get("minted_by") == "new-developer-key.sh":
        print(k["token"])
' <<<"$resp")"
  [ -z "$tokens" ] && break
  while read -r t; do
    body="$(python3 -I -c 'import json,sys; print(json.dumps({"key": sys.argv[1], "max_budget": float(sys.argv[2]), "budget_duration": sys.argv[3], "soft_budget": round(float(sys.argv[2]) * 0.8, 2)}))' "$t" "$budget" "$duration")"
    curl -sS --fail-with-body -X POST "$LITELLM_URL/key/update" -H "Authorization: Bearer $master" \
      -H "Content-Type: application/json" --data-binary "$body" -o /dev/null
    echo "updated ${t:0:12}…"
  done <<<"$tokens"
  page=$((page + 1))
done
