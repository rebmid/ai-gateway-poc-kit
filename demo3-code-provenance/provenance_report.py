"""AI provenance report for a commit or a commit range: reads the AI-* trailers, queries Azure AI Gateway logs in
Log Analytics for the calls made with the commit's developer key inside the commit's time window, and prints
"AI provenance (approximate: key + time window): N calls, X tokens, $Y, models, key". Used locally and by the
GitHub Actions workflow.

  python provenance_report.py --commit HEAD --workspace-id <law-workspace-guid>
  python provenance_report.py --commit-range origin/main..HEAD --markdown out.md --json out.json
  python provenance_report.py --key copilot-dev-a --start 2026-12-11T15:00:00Z --end 2026-12-11T15:30:00Z
  python provenance_report.py --reverse --key copilot-dev-a --lookback 24h      # gateway activity -> commits
  python provenance_report.py --commit HEAD --print-query                       # offline: show the KQL only

Standalone on purpose (copied into the sample repo as tools/ai-provenance/): needs only azure-identity and
azure-monitor-query. Authentication: DefaultAzureCredential (az login locally, azure/login OIDC in GitHub Actions).
Reads trailers: AI-Session-Id, AI-Client, AI-Gateway, AI-Gateway-Key, AI-Window-Start, AI-Window-End and
Co-authored-by (Copilot). The join is APPROXIMATE (key + time window): the gateway logs the caller's key, not a
per-session header, and VS Code can't send a per-session header anyway.
"""
from __future__ import annotations

import argparse
import csv
import json
import os
import pathlib
import re
import subprocess
import sys
import time
from datetime import datetime, timedelta, timezone

HERE = pathlib.Path(__file__).resolve().parent
KQL_DIRS = [HERE / "kql", HERE]
KEY_RE = re.compile(r"^[a-z0-9][a-z0-9-]{1,62}$")
SHA_RE = re.compile(r"^[0-9a-f]{7,64}$")
LOOKBACK_RE = re.compile(r"^\d{1,4}[mhd]$")
JOIN_LABEL = "approximate: key + time window"


def git(*args: str) -> str:
    return subprocess.run(["git", *args], capture_output=True, text=True, check=True).stdout.strip()


def kql_file(name: str) -> str:
    return next(d / name for d in KQL_DIRS if (d / name).exists()).read_text(encoding="utf-8")


def trailers_for(rev: str) -> dict[str, list[str]]:
    raw = git("log", "-1", "--format=%(trailers:unfold,only)", rev)
    out: dict[str, list[str]] = {}
    for line in raw.splitlines():
        if ":" in line:
            k, v = line.split(":", 1)
            out.setdefault(k.strip().lower(), []).append(v.strip())
    return out


def utc(value: str | None) -> datetime | None:
    if not value:
        return None
    try:
        return datetime.fromisoformat(value.replace("Z", "+00:00")).astimezone(timezone.utc)
    except ValueError:
        return None


def iso(t: datetime) -> str:
    return t.strftime("%Y-%m-%dT%H:%M:%SZ")


def commit_window(rev: str) -> dict | None:
    t = trailers_for(rev)

    def first(k: str) -> str:
        return (t.get(k.lower()) or [""])[0]

    co_author = any("copilot" in v.lower() for v in t.get("co-authored-by", []) + t.get("assisted-by", []))
    if not first("AI-Session-Id") and not co_author:
        return None
    sha = git("rev-parse", rev)
    return {"commit": sha, "short": sha[:8], "subject": git("log", "-1", "--format=%s", rev),
            "session_id": first("AI-Session-Id"), "client": first("AI-Client"), "gateway": first("AI-Gateway"),
            "key": first("AI-Gateway-Key"), "start": utc(first("AI-Window-Start")), "end": utc(first("AI-Window-End")),
            "co_authored_by_copilot": co_author}


def collect(args) -> list[dict]:
    if args.key and args.start:
        start, end = utc(args.start), utc(args.end) or datetime.now(timezone.utc)
        if not start:
            raise SystemExit("--start must be an ISO 8601 UTC time")
        return [{"commit": "manual", "short": "manual", "subject": "manual window", "session_id": "", "client": "",
                 "gateway": "", "key": args.key, "start": start, "end": end, "co_authored_by_copilot": False}]
    revs = git("rev-list", args.commit_range).split() if args.commit_range else [git("rev-parse", args.commit or "HEAD")]
    return [w for w in (commit_window(r) for r in reversed(revs)) if w]


def joinable(w: dict) -> bool:
    return bool(w["key"] and KEY_RE.match(w["key"]) and w["start"] and w["end"]
                and (w["commit"] == "manual" or SHA_RE.match(w["commit"])))


def build_query(windows: list[dict], slack_minutes: int) -> str:
    rows = ",\n".join(f'    "{w["commit"]}", "{w["key"]}", datetime({iso(w["start"])}), datetime({iso(w["end"])})'
                      for w in windows if joinable(w))
    return kql_file("session-provenance.kql").replace("{{WINDOWS}}", rows).replace("{{SLACK}}", f"{int(slack_minutes)}m")


def run_query(workspace_id: str, kql: str, days: int = 8) -> list[dict]:
    from azure.identity import DefaultAzureCredential
    from azure.monitor.query import LogsQueryClient, LogsQueryStatus

    client = LogsQueryClient(DefaultAzureCredential(exclude_interactive_browser_credential=True))
    resp = client.query_workspace(workspace_id, kql, timespan=timedelta(days=days))
    tables = resp.tables if resp.status == LogsQueryStatus.SUCCESS else resp.partial_data
    if not tables:
        return []
    t = tables[0]
    cols = [c if isinstance(c, str) else getattr(c, "name", str(c)) for c in t.columns]
    rows = []
    for r in t.rows:
        row = dict(zip(cols, r))
        for k, v in list(row.items()):
            if isinstance(v, str) and v.startswith("["):
                try:
                    row[k] = json.loads(v)
                except ValueError:
                    pass
            elif isinstance(v, datetime):
                row[k] = v.isoformat()
        rows.append(row)
    return rows


def developer_names(developers_csv: str | None) -> dict[str, str]:
    if not developers_csv or not pathlib.Path(developers_csv).exists():
        return {}
    with open(developers_csv, newline="", encoding="utf-8") as fh:
        return {(r.get("caller") or r.get("oid") or ""): r.get("developer", "") for r in csv.DictReader(fh)}


def _tokens(rows: list[dict], *cols: str) -> int | None:
    """Sum of reported token counts; None when every row has them blank (streamed calls report cost only)."""
    vals = [int(r[c]) for r in rows for c in cols if r.get(c) is not None]
    if not vals and any(r.get(c) is None for r in rows for c in cols):
        return None
    return sum(vals)


def _fmt_tokens(value: int | None, partial: bool) -> str:
    if value is None:
        return "n/a"
    return f"≥{value:,}" if partial else f"{value:,}"


def render(windows: list[dict], rows: list[dict], developers_csv: str | None) -> tuple[str, str]:
    names = developer_names(developers_csv)

    def who(key: str) -> str:
        return names.get(f"api-key:{key}") or key

    def partial(rs: list[dict]) -> bool:
        return any(int(r.get("NoTokenCalls") or 0) for r in rs)

    calls = sum(int(r.get("Calls") or 0) for r in rows)
    tin = _tokens(rows, "InputTokens")
    tout = _tokens(rows, "OutputTokens")
    some_missing = partial(rows)
    cost = sum(float(r.get("EstCostUsd") or 0) for r in rows)
    models = sorted({m for r in rows for m in (r.get("Models") or [])})
    keys = sorted({w["key"] for w in windows if w["key"]})
    missing = [w["short"] for w in windows if not joinable(w)]
    if not rows:
        status = f"AI provenance ({JOIN_LABEL}): no gateway calls found yet"
        md = (f"### AI provenance (Azure AI Gateway)\n\n{status} for {', '.join(w['short'] for w in windows) or 'no commits'}. "
              f"Log ingestion can take a few minutes; re-run the job if the commit was just made.\n")
        if missing:
            md += f"\nCommits without an `AI-Gateway-Key` trailer or window (can't be joined): {', '.join(missing)}.\n"
        return status, md
    total_tokens = None if tin is None and tout is None else (tin or 0) + (tout or 0)
    tokens_txt = "tokens n/a" if total_tokens is None else f"{_fmt_tokens(total_tokens, some_missing)} tokens"
    status = (f"AI provenance ({JOIN_LABEL}): {calls} calls, {tokens_txt}, ${cost:.4f} est., "
              f"models {', '.join(models)}, key {', '.join(keys)}")[:140]
    lines = [
        "### AI provenance (Azure AI Gateway)",
        "",
        f"**Join: {JOIN_LABEL}.** Gateway calls made with the commit's developer key between `AI-Window-Start` and "
        "`AI-Window-End`. Other calls made with the same key in that window are included.",
        "",
        "| Commit | Key (developer) | Client | Window (UTC) | Calls | Tokens in / out | Est. cost | Models | Co-authored-by: Copilot |",
        "|---|---|---|---|---|---|---|---|---|",
    ]
    by_commit: dict[str, list[dict]] = {}
    for r in rows:
        by_commit.setdefault(r.get("Commit", ""), []).append(r)
    for w in windows:
        window = f"{iso(w['start']) if w['start'] else '-'} → {iso(w['end']) if w['end'] else '-'}"
        co = "yes" if w["co_authored_by_copilot"] else "no"
        matched = by_commit.get(w["commit"], [])
        if not matched:
            lines.append(f"| {w['short']} | {w['key'] or '-'} | {w['client'] or '-'} | {window} | 0 | - | - | - | {co} |")
        for r in matched:
            p = partial([r])
            lines.append(
                f"| {w['short']} | {r.get('KeyName')} ({who(r.get('KeyName', ''))}) | {r.get('Client')} | {window} | "
                f"{r.get('Calls')} | {_fmt_tokens(_tokens([r], 'InputTokens'), p)} / {_fmt_tokens(_tokens([r], 'OutputTokens'), p)} | "
                f"${float(r.get('EstCostUsd') or 0):.4f} | {', '.join(r.get('Models') or [])} | {co} |")
    by_client: dict[str, list[dict]] = {}
    for r in rows:
        by_client.setdefault(r.get("Client", "?"), []).append(r)
    lines += ["", "| Client | Calls | Tokens | Est. cost |", "|---|---|---|---|"]
    for k, rs in sorted(by_client.items()):
        t = _tokens(rs, "InputTokens", "OutputTokens")
        lines.append(f"| {k} | {sum(int(r.get('Calls') or 0) for r in rs)} | {_fmt_tokens(t, partial(rs))} | "
                     f"${sum(float(r.get('EstCostUsd') or 0) for r in rs):.4f} |")
    lines += ["", f"**Total:** {calls} calls, {_fmt_tokens(tin, some_missing)} in / {_fmt_tokens(tout, some_missing)} out tokens, "
                  f"${cost:.4f} estimated (gateway estimate from tokens × public pricing; Azure Cost Management is the bill)."]
    if some_missing:
        lines += ["", "_Tokens: n/a (or ≥) because streamed calls, which is every GitHub Copilot call from VS Code, are logged "
                      "with their estimated cost but without token counts. The cost and call counts are complete._"]
    if missing:
        lines += ["", f"Commits without an `AI-Gateway-Key` trailer or window (not joined): {', '.join(missing)}."]
    lines += ["", "_Key names and token counts come from gateway logs. Prompts, code and completions are not logged._"]
    return status, "\n".join(lines) + "\n"


def reverse(args) -> int:
    """Gateway activity of one key -> the commits whose AI-Window-* covers each 10-minute bin."""
    if not (args.key and KEY_RE.match(args.key)) or not LOOKBACK_RE.match(args.lookback):
        raise SystemExit("--reverse needs --key copilot-<developer> and --lookback like 24h")
    kql = kql_file("key-activity.kql").replace("{{KEY_NAME}}", args.key).replace("{{LOOKBACK}}", args.lookback)
    if args.print_query:
        print(kql)
        return 0
    if not args.workspace_id:
        raise SystemExit("Set --workspace-id or LAW_WORKSPACE_ID (Log Analytics workspace ID, a GUID).")
    rows = run_query(args.workspace_id, kql)
    units = {"m": "minutes", "h": "hours", "d": "days"}
    log = git("log", "--all", f"--since={args.lookback[:-1]} {units[args.lookback[-1]]} ago",
              "--format=%H%x09%s%x09%(trailers:key=AI-Gateway-Key,valueonly,separator=%x2C)%x09"
              "%(trailers:key=AI-Window-Start,valueonly,separator=%x2C)%x09%(trailers:key=AI-Window-End,valueonly,separator=%x2C)")
    commits = []
    for line in log.splitlines():
        parts = line.split("\t")
        if len(parts) == 5 and parts[2] == args.key:
            commits.append((parts[0][:8], parts[1], utc(parts[3]), utc(parts[4])))
    print(f"Gateway activity for key {args.key} (last {args.lookback}), newest first; join: {JOIN_LABEL}\n")
    print(f"{'10-min bin (UTC)':<22} {'client':<26} {'calls':>5} {'tokens':>9} {'est. $':>8}  commits")
    for r in rows:
        b = utc(str(r.get("Bin")))
        hits = [f"{c[0]} {c[1][:40]}" for c in commits
                if b and c[2] and c[3] and c[2] - timedelta(minutes=10) <= b <= c[3]]
        tokens = "n/a" if r.get("Tokens") is None else f"{int(r.get('Tokens')):,}"
        print(f"{str(r.get('Bin'))[:19]:<22} {str(r.get('Client')):<26} {r.get('Calls'):>5} {tokens:>9} "
              f"{float(r.get('EstCostUsd') or 0):>8.4f}  {'; '.join(hits) or '(no commit yet)'}")
    return 0


def main() -> int:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    g = p.add_mutually_exclusive_group()
    g.add_argument("--commit")
    g.add_argument("--commit-range")
    p.add_argument("--key", help="runtime key name (manual window or --reverse)")
    p.add_argument("--start")
    p.add_argument("--end")
    p.add_argument("--reverse", action="store_true", help="start from gateway activity of --key and list matching commits")
    p.add_argument("--lookback", default="24h")
    p.add_argument("--slack-minutes", type=int, default=2, help="added on both sides of each window (clock skew, ingestion)")
    p.add_argument("--workspace-id", default=os.getenv("LAW_WORKSPACE_ID") or os.getenv("LAW_CUSTOMER_ID"))
    p.add_argument("--developers-csv", default=os.getenv("DEVELOPERS_CSV"))
    p.add_argument("--wait-seconds", type=int, default=0, help="retry while logs are still being ingested")
    p.add_argument("--markdown")
    p.add_argument("--json")
    p.add_argument("--print-query", action="store_true")
    a = p.parse_args()
    if a.reverse:
        return reverse(a)
    windows = collect(a)
    if not windows:
        print("No AI provenance trailers (AI-Session-Id or Co-authored-by: Copilot) found: nothing to report.")
        return 0
    if not any(joinable(w) for w in windows):
        _, md = render(windows, [], a.developers_csv)
        print(md)
        return 0
    kql = build_query(windows, a.slack_minutes)
    if a.print_query:
        print(kql)
        return 0
    if not a.workspace_id:
        raise SystemExit("Set --workspace-id or LAW_WORKSPACE_ID (Log Analytics workspace ID, a GUID).")
    deadline = time.time() + a.wait_seconds
    rows = run_query(a.workspace_id, kql)
    while not rows and time.time() < deadline:
        print("no rows yet; waiting 30s for log ingestion ...", file=sys.stderr)
        time.sleep(30)
        rows = run_query(a.workspace_id, kql)
    status, md = render(windows, rows, a.developers_csv)
    print(md)
    if a.markdown:
        pathlib.Path(a.markdown).write_text(md, encoding="utf-8")
    if a.json:
        ctx = [{**w, "start": iso(w["start"]) if w["start"] else None, "end": iso(w["end"]) if w["end"] else None}
               for w in windows]
        pathlib.Path(a.json).write_text(json.dumps({"status_line": status, "join": JOIN_LABEL, "commits": ctx,
                                                    "result": rows}, indent=1, default=str), encoding="utf-8")
    if os.getenv("GITHUB_STEP_SUMMARY"):
        with open(os.environ["GITHUB_STEP_SUMMARY"], "a", encoding="utf-8") as fh:
            fh.write(md)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
