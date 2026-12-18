#!/usr/bin/env bash
# Reset the demo 2 counters between rehearsal and the live run.
# Cost-limit counters are kept per policy ID ("editing the amount keeps accumulated spend"), so this script
# issues NEW policy IDs by bumping DEMO_RUN_ID and re-applying. VERIFY: a new policy ID starts a fresh counter.
# Fallbacks that always work: wait for the next UTC hour (DEMO_COST_PERIOD=hour) or run the demo as another identity.
set -euo pipefail
source "$(cd "$(dirname "$0")/../../infra" && pwd)/lib.sh"
load_env
NEW_RUN="run$(date -u +%m%d%H%M)"
persist DEMO_RUN_ID "$NEW_RUN"
ok "DEMO_RUN_ID=$NEW_RUN"
bash "$(dirname "$0")/apply-policies.sh"
warn "Per-minute token counters also reset by themselves after 60 seconds."
