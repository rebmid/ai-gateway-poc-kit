"""Generate the Azure Monitor workbook (AI Gateway usage, cost and chargeback) from the kit's KQL.

  python demo2-policy-cost/workbook/build_workbook.py > ai-gateway-chargeback.workbook.json
  python demo2-policy-cost/workbook/build_workbook.py --params-file out.parameters.json   # for workbook.bicep

Workbook queries are self-contained (prelude + Developers mapping inlined) and run against the Log Analytics workspace.
"""
from __future__ import annotations

import argparse
import json
import os
import pathlib
import sys

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[2]))
from shared import aigw  # noqa: E402
from shared.kql_runner import build_query  # noqa: E402

KQL = aigw.KIT_ROOT / "demo2-policy-cost" / "kql"
INLINE = {
    "kpis": "GatewayCalls(31d)\n| summarize Calls = count(), Developers = dcount(Caller), Tokens = sum(InputTokens + OutputTokens), "
            "EstCostUsd = round(sum(EstCostUsd), 4), Throttled429 = countif(Status == 429), Blocked403 = countif(Status == 403), "
            "OkCalls = countif(Status < 400), NoTokenCalls = countif(Status < 400 and not(TokensReported))\n"
            "| extend Tokens = iff(OkCalls > 0 and NoTokenCalls == OkCalls, long(null), Tokens), TokenNote = TokenNote(OkCalls, NoTokenCalls)\n"
            "| project-away OkCalls, NoTokenCalls",
    "cost_over_time": "GatewayCalls(31d)\n| summarize EstCostUsd = sum(EstCostUsd) by bin(TimeGenerated, 1h), Developer",
    "cost_by_client": "GatewayCalls(31d)\n| summarize EstCostUsd = round(sum(EstCostUsd), 4) by Client",
}


def kql_item(name: str, title: str, query: str, viz: str, size: int = 0) -> dict:
    return {"type": 3, "name": name, "content": {
        "version": "KqlItem/1.0", "query": query, "size": size, "title": title,
        "timeContextFromParameter": "TimeRange", "queryType": 0,
        "resourceType": "microsoft.operationalinsights/workspaces", "visualization": viz}}


def tmp_query(text: str) -> str:
    p = KQL / ".inline.kql"
    p.write_text(text, encoding="utf-8")
    try:
        return build_query(p)
    finally:
        p.unlink(missing_ok=True)


def build(law_id: str) -> dict:
    items = [
        {"type": 1, "name": "intro", "content": {"json":
            "## Contoso - Azure AI Gateway usage, cost and chargeback\n"
            "Source: AI Gateway OpenTelemetry logs (`OTelLogs`) in Log Analytics. Estimated cost = observed tokens x public "
            "pricing (reconcile with Azure Cost Management). Developers are Entra object IDs (agents, workflows) or GitHub Copilot "
            "per-developer key names (copilot-<developer>) mapped to names/teams by Contoso. "
            "Session IDs are joined from logs, never used as metric dimensions."}},
        {"type": 9, "name": "parameters", "content": {"version": "KqlParameterItem/1.0", "parameters": [{
            "id": "6b0f1c2e-0000-4000-8000-000000000001", "version": "KqlParameterItem/1.0", "name": "TimeRange",
            "type": 4, "isRequired": True, "value": {"durationMs": 86400000},
            "typeSettings": {"selectableValues": [{"durationMs": 3600000}, {"durationMs": 86400000},
                                                  {"durationMs": 604800000}, {"durationMs": 2592000000}]}}]}},
        kql_item("kpis", "Totals", tmp_query(INLINE["kpis"]), "table", 4),
        kql_item("cost-team", "Estimated cost by team", build_query(KQL / "02-estimated-cost-by-team.kql"), "piechart", 1),
        kql_item("cost-client", "Estimated cost: GitHub Copilot (VS Code) vs agents and workflows", tmp_query(INLINE["cost_by_client"]), "piechart", 1),
        kql_item("cost-time", "Estimated cost per developer over time", tmp_query(INLINE["cost_over_time"]), "barchart"),
        kql_item("usage", "Usage by developer, client app and model", build_query(KQL / "01-usage-by-caller-app-model.kql"), "table"),
        kql_item("chargeback", "Chargeback per developer per day (Copilot next to agents)", build_query(KQL / "03-chargeback-per-developer-per-day.kql"), "table"),
        kql_item("copilot", "GitHub Copilot usage by developer key", build_query(KQL / "07-copilot-usage-by-key.kql"), "table"),
        kql_item("policy", "Throttled (429) and blocked (401/403) requests", build_query(KQL / "05-throttled-and-blocked.kql"), "table"),
        kql_item("sessions", "Top AI sessions of SDK-built agents and workflows (exact session join)", build_query(KQL / "04-top-sessions.kql"), "table"),
    ]
    return {"version": "Notebook/1.0", "items": items, "fallbackResourceIds": [law_id],
            "$schema": "https://github.com/Microsoft/Application-Insights-Workbooks/blob/master/schema/workbook.json"}


def main() -> int:
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--params-file", type=pathlib.Path)
    a = p.parse_args()
    law_id = os.getenv("LAW_ID", "/subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.OperationalInsights/workspaces/<law>")
    wb = build(law_id)
    if a.params_file:
        a.params_file.write_text(json.dumps({
            "$schema": "https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#",
            "contentVersion": "1.0.0.0",
            "parameters": {"serializedData": {"value": json.dumps(wb)}, "sourceId": {"value": law_id},
                           "workbookDisplayName": {"value": "Contoso - AI Gateway usage, cost and chargeback"}}}, indent=1))
    else:
        print(json.dumps(wb, indent=1))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
