#!/usr/bin/env bash
# Create the demo repository "contoso-support-tools": a support-ticket SLA module with a deliberate bug, a test suite,
# the pilot VS Code settings (git.addAICoAuthor), the provenance hooks and the GitHub workflow.
#   ./setup-sample-repo.sh ~/demo/contoso-support-tools [git@github.com:<org>/contoso-support-tools.git] [--key copilot-dev-a]
set -euo pipefail
DEST="${1:?usage: setup-sample-repo.sh <dest-dir> [remote-url] [--key copilot-<developer>]}"; shift
REMOTE=""; KEY="copilot-dev-a"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --key) KEY="$2"; shift 2 ;;
    *) REMOTE="$1"; shift ;;
  esac
done
D3="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
KIT_ROOT="$(cd "$D3/.." && pwd)"
GATEWAY_LABEL="ai-gateway"
for f in "$KIT_ROOT/infra/.env" "$KIT_ROOT/infra/.env.azd" "$KIT_ROOT/infra/.env.generated"; do
  # shellcheck disable=SC1090
  [[ -f "$f" ]] && { set -a; source "$f"; set +a; }
done
GATEWAY_LABEL="${AI_GATEWAY_LABEL:-${GATEWAY_NAME:-$GATEWAY_LABEL}}"

mkdir -p "$DEST/src" "$DEST/tests" "$DEST/.github/workflows" "$DEST/tools/ai-provenance/kql" "$DEST/.vscode"
cd "$DEST"
[[ -d .git ]] || git init -q -b main

: > src/__init__.py
: > tests/__init__.py
cat > src/ticket_sla.py <<'PYEOF'
"""SLA due dates for Contoso support tickets (demo code; fictional SLA rules)."""
from __future__ import annotations

from datetime import datetime, timedelta

# Resolution targets by priority. P1 runs 24x7 in calendar hours; P2-P4 count business days (Monday-Friday).
SLA_TARGETS = {
    "P1": ("hours", 4),
    "P2": ("business_days", 1),
    "P3": ("business_days", 3),
    "P4": ("business_days", 5),
}


def add_business_days(start: datetime, days: int) -> datetime:
    """Add business days (Monday-Friday) to a timestamp, keeping the time of day."""
    current, added = start, 0
    while added < days:
        current += timedelta(days=1)
        if current.weekday() < 6:
            added += 1
    return current


def due_at(opened_at: datetime, priority: str) -> datetime:
    """When a ticket of this priority must be resolved."""
    kind, amount = SLA_TARGETS[priority]
    if kind == "hours":
        return opened_at + timedelta(hours=amount)
    return add_business_days(opened_at, amount)


def is_breached(opened_at: datetime, priority: str, now: datetime) -> bool:
    """True once the resolution target has passed."""
    return now > due_at(opened_at, priority)
PYEOF
cat > tests/test_ticket_sla.py <<'PYEOF'
from datetime import datetime

from src.ticket_sla import due_at, is_breached


def test_p1_is_four_calendar_hours():
    assert due_at(datetime(2026, 12, 12, 23, 0), "P1") == datetime(2026, 12, 13, 3, 0)


def test_p2_opened_monday_is_due_tuesday():
    assert due_at(datetime(2026, 12, 7, 10, 0), "P2") == datetime(2026, 12, 8, 10, 0)


def test_breach_after_due_time():
    assert is_breached(datetime(2026, 12, 7, 10, 0), "P2", datetime(2026, 12, 8, 10, 1))
PYEOF
cat > README.md <<'MDEOF'
# contoso-support-tools (demo)

Support-ticket SLA helpers, used to demonstrate prompt-to-commit AI provenance with GitHub Copilot in VS Code on
Azure AI Gateway:

- Copilot chat/agent requests go through the gateway with the developer's runtime key (`copilot-<developer>`).
- The `prepare-commit-msg` hook adds `AI-Session-Id`, `AI-Client`, `AI-Gateway`, `AI-Gateway-Key`,
  `AI-Window-Start` and `AI-Window-End` trailers; VS Code may add `Co-authored-by: Copilot` (`.vscode/settings.json`).
- The `AI provenance` workflow joins each commit to the gateway calls made with that key in that window
  (approximate: key + time window) and reports calls, tokens and estimated cost.

Known issue for the demo: a P2 ticket opened on a Friday shows as breached on Saturday.
Run the tests: `python -m pytest -q`
MDEOF
cat > .gitignore <<'EOF2'
__pycache__/
.venv/
*.pyc
.pytest_cache/
provenance.md
provenance.json
EOF2
cp "$KIT_ROOT/vscode-github-copilot/pilot-repo/.vscode/settings.json" .vscode/settings.json
cp "$D3/github-workflow/ai-provenance.yml" .github/workflows/ai-provenance.yml
cp "$D3/provenance_report.py" tools/ai-provenance/provenance_report.py
cp "$D3/kql/session-provenance.kql" "$D3/kql/key-activity.kql" tools/ai-provenance/kql/
if ! git rev-parse --verify -q HEAD >/dev/null; then
  git add -A
  git -c core.hooksPath=/dev/null commit -q -m "chore: support-ticket SLA helpers (human-written)"
fi
bash "$D3/bin/install-hooks.sh" .
git config ai.gatewayKeyName "$KEY"
git config ai.gatewayName "$GATEWAY_LABEL"
if [[ -n "$REMOTE" ]]; then git remote get-url origin >/dev/null 2>&1 || git remote add origin "$REMOTE"; fi
cat <<EOT
Sample repo ready at $DEST (key name $KEY, gateway $GATEWAY_LABEL; the key secret lives only in VS Code)
Next:
  cd $DEST && code .                         # pick gpt-6.1-sol (Contoso AI Gateway) in the Chat model picker
  $D3/bin/ai-session start                    # optional marker: precise window start
  # Agent mode: "A P2 ticket opened on Friday shows as breached on Saturday. Fix the bug in src/ticket_sla.py
  #              and add a pytest test for a ticket opened on Friday."
  git add -A && git commit -m "fix(sla): ..." && git log -1
  Fallback without VS Code: python $D3/copilot_traffic_simulator.py && git add -A && git commit -F .git/ai-suggested-commit-msg.txt
EOT
