# Claude Code client pack (v4)

Two files IT deploys to every developer machine. They close two gaps without LiteLLM in the path
(see ../docs/GAPS.md):

| File | Where it goes | What it does | Gap |
|-|-|-|-|
| `managed-settings.json` | macOS `/Library/Application Support/ClaudeCode/`, Linux and WSL `/etc/claude-code/`, Windows `C:\Program Files\ClaudeCode\` (or MDM / server-managed settings) | Points Claude Code at the gateway's Anthropic route and turns on Claude Code's own OpenTelemetry, sent to the v4 collector. Managed settings sit above user and project settings. | G11 |
| `CLAUDE.md` | The same folder as the managed settings file | Organization-wide instructions that developers cannot exclude. Holds the system message. | G14 (Claude Code only) |

Each developer still sets their own gateway key once, in `~/.claude/settings.json` under `env`:
`"ANTHROPIC_AUTH_TOKEN": "<value of gw-<key name> in Key Vault>"`. Use `ANTHROPIC_AUTH_TOKEN`, not
`ANTHROPIC_API_KEY`: the gateway rejects the `x-api-key` header that the second one sends (Microsoft lab 25).

## What the telemetry gives provenance

Every Claude Code API request event carries `session.id`, `user.email`, `model`, `cost_usd`, `request_id` and
`client_request_id` (Claude Code docs, "Monitoring"). The collector writes them to Application Insights
(`AppTraces` for events, `AppMetrics` for metrics). That gives the session for every call without the gateway or
LiteLLM passing a header through, so the commit-to-session chain no longer depends on EDGE-TEST-PLAN ET-03.

**Keep Acme's own session ID.** Acme's launcher generates the session ID that the git hook stamps as `AI-Session`
(requirements row 24). Have the launcher also set, for each session it starts:

```
OTEL_RESOURCE_ATTRIBUTES=acme.session.id=<launcher session id>,acme.engagement=<client>,acme.purpose=<purpose>,acme.tool=claude-code
```

Claude Code attaches resource attributes to every event, so the CI gate can find every Claude Code call for an
`AI-Session` trailer by `acme.session.id` (rows 23 to 25). That attribute is deliberately not in the managed
settings: a managed value would override the launcher's. Values cannot contain spaces.

```kusto
AppTraces
| where Properties["event.name"] == "api_request"
| project TimeGenerated, acmeSession = tostring(Properties["acme.session.id"]),
          session = tostring(Properties["session.id"]), user = tostring(Properties["user.email"]),
          model = tostring(Properties["model"]), usd = todouble(Properties["cost_usd"]),
          request = tostring(Properties["request_id"])
```

Field names follow the azuremonitor exporter's mapping of OpenTelemetry log attributes; check them on the first
real events (EDGE-TEST-PLAN ET-13). Prompts are not exported: `OTEL_LOG_USER_PROMPTS` is left off.

## Limits

- These events carry the session, model, tokens and cost, not the prompt and response bodies. The bodies come
  from the gateway's payload capture, keyed by API key and time, or from Langfuse with `routeVia=litellm`. Joining
  a body to a session is by key and time window unless ET-03 passes.
- Only Claude Code. Codex, OpenCode and apps need their own telemetry, or LiteLLM in their path, for session IDs
  and the system message.
- A developer can still run Claude Code without the managed file on a machine IT does not manage.
- The collector accepts OTLP over HTTPS from `developerPrivateCidrs` only. It has no authentication of its own.
