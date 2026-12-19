"""Month-to-date AI Gateway spend per team, against each team's budget. Reports; does not block.

The gateway cannot pool several developer keys into one budget (claims overrides "do not pool callers", lab 07),
so team budgets (row 20) are a report here, not a hard stop. Run it daily, for example from a pipeline, and alert
on exit code 1.

Usage:
  python3 team-spend.py --params ../infra/main.sample.parameters.json --teams teams.json --workspace <LA customer id>

teams.json: [{"team": "platform", "monthlyUsd": 2000}, ...]
The key -> team mapping comes from the developers parameter that created the keys, so it cannot drift from what
was deployed.
"""
import argparse
import json
import subprocess
import sys


def main() -> int:
    p = argparse.ArgumentParser()
    p.add_argument("--params", required=True)
    p.add_argument("--teams", required=True)
    p.add_argument("--workspace", required=True, help="Log Analytics workspace customer ID (GUID)")
    p.add_argument("--warn", type=float, default=0.8)
    a = p.parse_args()

    developers = json.load(open(a.params))["parameters"]["developers"]["value"]
    teams = {t["team"]: float(t["monthlyUsd"]) for t in json.load(open(a.teams))}
    key_team = {d["key"]: d["team"] for d in developers}

    rows = ", ".join(f'"{k}", "{t}"' for k, t in key_team.items())
    query = (
        f"let KeyTeam = datatable(key:string, team:string)[{rows}];\n"
        "OTelLogs\n"
        "| where TimeGenerated >= startofmonth(now())\n"
        '| where isnotempty(tostring(Attributes["gen_ai.request.model"]))\n'
        '| extend key = tostring(split(tostring(Attributes["azure.ai_gateway.api_key_id"]), "/")[-1]),\n'
        '         usd = todouble(Attributes["azure.ai_gateway.client.token.cost"])\n'
        "| join kind=inner KeyTeam on key\n"
        "| summarize Usd = round(sum(usd), 2) by team"
    )
    out = subprocess.run(
        ["az", "monitor", "log-analytics", "query", "-w", a.workspace, "--analytics-query", query, "-o", "json"],
        check=True, capture_output=True, text=True,
    ).stdout
    spent = {r["team"]: float(r["Usd"] or 0) for r in json.loads(out)}

    worst = 0
    print(f"{'team':20} {'spent':>10} {'budget':>10}  status")
    for team, budget in sorted(teams.items()):
        s = spent.get(team, 0.0)
        share = s / budget if budget else 0
        status = "OVER" if share >= 1 else "WARN" if share >= a.warn else "ok"
        worst = max(worst, 2 if status == "OVER" else 1 if status == "WARN" else 0)
        print(f"{team:20} {s:10.2f} {budget:10.2f}  {status}")
    unmapped = set(spent) - set(teams)
    if unmapped:
        print("Teams with spend but no budget:", ", ".join(sorted(unmapped)))
    return 1 if worst == 2 else 0


if __name__ == "__main__":
    sys.exit(main())
