#!/usr/bin/env bash
# Create (or update) a per-developer runtime key for GitHub Copilot on Azure AI Gateway, named copilot-<developer>,
# and give it a daily budget and a token limit on the Copilot alias. The key NAME is the attribution value used by
# chargeback and commit provenance; the key SECRET is never printed, logged or committed by this script.
#
#   ./vscode-github-copilot/new-developer-key.sh copilot-dev-a [--daily-budget 10] [--display "Dev A"] [--team oracle-ebs]
#   ./vscode-github-copilot/new-developer-key.sh copilot-dev-a --save-local      # demo only: secret -> infra/.secrets.env (600)
#   ./vscode-github-copilot/new-developer-key.sh copilot-dev-a --suspend|--resume  # cut off / restore access
#   ./vscode-github-copilot/new-developer-key.sh --policies-only                  # re-apply the Copilot alias policies
#
# Policies on the Copilot alias (ids start with "copilot-"; other policies on the alias are kept):
#   copilot-tpm          tokenLimit  COPILOT_TPM_PER_KEY tokens/minute, counter per caller (each key counts separately)
#   copilot-daily-budget costLimit   COPILOT_DAILY_BUDGET_USD per UTC day per caller, with per-key overrides
# Handing the secret to the developer: an admin reads it once with
#   az aigateway api-key list-secrets -g <rg> --gateway-name <gw> -n <key>
# and shares it through the customer's password manager or Key Vault. The developer pastes it into VS Code, which stores it.
set -euo pipefail
source "$(cd "$(dirname "$0")/../infra" && pwd)/lib.sh"
require az jq
load_env

KEY=""; BUDGET=""; DISPLAY_NAME=""; TEAM=""; SAVE_LOCAL=false; ACTION="create"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --daily-budget) BUDGET="$2"; shift 2 ;;
    --display) DISPLAY_NAME="$2"; shift 2 ;;
    --team) TEAM="$2"; shift 2 ;;
    --save-local) SAVE_LOCAL=true; shift ;;
    --suspend) ACTION="suspend"; shift ;;
    --resume) ACTION="resume"; shift ;;
    --policies-only) ACTION="policies"; shift ;;
    -h|--help) sed -n '2,17p' "$0"; exit 0 ;;
    -*) die "unknown option: $1" ;;
    *) KEY="$1"; shift ;;
  esac
done

ALIAS="${COPILOT_MODEL_NAME:-gpt-6.1-sol}"
if [[ "$ACTION" != "policies" ]]; then
  [[ -n "$KEY" ]] || die "usage: new-developer-key.sh copilot-<developer> [options] (see --help)"
  [[ "$KEY" =~ ^[a-z0-9][a-z0-9-]{1,62}$ ]] || die "key name must be lowercase letters, digits and hyphens: $KEY"
  [[ "$KEY" == copilot-* ]] || warn "key name $KEY doesn't start with copilot-; KQL classifies only copilot-* keys as GitHub Copilot"
fi

key_args() { printf '%s\n' -g "$RESOURCE_GROUP" --gateway-name "$GATEWAY_NAME" -n "$1"; }
key_id() { az aigateway api-key show $(key_args "$1") --query id -o tsv 2>/dev/null || true; }
secret_var() { printf 'AIGW_KEY_%s' "$(tr 'a-z-' 'A-Z_' <<<"$1")"; }

# Copilot alias policies: token limit per key + daily budget per key, with one override per key that has its own amount.
# Overrides live in infra/.work/copilot-overrides.json (key name -> amount) so re-runs are idempotent.
apply_copilot_policies() {
  local overrides_file="$KIT_INFRA_DIR/.work/copilot-overrides.json" overrides='[]' name amount id policies
  mkdir -p "$KIT_INFRA_DIR/.work"
  [[ -f "$overrides_file" ]] || echo '{}' > "$overrides_file"
  while IFS=$'\t' read -r name amount; do
    [[ -n "$name" ]] || continue
    id="$(key_id "$name")"
    [[ -n "$id" ]] || { warn "override for $name skipped: key not found"; continue; }
    overrides="$(jq -c --arg id "$id" --argjson amt "$amount" '. + [{apiKeyResourceId: $id, amount: $amt}]' <<<"$overrides")"
  done < <(jq -r 'to_entries[] | [.key, (.value|tostring)] | @tsv' "$overrides_file")
  # Same 2026-11-01 policy shape as demo 2. "identity" counters separate callers, including each API key (CLI reference).
  # VERIFY: tokenLimit has no per-key override, so every Copilot key gets the same per-minute allowance.
  policies="$(jq -n --argjson tpm "${COPILOT_TPM_PER_KEY:-100000}" --argjson amt "${COPILOT_DAILY_BUDGET_USD:-10}" \
    --argjson overrides "$overrides" '[
      {id: "copilot-tpm",          type: "tokenLimit", count: $tpm, period: "minute", counterKey: ["identity"]},
      {id: "copilot-daily-budget", type: "costLimit",  amount: $amt, period: "day",   counterKey: ["identity"], overrides: $overrides}
    ]')"
  merge_alias_policies "$ALIAS" "$policies" "copilot-"
}

case "$ACTION" in
  policies) apply_copilot_policies; exit 0 ;;
  suspend|resume)
    # VERIFY: flag name/values for key state on `az aigateway api-key update` (lab 24 suspends the key in the portal:
    # Access > API keys > Suspend). Fallback: the portal, or `api-key regenerate` for both key types.
    state="Suspended"; [[ "$ACTION" == "resume" ]] && state="Active"
    az aigateway api-key update $(key_args "$KEY") --state "$state" -o none \
      && ok "$KEY -> $state" \
      || die "could not set state with the CLI; use the AI Gateway portal: Access > API keys > $KEY > Suspend or Activate"
    exit 0 ;;
esac

# 1. Key (gateway-wide runtime key; the CLI reference lists api-key create/show/list/update/delete/list-secrets/regenerate)
if [[ -n "$(key_id "$KEY")" ]]; then
  ok "runtime key $KEY exists"
else
  # VERIFY: optional flags of `az aigateway api-key create` (run --help); the name is the only one this script relies on.
  az aigateway api-key create $(key_args "$KEY") -o none
  ok "created runtime key $KEY"
fi

# 2. Budget override for this key (only when it differs from the default)
if [[ -n "$BUDGET" ]]; then
  f="$KIT_INFRA_DIR/.work/copilot-overrides.json"; mkdir -p "$KIT_INFRA_DIR/.work"; [[ -f "$f" ]] || echo '{}' > "$f"
  if [[ "$BUDGET" == "${COPILOT_DAILY_BUDGET_USD:-10}" ]]; then
    jq --arg k "$KEY" 'del(.[$k])' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
  else
    jq --arg k "$KEY" --argjson amt "$BUDGET" '.[$k] = $amt' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
  fi
fi
apply_copilot_policies
ok "$KEY: ${COPILOT_TPM_PER_KEY:-100000} tokens/minute, \$${BUDGET:-${COPILOT_DAILY_BUDGET_USD:-10}}/UTC day on alias $ALIAS"

# 3. Chargeback directory row: caller "api-key:<key name>" -> developer/team (no secrets)
if [[ -z "$DISPLAY_NAME" ]]; then
  case "$KEY" in
    copilot-dev-a)  DISPLAY_NAME="${DEV_A_DISPLAY:-Dev A}";  TEAM="${TEAM:-${DEV_A_TEAM:-}}" ;;
    copilot-dev-b)  DISPLAY_NAME="${DEV_B_DISPLAY:-Dev B}";  TEAM="${TEAM:-${DEV_B_TEAM:-}}" ;;
    copilot-lead-c) DISPLAY_NAME="${LEAD_C_DISPLAY:-Lead C}"; TEAM="${TEAM:-${LEAD_C_TEAM:-}}" ;;
    *) DISPLAY_NAME="$KEY" ;;
  esac
fi
CSV="$KIT_INFRA_DIR/developers.csv"
[[ -f "$CSV" ]] || echo "caller,developer,team,kind" > "$CSV"
if ! grep -q "^api-key:${KEY}," "$CSV"; then
  printf 'api-key:%s,%s,%s,copilot-key\n' "$KEY" "${DISPLAY_NAME//,/ }" "${TEAM:-unmapped}" >> "$CSV"
  ok "developers.csv: api-key:$KEY -> $DISPLAY_NAME (${TEAM:-unmapped})"
fi

# 4. Secret handling
if [[ "$SAVE_LOCAL" == "true" ]]; then
  # Demo environment only (simulator, seed traffic, smoke test). VERIFY: property name of the primary secret.
  secret="$(az aigateway api-key list-secrets $(key_args "$KEY") -o json 2>/dev/null \
            | jq -r '.primaryKey // .primary // .value // (.keys // [] | .[0].value) // empty')"
  if [[ -n "$secret" ]]; then
    persist_secret "$(secret_var "$KEY")" "$secret" >/dev/null
    ok "secret stored as $(secret_var "$KEY") in infra/.secrets.env (chmod 600, gitignored; never printed)"
  else
    warn "could not read the secret for $KEY; copy it from the portal (Access > API keys) into infra/.secrets.env as $(secret_var "$KEY")"
  fi
  unset secret
else
  cat <<EOT
Next: an admin reads the secret once and hands it over securely (password manager or Key Vault), never by chat/email:
  az aigateway api-key list-secrets -g $RESOURCE_GROUP --gateway-name $GATEWAY_NAME -n $KEY
The developer pastes it into VS Code (Manage Language Models > Custom Endpoint), then runs:
  git config ai.gatewayKeyName $KEY
EOT
fi
