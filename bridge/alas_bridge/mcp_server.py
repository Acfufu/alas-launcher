#!/usr/bin/env python3
"""Stdio MCP server for the ALAS bridge control API (``/api/v1``).

Migrated from ``tools/mcp_server.py``. Dependency-light on purpose: only the
Python standard library is used (no third-party ``mcp`` SDK), so the server
runs in any Python 3.11+ interpreter that can reach the bridge.

Transport & protocol
--------------------
* stdio, one JSON-RPC 2.0 message per line (MCP stdio framing).
* MCP protocol traffic is written to **stdout only**; all diagnostics go to
  **stderr** via ``logging``.
* Local-only: the server binds nothing. It calls the loopback bridge at
  ``http://127.0.0.1:<port>/api/v1`` and sends the bridge bearer token.

Endpoint discovery
------------------
The bridge port + bearer token are read from the launcher's ``runtime.json``::

    {"port": 22367, "token": "<ALAS_BRIDGE_TOKEN>"}

Precedence for the file path: ``--runtime-json`` argument, then the
``ALAS_RUNTIME_JSON`` environment variable, then the default
``~/Library/Application Support/Alas/state/runtime.json``. The file is
re-read on every tool call so token rotation/port changes are picked up
without restarting the MCP server. ``--port`` overrides the port (kept for
backwards compatibility); the token is still taken from ``runtime.json``.
When the runtime file is absent, the server falls back to
``ALAS_BRIDGE_TOKEN`` / ``ALAS_BRIDGE_PORT`` (default 22267).

Tools
-----
  alas_health                          GET  /health
  alas_instances                       GET  /instances
  alas_scheduler_status {name}         GET  /instances/{name}/scheduler
  alas_scheduler_start  {name, func?}  POST /instances/{name}/start
  alas_scheduler_stop   {name, func?}  POST /instances/{name}/stop
  alas_notify {content, title?, instance?}
                                       POST /notify
  alas_logs {name, limit?, timeout?}   SSE  /events (log events, ANSI stripped)
  alas_schema {mod?, server?, instance?}
                                       GET  /schema[/{mod}]

Usage (e.g. in an MCP client config):
  python3 -m alas_bridge.mcp_server [--runtime-json PATH] [--port 22267]
  python3 /path/to/bridge/alas_bridge/mcp_server.py [--runtime-json PATH]
"""

from __future__ import annotations

import argparse
import http.client
import json
import logging
import os
import re
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass
from pathlib import Path
from typing import Any

PROTOCOL_VERSION = "2024-11-05"
SERVER_INFO = {"name": "alas-launcher-control", "version": "0.1.2"}
API_PREFIX = "/api/v1"
DEFAULT_RUNTIME_JSON = Path.home() / "Library/Application Support/Alas/state/runtime.json"
DEFAULT_PORT = 22267
DEFAULT_TIMEOUT = 10.0

LOGGER = logging.getLogger("alas_bridge.mcp_server")

_ANSI_RE = re.compile(r"\x1b\[[0-?]*[ -/]*[@-~]")


def strip_ansi(text: str) -> str:
    """Remove ANSI SGR/CSI sequences from rendered engine log text."""

    return _ANSI_RE.sub("", text)


class RuntimeConfigError(RuntimeError):
    """Raised when no usable bridge port/token configuration exists."""

    status_code = 503


@dataclass(frozen=True)
class Endpoint:
    port: int
    token: str
    host: str = "127.0.0.1"

    @property
    def base_url(self) -> str:
        return f"http://{self.host}:{self.port}{API_PREFIX}"

    def headers(self, extra: dict[str, str] | None = None) -> dict[str, str]:
        headers = {
            "Authorization": f"Bearer {self.token}",
            "Host": f"{self.host}:{self.port}",
            "Accept": "application/json",
        }
        if extra:
            headers.update(extra)
        return headers


def runtime_json_path(explicit: str | os.PathLike[str] | None = None) -> Path:
    """Resolve the runtime.json path with arg > env > default precedence."""

    if explicit:
        return Path(explicit).expanduser()
    env = os.environ.get("ALAS_RUNTIME_JSON", "").strip()
    if env:
        return Path(env).expanduser()
    return DEFAULT_RUNTIME_JSON


def _parse_port(value: Any) -> int | None:
    try:
        port = int(value)
    except (TypeError, ValueError):
        return None
    if 1 <= port <= 65535:
        return port
    return None


def load_runtime_config(path: Path) -> dict[str, Any]:
    """Read ``runtime.json`` and return its dict (raises on malformed data)."""

    try:
        text = path.read_text(encoding="utf-8")
    except FileNotFoundError as exc:
        raise RuntimeConfigError(f"runtime config not found: {path}") from exc
    except OSError as exc:
        raise RuntimeConfigError(f"cannot read runtime config {path}: {exc}") from exc
    try:
        data = json.loads(text)
    except ValueError as exc:
        raise RuntimeConfigError(f"runtime config {path} is not valid JSON: {exc}") from exc
    if not isinstance(data, dict):
        raise RuntimeConfigError(f"runtime config {path} must be a JSON object")
    return data


def resolve_endpoint(
    runtime_path: Path | None = None,
    *,
    port_override: int | None = None,
) -> Endpoint:
    """Build the bridge endpoint from runtime.json (with env fallbacks)."""

    path = runtime_path if runtime_path is not None else runtime_json_path()
    port: int | None = None
    token: str | None = None
    file_error: RuntimeConfigError | None = None
    try:
        data = load_runtime_config(path)
    except RuntimeConfigError as exc:
        file_error = exc
        data = {}
    if data:
        port = _parse_port(data.get("port"))
        raw_token = data.get("token")
        if isinstance(raw_token, str) and raw_token.strip():
            token = raw_token.strip()
    # Explicit --port wins; otherwise runtime.json, then env, then legacy default.
    if port_override is not None:
        override = _parse_port(port_override)
        if override is None:
            raise RuntimeConfigError(f"invalid --port value: {port_override!r}")
        port = override
    if port is None:
        port = _parse_port(os.environ.get("ALAS_BRIDGE_PORT"))
    if port is None:
        port = DEFAULT_PORT
    if token is None:
        env_token = os.environ.get("ALAS_BRIDGE_TOKEN", "").strip()
        if env_token:
            token = env_token
    if token is None:
        detail = str(file_error) if file_error is not None else f"missing 'token' in {path}"
        raise RuntimeConfigError(f"bridge bearer token unavailable ({detail})")
    return Endpoint(port=port, token=token)


def http_json(
    endpoint: Endpoint,
    method: str,
    path: str,
    body: dict[str, Any] | None = None,
    *,
    timeout: float = DEFAULT_TIMEOUT,
) -> tuple[int, Any]:
    """Call one bridge JSON endpoint; connection errors return status 0."""

    url = f"{endpoint.base_url}{path}"
    data = json.dumps(body).encode("utf-8") if body is not None else None
    headers = endpoint.headers({"Content-Type": "application/json"} if data else None)
    req = urllib.request.Request(url, data=data, method=method, headers=headers)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            raw = resp.read().decode("utf-8", "replace")
            try:
                return resp.status, json.loads(raw or "null")
            except ValueError:
                return resp.status, raw
    except urllib.error.HTTPError as exc:
        try:
            raw = exc.read().decode("utf-8", "replace")
            payload: Any = json.loads(raw or "null")
        except Exception:
            payload = None
        return exc.code, payload
    except urllib.error.URLError as exc:
        reason = getattr(exc, "reason", exc)
        return 0, f"connection failed (is the ALAS bridge running?): {reason}"
    except TimeoutError:
        return 0, "connection failed: request timed out"
    except OSError as exc:
        return 0, f"connection failed: {exc}"


def _payload_text(payload: Any) -> str:
    if isinstance(payload, str):
        return payload
    try:
        return json.dumps(payload, ensure_ascii=False)
    except (TypeError, ValueError):
        return str(payload)


def _https_error(status: int, payload: Any) -> str:
    if status == 0:
        return _payload_text(payload)
    return f"HTTP {status}: {_payload_text(payload)}"


def _quote_segment(value: str) -> str:
    return urllib.parse.quote(value, safe="")


# ---------------------------------------------------------------------------
# SSE log tail
# ---------------------------------------------------------------------------


def _iter_sse_frames(resp: http.client.HTTPResponse, deadline: float):
    """Yield parsed SSE frames from an open HTTP response until deadline."""

    event_type: str | None = None
    event_id: str | None = None
    data_lines: list[str] = []
    while True:
        if time.monotonic() >= deadline:
            break
        try:
            raw = resp.readline()
        except TimeoutError:
            break
        except (OSError, http.client.HTTPException):
            break
        if not raw:
            break
        line = raw.decode("utf-8", "replace").rstrip("\r\n")
        if line == "":
            if event_type is not None or data_lines:
                data_text = "\n".join(data_lines)
                try:
                    data: Any = json.loads(data_text) if data_text else None
                except ValueError:
                    data = None
                yield {"id": event_id, "event": event_type, "data": data}
            event_type = None
            event_id = None
            data_lines = []
            continue
        if line.startswith(":"):
            continue
        field, _, value = line.partition(":")
        if value.startswith(" "):
            value = value[1:]
        if field == "event":
            event_type = value
        elif field == "id":
            event_id = value
        elif field == "data":
            data_lines.append(value)


def tail_logs(
    endpoint: Endpoint,
    name: str,
    *,
    limit: int = 50,
    timeout: float = 2.0,
) -> tuple[bool, str]:
    """Tail rendered log events for ``name`` from the SSE stream."""

    limit = max(1, min(int(limit), 500))
    timeout = max(0.1, min(float(timeout), 30.0))
    conn = http.client.HTTPConnection(endpoint.host, endpoint.port, timeout=timeout)
    deadline = time.monotonic() + timeout
    lines: list[dict[str, Any]] = []
    try:
        conn.request(
            "GET",
            f"{API_PREFIX}/events",
            headers=endpoint.headers({"Accept": "text/event-stream"}),
        )
        resp = conn.getresponse()
        if resp.status != 200:
            body = resp.read().decode("utf-8", "replace")
            try:
                payload: Any = json.loads(body or "null")
            except ValueError:
                payload = body
            return False, _https_error(resp.status, payload)
        for frame in _iter_sse_frames(resp, deadline):
            if frame.get("event") != "log":
                continue
            data = frame.get("data")
            if not isinstance(data, dict) or data.get("instance") != name:
                continue
            ansi_text = data.get("ansi") or ""
            lines.append(
                {
                    "seq": data.get("seq"),
                    "ts": data.get("ts"),
                    "level": data.get("level"),
                    "error_dir": data.get("error_dir"),
                    "text": strip_ansi(str(ansi_text)),
                    "ansi": ansi_text,
                }
            )
            if len(lines) >= limit:
                break
    except TimeoutError:
        pass
    except (OSError, http.client.HTTPException) as exc:
        if not lines:
            return False, f"connection failed: {exc}"
    finally:
        try:
            conn.close()
        except Exception:
            pass
    return True, json.dumps(
        {"instance": name, "count": len(lines), "lines": lines},
        ensure_ascii=False,
    )


# ---------------------------------------------------------------------------
# Tool catalogue
# ---------------------------------------------------------------------------

TOOLS: list[dict[str, Any]] = [
    {
        "name": "alas_health",
        "description": (
            "Bridge health: bridge pid, upstream sha, OCR backend and an "
            "instances summary (total/running)."
        ),
        "inputSchema": {"type": "object", "properties": {}, "required": []},
    },
    {
        "name": "alas_instances",
        "description": (
            "List ALAS instances with scheduler states "
            "(state 1=running, 2=stopped, 3=error, 4=updating)."
        ),
        "inputSchema": {"type": "object", "properties": {}, "required": []},
    },
    {
        "name": "alas_scheduler_status",
        "description": (
            "Read-only scheduler snapshot for an instance: current/pending/"
            "waiting three-column view."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {"name": {"type": "string"}},
            "required": ["name"],
        },
    },
    {
        "name": "alas_scheduler_start",
        "description": "Start an ALAS instance scheduler (main loop) by name.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "name": {"type": "string"},
                "func": {
                    "type": "string",
                    "description": "Optional whitelisted tool func; omit/scheduler for the main loop.",
                },
            },
            "required": ["name"],
        },
    },
    {
        "name": "alas_scheduler_stop",
        "description": "Stop an ALAS instance scheduler (or a running tool func) by name.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "name": {"type": "string"},
                "func": {
                    "type": "string",
                    "description": "Optional func to stop; omit to stop the scheduler/main loop.",
                },
            },
            "required": ["name"],
        },
    },
    {
        "name": "alas_notify",
        "description": (
            "Push a notification through the main instance's onepush channel "
            "(requires a configured Error.OnePushConfig; unconfigured returns "
            "an honest ok with configured=false)."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "title": {"type": "string"},
                "content": {"type": "string"},
                "instance": {
                    "type": "string",
                    "description": "Optional instance whose config supplies OnePushConfig.",
                },
            },
            "required": ["content"],
        },
    },
    {
        "name": "alas_logs",
        "description": (
            "Tail recent rendered log lines for an instance (ANSI stripped in "
            "'text', raw ANSI in 'ansi'). Returns cached snapshot plus live lines."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "name": {"type": "string"},
                "limit": {"type": "integer", "minimum": 1, "maximum": 500},
                "timeout": {"type": "number", "minimum": 0.1, "maximum": 30},
            },
            "required": ["name"],
        },
    },
    {
        "name": "alas_schema",
        "description": (
            "Fetch the config schema for an instance mod ('alas'/'maa'/'fpy'); "
            "resolve the server via 'server' (cn/en/jp/tw) or 'instance'."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "mod": {"type": "string"},
                "server": {"type": "string"},
                "instance": {"type": "string"},
            },
            "required": [],
        },
    },
]

class McpServer:
    """Stateful stdio MCP handler bound to a runtime.json path."""

    def __init__(
        self,
        *,
        runtime_json: str | os.PathLike[str] | None = None,
        port_override: int | None = None,
        http_timeout: float = DEFAULT_TIMEOUT,
    ):
        self.runtime_path = runtime_json_path(runtime_json)
        self.port_override = port_override
        self.http_timeout = http_timeout

    def endpoint(self) -> Endpoint:
        return resolve_endpoint(self.runtime_path, port_override=self.port_override)

    # -- tool implementations ------------------------------------------------

    def _call_json(
        self,
        method: str,
        path: str,
        body: dict[str, Any] | None = None,
        *,
        timeout: float | None = None,
    ) -> tuple[bool, str]:
        endpoint = self.endpoint()
        status, payload = http_json(
            endpoint,
            method,
            path,
            body,
            timeout=self.http_timeout if timeout is None else timeout,
        )
        if status == 200:
            return True, _payload_text(payload)
        return False, _https_error(status, payload)

    def call_tool(self, name: str, args: dict[str, Any]) -> tuple[bool, str]:
        args = args or {}
        if name == "alas_health":
            return self._call_json("GET", "/health")
        if name == "alas_instances":
            return self._call_json("GET", "/instances")
        if name == "alas_scheduler_status":
            instance = str(args.get("name", "")).strip()
            if not instance:
                return False, "missing required argument: name"
            return self._call_json("GET", f"/instances/{_quote_segment(instance)}/scheduler")
        if name in ("alas_scheduler_start", "alas_scheduler_stop"):
            instance = str(args.get("name", "")).strip()
            if not instance:
                return False, "missing required argument: name"
            action = "start" if name.endswith("start") else "stop"
            body: dict[str, Any] = {"instance": instance}
            func = args.get("func")
            if func is not None and str(func).strip():
                body["func"] = str(func).strip()
            return self._call_json(
                "POST",
                f"/instances/{_quote_segment(instance)}/{action}",
                body,
            )
        if name == "alas_notify":
            content = str(args.get("content", "")).strip()
            if not content:
                return False, "missing required argument: content"
            title = str(args.get("title", "MCP"))
            body = {"title": title, "content": content}
            instance = args.get("instance")
            if instance is not None and str(instance).strip():
                body["instance"] = str(instance).strip()
            return self._call_json("POST", "/notify", body)
        if name in ("alas_logs", "alas_logs_tail"):
            instance = str(args.get("name", "")).strip()
            if not instance:
                return False, "missing required argument: name"
            try:
                limit = int(args.get("limit", 50))
            except (TypeError, ValueError):
                limit = 50
            try:
                timeout = float(args.get("timeout", 2.0))
            except (TypeError, ValueError):
                timeout = 2.0
            endpoint = self.endpoint()
            return tail_logs(endpoint, instance, limit=limit, timeout=timeout)
        if name == "alas_schema":
            mod = str(args.get("mod", "")).strip()
            path = f"/schema/{_quote_segment(mod)}" if mod else "/schema"
            params: dict[str, str] = {}
            server = str(args.get("server", "")).strip().lower()
            if server:
                if not re.fullmatch(r"[a-z0-9._-]{1,32}", server):
                    return False, f"invalid server: {server}"
                params["server"] = server
            instance = str(args.get("instance", "")).strip()
            if instance:
                params["instance"] = instance
            if params:
                path = f"{path}?{urllib.parse.urlencode(params)}"
            return self._call_json("GET", path)
        return False, f"unknown tool: {name}"

    # -- MCP JSON-RPC dispatch -------------------------------------------------

    def _error(self, msg_id: Any, code: int, message: str) -> dict[str, Any]:
        return {"jsonrpc": "2.0", "id": msg_id, "error": {"code": code, "message": message}}

    def handle(self, msg: dict[str, Any]) -> dict[str, Any] | None:
        if not isinstance(msg, dict):
            return self._error(None, -32600, "Invalid Request")
        method = msg.get("method", "")
        msg_id = msg.get("id")
        is_notification = "id" not in msg or msg_id is None
        if method == "initialize":
            return {
                "jsonrpc": "2.0",
                "id": msg_id,
                "result": {
                    "protocolVersion": PROTOCOL_VERSION,
                    "capabilities": {"tools": {}},
                    "serverInfo": SERVER_INFO,
                },
            }
        if method in ("notifications/initialized", "notifications/cancelled"):
            return None
        if isinstance(method, str) and method.startswith("notifications/"):
            return None
        if method == "ping":
            return {"jsonrpc": "2.0", "id": msg_id, "result": {}}
        if method == "tools/list":
            return {"jsonrpc": "2.0", "id": msg_id, "result": {"tools": TOOLS}}
        if method == "tools/call":
            params = msg.get("params") or {}
            if not isinstance(params, dict):
                return self._error(msg_id, -32602, "Invalid params")
            name = params.get("name", "")
            arguments = params.get("arguments") or {}
            if not isinstance(arguments, dict):
                return self._error(msg_id, -32602, "Invalid params: arguments must be an object")
            try:
                ok, text = self.call_tool(str(name), arguments)
            except RuntimeConfigError as exc:
                ok, text = False, str(exc)
            except Exception as exc:
                LOGGER.exception("tool %s failed", name)
                ok, text = False, f"tool failed: {exc}"
            return {
                "jsonrpc": "2.0",
                "id": msg_id,
                "result": {
                    "content": [{"type": "text", "text": text}],
                    "isError": not ok,
                },
            }
        if is_notification:
            return None
        return self._error(msg_id, -32601, f"Method not found: {method}")


def handle(
    msg: dict[str, Any] | int,
    server: McpServer | dict[str, Any] | None = None,
) -> dict[str, Any] | None:
    """Module-level convenience wrapper around :class:`McpServer.handle`.

    Also accepts the legacy ``handle(port, message)`` ordering for callers
    migrating from ``tools/mcp_server.py``.
    """

    if isinstance(msg, int) and isinstance(server, dict):
        legacy_port = msg
        legacy_msg = server
        return McpServer(port_override=legacy_port).handle(legacy_msg)
    if not isinstance(msg, dict):
        return McpServer()._error(None, -32600, "Invalid Request")
    return (server if isinstance(server, McpServer) else McpServer()).handle(msg)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="ALAS bridge stdio MCP server")
    parser.add_argument(
        "--runtime-json",
        default=None,
        help=(
            "path to runtime.json (overrides ALAS_RUNTIME_JSON; default "
            "~/Library/Application Support/Alas/state/runtime.json)"
        ),
    )
    parser.add_argument(
        "--port",
        type=int,
        default=None,
        help="override the bridge port from runtime.json (default: from runtime.json)",
    )
    parser.add_argument(
        "--http-timeout",
        type=float,
        default=DEFAULT_TIMEOUT,
        help="per-request HTTP timeout in seconds",
    )
    args = parser.parse_args(argv)

    logging.basicConfig(
        level=os.environ.get("ALAS_MCP_LOG_LEVEL", "WARNING").upper(),
        stream=sys.stderr,
        format="%(asctime)s %(levelname)s %(name)s: %(message)s",
    )
    server = McpServer(
        runtime_json=args.runtime_json,
        port_override=args.port,
        http_timeout=args.http_timeout,
    )
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            msg = json.loads(line)
        except ValueError:
            resp: dict[str, Any] | None = {
                "jsonrpc": "2.0",
                "id": None,
                "error": {"code": -32700, "message": "Parse error"},
            }
        else:
            try:
                resp = server.handle(msg)
            except Exception as exc:
                LOGGER.exception("unhandled MCP request failure")
                msg_id = msg.get("id") if isinstance(msg, dict) else None
                resp = (
                    {
                        "jsonrpc": "2.0",
                        "id": msg_id,
                        "error": {"code": -32603, "message": f"Internal error: {exc}"},
                    }
                    if msg_id is not None
                    else None
                )
        if resp is None:
            continue
        sys.stdout.write(json.dumps(resp, ensure_ascii=False) + "\n")
        sys.stdout.flush()
    return 0


if __name__ == "__main__":
    sys.exit(main())
