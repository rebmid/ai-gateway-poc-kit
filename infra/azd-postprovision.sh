#!/usr/bin/env bash
# azd postprovision hook: map azd outputs to infra/.env names, then run the CLI configuration steps.
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
[[ -f "$DIR/.env" ]] || cp "$DIR/.env.sample" "$DIR/.env"
{
  echo "AZURE_SUBSCRIPTION_ID=\"${AZURE_SUBSCRIPTION_ID}\""
  echo "RESOURCE_GROUP=\"${AZURE_RESOURCE_GROUP}\""
  echo "LOCATION=\"${AZURE_LOCATION}\""
  echo "GATEWAY_NAME=\"${GATEWAY_NAME}\""
  echo "FOUNDRY_ACCOUNT=\"${FOUNDRY_ACCOUNT}\""
  echo "LAW_NAME=\"${LAW_NAME}\""
  echo "APPI_NAME=\"${APPI_NAME}\""
  echo "AGENT_IDENTITY_NAME=\"${AGENT_IDENTITY_NAME}\""
} > "$DIR/.env.azd"
exec bash "$DIR/deploy.sh" --post-provision
