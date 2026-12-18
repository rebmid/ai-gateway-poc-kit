"""Load generator for demo 2: trigger the token limit (429 + Retry-After) and the per-developer cost budget
(403 LlmCostQuotaExceeded), printing status and gateway headers for every call.

  python demo2-policy-cost/loadgen.py --scenario tpm    --identity devA
  python demo2-policy-cost/loadgen.py --scenario budget --identity devA     # until 403
  python demo2-policy-cost/loadgen.py --scenario budget --identity devB     # same calls, bigger override: still 200
  python demo2-policy-cost/loadgen.py --scenario both   --identity devA
  python demo2-policy-cost/loadgen.py --scenario copilot-budget --key copilot-dev-b   # per-developer Copilot key -> 403

Bounded by design (max 12 requests per scenario, sequential, no client retries), as the product docs recommend
for limit verification. Header names for remaining tokens/budget are printed exactly as the gateway returns them.
"""
from __future__ import annotations

import argparse
import os
import pathlib
import sys
import time

import httpx

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))
from shared import aigw  # noqa: E402

# Rough client-side price table (USD per 1M tokens) only to narrate; the gateway's estimate is the one enforced.
PRICES = {"gpt-5-mini": (0.25, 2.00)}
SHORT_PROMPT = "List 25 common causes of slow Oracle E-Business Suite concurrent programs, one line each."
LONG_PROMPT = ("Write a detailed, 900-word runbook for diagnosing a doubled freight surcharge in SAP ECC SD pricing "
               "after a custom routine transport, including rollback, repricing and customer communication steps.")


def send(identity: str, alias: str, prompt: str, max_tokens: int, session_id: str) -> httpx.Response:
    headers = {"Authorization": f"Bearer {aigw.get_token(identity)}", "Content-Type": "application/json",
               **aigw.session_headers(session_id, client_app="loadgen")}
    body = {"model": alias, "messages": [{"role": "user", "content": prompt}], "max_completion_tokens": max_tokens}
    return httpx.post(f"{aigw.openai_base_url()}/chat/completions", headers=headers, json=body, timeout=180)


def send_key(key: str, alias: str, instructions: str, prompt: str, max_tokens: int) -> httpx.Response:
    """Same request shape as GitHub Copilot in VS Code: Responses API, runtime key as Bearer, x-ai-client header."""
    headers = {"Authorization": f"Bearer {aigw.developer_key(key)}", "Content-Type": "application/json",
               **aigw.copilot_client_header()}
    body = {"model": alias, "instructions": instructions, "input": prompt, "max_output_tokens": max_tokens}
    return httpx.post(f"{aigw.openai_base_url()}/responses", headers=headers, json=body, timeout=180)


def describe(i: int, identity: str, alias: str, r: httpx.Response, spent: float) -> float:
    hdrs = aigw.interesting_headers(r.headers)
    if r.status_code == 200:
        j = r.json()
        u = j.get("usage") or {}
        tin = u.get("prompt_tokens", u.get("input_tokens", 0))
        tout = u.get("completion_tokens", u.get("output_tokens", 0))
        p_in, p_out = PRICES.get(str(j.get("model", "")).split("-20")[0], (0, 0))
        est = (tin * p_in + tout * p_out) / 1_000_000
        spent += est
        print(f"#{i:<2} {identity:<6} {alias:<17} {aigw.GREEN}200{aigw.OFF}  in {tin:>5} / out {tout:>5} tok  "
              f"~${est:.4f} (session ~${spent:.4f})  {aigw.DIM}{hdrs}{aigw.OFF}")
    elif r.status_code == 429:
        print(f"#{i:<2} {identity:<6} {alias:<17} {aigw.YELLOW}429 Too Many Requests{aigw.OFF}  "
              f"Retry-After: {aigw.BOLD}{r.headers.get('retry-after', '?')}s{aigw.OFF}  {aigw.DIM}{hdrs}{aigw.OFF}")
        print(f"    {aigw.DIM}{r.text[:200]}{aigw.OFF}")
    elif r.status_code == 403:
        print(f"#{i:<2} {identity:<6} {alias:<17} {aigw.RED}403 Forbidden{aigw.OFF}  {r.text[:220]}")
        print(f"    {aigw.DIM}{hdrs}{aigw.OFF}")
    else:
        print(f"#{i:<2} {identity:<6} {alias:<17} {aigw.RED}{r.status_code}{aigw.OFF}  {r.text[:220]}")
    return spent


def scenario_tpm(identity: str, session_id: str, max_requests: int, honor_retry: bool) -> None:
    alias = os.getenv("ALIAS_DEMO_TPM", "chat-demo-tpm")
    aigw.banner(f"Token limit: {os.getenv('DEMO_TPM', '500')} tokens/min per caller on {alias} ({identity})")
    spent = 0.0
    for i in range(1, max_requests + 1):
        r = send(identity, alias, SHORT_PROMPT, 400, session_id)
        spent = describe(i, identity, alias, r, spent)
        if r.status_code == 429:
            if not honor_retry:
                print(f"\n{aigw.BOLD}The backend was never called for the 429.{aigw.OFF} Other callers keep their own counters.")
                return
            wait = int(r.headers.get("retry-after", "10") or 10)
            print(f"    waiting {wait}s as instructed by Retry-After ...")
            time.sleep(min(wait, 65))
        elif r.status_code != 200:
            return


def scenario_budget(identity: str, session_id: str, max_requests: int) -> None:
    alias = os.getenv("ALIAS_DEMO_BUDGET", "chat-demo-budget")
    aigw.banner(f"Per-developer cost budget on {alias} ({identity}); default ${os.getenv('DEMO_COST_BUDGET_USD', '0.01')} "
                f"per {os.getenv('DEMO_COST_PERIOD', 'hour')}, dev B override ${os.getenv('DEMO_COST_OVERRIDE_DEV_B_USD', '0.03')}")
    spent = 0.0
    for i in range(1, max_requests + 1):
        r = send(identity, alias, LONG_PROMPT, 1500, session_id)
        spent = describe(i, identity, alias, r, spent)
        if r.status_code == 403:
            print(f"\n{aigw.BOLD}Budget exhausted: stopped BEFORE the model was called.{aigw.OFF} "
                  f"Renews at the next UTC {os.getenv('DEMO_COST_PERIOD', 'hour')} boundary.")
            return
        if r.status_code != 200:
            return
    print(f"\n{aigw.DIM}No 403 within {max_requests} calls: check the override for this identity, or "
          f"azure.ai_gateway.price_missing (cost limits fail open when a price is missing).{aigw.OFF}")


def scenario_copilot_budget(key: str, max_requests: int, prompt_tokens: int) -> None:
    alias = aigw.copilot_alias()
    aigw.banner(f"Per-developer Copilot budget on {alias} for key {key} (policy copilot-daily-budget, per UTC day). "
                f"For a live 403, give the key a tiny override first: new-developer-key.sh {key} --daily-budget 0.02")
    instructions = aigw.copilot_like_instructions(prompt_tokens)
    spent = 0.0
    for i in range(1, max_requests + 1):
        r = send_key(key, alias, instructions, LONG_PROMPT, 1500)
        spent = describe(i, key, alias, r, spent)
        if r.status_code == 403:
            print(f"\n{aigw.BOLD}Key {key} is over its daily budget: stopped BEFORE the model was called.{aigw.OFF} "
                  f"Other developers' keys are not affected.")
            return
        if r.status_code != 200:
            return
    print(f"\n{aigw.DIM}No 403 within {max_requests} calls: the key's budget is larger than this run.{aigw.OFF}")


def main() -> int:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--scenario", choices=["tpm", "budget", "both", "copilot-budget"], default="tpm")
    p.add_argument("--key", default="copilot-dev-b", help="developer key for --scenario copilot-budget")
    p.add_argument("--copilot-prompt-tokens", type=int, default=6000)
    p.add_argument("--identity", default="devA")
    p.add_argument("--max-requests", type=int, default=12)
    p.add_argument("--honor-retry", action="store_true", help="wait Retry-After and continue (to approach the daily quota)")
    p.add_argument("--session-id", default=os.getenv("AI_SESSION_ID") or f"loadgen-{int(time.time())}")
    a = p.parse_args()
    if a.scenario == "copilot-budget":
        scenario_copilot_budget(a.key, min(a.max_requests, 12), a.copilot_prompt_tokens)
        return 0
    print(f"{aigw.DIM}caller: {aigw.describe_identity(a.identity)}  session: {a.session_id}{aigw.OFF}")
    if a.scenario in ("tpm", "both"):
        scenario_tpm(a.identity, a.session_id, min(a.max_requests, 12), a.honor_retry)
    if a.scenario in ("budget", "both"):
        scenario_budget(a.identity, a.session_id, min(a.max_requests, 12))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
