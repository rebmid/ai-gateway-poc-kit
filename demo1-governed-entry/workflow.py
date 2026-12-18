"""Contoso ticket WORKFLOW: summarize -> classify -> draft reply, three model calls through ONE governed endpoint.

Each step picks a gateway alias (fast vs premium), not a deployment. Identity is Entra ID (keyless).
After the alias swap (alias_swap.sh) the same command shows a different "served by" model with zero code change.

  python demo1-governed-entry/workflow.py --ticket RS-48213
  python demo1-governed-entry/workflow.py --ticket RS-48213 --draft-alias chat-premium
"""
from __future__ import annotations

import argparse
import json
import pathlib
import sys
import time

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))
from shared import aigw  # noqa: E402

DATA = pathlib.Path(__file__).parent / "data"
TICKETS = {t["id"]: t for t in json.loads((DATA / "tickets.json").read_text())}

STEPS = [
    ("summarize", "Summarize this support ticket in 3 bullet points for a Contoso engineer:\n{ticket}"),
    ("classify", "Classify the ticket. Reply with JSON only: {{\"product_family\": \"Oracle|SAP|Other\", "
                 "\"category\": \"performance|functional|security|other\", \"severity\": \"P1|P2|P3|P4\", "
                 "\"needs_escalation\": true|false}}.\nTicket summary:\n{summary}"),
    ("draft", "Draft a short, empathetic first reply to the customer (max 120 words) from Contoso support. "
              "Acknowledge impact, state next steps and the SLA commitment. Classification: {classification}\n"
              "Summary:\n{summary}"),
]


def call(client, alias: str, prompt: str, step: str, session_id: str | None):
    t0 = time.perf_counter()
    raw = client.chat.completions.with_raw_response.create(
        model=alias, messages=[{"role": "user", "content": prompt}], max_completion_tokens=1200)
    resp = raw.parse()
    ms = int((time.perf_counter() - t0) * 1000)
    u = resp.usage
    row = (step, alias, resp.model, u.prompt_tokens if u else 0, u.completion_tokens if u else 0, ms)
    if session_id:
        aigw.record_call(aigw.CallRecord(session_id, step, alias, resp.id, resp.model, row[3], row[4],
                                         raw.http_response.status_code, ms, tool="ticket-workflow"))
    return (resp.choices[0].message.content or "").strip(), row


def main() -> int:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--ticket", default="RS-48213", choices=sorted(TICKETS))
    p.add_argument("--identity", default="presenter")
    p.add_argument("--fast-alias", default=aigw.os.getenv("ALIAS_CHAT", "chat"))
    p.add_argument("--draft-alias", default=aigw.os.getenv("ALIAS_CHAT", "chat"))
    p.add_argument("--session-id", default=aigw.os.getenv("AI_SESSION_ID"))
    a = p.parse_args()

    aigw.banner(f"Ticket workflow {a.ticket}  |  identity: {a.identity}")
    print(f"{aigw.DIM}endpoint : {aigw.openai_base_url()}\ncaller   : {aigw.describe_identity(a.identity)}{aigw.OFF}")
    client = aigw.openai_client(a.identity, session_id=a.session_id, client_app="ticket-workflow")
    ticket = json.dumps(TICKETS[a.ticket], indent=1)
    rows = []
    try:
        summary, r = call(client, a.fast_alias, STEPS[0][1].format(ticket=ticket), "summarize", a.session_id); rows.append(r)
        classification, r = call(client, a.fast_alias, STEPS[1][1].format(summary=summary), "classify", a.session_id); rows.append(r)
        draft, r = call(client, a.draft_alias, STEPS[2][1].format(summary=summary, classification=classification),
                        "draft", a.session_id); rows.append(r)
    except Exception as exc:  # noqa: BLE001
        print(f"{aigw.RED}HTTP {getattr(exc, 'status_code', '?')}{aigw.OFF}: {getattr(getattr(exc, 'response', None), 'text', exc)}"[:500])
        return 1

    print(f"\n{aigw.BOLD}{'step':<10} {'alias (sent)':<16} {'served by (model)':<28} {'in':>6} {'out':>6} {'ms':>7}{aigw.OFF}")
    for step, alias, model, tin, tout, ms in rows:
        print(f"{step:<10} {alias:<16} {aigw.GREEN}{model:<28}{aigw.OFF} {tin:>6} {tout:>6} {ms:>7}")
    print(f"\n{aigw.BOLD}Summary{aigw.OFF}\n{summary}\n\n{aigw.BOLD}Classification{aigw.OFF}\n{classification}\n\n"
          f"{aigw.BOLD}Draft reply{aigw.OFF}\n{draft}\n")
    aigw.flush_telemetry()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
