"""Shared helpers for calling Azure AI Gateway keylessly (Microsoft Entra ID) from the demo scripts.

- One endpoint: {AI_GATEWAY_URL}/default/models/openai/v1 (OpenAI-compatible: Chat Completions and Responses).
- Identities: "presenter" (DefaultAzureCredential, e.g. your `az login`), "devA", "devB", "norole"
  (service principals created by infra/deploy.sh), or "none" (no token, to show a 401).
- GitHub Copilot developer keys (copilot-dev-a, ...): runtime keys whose secrets deploy.sh keeps in
  infra/.secrets.env for the demo tools only. The key NAME is the attribution value; the secret is never printed.
- Session ID: sent as the x-ai-session-id header (and optionally a W3C traceparent); never as a metric dimension.
"""
from __future__ import annotations

import base64
import json
import logging
import os
import pathlib
import subprocess
import time
import uuid
from dataclasses import dataclass, field
from datetime import datetime, timezone
from typing import Any

KIT_ROOT = pathlib.Path(__file__).resolve().parents[1]
GATEWAY_RESOURCE = "https://ai.gateway.azure.com"
IDENTITY_PREFIX = {"devA": "DEV_A", "devB": "DEV_B", "norole": "NOROLE"}

BOLD, DIM, GREEN, YELLOW, RED, CYAN, OFF = "\033[1m", "\033[2m", "\033[32m", "\033[33m", "\033[31m", "\033[36m", "\033[0m"


def load_env() -> None:
    """Load infra/.env, infra/.env.generated and infra/.secrets.env without overriding the shell."""
    try:
        from dotenv import load_dotenv
    except ImportError:  # pragma: no cover
        return
    # Most specific first: with override=False the first file to define a variable wins (the shell beats all).
    for name in (".secrets.env", ".env.generated", ".env.azd", ".env"):
        path = KIT_ROOT / "infra" / name
        if path.exists():
            load_dotenv(path, override=False)


load_env()


def env(name: str, default: str | None = None) -> str:
    value = os.getenv(name, default)
    if value is None or value == "":
        raise SystemExit(f"{RED}Missing {name}. Run infra/deploy.sh or set it in infra/.env{OFF}")
    return value


def gateway_url() -> str:
    return env("AI_GATEWAY_URL").rstrip("/")


def openai_base_url() -> str:
    return f"{gateway_url()}/default/models/openai/v1"


def copilot_alias() -> str:
    return os.getenv("COPILOT_MODEL_NAME") or "gpt-6.1-sol"


def copilot_client_header() -> dict[str, str]:
    """The static header VS Code sends through chatLanguageModels.json requestHeaders."""
    return {"x-ai-client": os.getenv("COPILOT_CLIENT_HEADER") or "vscode-github-copilot"}


def key_secret_var(key_name: str) -> str:
    return "AIGW_KEY_" + key_name.upper().replace("-", "_")


def developer_key(key_name: str) -> str:
    """Secret of a per-developer runtime key (copilot-<developer>), from the environment or infra/.secrets.env."""
    value = os.getenv(key_secret_var(key_name))
    if not value:
        raise SystemExit(f"{RED}No secret for key {key_name}: set {key_secret_var(key_name)} or run "
                         f"vscode-github-copilot/new-developer-key.sh {key_name} --save-local{OFF}")
    return value


# --------------------------------------------------------------------------- identity
def credential_for(identity: str):
    from azure.identity import ClientSecretCredential, DefaultAzureCredential

    if identity in ("presenter", "default"):
        return DefaultAzureCredential(exclude_interactive_browser_credential=True)
    if identity == "agent-mi":
        from azure.identity import ManagedIdentityCredential

        return ManagedIdentityCredential(client_id=env("AGENT_MI_CLIENT_ID"))
    prefix = IDENTITY_PREFIX.get(identity)
    if not prefix:
        raise SystemExit(f"Unknown identity '{identity}'. Use presenter, devA, devB, norole, agent-mi or none.")
    return ClientSecretCredential(
        tenant_id=env("AZURE_TENANT_ID"),
        client_id=env(f"{prefix}_CLIENT_ID"),
        client_secret=env(f"{prefix}_CLIENT_SECRET"),
    )


_TOKEN_CACHE: dict[str, tuple[str, float]] = {}


def get_token(identity: str = "presenter") -> str:
    """Entra access token for the gateway. Apps/SPs/MIs use /.default; a signed-in user (Azure CLI) uses /Data.All."""
    cached = _TOKEN_CACHE.get(identity)
    if cached and cached[1] - time.time() > 120:
        return cached[0]
    cred = credential_for(identity)
    # Lab 11: signed-in users (delegated) request /Data.All; service principals and managed identities /.default.
    preferred = [f"{GATEWAY_RESOURCE}/Data.All", f"{GATEWAY_RESOURCE}/.default"] if identity in ("presenter", "default") \
        else [f"{GATEWAY_RESOURCE}/.default"]
    scopes = ([os.environ["AIGW_TOKEN_SCOPE"]] if os.getenv("AIGW_TOKEN_SCOPE") else []) + preferred
    last_error: Exception | None = None
    for scope in dict.fromkeys(scopes):
        try:
            tok = cred.get_token(scope)
            _TOKEN_CACHE[identity] = (tok.token, float(tok.expires_on))
            return tok.token
        except Exception as exc:  # noqa: BLE001 - try the next documented scope
            last_error = exc
    raise SystemExit(f"{RED}Could not get an Entra token for {identity}: {last_error}{OFF}")


def token_claims(token: str) -> dict[str, Any]:
    """Decode (not validate) the JWT payload to show who the gateway will see. Never prints the token."""
    try:
        payload = token.split(".")[1]
        payload += "=" * (-len(payload) % 4)
        return json.loads(base64.urlsafe_b64decode(payload))
    except Exception:  # noqa: BLE001
        return {}


def describe_identity(identity: str) -> str:
    if identity == "none":
        return "no token"
    c = token_claims(get_token(identity))
    who = c.get("upn") or c.get("preferred_username") or c.get("app_displayname") or c.get("appid") or "?"
    return f"{who} (oid {c.get('oid', '?')}, aud {c.get('aud', '?')})"


# --------------------------------------------------------------------------- session id
def new_session_id() -> str:
    return str(uuid.uuid4())


def traceparent_for(session_id: str) -> str | None:
    """W3C traceparent whose trace-id is the session UUID (random, not user-identifying).
    VERIFY: whether the gateway continues an incoming trace context (then OTelLogs.TraceId == session hex)."""
    hex_id = session_id.replace("-", "").lower()
    if len(hex_id) != 32 or any(ch not in "0123456789abcdef" for ch in hex_id):
        return None
    return f"00-{hex_id}-{os.urandom(8).hex()}-01"


def session_headers(session_id: str | None = None, client_app: str | None = None) -> dict[str, str]:
    sid = session_id or os.getenv("AI_SESSION_ID")
    headers: dict[str, str] = {}
    if sid:
        headers[os.getenv("AI_SESSION_HEADER", "x-ai-session-id")] = sid
        if os.getenv("SEND_TRACEPARENT", "true").lower() == "true":
            tp = traceparent_for(sid)
            if tp:
                headers["traceparent"] = tp
    if client_app:
        # Informational only: on AI Gateway, app attribution comes from the Entra appid/azp claim or the API key.
        headers["x-client-app"] = client_app
    return headers


# --------------------------------------------------------------------------- clients
_TOOL_NAMES = ("read_file", "list_dir", "grep_search", "semantic_search", "replace_string_in_file", "create_file",
               "run_in_terminal", "get_errors", "run_tests", "fetch_webpage", "get_changed_files", "manage_todo_list")


def copilot_like_instructions(target_tokens: int = 16000) -> str:
    """A synthetic agent system prompt (instructions + tool schemas + workspace summary) of roughly target_tokens,
    so simulated traffic has GitHub Copilot agent-mode request sizes (lab 24 measured 14,000-38,000 input tokens).
    Contains no customer data and no real Copilot prompt text."""
    parts = ["You are a coding agent running in VS Code. Use the tools to read, edit and test code. "
             "Ask before running commands. Keep edits minimal and explain them briefly.\n"]
    i = 0
    while len(" ".join(parts)) < target_tokens * 4:  # ~4 characters per token
        name = _TOOL_NAMES[i % len(_TOOL_NAMES)]
        parts.append(json.dumps({"type": "function", "name": f"{name}_{i}", "description":
                                 f"Tool {name}: operates on the current workspace. Returns structured output. " * 3,
                                 "parameters": {"type": "object", "properties": {
                                     "path": {"type": "string", "description": "Absolute path in the workspace."},
                                     "query": {"type": "string", "description": "Search text or command."},
                                     "maxResults": {"type": "integer", "description": "Upper bound on results."}},
                                     "required": ["path"]}}))
        i += 1
    return "\n".join(parts)


def key_client(key_name: str, extra_headers: dict[str, str] | None = None):
    """OpenAI SDK client that authenticates with a per-developer runtime key (Authorization: Bearer), like VS Code."""
    from openai import OpenAI

    return OpenAI(base_url=openai_base_url(), api_key=developer_key(key_name),
                  default_headers=extra_headers or {}, max_retries=0, timeout=180)


def openai_client(identity: str = "presenter", session_id: str | None = None, client_app: str | None = None):
    """OpenAI SDK client pointed at the gateway. The token goes in Authorization: Bearer (never add an api-key header
    as well: the gateway answers 400 when both are present)."""
    from openai import OpenAI

    api_key = "no-token" if identity == "none" else get_token(identity)
    return OpenAI(
        base_url=openai_base_url(),
        api_key=api_key,
        default_headers=session_headers(session_id, client_app),
        max_retries=0,
        timeout=120,
    )


INTERESTING_HEADER_HINTS = ("retry-after", "token", "quota", "cost", "budget", "remaining", "limit", "x-ms-", "x-ai", "apim", "request-id")


def interesting_headers(headers) -> dict[str, str]:
    """Headers worth showing on stage. Header names for remaining budget/tokens are printed as returned (not assumed)."""
    out = {}
    for k, v in headers.items():
        lk = k.lower()
        if lk in ("content-type", "content-length", "date", "connection", "strict-transport-security"):
            continue
        if any(h in lk for h in INTERESTING_HEADER_HINTS):
            out[k] = v
    return out


# --------------------------------------------------------------------------- provenance ledger
@dataclass
class CallRecord:
    session_id: str
    step: str
    alias: str
    response_id: str | None
    served_model: str | None
    prompt_tokens: int | None
    completion_tokens: int | None
    status: int
    latency_ms: int
    tool: str = "simulator"
    ts: str = field(default_factory=lambda: datetime.now(timezone.utc).isoformat())


def _git_dir() -> pathlib.Path | None:
    try:
        out = subprocess.run(["git", "rev-parse", "--absolute-git-dir"], capture_output=True, text=True, check=True)
        return pathlib.Path(out.stdout.strip())
    except Exception:  # noqa: BLE001
        return None


_APPINSIGHTS_LOGGER: logging.Logger | None = None


def _appinsights_logger() -> logging.Logger | None:
    """Client-side provenance record in Application Insights (AppTraces). Optional: needs the connection string."""
    global _APPINSIGHTS_LOGGER
    if _APPINSIGHTS_LOGGER is not None:
        return _APPINSIGHTS_LOGGER
    conn = os.getenv("APPLICATIONINSIGHTS_CONNECTION_STRING")
    if not conn:
        return None
    try:
        from azure.monitor.opentelemetry import configure_azure_monitor

        configure_azure_monitor(connection_string=conn, logger_name="ai.provenance")
        logger = logging.getLogger("ai.provenance")
        logger.setLevel(logging.INFO)
        _APPINSIGHTS_LOGGER = logger
        return logger
    except Exception as exc:  # noqa: BLE001
        print(f"{YELLOW}App Insights logging disabled: {exc}{OFF}")
        return None


def record_call(rec: CallRecord) -> None:
    """Append to the local session ledger (.git/ai-sessions/<id>.jsonl, never committed) and, when configured,
    to Application Insights. Contains IDs, model names and token counts. No prompt or completion text."""
    gd = _git_dir()
    ledger_dir = (gd / "ai-sessions") if gd else (KIT_ROOT / ".ai-sessions")
    ledger_dir.mkdir(parents=True, exist_ok=True)
    with open(ledger_dir / f"{rec.session_id}.jsonl", "a", encoding="utf-8") as fh:
        fh.write(json.dumps(rec.__dict__) + "\n")
    logger = _appinsights_logger()
    if logger:
        logger.info(
            "ai.gateway.call",
            extra={
                "ai.session.id": rec.session_id,
                "gen_ai.response.id": rec.response_id or "",
                "gen_ai.request.model": rec.alias,
                "gen_ai.response.model": rec.served_model or "",
                "ai.step": rec.step,
                "ai.tool": rec.tool,
                "http.response.status_code": rec.status,
            },
        )


def flush_telemetry() -> None:
    try:
        from opentelemetry import _logs

        provider = _logs.get_logger_provider()
        if hasattr(provider, "force_flush"):
            provider.force_flush()
    except Exception:  # noqa: BLE001
        pass


def banner(title: str) -> None:
    print(f"\n{BOLD}{CYAN}=== {title} ==={OFF}")
