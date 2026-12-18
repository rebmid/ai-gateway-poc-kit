#!/usr/bin/env bash
# Create a read-only identity for the GitHub Actions "AI provenance" workflow (OIDC, no secrets):
# Entra app + service principal + federated credentials (main branch and pull requests) + Log Analytics Reader.
#   ./infra/setup-github-oidc.sh <github-org>/<repo>
set -euo pipefail
source "$(dirname "$0")/lib.sh"
require az jq
load_env
REPO="${1:?usage: setup-github-oidc.sh <org>/<repo>}"
APP_NAME="gh-${REPO//\//-}-ai-provenance"

APP_ID="$(az ad app list --display-name "$APP_NAME" --query '[0].appId' -o tsv)"
if [[ -z "$APP_ID" ]]; then
  APP_ID="$(az ad app create --display-name "$APP_NAME" --query appId -o tsv)"
  ok "created app $APP_NAME ($APP_ID)"
fi
az ad sp show --id "$APP_ID" -o none 2>/dev/null || az ad sp create --id "$APP_ID" -o none
SP_OID="$(az ad sp show --id "$APP_ID" --query id -o tsv)"

add_fic() { # name subject
  local current
  current="$(az ad app federated-credential list --id "$APP_ID" --query "[?name=='$1'] | [0].subject" -o tsv)"
  if [[ "$current" == "$2" ]]; then ok "federated credential $1 -> $2 exists"; return; fi
  jq -n --arg n "$1" --arg s "$2" \
    '{name:$n, issuer:"https://token.actions.githubusercontent.com", subject:$s, audiences:["api://AzureADTokenExchange"]}' \
    > "$KIT_INFRA_DIR/.work/fic-$1.json"
  if [[ -n "$current" ]]; then
    az ad app federated-credential update --id "$APP_ID" --federated-credential-id "$1" --parameters @"$KIT_INFRA_DIR/.work/fic-$1.json" -o none
    ok "federated credential $1 updated: $current -> $2"
  else
    az ad app federated-credential create --id "$APP_ID" --parameters @"$KIT_INFRA_DIR/.work/fic-$1.json" -o none
    ok "federated credential $1 -> $2"
  fi
}
mkdir -p "$KIT_INFRA_DIR/.work"
# GitHub's OIDC subject prefix depends on the repo: newer repos default to immutable IDs
# (repo:<owner>@<owner-id>/<repo>@<repo-id>), older ones use repo:<owner>/<repo>. Ask GitHub when gh is available.
SUB_PREFIX="repo:${REPO}"
if command -v gh >/dev/null 2>&1; then
  p="$(gh api "repos/${REPO}/actions/oidc/customization/sub" --jq '.sub_claim_prefix // empty' 2>/dev/null || true)"
  [[ -n "$p" ]] && SUB_PREFIX="$p"
fi
ok "OIDC subject prefix: $SUB_PREFIX"
add_fic main "${SUB_PREFIX}:ref:refs/heads/main"
add_fic pull-request "${SUB_PREFIX}:pull_request"

assign_role "$SP_OID" ServicePrincipal "$ROLE_LOG_ANALYTICS_READER" "$LAW_ID"
persist GITHUB_OIDC_APP_ID "$APP_ID"

cat <<EOF

Set these repository variables (not secrets; nothing here is sensitive):
  gh variable set AZURE_CLIENT_ID       --repo $REPO --body "$APP_ID"
  gh variable set AZURE_TENANT_ID       --repo $REPO --body "$AZURE_TENANT_ID"
  gh variable set AZURE_SUBSCRIPTION_ID --repo $REPO --body "$AZURE_SUBSCRIPTION_ID"
  gh variable set LAW_WORKSPACE_ID      --repo $REPO --body "$LAW_CUSTOMER_ID"
EOF
if command -v gh >/dev/null 2>&1 && [[ "${APPLY_GH_VARIABLES:-false}" == "true" ]]; then
  gh variable set AZURE_CLIENT_ID --repo "$REPO" --body "$APP_ID"
  gh variable set AZURE_TENANT_ID --repo "$REPO" --body "$AZURE_TENANT_ID"
  gh variable set AZURE_SUBSCRIPTION_ID --repo "$REPO" --body "$AZURE_SUBSCRIPTION_ID"
  gh variable set LAW_WORKSPACE_ID --repo "$REPO" --body "$LAW_CUSTOMER_ID"
  ok "repository variables set"
fi
