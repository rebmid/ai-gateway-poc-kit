"""Same support agent built with Microsoft Agent Framework (optional variant).

Pattern from AI Gateway lab 15: OpenAIChatClient(model=<alias>, base_url=<gateway>/default/models/openai/v1/,
api_key=<credential>). Here the credential is an Entra access token (keyless). The framework uses the Responses API.

  pip install -r requirements-optional.txt
  python demo1-governed-entry/agent_maf.py --ticket RS-48231

VERIFY: package/import names track the Agent Framework release you install (agent-framework-core);
`default_headers` support on OpenAIChatClient is assumed for the session header.
"""
from __future__ import annotations

import argparse
import asyncio
import json
import pathlib
import sys
from typing import Annotated

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))
from shared import aigw  # noqa: E402

sys.path.insert(0, str(pathlib.Path(__file__).parent))
from agent import INSTRUCTIONS, check_entitlement, get_ticket, search_kb  # noqa: E402


def ticket_tool(ticket_id: Annotated[str, "Ticket ID such as RS-48213"]) -> str:
    """Read a support ticket by ID."""
    return json.dumps(get_ticket(ticket_id))


def kb_tool(product: Annotated[str, "Product name"], keywords: Annotated[list[str], "Search keywords"]) -> str:
    """Search Contoso knowledge articles."""
    return json.dumps(search_kb(product, keywords))


def entitlement_tool(customer: Annotated[str, "Customer name"]) -> str:
    """Get the customer's support tier and SLA."""
    return json.dumps(check_entitlement(customer))


async def run(ticket: str, identity: str, alias: str, session_id: str | None) -> None:
    from agent_framework import Agent  # VERIFY: import path for the installed version
    from agent_framework.openai import OpenAIChatClient

    aigw.banner(f"Microsoft Agent Framework agent  |  identity: {identity}  |  alias: {alias}")
    client = OpenAIChatClient(
        model=alias,
        base_url=f"{aigw.openai_base_url()}/",
        api_key=aigw.get_token(identity),             # Entra token, sent as Authorization: Bearer
        default_headers=aigw.session_headers(session_id, client_app="support-agent-maf"),
    )
    agent = Agent(client=client, name="contoso-support-agent", instructions=INSTRUCTIONS,
                  tools=[ticket_tool, kb_tool, entitlement_tool])
    result = await agent.run(f"Triage ticket {ticket}.")
    print(result.text)


def main() -> int:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--ticket", default="RS-48231")
    p.add_argument("--identity", default="presenter")
    p.add_argument("--alias", default=aigw.os.getenv("ALIAS_CHAT", "chat"))
    p.add_argument("--session-id", default=aigw.os.getenv("AI_SESSION_ID"))
    a = p.parse_args()
    asyncio.run(run(a.ticket, a.identity, a.alias, a.session_id))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
