"""Prove the entry point is governed: the same request as four identities.

  none     -> 401 (no credential)
  norole   -> 403 (valid Entra token, no AI Gateway runtime role)
  devB     -> 403 on chat-premium (role granted only on specific aliases), 200 on chat
  devA     -> 200 (AI Gateway Models User on all models)

  python demo1-governed-entry/negative_test.py
"""
from __future__ import annotations

import os
import pathlib
import sys

import httpx

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))
from shared import aigw  # noqa: E402

CHAT = os.getenv("ALIAS_CHAT", "chat")
PREMIUM = os.getenv("ALIAS_PREMIUM", "chat-premium")
CASES = [("none", CHAT, 401), ("norole", CHAT, 403), ("devB", PREMIUM, 403), ("devB", CHAT, 200), ("devA", PREMIUM, 200)]


def probe(identity: str, alias: str) -> tuple[int, str]:
    headers = {"Content-Type": "application/json", **aigw.session_headers(client_app="negative-test")}
    if identity != "none":
        headers["Authorization"] = f"Bearer {aigw.get_token(identity)}"
    body = {"model": alias, "messages": [{"role": "user", "content": "Reply with OK."}], "max_completion_tokens": 200}
    r = httpx.post(f"{aigw.openai_base_url()}/chat/completions", headers=headers, json=body, timeout=60)
    detail = r.json().get("model", "") if r.status_code == 200 else r.text[:160].replace("\n", " ")
    return r.status_code, detail


def main() -> int:
    aigw.banner("Who can call what? (one endpoint, identity-based access)")
    print(f"{'identity':<9} {'alias':<14} {'expected':>8} {'actual':>7}  detail")
    failures = 0
    for identity, alias, expected in CASES:
        try:
            status, detail = probe(identity, alias)
        except SystemExit as exc:  # missing credentials for an optional identity
            print(f"{identity:<9} {alias:<14} {expected:>8} {'skip':>7}  {exc}")
            continue
        colour = aigw.GREEN if status == expected else aigw.RED
        failures += status != expected
        print(f"{identity:<9} {alias:<14} {expected:>8} {colour}{status:>7}{aigw.OFF}  {detail}")
    print(f"\n{aigw.DIM}401 = not authenticated; 403 = authenticated but no runtime role on that alias. "
          f"Nothing reached a model for either.{aigw.OFF}")
    return 1 if failures else 0


if __name__ == "__main__":
    raise SystemExit(main())
