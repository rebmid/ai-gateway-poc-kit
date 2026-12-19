"""Keeps Acme's per-person dollar cap whole across the AI Gateway and LiteLLM, stops teams that go over, warns
at 80 percent, and re-applies the premium-model condition. Runs every 15 minutes as a Container Apps job
(infra/ops-behind.bicep) inside the VNet, so it can reach the internal LiteLLM.

What it closes (docs/GAPS.md):
  G2  One cap across modalities. Text goes through the gateway, images and rerank through LiteLLM. For each
      developer, with G = gateway spend and L = LiteLLM spend this calendar month and cap = their monthly USD:
        gateway cost-limit override = cap - L          (the gateway counter holds G)
        LiteLLM key max_budget      = key spend + max(0, cap - G - L)
      So G + L stays at or under cap, a run behind (up to 15 minutes, plus telemetry ingestion).
  G6  Team hard stop. When a team's G + L reaches its budget, its gateway keys are suspended (state, lab 10) and
      its LiteLLM keys blocked. Both are released when the team is back under, for example on the 1st.
  G7  80 percent warning. Prints BUDGET-WARN and BUDGET-OVER lines that the budget-warning alert picks up.
  G5  Premium models. Re-applies the alias backend condition, because aliases published with the CLI
      (import-claude.ps1, routeVia=foundry) do not get it from Bicep.

Limits:
  - A redeploy of the Bicep resets the overrides to their Bicep values until the next run.
  - Gateway spend comes from OTelLogs, a few minutes behind. Concurrent calls can overshoot (lab 07).
  - If LiteLLM cannot be read, nothing is changed: guessing L = 0 would hand back the full cap.

Usage: python3 budget_sync.py --config config.json [--dry-run]
Needs: az signed in (the job uses its managed identity), LITELLM_MASTER_KEY in the environment.
"""
import argparse
import datetime as dt
import json
import os
import subprocess
import sys
import urllib.parse
import urllib.request

API = "2026-11-01"
HOLD = "hold=team-budget"


def az(args, body=None):
    cmd = ["az"] + args + ["-o", "json", "--only-show-errors"]
    if body is not None:
        cmd += ["--body", json.dumps(body), "--headers", "Content-Type=application/json"]
    out = subprocess.run(cmd, check=True, capture_output=True, text=True).stdout
    return json.loads(out) if out.strip() else None


def arm(method, path, body=None):
    url = f"https://management.azure.com{path}{'&' if '?' in path else '?'}api-version={API}"
    return az(["rest", "--method", method, "--url", url], body)


def litellm(method, url, path, body=None, query=None):
    full = url.rstrip("/") + path + ("?" + urllib.parse.urlencode(query) if query else "")
    req = urllib.request.Request(full, method=method, data=json.dumps(body).encode() if body is not None else None)
    req.add_header("Authorization", "Bearer " + os.environ["LITELLM_MASTER_KEY"])
    req.add_header("Content-Type", "application/json")
    with urllib.request.urlopen(req, timeout=30) as r:
        raw = r.read()
    return json.loads(raw) if raw else None


def gateway_spend(cfg):
    query = (
        "OTelLogs\n"
        "| where TimeGenerated >= startofmonth(now())\n"
        '| where isnotempty(tostring(Attributes["gen_ai.request.model"]))\n'
        '| extend key = tostring(split(tostring(Attributes["azure.ai_gateway.api_key_id"]), "/")[-1]),\n'
        '         usd = todouble(Attributes["azure.ai_gateway.client.token.cost"])\n'
        "| where isnotempty(key)\n"
        "| summarize Usd = sum(usd) by key"
    )
    rows = az(["monitor", "log-analytics", "query", "-w", cfg["workspaceCustomerId"], "--analytics-query", query])
    return {r["key"]: float(r["Usd"] or 0) for r in rows}


def litellm_state(cfg, keys):
    """Month-to-date spend per developer (spend logs by user_id, set to the key name by new-developer.ps1), and
    each developer's LiteLLM key row."""
    today = dt.datetime.now(dt.timezone.utc).date()
    start, end = today.replace(day=1).isoformat(), (today + dt.timedelta(days=1)).isoformat()
    spend = {}
    for k in keys:
        days = litellm("GET", cfg["litellmUrl"], "/spend/logs",
                       query={"user_id": k, "start_date": start, "end_date": end}) or []
        spend[k] = sum(float(d.get("spend") or 0) for d in days)
    rows, page = {}, 1
    while True:
        res = litellm("GET", cfg["litellmUrl"], "/key/list",
                      query={"page": page, "size": 100, "return_full_object": "true"})
        for r in res.get("keys", []):
            if isinstance(r, dict) and r.get("key_alias") in keys:
                rows[r["key_alias"]] = r
        if page >= int(res.get("total_pages") or 1):
            break
        page += 1
    return spend, rows


def main() -> int:
    p = argparse.ArgumentParser()
    p.add_argument("--config", required=True)
    p.add_argument("--dry-run", action="store_true")
    a = p.parse_args()
    cfg = json.load(open(a.config))
    dry = a.dry_run

    gw_path = (f"/subscriptions/{cfg['subscriptionId']}/resourceGroups/{cfg['resourceGroup']}"
               f"/providers/Microsoft.ApiManagement/aigateways/{cfg['gatewayName']}")
    devs = cfg["developers"]
    default_cap = float(cfg["defaultMonthlyUsd"])
    warn = float(cfg.get("warnShare", 0.8))
    keys = [d["key"] for d in devs]
    cap = {d["key"]: float(d.get("monthlyUsd") or default_cap) for d in devs}
    team_of = {d["key"]: d["team"] for d in devs}

    g = gateway_spend(cfg)
    try:
        l, rows = litellm_state(cfg, keys)
    except Exception as e:  # noqa: BLE001 - any failure means L is unknown
        print(f"SYNC-ERROR LiteLLM unreadable, nothing changed: {e}")
        return 2

    # ---- per developer: status, gateway override, LiteLLM budget ----
    overrides = {}
    for k in keys:
        gk, lk, c = g.get(k, 0.0), l.get(k, 0.0), cap[k]
        total = gk + lk
        status = "BUDGET-OVER" if total >= c else "BUDGET-WARN" if total >= warn * c else "ok"
        if status != "ok":
            print(f"{status} key={k} team={team_of[k]} gateway={gk:.2f} litellm={lk:.2f} total={total:.2f} cap={c:.2f}")
        overrides[k] = max(0.01, round(c - lk, 2))
        row = rows.get(k)
        if row is not None:
            target = round(float(row.get("spend") or 0) + max(0.0, c - gk - lk), 4)
            if abs(float(row.get("max_budget") or -1) - target) > 0.01:
                print(f"litellm key={k} max_budget {row.get('max_budget')} -> {target}")
                if not dry:
                    litellm("POST", cfg["litellmUrl"], "/key/update", {"key": row["token"], "max_budget": target})

    # ---- aliases: cost-limit overrides (G2) and premium condition (G5) ----
    aliases = arm("GET", f"{gw_path}/workspaces/default/aliases").get("value", [])
    for al in aliases:
        props = al["properties"]
        patch = {}
        policies = props.get("policies") or []
        new_policies = []
        for pol in policies:
            if pol.get("type") == "costLimit" and pol.get("id") == cfg["costPolicyId"]:
                kept = [o for o in pol.get("overrides") or [] if not o.get("apiKeyResourceId")]
                keyed = [{"apiKeyResourceId": f"{gw_path}/apiKeys/{k}", "amount": overrides[k]} for k in keys
                         if overrides[k] != float(pol.get("amount") or 0)]
                pol = {**pol, "overrides": keyed + kept}
            new_policies.append(pol)
        if json.dumps(new_policies, sort_keys=True).lower() != json.dumps(policies, sort_keys=True).lower():
            patch["policies"] = new_policies
        if props.get("aliasName", al["name"]) in cfg.get("premiumModels", []):
            backends = props.get("backendModels") or []
            if any(b.get("when") != cfg["premiumCondition"] for b in backends):
                patch["backendModels"] = [{**b, "when": cfg["premiumCondition"]} for b in backends]
        if patch:
            print(f"alias {al['name']}: update {', '.join(patch)}")
            if not dry:
                arm("PATCH", f"{gw_path}/workspaces/default/aliases/{al['name']}", {"properties": patch})

    # ---- teams: hard stop (G6) ----
    for t in cfg.get("teams", []):
        team, budget = t["team"], float(t["monthlyUsd"])
        members = [k for k in keys if team_of[k] == team]
        spent = sum(g.get(k, 0.0) + l.get(k, 0.0) for k in members)
        over = budget > 0 and spent >= budget
        if over:
            print(f"TEAM-OVER team={team} spent={spent:.2f} budget={budget:.2f}")
        elif budget > 0 and spent >= warn * budget:
            print(f"TEAM-WARN team={team} spent={spent:.2f} budget={budget:.2f}")
        if not cfg.get("enforceTeams", True):
            continue
        for k in members:
            key = arm("GET", f"{gw_path}/apiKeys/{k}")
            kp = key.get("properties", {})
            name = kp.get("displayName") or k
            held = HOLD in name
            if over and (kp.get("state") != "suspended" or not held):
                print(f"suspend key={k} team={team}")
                if not dry:
                    arm("PATCH", f"{gw_path}/apiKeys/{k}",
                        {"properties": {"state": "suspended", "displayName": name if held else f"{name} | {HOLD}"}})
            elif not over and held:
                print(f"release key={k} team={team}")
                if not dry:
                    arm("PATCH", f"{gw_path}/apiKeys/{k}",
                        {"properties": {"state": "active", "displayName": name.replace(f" | {HOLD}", "")}})
            row = rows.get(k)
            if row is None:
                continue
            meta = dict(row.get("metadata") or {})
            if over and meta.get("hold") != "team-budget":
                if not dry:
                    litellm("POST", cfg["litellmUrl"], "/key/block", {"key": row["token"]})
                    litellm("POST", cfg["litellmUrl"], "/key/update",
                            {"key": row["token"], "metadata": {**meta, "hold": "team-budget"}})
            elif not over and meta.get("hold") == "team-budget":
                meta.pop("hold")
                if not dry:
                    litellm("POST", cfg["litellmUrl"], "/key/unblock", {"key": row["token"]})
                    litellm("POST", cfg["litellmUrl"], "/key/update", {"key": row["token"], "metadata": meta})
    print("SYNC-OK")
    return 0


if __name__ == "__main__":
    sys.exit(main())
