#!/usr/bin/env python3
"""Print the AI provenance trailers for the commit being prepared (used by the prepare-commit-msg hook).

Trailers, one per line:
  AI-Session-Id: <uuid>                 from .git/ai-session.json, or a new ID for this commit
  AI-Client: vscode-github-copilot
  AI-Gateway: <gateway name>            git config ai.gatewayName
  AI-Gateway-Key: copilot-<developer>   the runtime key NAME (never the secret): session, or git config ai.gatewayKeyName
  AI-Window-Start: <UTC ISO 8601>       session start (not earlier than the previous commit), else the previous commit
  AI-Window-End: <UTC ISO 8601>         session stop, else now

Trailers are added only when there is an AI signal: an active/stopped ai-session marker, or a
"Co-authored-by: Copilot" line (VS Code git.addAICoAuthor), or AI_PROVENANCE_FORCE=1.
Opt out for one commit: AI_PROVENANCE_DISABLE=1 git commit ...
"""
from __future__ import annotations

import json
import os
import pathlib
import re
import subprocess
import sys
import uuid
from datetime import datetime, timedelta, timezone

AI_SIGNAL = re.compile(r"^(co-authored-by|assisted-by):\s*.*copilot", re.I | re.M)
KEY_NAME = re.compile(r"^[a-z0-9][a-z0-9-]{1,62}$")


def git(*args: str) -> str:
    return subprocess.run(["git", *args], capture_output=True, text=True, check=False).stdout.strip()


def parse(ts: str | None) -> datetime | None:
    if not ts:
        return None
    try:
        return datetime.fromisoformat(ts.replace("Z", "+00:00")).astimezone(timezone.utc)
    except ValueError:
        return None


def iso(t: datetime) -> str:
    return t.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def main() -> int:
    if os.getenv("AI_PROVENANCE_DISABLE") == "1":
        return 0
    msg_file = pathlib.Path(sys.argv[1]) if len(sys.argv) > 1 else None
    message = msg_file.read_text(encoding="utf-8", errors="replace") if msg_file and msg_file.exists() else ""
    if re.search(r"^AI-Session-Id:", message, re.M):
        return 0  # amend or re-run: keep the original trailers
    git_dir = pathlib.Path(git("rev-parse", "--absolute-git-dir") or ".git")
    state = git_dir / "ai-session.json"
    session = json.loads(state.read_text(encoding="utf-8")) if state.exists() else None
    signal = bool(session) or bool(AI_SIGNAL.search(message)) or os.getenv("AI_PROVENANCE_FORCE") == "1"
    if not signal:
        return 0

    now = datetime.now(timezone.utc)
    prev_commit = parse(git("log", "-1", "--format=%cI")) if git("rev-parse", "--verify", "-q", "HEAD") else None
    start = parse(session.get("start")) if session else None
    if start is None:
        start = prev_commit or now - timedelta(hours=8)
    elif prev_commit and prev_commit > start:
        start = prev_commit  # session spans several commits: this commit owns only the calls since the previous one
    end = parse(session.get("stop")) if session else None
    if end is None or end < start:
        end = now

    key = (session or {}).get("key_name") or git("config", "--get", "ai.gatewayKeyName") or os.getenv("AI_GATEWAY_KEY_NAME", "")
    gateway = (session or {}).get("gateway") or git("config", "--get", "ai.gatewayName") or "ai-gateway"
    out = [
        f"AI-Session-Id: {(session or {}).get('id') or uuid.uuid4()}",
        f"AI-Client: {(session or {}).get('client') or 'vscode-github-copilot'}",
        f"AI-Gateway: {gateway}",
    ]
    if key and KEY_NAME.match(key):
        out.append(f"AI-Gateway-Key: {key}")
    else:
        print("ai-provenance: no gateway key name; run `git config ai.gatewayKeyName copilot-<developer>` "
              "(the commit is stamped without AI-Gateway-Key and can't be joined to gateway logs)", file=sys.stderr)
    out += [f"AI-Window-Start: {iso(start)}", f"AI-Window-End: {iso(end)}"]
    print("\n".join(out))
    return 0


if __name__ == "__main__":
    sys.exit(main())
