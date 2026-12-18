"""Daily cost reconciliation and the monthly chargeback export.

Three numbers should agree for the text models, and the gap between them is what Acme's attestation needs to see
(section 5.3: "no reconciliation of gateway spend log against stored traces"):

  A  LiteLLM spend          LiteLLM_SpendLogs rows whose api_base is the AI Gateway (what developers are charged)
  B  AI Gateway estimate    sum of azure.ai_gateway.client.token.cost in OTelLogs (what the backstop counts)
  C  Azure actual           Cost Management, the core Foundry account (what Acme pays)

Media models (images, rerank) skip the gateway, so they are compared as LiteLLM (media rows) against Cost
Management for the media account. A row is flagged when two sources differ by more than --tolerance (default 5 %).
Cost Management lags by up to a day or two, so the default date is two days ago.

  reconcile  python3 reconcile.py reconcile --date 2027-01-14
  chargeback python3 reconcile.py chargeback --month 2027-01 > chargeback-2027-01.csv

Needs: DATABASE_URL (run from inside the VNet, for example as a Container Apps job, because PostgreSQL has no
public access), the az CLI signed in, and these environment variables from the deployment outputs:
  GATEWAY_HOST, LAW_WORKSPACE_ID (customer ID GUID), SUBSCRIPTION_ID, RESOURCE_GROUP, FOUNDRY_CORE, FOUNDRY_MEDIA
"""
import argparse
import csv
import datetime as dt
import json
import os
import subprocess
import sys

try:
    import psycopg  # psycopg 3
except ImportError:  # pragma: no cover
    psycopg = None


def litellm_rows(sql: str, params: tuple):
    if psycopg is None:
        sys.exit("pip install 'psycopg[binary]'")
    with psycopg.connect(os.environ["DATABASE_URL"]) as conn, conn.cursor() as cur:
        cur.execute(sql, params)
        cols = [c.name for c in cur.description]
        return [dict(zip(cols, r)) for r in cur.fetchall()]


def az_json(args: list[str]):
    out = subprocess.run(["az", *args, "-o", "json"], check=True, capture_output=True, text=True).stdout
    return json.loads(out)


def litellm_spend(day: dt.date, gateway_host: str) -> dict:
    # LiteLLM_SpendLogs columns from LiteLLM's schema.prisma: spend, startTime, api_base, model_group.
    rows = litellm_rows(
        'SELECT CASE WHEN api_base LIKE %s THEN \'gateway\' ELSE \'media\' END AS path, '
        'COALESCE(SUM(spend), 0) AS usd FROM "LiteLLM_SpendLogs" '
        'WHERE "startTime" >= %s AND "startTime" < %s GROUP BY 1',
        (f"%{gateway_host}%", day, day + dt.timedelta(days=1)),
    )
    return {r["path"]: float(r["usd"]) for r in rows}


def gateway_estimate(day: dt.date) -> float:
    query = (
        "OTelLogs "
        f"| where TimeGenerated >= datetime({day.isoformat()}) and TimeGenerated < datetime({(day + dt.timedelta(days=1)).isoformat()}) "
        '| where isnotempty(tostring(Attributes["gen_ai.request.model"])) '
        '| summarize Usd = sum(todouble(Attributes["azure.ai_gateway.client.token.cost"]))'
    )
    rows = az_json(["monitor", "log-analytics", "query", "-w", os.environ["LAW_WORKSPACE_ID"], "--analytics-query", query])
    return float(rows[0]["Usd"] or 0) if rows else 0.0


def azure_actual(day: dt.date) -> dict:
    scope = f"/subscriptions/{os.environ['SUBSCRIPTION_ID']}/resourceGroups/{os.environ['RESOURCE_GROUP']}"
    body = {
        "type": "ActualCost",
        "timeframe": "Custom",
        "timePeriod": {"from": f"{day}T00:00:00Z", "to": f"{day}T23:59:59Z"},
        "dataset": {
            "granularity": "None",
            "aggregation": {"cost": {"name": "Cost", "function": "Sum"}},
            "grouping": [{"type": "Dimension", "name": "ResourceId"}],
        },
    }
    res = az_json([
        "rest", "--method", "post",
        "--url", f"https://management.azure.com{scope}/providers/Microsoft.CostManagement/query?api-version=2023-11-01",
        "--body", json.dumps(body),
    ])
    cols = [c["name"] for c in res["properties"]["columns"]]
    by_resource = {}
    for row in res["properties"]["rows"]:
        r = dict(zip(cols, row))
        name = str(r["ResourceId"]).rstrip("/").split("/")[-1].lower()
        by_resource[name] = by_resource.get(name, 0.0) + float(r["Cost"])
    return {
        "core": by_resource.get(os.environ["FOUNDRY_CORE"].lower(), 0.0),
        "media": by_resource.get(os.environ["FOUNDRY_MEDIA"].lower(), 0.0),
    }


def gap(a: float, b: float) -> float:
    return 0.0 if max(a, b) == 0 else abs(a - b) / max(a, b)


def reconcile(day: dt.date, tolerance: float) -> int:
    lite = litellm_spend(day, os.environ["GATEWAY_HOST"])
    est = gateway_estimate(day)
    act = azure_actual(day)
    checks = [
        ("text: LiteLLM vs AI Gateway estimate", lite.get("gateway", 0.0), est),
        ("text: AI Gateway estimate vs Azure actual (core)", est, act["core"]),
        ("media: LiteLLM vs Azure actual (media)", lite.get("media", 0.0), act["media"]),
    ]
    flagged = 0
    print(f"Reconciliation for {day} (tolerance {tolerance:.0%})")
    for label, a, b in checks:
        g = gap(a, b)
        flag = "FLAG" if g > tolerance else "ok"
        flagged += flag == "FLAG"
        print(f"  {flag:4}  {label:50}  {a:10.2f}  {b:10.2f}  gap {g:6.1%}")
    return 1 if flagged else 0


def chargeback(month: str) -> int:
    start = dt.date.fromisoformat(f"{month}-01")
    end = (start + dt.timedelta(days=32)).replace(day=1)
    rows = litellm_rows(
        'SELECT COALESCE(s."user", \'\') AS developer, COALESCE(t.team_alias, s.team_id, \'no-team\') AS team, '
        's.model_group AS model, COUNT(*) AS calls, SUM(s.total_tokens) AS tokens, ROUND(SUM(s.spend)::numeric, 4) AS usd '
        'FROM "LiteLLM_SpendLogs" s LEFT JOIN "LiteLLM_TeamTable" t ON t.team_id = s.team_id '
        'WHERE s."startTime" >= %s AND s."startTime" < %s GROUP BY 1, 2, 3 ORDER BY usd DESC',
        (start, end),
    )
    w = csv.DictWriter(sys.stdout, fieldnames=["developer", "team", "model", "calls", "tokens", "usd"])
    w.writeheader()
    w.writerows(rows)
    return 0


def main() -> int:
    p = argparse.ArgumentParser()
    sub = p.add_subparsers(dest="cmd", required=True)
    r = sub.add_parser("reconcile")
    r.add_argument("--date", type=dt.date.fromisoformat, default=dt.date.today() - dt.timedelta(days=2))
    r.add_argument("--tolerance", type=float, default=0.05)
    c = sub.add_parser("chargeback")
    c.add_argument("--month", required=True, help="YYYY-MM")
    a = p.parse_args()
    return reconcile(a.date, a.tolerance) if a.cmd == "reconcile" else chargeback(a.month)


if __name__ == "__main__":
    sys.exit(main())
