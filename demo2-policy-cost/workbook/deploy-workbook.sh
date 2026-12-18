#!/usr/bin/env bash
# Build the workbook from the kit's KQL (with the real developer mapping) and deploy it next to the gateway.
set -euo pipefail
source "$(cd "$(dirname "$0")/../../infra" && pwd)/lib.sh"
require az python3
load_env
HERE="$(cd "$(dirname "$0")" && pwd)"
mkdir -p "$KIT_INFRA_DIR/.work"
python3 "$HERE/build_workbook.py" --params-file "$KIT_INFRA_DIR/.work/workbook.parameters.json"
az deployment group create -g "$RESOURCE_GROUP" -n contoso-aigw-workbook -f "$HERE/workbook.bicep" \
  -p @"$KIT_INFRA_DIR/.work/workbook.parameters.json" --query properties.outputs.workbookId.value -o tsv
ok "Workbook deployed: Azure portal > Monitor > Workbooks > 'Contoso - AI Gateway usage, cost and chargeback'"
