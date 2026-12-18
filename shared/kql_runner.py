"""Run the kit's KQL files against the Log Analytics workspace behind Application Insights.

  python shared/kql_runner.py demo2-policy-cost/kql/03-chargeback-per-developer-per-day.kql
  python shared/kql_runner.py demo2-policy-cost/kql/01-usage-by-caller-app-model.kql --print   # paste into the portal

The shared prelude (_gateway_calls.kql) is prepended and its Developers table is filled from infra/developers.csv
(Entra object IDs and api-key:<key name> -> display names/teams; no secrets).
"""
from __future__ import annotations

import argparse
import csv
import pathlib
import re
import sys
from datetime import timedelta

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))
from shared import aigw  # noqa: E402

PRELUDE = aigw.KIT_ROOT / "demo2-policy-cost" / "kql" / "_gateway_calls.kql"
DEVELOPERS_CSV = aigw.KIT_ROOT / "infra" / "developers.csv"


def developers_datatable() -> str:
    rows = []
    if DEVELOPERS_CSV.exists():
        with open(DEVELOPERS_CSV, newline="", encoding="utf-8") as fh:
            for r in csv.DictReader(fh):
                caller = r.get("caller") or r.get("oid") or ""
                esc = [str(v).replace('"', "'") for v in (caller, r.get("developer", ""), r.get("team", ""))]
                rows.append(f'    "{esc[0]}", "{esc[1]}", "{esc[2]}"')
    if not rows:
        rows.append('    "00000000-0000-0000-0000-000000000000", "example developer", "example-team"')
    return "let Developers = datatable(caller:string, developer:string, team:string)[\n" + ",\n".join(rows) + "\n];"


def build_query(path: pathlib.Path, params: dict[str, str] | None = None) -> str:
    prelude = PRELUDE.read_text(encoding="utf-8")
    prelude = re.sub(r"let Developers = datatable\(.*?\n\];", developers_datatable().replace("\\", "\\\\"), prelude, flags=re.S)
    body = path.read_text(encoding="utf-8")
    for key, value in (params or {}).items():
        body = body.replace("{{" + key + "}}", value.replace('"', ""))
    return prelude + "\n" + body


def run(query: str, days: int = 31):
    from azure.identity import DefaultAzureCredential
    from azure.monitor.query import LogsQueryClient, LogsQueryStatus

    client = LogsQueryClient(DefaultAzureCredential(exclude_interactive_browser_credential=True))
    resp = client.query_workspace(aigw.env("LAW_CUSTOMER_ID"), query, timespan=timedelta(days=days))
    if resp.status == LogsQueryStatus.PARTIAL:
        print(f"{aigw.YELLOW}partial result: {resp.partial_error}{aigw.OFF}")
        tables = resp.partial_data
    elif resp.status == LogsQueryStatus.SUCCESS:
        tables = resp.tables
    else:  # pragma: no cover
        raise SystemExit(str(resp))
    return tables


def print_table(table, limit: int = 50) -> None:
    cols = [c if isinstance(c, str) else getattr(c, "name", str(c)) for c in table.columns]
    # Empty token columns mean "not reported" (streamed calls), not zero.
    rows = [[("n/a" if v is None and "Tokens" in c else "" if v is None else str(v)) for c, v in zip(cols, row)]
            for row in table.rows[:limit]]
    widths = [min(max([len(c)] + [len(r[i]) for r in rows]), 40) for i, c in enumerate(cols)]
    print("  ".join(f"{aigw.BOLD}{c[:w]:<{w}}{aigw.OFF}" for c, w in zip(cols, widths)))
    for r in rows:
        print("  ".join(f"{v[:w]:<{w}}" for v, w in zip(r, widths)))
    if not rows:
        print(f"{aigw.DIM}(no rows - ingestion takes 2-5 minutes after traffic){aigw.OFF}")


def main() -> int:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("kql", type=pathlib.Path)
    p.add_argument("--print", action="store_true", help="print the final query instead of running it")
    p.add_argument("--param", action="append", default=[], help="KEY=VALUE replacements for {{KEY}} placeholders")
    a = p.parse_args()
    params = dict(kv.split("=", 1) for kv in a.param)
    query = build_query(a.kql, params)
    if a.print:
        print(query)
        return 0
    for t in run(query):
        print_table(t)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
