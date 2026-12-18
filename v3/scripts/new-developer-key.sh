#!/usr/bin/env bash
# Mints one developer's LiteLLM virtual key and stores it in Key Vault (row 14).
#
# Every value that controls spend is set explicitly on the key, never left to a default, because LiteLLM copies
# limits onto the key at mint time and a changed default does not reach existing keys (section 5.2 constraint).
#
#   max_budget      200 USD   hard stop (row 18)
#   budget_duration 30d       rolling window from the key's first reset, not a calendar month (row 18)
#   soft_budget     160 USD   alert at 80 % without blocking (row 21)
#   team_id                   cost roll-up and the team budget (rows 15, 20)
#   models                    allow-list (row 11); empty means the team's list
#   tpm_limit / rpm_limit     burst limits, shared across replicas through Redis (row 19)
#
# Usage: new-developer-key.sh <key-vault> <developer-upn> <team-id> [models] [budget] [tpm] [rpm]
#   LITELLM_URL must be set. The key is printed once, for handing to the developer, and stored in Key Vault as
#   dev-<upn with @ and . replaced>.
set -euo pipefail
kv="$1"; upn="$2"; team_id="$3"; models="${4:-}"
budget="${5:-200}"; tpm="${6:-400000}"; rpm="${7:-120}"
: "${LITELLM_URL:?Set LITELLM_URL to the litellmUrl deployment output}"

master="$(az keyvault secret show --vault-name "$kv" -n litellm-master-key --query value -o tsv)"
secret_name="dev-$(echo "$upn" | tr '@.' '--' | tr -cd 'A-Za-z0-9-')"

body="$(python3 -I - "$upn" "$team_id" "$models" "$budget" "$tpm" "$rpm" <<'PY'
import json, sys
upn, team_id, models, budget, tpm, rpm = sys.argv[1:7]
budget = float(budget)
print(json.dumps({
    "key_alias": upn,
    "user_id": upn,
    "team_id": team_id,
    "models": [m for m in models.split(",") if m],
    "max_budget": budget,
    "budget_duration": "30d",
    "soft_budget": round(budget * 0.8, 2),
    "tpm_limit": int(tpm),
    "rpm_limit": int(rpm),
    "metadata": {"owner": upn, "minted_by": "new-developer-key.sh"},
}))
PY
)"

key="$(curl -sS --fail-with-body -X POST "$LITELLM_URL/key/generate" \
  -H "Authorization: Bearer $master" -H "Content-Type: application/json" \
  --data-binary "$body" | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["key"])')"

az keyvault secret set --vault-name "$kv" -n "$secret_name" --value "$key" \
  --tags owner="$upn" team="$team_id" -o none
echo "Stored in Key Vault as $secret_name"
echo "Key for $upn (give it to the developer once): $key"
