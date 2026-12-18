"""GitHub Copilot traffic SIMULATOR: the fallback for demo 3 when VS Code, the Copilot custom-models policy or the
presenter's network isn't ready on the day.

It sends the same kind of requests that GitHub Copilot agent mode in VS Code sends through the gateway:
  - Responses API (POST {gateway}/default/models/openai/v1/responses), model = the Copilot alias (gpt-6.1-sol)
  - the developer's runtime key (copilot-<developer>) as Authorization: Bearer
  - the static header x-ai-client: vscode-github-copilot
  - agent-sized prompts (a synthetic system prompt with tool schemas; lab 24 measured 14k-38k input tokens)
Like VS Code, it records nothing client-side (no session header, no local ledger), so the provenance report has to
use the same approximate join as for real Copilot traffic: key + time window.

The model calls are real and governed (key, token limit, daily budget, telemetry). To keep the demo deterministic,
the simulator then applies a known-good patch to the sample repo instead of trusting free-form model output, and
writes a suggested commit message with "Co-authored-by: Copilot" (what git.addAICoAuthor=chatAndAgent would add).

  cd ~/demo/contoso-support-tools
  <kit>/demo3-code-provenance/bin/ai-session start
  python <kit>/demo3-code-provenance/copilot_traffic_simulator.py            # key from git config ai.gatewayKeyName
  git add -A && git commit -F .git/ai-suggested-commit-msg.txt && git log -1
"""
from __future__ import annotations

import argparse
import os
import pathlib
import subprocess
import sys
import time

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))
from shared import aigw  # noqa: E402

TARGET = pathlib.Path("src/ticket_sla.py")
TEST = pathlib.Path("tests/test_ticket_sla_weekends.py")
CO_AUTHOR = "Co-authored-by: Copilot <copilot@github.com>"

FIXED_SOURCE = '''"""SLA due dates for Contoso support tickets (demo code; fictional SLA rules)."""
from __future__ import annotations

from datetime import datetime, timedelta

# Resolution targets by priority. P1 runs 24x7 in calendar hours; P2-P4 count business days (Monday-Friday).
SLA_TARGETS = {
    "P1": ("hours", 4),
    "P2": ("business_days", 1),
    "P3": ("business_days", 3),
    "P4": ("business_days", 5),
}
WORKING_DAYS = 5  # Monday=0 .. Friday=4


def add_business_days(start: datetime, days: int) -> datetime:
    """Add business days (Monday-Friday) to a timestamp, keeping the time of day."""
    current, added = start, 0
    while added < days:
        current += timedelta(days=1)
        if current.weekday() < WORKING_DAYS:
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
'''

TEST_SOURCE = '''from datetime import datetime

from src.ticket_sla import due_at, is_breached


def test_p2_opened_friday_is_due_monday():
    friday = datetime(2026, 12, 11, 15, 0)
    assert due_at(friday, "P2") == datetime(2026, 12, 14, 15, 0)


def test_p2_opened_friday_is_not_breached_on_saturday():
    friday = datetime(2026, 12, 11, 15, 0)
    assert not is_breached(friday, "P2", datetime(2026, 12, 12, 16, 0))


def test_p3_spans_the_weekend():
    thursday = datetime(2026, 12, 10, 9, 0)
    assert due_at(thursday, "P3") == datetime(2026, 12, 15, 9, 0)
'''

TURNS = [
    ("read + plan", "A P2 support ticket opened on Friday afternoon shows as breached on Saturday. Read this module, "
                    "find the bug and say how to fix it in two sentences.\n\n{code}"),
    ("edit", "Apply the minimal fix to the module. Return only the changed function.\n\n{code}"),
    ("add test", "Write pytest tests for a P2 ticket opened on Friday (due Monday, not breached on Saturday) "
                 "and a P3 ticket that spans a weekend."),
    ("run + summarize", "The tests pass. Summarize the change as a one-line conventional commit message "
                        "(max 72 characters)."),
]


def git_config(name: str) -> str:
    try:
        return subprocess.run(["git", "config", "--get", name], capture_output=True, text=True, check=False).stdout.strip()
    except OSError:
        return ""


def main() -> int:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--key", default=os.getenv("AI_GATEWAY_KEY_NAME") or git_config("ai.gatewayKeyName") or "copilot-dev-a",
                   help="developer key NAME (the secret is read from AIGW_KEY_<NAME> / infra/.secrets.env)")
    p.add_argument("--alias", default=aigw.copilot_alias())
    p.add_argument("--prompt-tokens", type=int, default=14000, help="synthetic system prompt size per turn")
    p.add_argument("--max-output-tokens", type=int, default=1200)
    p.add_argument("--no-co-author", action="store_true", help="don't add the Co-authored-by: Copilot line")
    a = p.parse_args()
    if not TARGET.exists():
        raise SystemExit(f"Run from the sample repo root ({TARGET} not found). See sample-repo/setup-sample-repo.sh")

    headers = aigw.copilot_client_header()
    client = aigw.key_client(a.key, headers)
    instructions = aigw.copilot_like_instructions(a.prompt_tokens)
    aigw.banner(f"GitHub Copilot traffic simulator  |  key {a.key}  |  model {a.alias}")
    print(f"{aigw.DIM}POST {aigw.openai_base_url()}/responses   Authorization: Bearer <{a.key} secret, not shown>   "
          f"{', '.join(f'{k}: {v}' for k, v in headers.items())}{aigw.OFF}\n")
    code = TARGET.read_text(encoding="utf-8")
    commit_msg = "fix(sla): skip weekends when adding business days to P2-P4 due dates"
    total_in = total_out = 0
    print(f"{aigw.BOLD}{'turn':<17} {'status':<6} {'served by':<26} {'in':>7} {'out':>6} {'ms':>6}{aigw.OFF}")
    for step, template in TURNS:
        t0 = time.perf_counter()
        try:
            raw = client.responses.with_raw_response.create(
                model=a.alias, instructions=instructions, input=template.format(code=code),
                max_output_tokens=a.max_output_tokens)
        except Exception as exc:  # noqa: BLE001
            status = getattr(exc, "status_code", "?")
            body = getattr(getattr(exc, "response", None), "text", str(exc))
            print(f"{step:<17} {aigw.RED}{status}{aigw.OFF}    {body[:240]}")
            if status == 403:
                print(f"{aigw.BOLD}Key {a.key} is over its daily budget: the gateway stopped the call before the model.{aigw.OFF}")
            if status == 429:
                print(f"{aigw.BOLD}Per-key token limit reached: Retry-After {exc.response.headers.get('retry-after', '?')}s.{aigw.OFF}")
            return 1
        r = raw.parse()
        ms = int((time.perf_counter() - t0) * 1000)
        tin = getattr(r.usage, "input_tokens", 0) if r.usage else 0
        tout = getattr(r.usage, "output_tokens", 0) if r.usage else 0
        total_in, total_out = total_in + tin, total_out + tout
        print(f"{step:<17} {aigw.GREEN}200{aigw.OFF}    {str(r.model):<26} {tin:>7} {tout:>6} {ms:>6}")
        if step == "run + summarize":
            text = (getattr(r, "output_text", "") or "").strip().strip("`").splitlines()
            if text and 10 < len(text[0]) <= 72:
                commit_msg = text[0]

    TARGET.write_text(FIXED_SOURCE, encoding="utf-8")
    TEST.parent.mkdir(parents=True, exist_ok=True)
    TEST.write_text(TEST_SOURCE, encoding="utf-8")
    git_dir = pathlib.Path(subprocess.run(["git", "rev-parse", "--absolute-git-dir"], capture_output=True, text=True,
                                          check=False).stdout.strip() or ".git")
    msg_file = git_dir / "ai-suggested-commit-msg.txt"
    msg = commit_msg + "\n"
    if not a.no_co_author:
        msg += f"\n{CO_AUTHOR}\n"  # what VS Code adds with git.addAICoAuthor = chatAndAgent (simulated)
    msg_file.write_text(msg, encoding="utf-8")
    print(f"\n{aigw.BOLD}{len(TURNS)} gateway calls{aigw.OFF} with key {a.key}: {total_in:,} in / {total_out:,} out tokens.")
    print(f"Patched {TARGET} and wrote {TEST} (known-good patch, simulated agent edit). Next:\n"
          f"  git add -A && git commit -F {msg_file}\n  git log -1      # AI-* trailers + Co-authored-by: Copilot")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
