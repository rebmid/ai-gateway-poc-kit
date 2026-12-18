#!/usr/bin/env bash
# Apply the demo 2 policies to their dedicated aliases (isolated from the aliases used by demos 1 and 3).
#   chat-demo-tpm    : token limit 500 tokens/minute + 2,000 tokens/day per caller identity (session 1 values)
#   chat-demo-budget : estimated-spend budget per developer (Entra identity), with an override for developer B
# Optional: --with-baseline also sets a generous gateway-wide token limit (production-style baseline).
#
# Policies live inline in the alias's properties.policies array. A PATCH replaces the whole array, so the
# script reads it, replaces only entries whose id starts with "demo-", and writes it back (lab 06 pattern).
set -euo pipefail
source "$(cd "$(dirname "$0")/../../infra" && pwd)/lib.sh"
require az jq
load_env

WITH_BASELINE=false
[[ "${1:-}" == "--with-baseline" ]] && WITH_BASELINE=true
RUN="${DEMO_RUN_ID:-run1}"
TENANT="${AZURE_TENANT_ID:?}"

log "Token limits on $ALIAS_DEMO_TPM (run $RUN)"
# VERIFY: two tokenLimit entries (minute + day) on one alias. If the service rejects the second entry,
# keep the per-minute limit here and put the daily quota on the model with
# `az aigateway model policy set-token-limit ... --token-period day`.
TPM_POLICIES="$(jq -n --arg run "$RUN" --argjson tpm "${DEMO_TPM:-500}" --argjson quota "${DEMO_DAILY_TOKEN_QUOTA:-2000}" '[
  {id: ("demo-tpm-" + $run),   type: "tokenLimit", count: $tpm,   period: "minute", counterKey: ["identity"]},
  {id: ("demo-quota-" + $run), type: "tokenLimit", count: $quota, period: "day",    counterKey: ["identity"]}
]')"
merge_alias_policies "$ALIAS_DEMO_TPM" "$TPM_POLICIES" "demo-"

log "Per-developer cost budget on $ALIAS_DEMO_BUDGET (run $RUN)"
OVERRIDES='[]'
if [[ -n "${DEV_B_OBJECT_ID:-}" ]]; then
  # First matching override wins. Claims selector = exact tid + oid of developer B (API version 2026-11-01 shape).
  OVERRIDES="$(jq -n --arg tid "$TENANT" --arg oid "$DEV_B_OBJECT_ID" --argjson amt "${DEMO_COST_OVERRIDE_DEV_B_USD:-0.03}" \
    '[{claims: [{name: "tid", value: $tid}, {name: "oid", value: $oid}], amount: $amt}]')"
fi
BUDGET_POLICIES="$(jq -n --arg run "$RUN" --argjson amt "${DEMO_COST_BUDGET_USD:-0.01}" --arg period "${DEMO_COST_PERIOD:-hour}" \
  --argjson overrides "$OVERRIDES" '[
  {id: ("demo-budget-" + $run), type: "costLimit", amount: $amt, period: $period,
   counterKey: ["identity"], overrides: $overrides}
]')"
merge_alias_policies "$ALIAS_DEMO_BUDGET" "$BUDGET_POLICIES" "demo-"

if [[ "$WITH_BASELINE" == "true" ]]; then
  log "Gateway-wide baseline: 30,000 tokens/minute per caller identity (documented CLI)"
  az aigateway policy set -g "$RESOURCE_GROUP" --gateway-name "$GATEWAY_NAME" \
    --token-limit 30000 --token-period minute --token-counter-key Identity -o none
  warn "Gateway-scope per-developer cost budgets with overrides: configure in the portal (Policies > Add policy >"
  warn "Cost limit > Scope: Gateway > Overrides) using policies/production-per-developer-budget.json as the spec."
fi

log "Current policies"
for a in "$ALIAS_DEMO_TPM" "$ALIAS_DEMO_BUDGET"; do
  printf '%s%s%s\n' "$c_blue" "$a" "$c_off"
  az rest --method get --url "$(alias_arm_url "$a")" --query 'properties.policies' -o json | jq -c '.[]'
done
