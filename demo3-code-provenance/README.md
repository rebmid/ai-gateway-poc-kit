# Demo 3: code provenance (prompt to commit) with GitHub Copilot in VS Code

**Story:** a customer developer opens the `acme-support-tools` repo in VS Code, picks the gateway model
(`gpt-6.1-sol`, Enterprise AI Gateway) in the Copilot Chat model picker and uses **agent mode** to fix a bug in the
support-ticket SLA module and add a test. Every model call goes through Azure AI Gateway with the developer's own
runtime key (`copilot-dev-a`). The developer commits and pushes; a GitHub Action posts an AI provenance summary:
calls, tokens, estimated cost and model for that commit.

| File | Purpose |
|---|---|
| `bin/ai-session` | Optional start/stop marker. Writes `.git/ai-session.json` (id, start, key name, client). Launches nothing. |
| `hooks/prepare-commit-msg` + `bin/ai-provenance-trailers.py` | Adds `AI-Session-Id`, `AI-Client`, `AI-Gateway`, `AI-Gateway-Key`, `AI-Window-Start`, `AI-Window-End`. Keeps any `Co-authored-by: Copilot` line and treats it as an AI-involvement signal. |
| `hooks/post-commit` | Closes a stopped session marker after the commit |
| `bin/install-hooks.sh` | Installs both hooks and the helper into a repo |
| `provenance_report.py` | Commit(s) → gateway calls (key + window); `--reverse` goes from a key's gateway activity to commits |
| `kql/session-provenance.kql` | The join, with a client breakdown (`Client`); `kql/key-activity.kql` for the reverse view |
| `github-workflow/ai-provenance.yml` | OIDC to Azure, Log Analytics Reader only: parses trailers, queries, writes the job summary, commit status and PR comment |
| `copilot_traffic_simulator.py` | Fallback: Responses API calls with the developer key, `x-ai-client: vscode-github-copilot` and Copilot-sized prompts |
| `sample-repo/` | `setup-sample-repo.sh` (SLA module with a deliberate weekend bug, tests, `.vscode/settings.json`, hooks, workflow) and `WALKTHROUGH.md` |

## How a commit is linked to gateway calls (and why it is approximate)

| Step | What happens |
|---|---|
| Calls | VS Code sends Copilot chat/agent requests to `https://<gw>/default/models/openai/v1/responses` with the key `copilot-dev-a` (Bearer) and `x-ai-client: vscode-github-copilot`. The gateway logs the call with the key, model, tokens and estimated cost. |
| Commit | The hook writes the key **name** and a time window: from `ai-session start` (never earlier than the previous commit) or, without a session, from the previous commit's time; to `ai-session stop` or the commit time. |
| Report | KQL selects the gateway calls with that key inside that window (±2 minutes). |

**Approximate: key + time window.** The gateway's telemetry attributes are claims/identity-based: a custom header
value is not logged as an attribute (the gateway reads `x-ai-session-id` only for session affinity), and VS Code
can't send a per-session header anyway. So the join counts every call made with that key in the window, including
another VS Code window or the Copilot CLI using the same key. One key per developer (and per tool if the customer wants
the split, for example `copilot-dev-a-cli`) keeps it tight.

Exact joins remain available where the customer controls the client: SDK-built agents and workflows (demos 1–2) send
`x-ai-session-id` and record `{session id, response id}`, so KQL 04 joins on the response ID. If the customer needs exact
session joins for Copilot too, APIM can log a request header directly (see `../demo2-policy-cost/apim-equivalent/`).

## VS Code's own trailer

With `git.addAICoAuthor` set to `chatAndAgent` (pilot repo only, opt-in), VS Code adds
`Co-authored-by: Copilot <copilot@github.com>` when committed code came from chat or agent mode. The hook keeps it,
and the report shows it as a column. It is a useful signal, not proof: the default is `off` since VS Code 1.119, the
VS Code team plans a consent prompt and may change the trailer text (verify item), and it doesn't cover inline
completions, which don't go through the gateway.

## Privacy

- **Logged by the gateway:** timestamp, key name, model/alias, token counts, estimated cost, HTTP status.
- **Not logged:** prompts, code and completions. Gateway **payload capture is off** and the kit never turns it on.
- **Commit trailers:** a random session ID, the client name, the gateway name, the key **name** and two timestamps.
  Never the key secret.
