#!/usr/bin/env bash
# End-to-end deployment of the Contoso AI gateway demo environment.
# Idempotent: re-running skips what exists and re-applies configuration.
#
#   ./infra/deploy.sh                    # everything
#   ./infra/deploy.sh --post-provision   # after `azd provision` (skips provider registration and RG creation)
#   ./infra/deploy.sh --skip-identities --skip-policies
set -euo pipefail
source "$(dirname "$0")/lib.sh"

POST_PROVISION=false; SKIP_IDENTITIES=false; SKIP_POLICIES=false; SKIP_TELEMETRY=false
for arg in "$@"; do
  case "$arg" in
    --post-provision)  POST_PROVISION=true ;;
    --skip-identities) SKIP_IDENTITIES=true ;;
    --skip-policies)   SKIP_POLICIES=true ;;
    --skip-telemetry)  SKIP_TELEMETRY=true ;;
    -h|--help) sed -n '2,8p' "$0"; exit 0 ;;
    *) die "unknown argument: $arg" ;;
  esac
done

require az jq curl
load_env
mkdir -p "$KIT_INFRA_DIR/.work"

# --------------------------------------------------------------------------- 0. tooling and context
log "Azure context"
az account set --subscription "$AZURE_SUBSCRIPTION_ID"
TENANT="$(az account show --query tenantId -o tsv)"
persist AZURE_TENANT_ID "$TENANT"
if ! az aigateway version >/dev/null 2>&1; then
  if [[ "${AUTO_INSTALL_AIGW_EXTENSION:-false}" == "true" ]]; then
    log "Installing the aigateway Azure CLI extension (published installer verifies the wheel SHA-256)"
    curl -fsSL https://aka.ms/aigateway-cli-install -o "$KIT_INFRA_DIR/.work/install-aigw.sh"
    sh "$KIT_INFRA_DIR/.work/install-aigw.sh"
  else
    die "az aigateway extension missing. Install: curl -fsSL https://aka.ms/aigateway-cli-install | sh (or set AUTO_INSTALL_AIGW_EXTENSION=true)"
  fi
fi
ok "aigateway extension: $(az aigateway version -o tsv 2>/dev/null | tr '\n' ' ')"

if [[ "$POST_PROVISION" == "false" ]]; then
  log "Registering resource providers (no-op when already registered)"
  for ns in Microsoft.ApiManagement Microsoft.CognitiveServices Microsoft.Insights Microsoft.OperationalInsights Microsoft.ManagedIdentity Microsoft.Monitor; do
    az provider register --namespace "$ns" -o none || warn "could not register $ns"
  done

  # ------------------------------------------------------------------------- 1. resource group
  log "Resource group $RESOURCE_GROUP in $LOCATION"
  az group create -n "$RESOURCE_GROUP" -l "$LOCATION" -o none
fi
# Every step below is show-or-create, so it is safe after `azd provision` too (it fills in what Bicep skipped).
{
  # ------------------------------------------------------------------------- 2. Foundry + model deployments
  log "Foundry account $FOUNDRY_ACCOUNT"
  if ! az cognitiveservices account show -g "$RESOURCE_GROUP" -n "$FOUNDRY_ACCOUNT" -o none 2>/dev/null; then
    # VERIFY: --allow-project-management requires a recent az CLI; drop it if your CLI rejects it (models still deploy).
    az cognitiveservices account create -g "$RESOURCE_GROUP" -n "$FOUNDRY_ACCOUNT" -l "$LOCATION" \
      --kind AIServices --sku S0 --custom-domain "$FOUNDRY_ACCOUNT" --allow-project-management true --yes -o none
  fi
  ok "Foundry account ready"

  resolve_version() { # name format explicit-version
    if [[ -n "$3" ]]; then printf '%s' "$3"; return; fi
    { az cognitiveservices model list -l "$LOCATION" \
        --query "[?model.name=='$1' && model.format=='$2'].model.version" -o tsv 2>/dev/null || true; } | sort -r | head -n1
  }

  deploy_model() { # deployment-name format version sku capacity
    local name="$1" fmt="$2" ver sku="$4" cap="$5"
    if az cognitiveservices account deployment show -g "$RESOURCE_GROUP" -n "$FOUNDRY_ACCOUNT" --deployment-name "$name" -o none 2>/dev/null; then
      ok "deployment $name exists"; return 0
    fi
    ver="$(resolve_version "$name" "$fmt" "$3")"
    if [[ -z "$ver" ]]; then warn "no $fmt version of $name found in $LOCATION; skipping (set its *_VERSION in .env)"; return 1; fi
    log "Deploying $name ($fmt $ver, $sku x$cap)"
    az cognitiveservices account deployment create -g "$RESOURCE_GROUP" -n "$FOUNDRY_ACCOUNT" \
      --deployment-name "$name" --model-name "$name" --model-version "$ver" --model-format "$fmt" \
      --sku-name "$sku" --sku-capacity "$cap" -o none && ok "deployment $name created"
  }

  deploy_model "$MODEL_1_NAME" "$MODEL_1_FORMAT" "${MODEL_1_VERSION:-}" "$MODEL_1_SKU" "$MODEL_1_CAPACITY" || die "primary model is required"
  if deploy_model "$MODEL_2_NAME" "$MODEL_2_FORMAT" "${MODEL_2_VERSION:-}" "$MODEL_2_SKU" "$MODEL_2_CAPACITY"; then
    persist MODEL_2_DEPLOYED "true"
  else
    persist MODEL_2_DEPLOYED "false"
  fi
  if [[ "${DEPLOY_COPILOT_MODEL:-true}" == "true" ]]; then
    # GitHub Copilot model (lab 24: gpt-6.1-sol, version 2026-09-29, 100k TPM). VERIFY: available in $LOCATION.
    # Fallback: set COPILOT_MODEL_NAME/COPILOT_MODEL_VERSION to any GPT-5-class model with tool calling and streaming.
    if deploy_model "${COPILOT_MODEL_NAME:-gpt-6.1-sol}" "${COPILOT_MODEL_FORMAT:-OpenAI}" "${COPILOT_MODEL_VERSION:-}" \
         "${COPILOT_MODEL_SKU:-GlobalStandard}" "${COPILOT_MODEL_CAPACITY:-100}"; then
      persist COPILOT_MODEL_DEPLOYED "true"
    else
      persist COPILOT_MODEL_DEPLOYED "false"
      warn "Copilot model ${COPILOT_MODEL_NAME:-gpt-6.1-sol} not deployed: demo 3 can still run on the simulator with another model"
    fi
  fi

  # ------------------------------------------------------------------------- 3. AI Gateway
  log "AI Gateway $GATEWAY_NAME"
  if ! az aigateway show -g "$RESOURCE_GROUP" -n "$GATEWAY_NAME" -o none 2>/dev/null; then
    az aigateway create -g "$RESOURCE_GROUP" -n "$GATEWAY_NAME" -l "$LOCATION" --system-assigned true -o none
  fi
  [[ "$(az aigateway show -g "$RESOURCE_GROUP" -n "$GATEWAY_NAME" --query type -o tsv)" == "Microsoft.ApiManagement/aigateways" ]] \
    || die "resource $GATEWAY_NAME is not a Microsoft.ApiManagement/aigateways resource"
  ok "gateway ready"

  # ------------------------------------------------------------------------- 4. Log Analytics + App Insights
  log "Log Analytics $LAW_NAME and Application Insights $APPI_NAME"
  az monitor log-analytics workspace show -g "$RESOURCE_GROUP" -n "$LAW_NAME" -o none 2>/dev/null \
    || az monitor log-analytics workspace create -g "$RESOURCE_GROUP" -n "$LAW_NAME" -l "$LOCATION" -o none
  az monitor app-insights component show -g "$RESOURCE_GROUP" -a "$APPI_NAME" -o none 2>/dev/null \
    || az monitor app-insights component create -g "$RESOURCE_GROUP" -a "$APPI_NAME" -l "$LOCATION" \
         --kind web --application-type web --workspace "$LAW_NAME" -o none
  ok "monitoring resources ready"

  # ------------------------------------------------------------------------- 5. agent managed identity
  log "User-assigned managed identity $AGENT_IDENTITY_NAME (the hosted support agent's identity)"
  az identity show -g "$RESOURCE_GROUP" -n "$AGENT_IDENTITY_NAME" -o none 2>/dev/null \
    || az identity create -g "$RESOURCE_GROUP" -n "$AGENT_IDENTITY_NAME" -l "$LOCATION" -o none
}

# --------------------------------------------------------------------------- 6. discover IDs
GATEWAY_ID="$(gateway_id)"; persist GATEWAY_ID "$GATEWAY_ID"
AI_GATEWAY_URL="$(gateway_url)"; persist AI_GATEWAY_URL "$AI_GATEWAY_URL"
persist GATEWAY_NAME "$GATEWAY_NAME"
FOUNDRY_ID="$(az cognitiveservices account show -g "$RESOURCE_GROUP" -n "$FOUNDRY_ACCOUNT" --query id -o tsv)"; persist FOUNDRY_ID "$FOUNDRY_ID"
LAW_ID="$(az monitor log-analytics workspace show -g "$RESOURCE_GROUP" -n "$LAW_NAME" --query id -o tsv)"; persist LAW_ID "$LAW_ID"
persist LAW_CUSTOMER_ID "$(az monitor log-analytics workspace show -g "$RESOURCE_GROUP" -n "$LAW_NAME" --query customerId -o tsv)"
APPI_ID="$(az monitor app-insights component show -g "$RESOURCE_GROUP" -a "$APPI_NAME" --query id -o tsv)"; persist APPI_ID "$APPI_ID"
persist_secret APPLICATIONINSIGHTS_CONNECTION_STRING "$(az monitor app-insights component show -g "$RESOURCE_GROUP" -a "$APPI_NAME" --query connectionString -o tsv)"
persist AGENT_MI_PRINCIPAL_ID "$(az identity show -g "$RESOURCE_GROUP" -n "$AGENT_IDENTITY_NAME" --query principalId -o tsv)"
persist AGENT_MI_CLIENT_ID "$(az identity show -g "$RESOURCE_GROUP" -n "$AGENT_IDENTITY_NAME" --query clientId -o tsv)"
ok "gateway runtime URL: $AI_GATEWAY_URL"

# --------------------------------------------------------------------------- 7. import Foundry models + aliases
log "Importing Foundry deployments into provider $MODEL_PROVIDER_NAME (grants the gateway identity Foundry User)"
if az aigateway model-provider show -g "$RESOURCE_GROUP" --gateway-name "$GATEWAY_NAME" -n "$MODEL_PROVIDER_NAME" -o none 2>/dev/null; then
  # VERIFY: `model-provider sync` flags (documented with --dry-run; apply = same command without it).
  az aigateway model-provider sync -g "$RESOURCE_GROUP" --gateway-name "$GATEWAY_NAME" -n "$MODEL_PROVIDER_NAME" -o none \
    || warn "provider sync failed; existing model registrations are kept"
else
  az aigateway model-provider import -g "$RESOURCE_GROUP" --gateway-name "$GATEWAY_NAME" \
    -n "$MODEL_PROVIDER_NAME" --foundry-resource-id "$FOUNDRY_ID" -o none
fi

az aigateway model list -g "$RESOURCE_GROUP" --gateway-name "$GATEWAY_NAME" --provider-name "$MODEL_PROVIDER_NAME" -o json \
  > "$KIT_INFRA_DIR/.work/models.json"
model_id_for() { # deployment name -> gateway model registration ARM id
  jq -r --arg d "$1" '[ .[] | select(.name == $d
        or (.properties.deployment.modelName // "") == $d
        or ((.properties.deployment.resourceId // "") | endswith("/deployments/" + $d))) ][0].id // empty' \
    "$KIT_INFRA_DIR/.work/models.json"
}

MODEL_1_ID="$(model_id_for "$MODEL_1_NAME")"; [[ -n "$MODEL_1_ID" ]] || die "model $MODEL_1_NAME not registered on the gateway"
persist MODEL_1_ID "$MODEL_1_ID"
MODEL_2_ID="$(model_id_for "$MODEL_2_NAME")"
if [[ -z "$MODEL_2_ID" ]]; then
  warn "$MODEL_2_NAME not registered; chat-premium and the alias swap fall back to $MODEL_1_NAME"
  MODEL_2_ID="$MODEL_1_ID"
fi
persist MODEL_2_ID "$MODEL_2_ID"

set_alias() { # alias model-id
  # VERIFY: `model-alias set` (create-or-update) accepts the same flags as `model-alias create`.
  az aigateway model-alias set -g "$RESOURCE_GROUP" --gateway-name "$GATEWAY_NAME" -n "$1" --routing-name "$1" \
    --backend-model resource-id="$2" priority=0 weight=100 -o none && ok "alias $1 -> ${2##*/}"
}
log "Publishing aliases"
set_alias "$ALIAS_CHAT"        "$MODEL_1_ID"
set_alias "$ALIAS_PREMIUM"     "$MODEL_2_ID"
set_alias "$ALIAS_DEMO_TPM"    "$MODEL_1_ID"
set_alias "$ALIAS_DEMO_BUDGET" "$MODEL_1_ID"
COPILOT_ALIAS_READY=false
if [[ "${DEPLOY_COPILOT_MODEL:-true}" == "true" ]]; then
  # The alias carries the model's well-known name, so GitHub Copilot applies its known prompts and token sizes.
  C_ID="$(model_id_for "${COPILOT_MODEL_NAME:-gpt-6.1-sol}")"
  if [[ -n "$C_ID" ]]; then
    persist COPILOT_MODEL_ID "$C_ID"
    set_alias "${COPILOT_MODEL_NAME:-gpt-6.1-sol}" "$C_ID" && COPILOT_ALIAS_READY=true
  else
    warn "${COPILOT_MODEL_NAME:-gpt-6.1-sol} not registered on the gateway; Copilot alias, policies and keys skipped"
  fi
fi

# --------------------------------------------------------------------------- 8. telemetry exporter + claims
if [[ "$SKIP_TELEMETRY" == "false" ]]; then
  log "Telemetry: OpenTelemetry exporter to Application Insights"
  EXPORTER="$(az aigateway telemetry-exporter list -g "$RESOURCE_GROUP" --gateway-name "$GATEWAY_NAME" \
              --query "[?properties.telemetryExporterType=='OpenTelemetry'] | [0].name" -o tsv 2>/dev/null || true)"
  if [[ -z "$EXPORTER" && -n "${OTLP_LOGS_ENDPOINT:-}" ]]; then
    # VERIFY: CLI path. Endpoints and the DCR come from the App Insights OTLP configuration; the gateway identity
    # needs Monitoring Metrics Publisher on that DCR before data flows.
    jq -n --arg l "$OTLP_LOGS_ENDPOINT" --arg t "$OTLP_TRACES_ENDPOINT" --arg m "$OTLP_METRICS_ENDPOINT" --arg a "$OTLP_AUDIENCE" \
      '{logsEndpoint:$l, tracesEndpoint:$t, metricsEndpoint:$m, credentials:{managedIdentity:{resource:$a}}}' > "$KIT_INFRA_DIR/.work/otlp.json"
    jq -n --arg id "$APPI_ID" '{resourceId:$id}' > "$KIT_INFRA_DIR/.work/appi-link.json"
    az aigateway telemetry-exporter create -g "$RESOURCE_GROUP" --gateway-name "$GATEWAY_NAME" -n "$TELEMETRY_EXPORTER_NAME" \
      --kind OpenTelemetry --open-telemetry @"$KIT_INFRA_DIR/.work/otlp.json" \
      --application-insights @"$KIT_INFRA_DIR/.work/appi-link.json" --payload-capture false -o none
    EXPORTER="$TELEMETRY_EXPORTER_NAME"
  fi
  if [[ -z "$EXPORTER" ]]; then
    warn "No OpenTelemetry exporter yet. Do this once in the portal (2 minutes):"
    cat <<EOF
    1. Open https://ai.gateway.azure.com, select gateway $GATEWAY_NAME, then Monitoring > Configure.
    2. Destination: Existing Azure Application Insights resource -> $APPI_NAME.
    3. Authentication: system-assigned managed identity. Keep "Include recommended token claims" selected.
    4. Payload capture (if the wizard shows it): OFF. Apply. Then re-run: ./infra/deploy.sh --post-provision --skip-identities --skip-policies
EOF
  else
    ok "exporter: $EXPORTER"
    persist TELEMETRY_EXPORTER_NAME "$EXPORTER"
    # Claims: tid+oid on all signals (bounded: one value per developer); app claims on logs+traces only.
    # The session ID is NEVER a metric dimension; it isn't a claim and isn't exported as an attribute.
    jq -n --arg upn "${EXPORT_UPN_CLAIM_TO_LOGS:-false}" '{attributes: ([
        {source:{kind:"claims",value:"tid"},   signals:["logs","traces","metrics"]},
        {source:{kind:"claims",value:"oid"},   signals:["logs","traces","metrics"]},
        {source:{kind:"claims",value:"appid"}, signals:["logs","traces"]},
        {source:{kind:"claims",value:"azp"},   signals:["logs","traces"]}
      ] + (if $upn == "true" then [{source:{kind:"claims",value:"upn"}, signals:["logs"]}] else [] end))}' \
      > "$KIT_INFRA_DIR/.work/telemetry.json"
    az aigateway telemetry-exporter update -g "$RESOURCE_GROUP" --gateway-name "$GATEWAY_NAME" -n "$EXPORTER" \
      --telemetry @"$KIT_INFRA_DIR/.work/telemetry.json" -o none && ok "token-claim attributes set (tid, oid, appid, azp)"
  fi
fi

# --------------------------------------------------------------------------- 9. identities + runtime roles
if [[ "$SKIP_IDENTITIES" == "false" ]]; then
  log "Identities and runtime roles (keyless access)"
  PRESENTER_OID="$(az ad signed-in-user show --query id -o tsv 2>/dev/null || true)"
  [[ -n "$PRESENTER_OID" ]] && persist PRESENTER_OBJECT_ID "$PRESENTER_OID"

  ensure_sp() { # KEY display-name
    local key="$1" name="$2" cid json oid
    case "$key" in
      DEV_A) cid="${DEV_A_CLIENT_ID:-}" ;;
      DEV_B) cid="${DEV_B_CLIENT_ID:-}" ;;
      NOROLE) cid="${NOROLE_CLIENT_ID:-}" ;;
      *) cid="" ;;
    esac
    if [[ -z "$cid" ]]; then
      if [[ "${CREATE_DEMO_SERVICE_PRINCIPALS:-true}" != "true" ]]; then warn "$key: no client ID and SP creation disabled"; return 0; fi
      log "Creating service principal $name (no Azure role; secret stored in infra/.secrets.env)"
      json="$(az ad sp create-for-rbac --name "$name" --years 1 -o json)"
      persist_secret "${key}_CLIENT_ID" "$(jq -r .appId <<<"$json")"
      persist_secret "${key}_CLIENT_SECRET" "$(jq -r .password <<<"$json")"
      cid="$(jq -r .appId <<<"$json")"
    fi
    oid="$(az ad sp show --id "$cid" --query id -o tsv)"
    persist "${key}_OBJECT_ID" "$oid"
    ok "$key = $name (object id $oid)"
  }
  ensure_sp DEV_A  "sp-${NAME_PREFIX}-aigw-dev-a"
  ensure_sp DEV_B  "sp-${NAME_PREFIX}-aigw-dev-b"
  ensure_sp NOROLE "sp-${NAME_PREFIX}-aigw-no-role"
  load_env

  WS_SCOPE="$GATEWAY_ID/workspaces/default"
  alias_scope() { printf '%s/workspaces/default/aliases/%s' "$GATEWAY_ID" "$1"; }

  [[ -n "${PRESENTER_OBJECT_ID:-}" ]] && assign_role "$PRESENTER_OBJECT_ID" User "$ROLE_AIGW_USER" "$WS_SCOPE"
  [[ -n "${PRESENTER_OBJECT_ID:-}" ]] && assign_role "$PRESENTER_OBJECT_ID" User "$ROLE_LOG_ANALYTICS_READER" "$LAW_ID"
  [[ -n "${DEV_A_OBJECT_ID:-}" ]] && assign_role "$DEV_A_OBJECT_ID" ServicePrincipal "$ROLE_AIGW_MODELS_USER" "$WS_SCOPE"
  if [[ -n "${DEV_B_OBJECT_ID:-}" ]]; then
    # Dev B: alias-scoped grants only. No chat-premium -> 403 in demo 1 (least privilege per alias).
    for a in "$ALIAS_CHAT" "$ALIAS_DEMO_TPM" "$ALIAS_DEMO_BUDGET"; do
      assign_role "$DEV_B_OBJECT_ID" ServicePrincipal "$ROLE_AIGW_MODELS_USER" "$(alias_scope "$a")"
    done
  fi
  [[ -n "${AGENT_MI_PRINCIPAL_ID:-}" ]] && assign_role "$AGENT_MI_PRINCIPAL_ID" ServicePrincipal "$ROLE_AIGW_MODELS_USER" "$(alias_scope "$ALIAS_CHAT")"
  # NOROLE gets nothing on purpose (demo 1 negative test -> 403).

  # Developer directory for chargeback: caller (Entra object ID, or "api-key:<key name>") -> name/team. No secrets.
  # vscode-github-copilot/new-developer-key.sh appends one "api-key:copilot-<developer>" row per Copilot key.
  {
    echo "caller,developer,team,kind"
    [[ -n "${PRESENTER_OBJECT_ID:-}" ]] && echo "${PRESENTER_OBJECT_ID},Presenter (Wael),${PRESENTER_TEAM:-platform},user"
    [[ -n "${DEV_A_OBJECT_ID:-}" ]] && echo "${DEV_A_OBJECT_ID},${DEV_A_DISPLAY},${DEV_A_TEAM},sp"
    [[ -n "${DEV_B_OBJECT_ID:-}" ]] && echo "${DEV_B_OBJECT_ID},${DEV_B_DISPLAY},${DEV_B_TEAM},sp"
    [[ -n "${AGENT_MI_PRINCIPAL_ID:-}" ]] && echo "${AGENT_MI_PRINCIPAL_ID},Support agent (managed identity),support-ops,mi"
  } > "$KIT_INFRA_DIR/developers.csv"
  ok "wrote infra/developers.csv"
  warn "RBAC propagation can take up to 5-10 minutes before keyless calls succeed."
fi

# --------------------------------------------------------------------------- 10. demo policies
if [[ "$SKIP_POLICIES" == "false" ]]; then
  log "Applying demo policies"
  bash "$KIT_ROOT/demo2-policy-cost/policies/apply-policies.sh"
fi

# --------------------------------------------------------------------------- 10b. GitHub Copilot developer keys
if [[ "$SKIP_POLICIES" == "false" && "${COPILOT_ALIAS_READY:-false}" == "true" ]]; then
  log "GitHub Copilot: per-developer runtime keys on alias ${COPILOT_MODEL_NAME:-gpt-6.1-sol}"
  for key in ${COPILOT_DEV_KEYS:-copilot-dev-a copilot-dev-b copilot-lead-c}; do
    budget="${COPILOT_DAILY_BUDGET_USD:-10}"
    [[ "$key" == *lead* ]] && budget="${COPILOT_LEAD_DAILY_BUDGET_USD:-25}"
    # --save-local keeps the demo secrets in infra/.secrets.env (chmod 600) for the simulator and seed traffic only.
    bash "$KIT_ROOT/vscode-github-copilot/new-developer-key.sh" "$key" --daily-budget "$budget" --save-local \
      || warn "key $key not configured (see RUNBOOK verify items for the api-key CLI)"
  done
  load_env
fi

# --------------------------------------------------------------------------- 11. smoke test
log "Smoke test (presenter, keyless)"
TOKEN="$(az account get-access-token --scope https://ai.gateway.azure.com/Data.All --query accessToken -o tsv 2>/dev/null || true)"
if [[ -n "$TOKEN" ]]; then
  CODE="$(curl -sS -o "$KIT_INFRA_DIR/.work/smoke.json" -w '%{http_code}' \
    "$AI_GATEWAY_URL/default/models/openai/v1/chat/completions" \
    -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" -H "x-ai-session-id: deploy-smoke-test" \
    -d "{\"model\":\"$ALIAS_CHAT\",\"messages\":[{\"role\":\"user\",\"content\":\"Reply with: gateway ok\"}],\"max_completion_tokens\":200}" || true)"
  if [[ "$CODE" == "200" ]]; then ok "HTTP 200 via alias $ALIAS_CHAT -> $(jq -r .model "$KIT_INFRA_DIR/.work/smoke.json")"
  else warn "HTTP $CODE (403 right after deploy usually means RBAC is still propagating): $(head -c 300 "$KIT_INFRA_DIR/.work/smoke.json")"; fi
else
  warn "could not get an Entra token for https://ai.gateway.azure.com/Data.All"
fi

COPILOT_SMOKE_KEY="${AIGW_KEY_COPILOT_DEV_A:-}"
if [[ "${COPILOT_ALIAS_READY:-false}" == "true" && -n "$COPILOT_SMOKE_KEY" ]]; then
  log "Smoke test (GitHub Copilot path: Responses API, runtime key copilot-dev-a, x-ai-client header)"
  # Same URL, model, API and header that VS Code sends. The key is read from infra/.secrets.env and never printed.
  CODE="$(curl -sS -o "$KIT_INFRA_DIR/.work/smoke-copilot.json" -w '%{http_code}' \
    "$AI_GATEWAY_URL/default/models/openai/v1/responses" \
    -H "Authorization: Bearer $COPILOT_SMOKE_KEY" -H "Content-Type: application/json" \
    -H "x-ai-client: ${COPILOT_CLIENT_HEADER:-vscode-github-copilot}" \
    -d "{\"model\":\"${COPILOT_MODEL_NAME:-gpt-6.1-sol}\",\"input\":\"Reply with: copilot path ok\",\"max_output_tokens\":200}" || true)"
  if [[ "$CODE" == "200" ]]; then ok "HTTP 200 via /responses, alias ${COPILOT_MODEL_NAME:-gpt-6.1-sol}, key copilot-dev-a"
  else warn "Copilot path HTTP $CODE: $(head -c 300 "$KIT_INFRA_DIR/.work/smoke-copilot.json")"; fi
fi

log "Done. Values written to infra/.env.generated (and secrets to infra/.secrets.env)."
