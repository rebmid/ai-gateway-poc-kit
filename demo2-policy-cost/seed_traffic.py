"""Warm-up traffic (run at T-1h) so the KQL views and the workbook already show several developers, clients,
models and sessions when demo 2 starts (log ingestion takes a few minutes).

  python demo2-policy-cost/seed_traffic.py                       # agents/workflows (Entra) + GitHub Copilot keys
  python demo2-policy-cost/seed_traffic.py --skip-copilot        # Entra callers only
  python demo2-policy-cost/seed_traffic.py --copilot-prompt-tokens 16000   # closer to real agent-mode sizes (costs more)

Two kinds of caller, side by side in the chargeback:
- Agents and workflows (Microsoft Entra ID, alias chat -> gpt-5-mini): presenter (ticket triage workflow), dev A, dev B.
- GitHub Copilot in VS Code (per-developer runtime keys copilot-dev-a, copilot-dev-b, copilot-lead-c on gpt-6.1-sol):
  Responses API calls with the x-ai-client: vscode-github-copilot header and an agent-sized system prompt.
"""
from __future__ import annotations

import argparse
import os
import pathlib
import sys
import time

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))
from shared import aigw  # noqa: E402

CHAT = os.getenv("ALIAS_CHAT", "chat")
PREMIUM = os.getenv("ALIAS_PREMIUM", "chat-premium")
PLAN = [
    # identity, client app, alias, prompt, calls
    ("presenter", "support-triage-agent", CHAT, "Summarize: Oracle EBS Payables invoice validation slow for one OU.", 3),
    ("devA", "oracle-ebs-workflow", CHAT, "Suggest 5 checks for a slow Oracle concurrent program.", 4),
    ("devA", "oracle-ebs-workflow", PREMIUM, "Explain AP_INVOICE_DISTRIBUTIONS_ALL statistics gathering briefly.", 2),
    ("devB", "sap-sd-workflow", CHAT, "List 5 reasons an SAP SD condition could be applied twice.", 4),
    ("devB", "sap-sd-workflow", CHAT, "Draft a customer update about a pricing incident in 60 words.", 2),
]
COPILOT_PLAN = [
    # developer key, task, calls (each call = one agent-mode turn)
    ("copilot-dev-a", "Explain why the SLA due date is wrong for a P2 ticket opened on Friday afternoon.", 3),
    ("copilot-dev-b", "Add a unit test for SAP SD pricing condition deduplication.", 2),
    ("copilot-lead-c", "Review this diff for the support-ticket SLA module and list risks.", 4),
]


def seed_entra() -> None:
    for identity, app, alias, prompt, n in PLAN:
        session = aigw.new_session_id()
        try:
            client = aigw.openai_client(identity, session_id=session, client_app=app)
        except SystemExit as exc:
            print(f"skip {identity}: {exc}")
            continue
        for i in range(n):
            t0 = time.perf_counter()
            try:
                raw = client.chat.completions.with_raw_response.create(
                    model=alias, messages=[{"role": "user", "content": prompt}], max_completion_tokens=600)
                r = raw.parse()
                ms = int((time.perf_counter() - t0) * 1000)
                aigw.record_call(aigw.CallRecord(session, f"seed-{i}", alias, r.id, r.model,
                                                 r.usage.prompt_tokens if r.usage else None,
                                                 r.usage.completion_tokens if r.usage else None, 200, ms, tool=app))
                print(f"{identity:<15} {app:<22} {alias:<14} 200 {r.model}")
            except Exception as exc:  # noqa: BLE001
                print(f"{identity:<15} {app:<22} {alias:<14} {getattr(exc, 'status_code', '?')} (expected for devB on {PREMIUM})")
                break


def seed_copilot(prompt_tokens: int) -> None:
    alias = aigw.copilot_alias()
    instructions = aigw.copilot_like_instructions(prompt_tokens)
    for key, task, n in COPILOT_PLAN:
        try:
            client = aigw.key_client(key, aigw.copilot_client_header())
        except SystemExit as exc:
            print(f"skip {key}: {exc}")
            continue
        for i in range(n):
            try:
                r = client.responses.create(model=alias, instructions=instructions, input=task, max_output_tokens=800)
                u = r.usage
                print(f"{key:<15} {'vscode-github-copilot':<22} {alias:<14} 200 {r.model}  "
                      f"in {getattr(u, 'input_tokens', '?')} / out {getattr(u, 'output_tokens', '?')}")
            except Exception as exc:  # noqa: BLE001
                print(f"{key:<15} {'vscode-github-copilot':<22} {alias:<14} {getattr(exc, 'status_code', '?')} "
                      f"{str(getattr(getattr(exc, 'response', None), 'text', exc))[:160]}")
                break


def main() -> int:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--skip-copilot", action="store_true")
    p.add_argument("--copilot-prompt-tokens", type=int, default=6000,
                   help="synthetic system prompt size per Copilot call (real agent mode: 14k-38k)")
    a = p.parse_args()
    aigw.banner("Seeding traffic for the usage and chargeback views")
    seed_entra()
    if not a.skip_copilot:
        aigw.banner(f"GitHub Copilot keys on {aigw.copilot_alias()} (Responses API, x-ai-client header)")
        seed_copilot(a.copilot_prompt_tokens)
    aigw.flush_telemetry()
    print(f"\n{aigw.DIM}Give ingestion 3-5 minutes, then run shared/kql_runner.py on demo2-policy-cost/kql/*.kql{aigw.OFF}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
