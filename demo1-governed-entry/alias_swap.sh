#!/usr/bin/env bash
# Re-point the "chat" alias to another backend model with NO client change, then point it back.
#   ./demo1-governed-entry/alias_swap.sh show
#   ./demo1-governed-entry/alias_swap.sh swap      # chat -> MODEL_2 (e.g. gpt-5.5)
#   ./demo1-governed-entry/alias_swap.sh restore   # chat -> MODEL_1 (e.g. gpt-5-mini)
#   ./demo1-governed-entry/alias_swap.sh canary    # chat -> 80% MODEL_1 / 20% MODEL_2 (weighted)
set -euo pipefail
source "$(cd "$(dirname "$0")/../infra" && pwd)/lib.sh"
require az jq
load_env

show() {
  az aigateway model-alias show -g "$RESOURCE_GROUP" --gateway-name "$GATEWAY_NAME" -n "$ALIAS_CHAT" -o json \
    | jq -r '"alias " + .name + " -> " + ([.properties.backendModels[]? | ((.resourceId // .id // "?") | split("/") | last) + " (priority " + ((.priority // 0)|tostring) + ", weight " + ((.weight // 100)|tostring) + ")"] | join(", "))' \
    || az aigateway model-alias show -g "$RESOURCE_GROUP" --gateway-name "$GATEWAY_NAME" -n "$ALIAS_CHAT" -o table
}

point_to() { # one or two "resource-id=... priority=... weight=..." targets
  # VERIFY: `model-alias set` replaces the whole backend pool (documented: replacing the list replaces the pool).
  az aigateway model-alias set -g "$RESOURCE_GROUP" --gateway-name "$GATEWAY_NAME" -n "$ALIAS_CHAT" --routing-name "$ALIAS_CHAT" \
    --backend-model "$@" -o none
}

case "${1:-show}" in
  show)    show ;;
  swap)    point_to resource-id="$MODEL_2_ID" priority=0 weight=100; ok "chat now -> ${MODEL_2_ID##*/}"; show ;;
  restore) point_to resource-id="$MODEL_1_ID" priority=0 weight=100; ok "chat now -> ${MODEL_1_ID##*/}"; show ;;
  canary)  az aigateway model-alias set -g "$RESOURCE_GROUP" --gateway-name "$GATEWAY_NAME" -n "$ALIAS_CHAT" --routing-name "$ALIAS_CHAT" \
             --backend-model resource-id="$MODEL_1_ID" priority=0 weight=80 \
             --backend-model resource-id="$MODEL_2_ID" priority=0 weight=20 -o none   # VERIFY: repeated --backend-model
           ok "chat now 80/20"; show ;;
  *) die "usage: $0 show|swap|restore|canary" ;;
esac
warn "Alias changes can take a few seconds to reach every gateway instance; run the workflow twice if needed."
