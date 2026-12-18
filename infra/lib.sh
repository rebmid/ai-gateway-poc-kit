#!/usr/bin/env bash
# Shared helpers for the demo kit scripts. Source it; don't execute it.
# shellcheck disable=SC2034

KIT_INFRA_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
KIT_ROOT="$(cd "$KIT_INFRA_DIR/.." && pwd)"
AIGW_API_VERSION="${AIGW_API_VERSION:-2026-11-01}"

# Built-in AI Gateway runtime roles (lab 11)
ROLE_AIGW_USER="caad7a21-134e-43f4-a550-c5ffc17e051c"         # AI Gateway User: models + tools
ROLE_AIGW_MODELS_USER="a6b68e3d-a1f0-4c60-8678-237c050cf4ea"  # AI Gateway Models User: models only
ROLE_LOG_ANALYTICS_READER="73c42c96-874c-492b-b04d-ab87d138a893"

c_blue=$'\033[1;34m'; c_green=$'\033[1;32m'; c_yellow=$'\033[1;33m'; c_red=$'\033[1;31m'; c_off=$'\033[0m'
log()  { printf '%s==>%s %s\n' "$c_blue" "$c_off" "$*"; }
ok()   { printf '%s ok%s %s\n' "$c_green" "$c_off" "$*"; }
warn() { printf '%swarn%s %s\n' "$c_yellow" "$c_off" "$*" >&2; }
die()  { printf '%sfail%s %s\n' "$c_red" "$c_off" "$*" >&2; exit 1; }

require() {
  local t
  for t in "$@"; do command -v "$t" >/dev/null 2>&1 || die "missing tool: $t"; done
}

load_env() {
  local f
  for f in "$KIT_INFRA_DIR/.env" "$KIT_INFRA_DIR/.env.azd" "$KIT_INFRA_DIR/.env.generated" "$KIT_INFRA_DIR/.secrets.env"; do
    if [[ -f "$f" ]]; then
      set -a
      # shellcheck disable=SC1090
      source "$f"
      set +a
    fi
  done
  [[ -f "$KIT_INFRA_DIR/.env" ]] || die "infra/.env not found. Run: cp infra/.env.sample infra/.env and edit it."
  derive_names
}

derive_names() {
  if [[ -z "${SUFFIX:-}" ]]; then
    local hasher="sha1sum"; command -v sha1sum >/dev/null 2>&1 || hasher="shasum"
    SUFFIX="$(printf '%s' "${AZURE_SUBSCRIPTION_ID:-local}" | $hasher | cut -c1-5)"
  fi
  GATEWAY_NAME="${GATEWAY_NAME:-${NAME_PREFIX}-aigw-${SUFFIX}}"
  FOUNDRY_ACCOUNT="${FOUNDRY_ACCOUNT:-${NAME_PREFIX}foundry${SUFFIX}}"
  LAW_NAME="${LAW_NAME:-${NAME_PREFIX}-law-${SUFFIX}}"
  APPI_NAME="${APPI_NAME:-${NAME_PREFIX}-appi-${SUFFIX}}"
  AGENT_IDENTITY_NAME="${AGENT_IDENTITY_NAME:-id-${NAME_PREFIX}-support-agent}"
  AI_GATEWAY_LABEL="${AI_GATEWAY_LABEL:-$GATEWAY_NAME}"
  export SUFFIX GATEWAY_NAME FOUNDRY_ACCOUNT LAW_NAME APPI_NAME AGENT_IDENTITY_NAME AI_GATEWAY_LABEL
}

# Write or replace KEY="VALUE" in infra/.env.generated (idempotent).
persist() {
  local key="$1" value="$2" file="$KIT_INFRA_DIR/.env.generated"
  touch "$file"
  if grep -q "^${key}=" "$file"; then
    local tmp; tmp="$(mktemp "$KIT_INFRA_DIR/.envgen.XXXXXX")"
    grep -v "^${key}=" "$file" > "$tmp" || true
    mv "$tmp" "$file"
  fi
  printf '%s="%s"\n' "$key" "$value" >> "$file"
  export "$key=$value"
}

persist_secret() {
  local key="$1" value="$2" file="$KIT_INFRA_DIR/.secrets.env"
  touch "$file"; chmod 600 "$file"
  if grep -q "^${key}=" "$file"; then
    local tmp; tmp="$(mktemp "$KIT_INFRA_DIR/.secrets.XXXXXX")"
    grep -v "^${key}=" "$file" > "$tmp" || true
    mv "$tmp" "$file"; chmod 600 "$file"
  fi
  printf '%s="%s"\n' "$key" "$value" >> "$file"
  export "$key=$value"
}

gateway_id() {
  az aigateway show -g "$RESOURCE_GROUP" -n "$GATEWAY_NAME" --query id -o tsv
}

gateway_url() {
  printf 'https://%s' "$(az aigateway show -g "$RESOURCE_GROUP" -n "$GATEWAY_NAME" --query properties.frontend.defaultHostname -o tsv)"
}

alias_arm_url() {
  # VERIFY: alias child path "workspaces/default/aliases/<alias>" (role scopes in lab 11 use this path).
  printf 'https://management.azure.com%s/workspaces/default/aliases/%s?api-version=%s' "$(gateway_id)" "$1" "$AIGW_API_VERSION"
}

# Idempotent role assignment. Args: principal-object-id principal-type role-id scope
assign_role() {
  local oid="$1" ptype="$2" role="$3" scope="$4" existing
  existing="$(az role assignment list --assignee "$oid" --role "$role" --scope "$scope" --query '[0].id' -o tsv 2>/dev/null || true)"
  if [[ -n "$existing" ]]; then ok "role $role already on $oid @ ${scope##*/providers/}"; return 0; fi
  az role assignment create --assignee-object-id "$oid" --assignee-principal-type "$ptype" \
    --role "$role" --scope "$scope" -o none \
    && ok "granted role $role to $oid @ ${scope##*/providers/}" \
    || warn "role assignment failed for $oid (need Owner, User Access Administrator or RBAC Administrator)"
}

# Replace policies of a given id prefix on an alias, keeping all others (PATCH replaces the whole array).
# Args: alias-name json-array-of-new-policies id-prefix-to-replace
merge_alias_policies() {
  local alias="$1" new="$2" prefix="$3" url current merged
  url="$(alias_arm_url "$alias")"
  current="$(az rest --method get --url "$url" --query 'properties.policies' -o json 2>/dev/null || echo '[]')"
  [[ -z "$current" || "$current" == "null" ]] && current='[]'
  # The gateway drops "id" from stored tokenLimit policies, so id-less policies of a type being re-applied are
  # replaced too; otherwise every run would append another copy.
  merged="$(jq -c --argjson new "$new" --arg p "$prefix" \
    '[ .[] | select(.type as $t | (.id // "") as $id
        | if $id == "" then ([$new[].type] | index($t)) == null else ($id | startswith($p) | not) end)
     ] + $new' <<<"$current")"
  az rest --method patch --url "$url" --body "{\"properties\":{\"policies\":$merged}}" -o none \
    && ok "policies on alias $alias: $(jq -r '[.[].id] | join(", ")' <<<"$merged")"
}
