#!/usr/bin/env bash
# Remove everything the kit created: resource group (gateway, Foundry, monitoring, identity), demo service principals,
# the GitHub OIDC app, and local secret files. Purges the soft-deleted Foundry account so the name can be reused.
#   ./infra/teardown.sh            # asks for confirmation
#   ./infra/teardown.sh --yes
set -euo pipefail
source "$(dirname "$0")/lib.sh"
require az
load_env
if [[ "${1:-}" != "--yes" ]]; then
  read -r -p "Delete resource group $RESOURCE_GROUP, demo service principals and local secrets? [y/N] " ans
  [[ "$ans" =~ ^[Yy]$ ]] || { echo "aborted"; exit 1; }
fi
az account set --subscription "$AZURE_SUBSCRIPTION_ID"

for cid in "${DEV_A_CLIENT_ID:-}" "${DEV_B_CLIENT_ID:-}" "${NOROLE_CLIENT_ID:-}"; do
  if [[ -n "$cid" ]]; then az ad app delete --id "$cid" && ok "deleted demo app registration $cid" || warn "could not delete $cid"; fi
done
if [[ -n "${GITHUB_OIDC_APP_ID:-}" ]]; then
  az ad app delete --id "$GITHUB_OIDC_APP_ID" && ok "deleted GitHub OIDC app" || warn "could not delete GitHub OIDC app"
fi

if az group exists -n "$RESOURCE_GROUP" | grep -q true; then
  log "Deleting resource group $RESOURCE_GROUP (takes several minutes)"
  az group delete -n "$RESOURCE_GROUP" --yes
fi
az cognitiveservices account purge -l "$LOCATION" -g "$RESOURCE_GROUP" -n "$FOUNDRY_ACCOUNT" 2>/dev/null \
  && ok "purged soft-deleted Foundry account" || true

rm -f "$KIT_INFRA_DIR/.secrets.env" "$KIT_INFRA_DIR/.env.generated" "$KIT_INFRA_DIR/developers.csv"
rm -rf "$KIT_INFRA_DIR/.work" "$KIT_ROOT/vscode-github-copilot/out"
ok "teardown complete (infra/.env kept)"
warn "The AI Gateway itself may keep a soft-delete record; a new deployment with the same name may need a new SUFFIX."
