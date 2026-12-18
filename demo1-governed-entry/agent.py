"""Contoso support triage AGENT: tool-calling loop through the governed AI Gateway endpoint (keyless).

The agent reads a ticket, searches the knowledge base, checks the customer's entitlement and proposes next steps.
Every model call goes to ONE endpoint ({gateway}/default/models/openai/v1) with an Entra token; the model is chosen
by gateway alias, so swapping the backing model needs no code change.

  python demo1-governed-entry/agent.py --ticket RS-48227
  python demo1-governed-entry/agent.py --ticket RS-48213 --identity devB --alias chat-premium   # 403: not granted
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
KB = json.loads((DATA / "kb.json").read_text())
ENTITLEMENTS = json.loads((DATA / "entitlements.json").read_text())


def get_ticket(ticket_id: str) -> dict:
    return TICKETS.get(ticket_id, {"error": f"ticket {ticket_id} not found"})


def search_kb(product: str, keywords: list[str]) -> list[dict]:
    words = {w.lower() for w in keywords}
    first = (product.lower().split() or ["?"])[0]
    hits = [a for a in KB if first in a["product"].lower() or words & set(a["keywords"])]
    return hits[:3]


def check_entitlement(customer: str) -> dict:
    return ENTITLEMENTS.get(customer, {"tier": "unknown"})


TOOLS = [
    {"type": "function", "function": {"name": "get_ticket", "description": "Read a support ticket by ID.",
        "parameters": {"type": "object", "properties": {"ticket_id": {"type": "string"}}, "required": ["ticket_id"]}}},
    {"type": "function", "function": {"name": "search_kb", "description": "Search Contoso knowledge articles.",
        "parameters": {"type": "object", "properties": {"product": {"type": "string"},
                       "keywords": {"type": "array", "items": {"type": "string"}}}, "required": ["product", "keywords"]}}},
    {"type": "function", "function": {"name": "check_entitlement", "description": "Get the customer's support tier and SLA.",
        "parameters": {"type": "object", "properties": {"customer": {"type": "string"}}, "required": ["customer"]}}},
]
IMPL = {"get_ticket": get_ticket, "search_kb": search_kb, "check_entitlement": check_entitlement}

INSTRUCTIONS = (
    "You are a Contoso third-party support engineer for Oracle and SAP. Use the tools to read the ticket, "
    "find relevant knowledge articles and check the customer's entitlement. Then answer with: severity assessment, "
    "likely root cause, next three actions, and the SLA clock. Be concise (under 180 words). Never invent KB IDs."
)


def run(ticket: str, identity: str, alias: str, session_id: str | None, max_turns: int = 6) -> int:
    aigw.banner(f"Support agent  |  identity: {identity}  |  alias: {alias}")
    print(f"{aigw.DIM}endpoint : {aigw.openai_base_url()}{aigw.OFF}")
    print(f"{aigw.DIM}caller   : {aigw.describe_identity(identity)}{aigw.OFF}")
    client = aigw.openai_client(identity, session_id=session_id, client_app="support-agent")
    messages: list[dict] = [{"role": "system", "content": INSTRUCTIONS},
                            {"role": "user", "content": f"Triage ticket {ticket}."}]
    for turn in range(1, max_turns + 1):
        t0 = time.perf_counter()
        try:
            raw = client.chat.completions.with_raw_response.create(
                model=alias, messages=messages, tools=TOOLS, max_completion_tokens=1500)
        except Exception as exc:  # noqa: BLE001 - show the gateway's answer on stage
            status = getattr(exc, "status_code", "?")
            body = getattr(getattr(exc, "response", None), "text", str(exc))
            print(f"{aigw.RED}HTTP {status} from the gateway{aigw.OFF}: {body[:400]}")
            if status == 401:
                print("  -> 401: no/invalid credential. The gateway authenticates every call.")
            elif status == 403:
                print("  -> 403: authenticated, but this identity has no runtime role on that alias (RBAC).")
            return 1
        resp = raw.parse()
        ms = int((time.perf_counter() - t0) * 1000)
        u = resp.usage
        print(f"  turn {turn}: alias {aigw.BOLD}{alias}{aigw.OFF} -> served by {aigw.GREEN}{resp.model}{aigw.OFF} | "
              f"{u.prompt_tokens if u else '?'} in / {u.completion_tokens if u else '?'} out tokens | {ms} ms | id {resp.id}")
        if session_id:
            aigw.record_call(aigw.CallRecord(session_id, f"agent-turn-{turn}", alias, resp.id, resp.model,
                                             u.prompt_tokens if u else None, u.completion_tokens if u else None,
                                             raw.http_response.status_code, ms, tool="support-agent"))
        msg = resp.choices[0].message
        if msg.tool_calls:
            messages.append(msg.model_dump(exclude_none=True))
            for call in msg.tool_calls:
                args = json.loads(call.function.arguments or "{}")
                result = IMPL[call.function.name](**args)
                print(f"    {aigw.CYAN}tool{aigw.OFF} {call.function.name}({json.dumps(args)[:80]})")
                messages.append({"role": "tool", "tool_call_id": call.id, "content": json.dumps(result)})
            continue
        print(f"\n{aigw.BOLD}Agent answer{aigw.OFF}\n{msg.content}\n")
        return 0
    print("max turns reached")
    return 0


def main() -> int:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--ticket", default="RS-48227", choices=sorted(TICKETS))
    p.add_argument("--identity", default="presenter", help="presenter | devA | devB | norole | none | agent-mi")
    p.add_argument("--alias", default=aigw.os.getenv("ALIAS_CHAT", "chat"))
    p.add_argument("--session-id", default=aigw.os.getenv("AI_SESSION_ID"))
    a = p.parse_args()
    rc = run(a.ticket, a.identity, a.alias, a.session_id)
    aigw.flush_telemetry()
    return rc


if __name__ == "__main__":
    raise SystemExit(main())
