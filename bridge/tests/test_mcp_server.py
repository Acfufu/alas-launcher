"""Unit tests for ``alas_bridge.mcp_server`` (stdio MCP bridge client).

Covers runtime.json discovery precedence, endpoint resolution, HTTP JSON
transport error mapping, SSE log tailing with a fake connection, JSON-RPC
dispatch (initialize/ping/tools/list/tools/call/notifications), the stdio
loop, the legacy module-level ``handle`` and an integration-lite roundtrip
against a live bridge on an ephemeral loopback port.
"""

from __future__ import annotations

import io
import json
import os
import time
import urllib.error
import urllib.request
from collections.abc import Callable, Sequence
from email.message import Message
from pathlib import Path
from typing import Any, ClassVar, cast

import pytest

from alas_bridge import mcp_server as mcp
from support import LiveBridge

TOKEN = "mcp-test-token"


@pytest.fixture(autouse=True)
def _clean_env(monkeypatch: pytest.MonkeyPatch) -> None:
    for key in (
        "ALAS_RUNTIME_JSON",
        "ALAS_SHELL_CONTROL_JSON",
        "ALAS_BRIDGE_PORT",
        "ALAS_BRIDGE_TOKEN",
    ):
        monkeypatch.delenv(key, raising=False)


def _write_runtime(path: Path, payload: Any) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    if isinstance(payload, str):
        path.write_text(payload, encoding="utf-8")
    else:
        path.write_text(json.dumps(payload), encoding="utf-8")
    return path


def _sse_frame(event: str, data: Any, *, event_id: str | None = None) -> bytes:
    lines: list[str] = []
    if event_id is not None:
        lines.append(f"id: {event_id}")
    lines.append(f"event: {event}")
    text = data if isinstance(data, str) else json.dumps(data)
    for part in text.split("\n"):
        lines.append(f"data: {part}")
    return ("\n".join(lines) + "\n\n").encode("utf-8")


# ---------------------------------------------------------------------------
# Endpoint discovery / resolution
# ---------------------------------------------------------------------------


def test_strip_ansi() -> None:
    raw = "\x1b[31mERROR\x1b[0m plain \x1b[1;33mWARN\x1b[0m"
    assert mcp.strip_ansi(raw) == "ERROR plain WARN"
    assert mcp.strip_ansi("no escapes") == "no escapes"


def test_endpoint_defaults_and_headers() -> None:
    ep = mcp.Endpoint(port=23456, token="tok")
    assert ep.host == "127.0.0.1"
    assert ep.base_url == "http://127.0.0.1:23456/api/v1"
    headers = ep.headers()
    assert headers == {
        "Authorization": "Bearer tok",
        "Host": "127.0.0.1:23456",
        "Accept": "application/json",
    }
    merged = ep.headers({"Accept": "text/event-stream", "X-Extra": "1"})
    assert merged["Accept"] == "text/event-stream"
    assert merged["X-Extra"] == "1"
    assert merged["Authorization"] == "Bearer tok"
    custom = mcp.Endpoint(port=1, token="t", host="127.0.0.2")
    assert custom.base_url == "http://127.0.0.2:1/api/v1"
    assert custom.headers()["Host"] == "127.0.0.2:1"


def test_runtime_json_path_precedence(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    assert mcp.runtime_json_path() == mcp.DEFAULT_RUNTIME_JSON
    monkeypatch.setenv("ALAS_RUNTIME_JSON", "   ")
    assert mcp.runtime_json_path() == mcp.DEFAULT_RUNTIME_JSON
    env_path = tmp_path / "env-runtime.json"
    monkeypatch.setenv("ALAS_RUNTIME_JSON", f"  {env_path}  ")
    assert mcp.runtime_json_path() == env_path
    explicit = tmp_path / "explicit.json"
    assert mcp.runtime_json_path(explicit) == explicit
    assert mcp.runtime_json_path(str(explicit)) == explicit
    monkeypatch.setenv("HOME", str(tmp_path))
    assert mcp.runtime_json_path("~/nested/runtime.json") == tmp_path / "nested" / "runtime.json"
    monkeypatch.setenv("ALAS_RUNTIME_JSON", "~/from-env.json")
    assert mcp.runtime_json_path() == tmp_path / "from-env.json"


def test_load_runtime_config(tmp_path: Path) -> None:
    good = _write_runtime(tmp_path / "runtime.json", {"port": 23456, "token": "tok"})
    assert mcp.load_runtime_config(good) == {"port": 23456, "token": "tok"}

    missing = tmp_path / "missing.json"
    with pytest.raises(mcp.RuntimeConfigError) as excinfo:
        mcp.load_runtime_config(missing)
    assert str(excinfo.value) == f"runtime config not found: {missing}"

    bad_json = _write_runtime(tmp_path / "bad.json", "{not json")
    with pytest.raises(mcp.RuntimeConfigError) as excinfo:
        mcp.load_runtime_config(bad_json)
    assert str(excinfo.value).startswith(f"runtime config {bad_json} is not valid JSON:")

    not_object = _write_runtime(tmp_path / "list.json", "[1, 2]")
    with pytest.raises(mcp.RuntimeConfigError) as excinfo:
        mcp.load_runtime_config(not_object)
    assert str(excinfo.value) == f"runtime config {not_object} must be a JSON object"

    directory = tmp_path / "as-dir"
    directory.mkdir()
    with pytest.raises(mcp.RuntimeConfigError) as excinfo:
        mcp.load_runtime_config(directory)
    assert str(excinfo.value).startswith(f"cannot read runtime config {directory}:")
    assert mcp.RuntimeConfigError.status_code == 503


def test_resolve_endpoint_from_runtime_file(tmp_path: Path) -> None:
    path = _write_runtime(tmp_path / "runtime.json", {"port": 23456, "token": "  tok  "})
    ep = mcp.resolve_endpoint(path)
    assert ep == mcp.Endpoint(port=23456, token="tok")
    # Port as string is parsed; surrounding whitespace stripped.
    path = _write_runtime(tmp_path / "runtime.json", {"port": "23457", "token": " t2 "})
    assert mcp.resolve_endpoint(path) == mcp.Endpoint(port=23457, token="t2")


def test_resolve_endpoint_port_override_wins(tmp_path: Path) -> None:
    path = _write_runtime(tmp_path / "runtime.json", {"port": 23456, "token": "tok"})
    assert mcp.resolve_endpoint(path, port_override=34567) == mcp.Endpoint(port=34567, token="tok")


@pytest.mark.parametrize("bad_override", [0, -1, 65536])
def test_resolve_endpoint_rejects_invalid_port_override(tmp_path: Path, bad_override: int) -> None:
    path = _write_runtime(tmp_path / "runtime.json", {"port": 23456, "token": "tok"})
    with pytest.raises(mcp.RuntimeConfigError) as excinfo:
        mcp.resolve_endpoint(path, port_override=bad_override)
    assert str(excinfo.value) == f"invalid --port value: {bad_override!r}"


def test_resolve_endpoint_env_fallbacks(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    missing = tmp_path / "missing.json"
    monkeypatch.setenv("ALAS_BRIDGE_PORT", "45678")
    monkeypatch.setenv("ALAS_BRIDGE_TOKEN", " env-token ")
    ep = mcp.resolve_endpoint(missing)
    assert ep == mcp.Endpoint(port=45678, token="env-token")

    monkeypatch.delenv("ALAS_BRIDGE_PORT")
    ep = mcp.resolve_endpoint(missing)
    assert ep == mcp.Endpoint(port=mcp.DEFAULT_PORT, token="env-token")

    monkeypatch.setenv("ALAS_BRIDGE_PORT", "not-a-port")
    ep = mcp.resolve_endpoint(missing)
    assert ep.port == mcp.DEFAULT_PORT


def test_resolve_endpoint_port_precedence(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    path = _write_runtime(tmp_path / "runtime.json", {"port": 23456, "token": "tok"})
    monkeypatch.setenv("ALAS_BRIDGE_PORT", "45678")
    # File port wins over env port; explicit --port wins over both.
    assert mcp.resolve_endpoint(path).port == 23456
    assert mcp.resolve_endpoint(path, port_override=34567).port == 34567
    # Invalid file port falls through to env port; non-string token falls through to env.
    monkeypatch.setenv("ALAS_BRIDGE_TOKEN", "env-tok")
    path = _write_runtime(tmp_path / "runtime.json", {"port": "abc", "token": 123})
    ep = mcp.resolve_endpoint(path)
    assert ep == mcp.Endpoint(port=45678, token="env-tok")
    # Port override with bad value still raises even when file/env are usable.
    with pytest.raises(mcp.RuntimeConfigError):
        mcp.resolve_endpoint(path, port_override=0)


def test_resolve_endpoint_blank_file_token_falls_back(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    path = _write_runtime(tmp_path / "runtime.json", {"port": 23456, "token": "   "})
    monkeypatch.setenv("ALAS_BRIDGE_TOKEN", "env-tok")
    assert mcp.resolve_endpoint(path) == mcp.Endpoint(port=23456, token="env-tok")


def test_resolve_endpoint_missing_token_errors(tmp_path: Path) -> None:
    missing = tmp_path / "missing.json"
    with pytest.raises(mcp.RuntimeConfigError) as excinfo:
        mcp.resolve_endpoint(missing)
    assert str(excinfo.value) == (
        f"bridge bearer token unavailable (runtime config not found: {missing})"
    )

    no_token = _write_runtime(tmp_path / "no-token.json", {"port": 23456})
    with pytest.raises(mcp.RuntimeConfigError) as excinfo:
        mcp.resolve_endpoint(no_token)
    assert str(excinfo.value) == f"bridge bearer token unavailable (missing 'token' in {no_token})"

    malformed = _write_runtime(tmp_path / "malformed.json", "{oops")
    with pytest.raises(mcp.RuntimeConfigError) as excinfo:
        mcp.resolve_endpoint(malformed)
    assert str(excinfo.value).startswith(
        f"bridge bearer token unavailable (runtime config {malformed} is not valid JSON:"
    )


def test_resolve_endpoint_uses_env_runtime_json_path(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    path = _write_runtime(tmp_path / "env.json", {"port": 23458, "token": "env-path-tok"})
    monkeypatch.setenv("ALAS_RUNTIME_JSON", str(path))
    assert mcp.resolve_endpoint() == mcp.Endpoint(port=23458, token="env-path-tok")


def test_mcp_server_rereads_runtime_file(tmp_path: Path) -> None:
    path = _write_runtime(tmp_path / "runtime.json", {"port": 23451, "token": "t1"})
    server = mcp.McpServer(runtime_json=path)
    assert server.runtime_path == path
    assert server.endpoint() == mcp.Endpoint(port=23451, token="t1")
    _write_runtime(path, {"port": 23452, "token": "t2"})
    assert server.endpoint() == mcp.Endpoint(port=23452, token="t2")


def test_mcp_server_constructor_path_precedence(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    env_path = tmp_path / "env.json"
    monkeypatch.setenv("ALAS_RUNTIME_JSON", str(env_path))
    assert mcp.McpServer().runtime_path == env_path
    explicit = tmp_path / "explicit.json"
    server = mcp.McpServer(runtime_json=explicit, port_override=34567, http_timeout=2.5)
    assert server.runtime_path == explicit
    assert server.port_override == 34567
    assert server.http_timeout == 2.5


# ---------------------------------------------------------------------------
# HTTP JSON transport
# ---------------------------------------------------------------------------


class _FakeUrlResponse:
    def __init__(self, status: int, body: bytes) -> None:
        self.status = status
        self._body = body

    def read(self) -> bytes:
        return self._body

    def __enter__(self) -> _FakeUrlResponse:
        return self

    def __exit__(self, *exc: Any) -> bool:
        return False


def test_http_json_success_get_and_post(monkeypatch: pytest.MonkeyPatch) -> None:
    captured: list[tuple[urllib.request.Request, float | None]] = []

    def fake_urlopen(req: urllib.request.Request, timeout: float | None = None) -> _FakeUrlResponse:
        captured.append((req, timeout))
        return _FakeUrlResponse(200, b'{"ok": true}')

    monkeypatch.setattr(mcp.urllib.request, "urlopen", fake_urlopen)
    ep = mcp.Endpoint(port=23456, token="tok")

    status, payload = mcp.http_json(ep, "GET", "/health", timeout=3.5)
    assert (status, payload) == (200, {"ok": True})
    req, timeout = captured[-1]
    assert timeout == 3.5
    assert req.full_url == f"http://127.0.0.1:23456{mcp.API_PREFIX}/health"
    assert req.get_method() == "GET"
    assert req.data is None
    assert req.get_header("Authorization") == "Bearer tok"
    assert req.get_header("Host") == "127.0.0.1:23456"
    assert req.get_header("Accept") == "application/json"
    assert req.get_header("Content-type") is None

    status, payload = mcp.http_json(ep, "POST", "/notify", {"title": "T", "content": "C"})
    assert (status, payload) == (200, {"ok": True})
    req, timeout = captured[-1]
    assert timeout == mcp.DEFAULT_TIMEOUT
    assert req.get_method() == "POST"
    assert req.data == b'{"title": "T", "content": "C"}'
    assert req.get_header("Content-type") == "application/json"


def test_http_json_non_json_and_empty_bodies(monkeypatch: pytest.MonkeyPatch) -> None:
    bodies = [b"plain text", b""]
    seen: list[int] = []

    def fake_urlopen(req: urllib.request.Request, timeout: float | None = None) -> _FakeUrlResponse:
        body = bodies[seen.__len__()]
        seen.append(1)
        return _FakeUrlResponse(200, body)

    monkeypatch.setattr(mcp.urllib.request, "urlopen", fake_urlopen)
    ep = mcp.Endpoint(port=23456, token="tok")
    assert mcp.http_json(ep, "GET", "/a") == (200, "plain text")
    assert mcp.http_json(ep, "GET", "/b") == (200, None)


def test_http_json_http_error_variants(monkeypatch: pytest.MonkeyPatch) -> None:
    def raise_error(exc: Exception) -> Callable[..., Any]:
        def fake_urlopen(req: urllib.request.Request, timeout: float | None = None) -> Any:
            raise exc

        return fake_urlopen

    ep = mcp.Endpoint(port=23456, token="tok")
    url = f"http://127.0.0.1:23456{mcp.API_PREFIX}/health"

    json_error = urllib.error.HTTPError(url, 404, "Not Found", Message(), io.BytesIO(b'{"detail": "nope"}'))
    monkeypatch.setattr(mcp.urllib.request, "urlopen", raise_error(json_error))
    assert mcp.http_json(ep, "GET", "/health") == (404, {"detail": "nope"})

    text_error = urllib.error.HTTPError(url, 500, "Server Error", Message(), io.BytesIO(b"<html>boom</html>"))
    monkeypatch.setattr(mcp.urllib.request, "urlopen", raise_error(text_error))
    assert mcp.http_json(ep, "GET", "/health") == (500, None)

    class _BrokenBody(io.BytesIO):
        def read(self, *args: Any, **kwargs: Any) -> bytes:
            raise OSError("read failed")

    broken_error = urllib.error.HTTPError(url, 502, "Bad Gateway", Message(), _BrokenBody())
    monkeypatch.setattr(mcp.urllib.request, "urlopen", raise_error(broken_error))
    assert mcp.http_json(ep, "GET", "/health") == (502, None)


def test_http_json_connection_errors(monkeypatch: pytest.MonkeyPatch) -> None:
    def make_raiser(exc: Exception) -> Callable[..., Any]:
        def fake_urlopen(req: urllib.request.Request, timeout: float | None = None) -> Any:
            raise exc

        return fake_urlopen

    ep = mcp.Endpoint(port=23456, token="tok")

    monkeypatch.setattr(mcp.urllib.request, "urlopen", make_raiser(urllib.error.URLError("refused")))
    assert mcp.http_json(ep, "GET", "/health") == (
        0,
        "connection failed (is the ALAS bridge running?): refused",
    )

    monkeypatch.setattr(mcp.urllib.request, "urlopen", make_raiser(TimeoutError("slow")))
    assert mcp.http_json(ep, "GET", "/health") == (0, "connection failed: request timed out")

    monkeypatch.setattr(mcp.urllib.request, "urlopen", make_raiser(OSError("reset by peer")))
    assert mcp.http_json(ep, "GET", "/health") == (0, "connection failed: reset by peer")


def test_payload_text_and_https_error() -> None:
    assert mcp._payload_text("raw") == "raw"
    assert mcp._payload_text({"name": "\u963f"}) == '{"name": "\u963f"}'
    assert mcp._payload_text({"a": 1}) == '{"a": 1}'

    class _Unserializable:
        def __repr__(self) -> str:
            return "<obj>"

    plain = object()
    assert mcp._payload_text(plain) == str(plain)  # json TypeError -> str fallback
    assert mcp._payload_text(_Unserializable()) == "<obj>"
    assert mcp._https_error(0, "connection failed: x") == "connection failed: x"
    assert mcp._https_error(404, {"detail": "nope"}) == 'HTTP 404: {"detail": "nope"}'


def test_quote_segment() -> None:
    assert mcp._quote_segment("alas") == "alas"
    assert mcp._quote_segment("a b/c") == "a%20b%2Fc"
    assert mcp._quote_segment("maa1") == "maa1"


# ---------------------------------------------------------------------------
# SSE frame parsing / tail_logs
# ---------------------------------------------------------------------------


class _FakeSseResponse:
    def __init__(self, status: int, lines: Sequence[bytes | Exception], body: bytes = b"") -> None:
        self.status = status
        expanded: list[bytes | Exception] = []
        for item in lines:
            if isinstance(item, Exception):
                expanded.append(item)
            else:
                expanded.extend(item.splitlines(keepends=True))
        self._lines = expanded
        self._body = body

    def read(self) -> bytes:
        return self._body

    def readline(self) -> bytes:
        if not self._lines:
            return b""
        item = self._lines.pop(0)
        if isinstance(item, Exception):
            raise item
        return item


def _install_fake_http(
    monkeypatch: pytest.MonkeyPatch,
    response: _FakeSseResponse | None,
    *,
    request_error: BaseException | None = None,
) -> type:
    class FakeConn:
        instances: ClassVar[list[FakeConn]] = []

        def __init__(self, host: str, port: int, timeout: float | None = None) -> None:
            self.host = host
            self.port = port
            self.timeout = timeout
            self.requests: list[tuple[str, str, dict[str, str]]] = []
            self.closed = False
            FakeConn.instances.append(self)

        def request(self, method: str, path: str, headers: dict[str, str] | None = None) -> None:
            if request_error is not None:
                raise request_error
            self.requests.append((method, path, dict(headers or {})))

        def getresponse(self) -> _FakeSseResponse:
            assert response is not None
            return response

        def close(self) -> None:
            self.closed = True

    monkeypatch.setattr(mcp.http.client, "HTTPConnection", FakeConn)
    return FakeConn


def test_iter_sse_frames_multiline_and_errors() -> None:
    raw = (
        b": comment\n"
        b"event: log\n"
        b"id: 7\n"
        b"data: {\"a\": 1}\n"
        b"data: tail\n"
        b"\n"
        b"event: heartbeat\n"
        b"data: \n"
        b"\n"
        b"event: log\n"
        b"data: not-json\n"
        b"\n"
    )
    resp = _FakeSseResponse(200, [line + b"\n" for line in raw.split(b"\n")][:-1])
    frames = list(mcp._iter_sse_frames(resp, time.monotonic() + 5.0))  # type: ignore[arg-type]
    assert len(frames) == 3
    assert frames[0]["id"] == "7"
    assert frames[0]["event"] == "log"
    assert frames[0]["data"] is None  # multi-line invalid JSON collapses to None
    assert frames[1]["event"] == "heartbeat"
    assert frames[1]["data"] is None
    assert frames[2]["event"] == "log"
    assert frames[2]["data"] is None

    assert list(mcp._iter_sse_frames(resp, 0.0)) == []  # type: ignore[arg-type]

    timeout_resp = _FakeSseResponse(200, [_sse_frame("log", {"a": 1}), TimeoutError("t")])
    assert len(list(mcp._iter_sse_frames(timeout_resp, time.monotonic() + 5.0))) == 1  # type: ignore[arg-type]

    broken_resp = _FakeSseResponse(200, [_sse_frame("log", {"a": 1}), OSError("reset")])
    assert len(list(mcp._iter_sse_frames(broken_resp, time.monotonic() + 5.0))) == 1  # type: ignore[arg-type]


def test_tail_logs_filters_and_strips_ansi(monkeypatch: pytest.MonkeyPatch) -> None:
    lines: list[bytes | Exception] = [
        b": keepalive\n",
        b"\n",
        _sse_frame("status", {"instance": "alas", "alive": True}, event_id="1"),
        _sse_frame("log", {"instance": "other", "seq": 1, "ansi": "other"}),
        _sse_frame(
            "log",
            {
                "instance": "alas",
                "seq": 4,
                "ts": "2026-01-01T00:00:00Z",
                "level": "ERROR",
                "error_dir": "./log/error/20260101",
                "ansi": "\x1b[31mERROR\x1b[0m boom",
            },
            event_id="2",
        ),
        _sse_frame(
            "log",
            {"instance": "alas", "seq": 5, "ts": "t2", "level": "INFO", "error_dir": None, "ansi": "second"},
            event_id="3",
        ),
    ]
    fake_conn = _install_fake_http(monkeypatch, _FakeSseResponse(200, lines))
    ep = mcp.Endpoint(port=23456, token="tok")

    ok, text = mcp.tail_logs(ep, "alas", limit=50, timeout=2.0)
    assert ok is True
    payload = json.loads(text)
    assert payload["instance"] == "alas"
    assert payload["count"] == 2
    first = payload["lines"][0]
    assert first == {
        "seq": 4,
        "ts": "2026-01-01T00:00:00Z",
        "level": "ERROR",
        "error_dir": "./log/error/20260101",
        "text": "ERROR boom",
        "ansi": "\x1b[31mERROR\x1b[0m boom",
    }
    assert payload["lines"][1]["text"] == "second"

    conn = fake_conn.instances[-1]
    assert conn.host == "127.0.0.1"
    assert conn.port == 23456
    assert conn.timeout == 2.0
    assert conn.closed is True
    method, path, headers = conn.requests[0]
    assert (method, path) == ("GET", "/api/v1/events")
    assert headers["Authorization"] == "Bearer tok"
    assert headers["Host"] == "127.0.0.1:23456"
    assert headers["Accept"] == "text/event-stream"


def test_tail_logs_limit_and_timeout_clamps(monkeypatch: pytest.MonkeyPatch) -> None:
    frames = [
        _sse_frame("log", {"instance": "alas", "seq": 1, "ansi": "one"}),
        _sse_frame("log", {"instance": "alas", "seq": 2, "ansi": "two"}),
    ]
    fake_conn = _install_fake_http(monkeypatch, _FakeSseResponse(200, list(frames)))
    ep = mcp.Endpoint(port=23456, token="tok")
    ok, text = mcp.tail_logs(ep, "alas", limit=0, timeout=0.01)
    assert ok is True
    assert json.loads(text)["count"] == 1
    assert fake_conn.instances[-1].timeout == 0.1

    fake_conn = _install_fake_http(monkeypatch, _FakeSseResponse(200, list(frames)))
    ok, text = mcp.tail_logs(ep, "alas", limit=9999, timeout=9999.0)
    assert ok is True
    assert json.loads(text)["count"] == 2
    assert fake_conn.instances[-1].timeout == 30.0


def test_tail_logs_non_200_and_connection_errors(monkeypatch: pytest.MonkeyPatch) -> None:
    ep = mcp.Endpoint(port=23456, token="tok")

    fake_conn = _install_fake_http(
        monkeypatch,
        _FakeSseResponse(403, [], body=b'{"detail":"Forbidden"}'),
    )
    ok, text = mcp.tail_logs(ep, "alas")
    assert (ok, text) == (False, 'HTTP 403: {"detail": "Forbidden"}')
    assert fake_conn.instances[-1].closed is True

    _install_fake_http(monkeypatch, _FakeSseResponse(500, [], body=b"oops"))
    assert mcp.tail_logs(ep, "alas") == (False, "HTTP 500: oops")

    _install_fake_http(monkeypatch, None, request_error=OSError("connection refused"))
    assert mcp.tail_logs(ep, "alas") == (False, "connection failed: connection refused")

    _install_fake_http(monkeypatch, None, request_error=TimeoutError("slow"))
    assert mcp.tail_logs(ep, "alas") == (True, json.dumps({"instance": "alas", "count": 0, "lines": []}))


def test_tail_logs_partial_success_on_reset(monkeypatch: pytest.MonkeyPatch) -> None:
    lines: list[bytes | Exception] = [
        _sse_frame("log", {"instance": "alas", "seq": 1, "ansi": "kept"}),
        OSError("reset by peer"),
    ]
    fake_conn = _install_fake_http(monkeypatch, _FakeSseResponse(200, lines))
    ep = mcp.Endpoint(port=23456, token="tok")
    ok, text = mcp.tail_logs(ep, "alas")
    assert ok is True
    payload = json.loads(text)
    assert payload["count"] == 1
    assert payload["lines"][0]["text"] == "kept"
    assert fake_conn.instances[-1].closed is True


# ---------------------------------------------------------------------------
# Tool catalogue / dispatch
# ---------------------------------------------------------------------------


def test_tools_catalogue() -> None:
    names = [tool["name"] for tool in mcp.TOOLS]
    assert names == [
        "alas_health",
        "alas_instances",
        "alas_scheduler_status",
        "alas_scheduler_start",
        "alas_scheduler_stop",
        "alas_notify",
        "alas_logs",
        "alas_schema",
        "alas_emulators",
        "alas_emulator_start",
        "alas_emulator_stop",
        "alas_emulator_restart",
    ]
    by_name = {tool["name"]: tool for tool in mcp.TOOLS}
    for tool in mcp.TOOLS:
        assert isinstance(tool["description"], str) and tool["description"]
        schema = tool["inputSchema"]
        assert schema["type"] == "object"
        assert isinstance(schema["properties"], dict)
        assert isinstance(schema["required"], list)
    assert by_name["alas_scheduler_status"]["inputSchema"]["required"] == ["name"]
    assert by_name["alas_scheduler_start"]["inputSchema"]["required"] == ["name"]
    assert by_name["alas_scheduler_stop"]["inputSchema"]["required"] == ["name"]
    assert by_name["alas_notify"]["inputSchema"]["required"] == ["content"]
    assert by_name["alas_logs"]["inputSchema"]["required"] == ["name"]
    assert by_name["alas_schema"]["inputSchema"]["required"] == []
    assert by_name["alas_emulators"]["inputSchema"]["required"] == []
    assert by_name["alas_emulator_start"]["inputSchema"]["required"] == ["avd"]
    assert by_name["alas_emulator_stop"]["inputSchema"]["required"] == ["avd"]
    assert by_name["alas_emulator_restart"]["inputSchema"]["required"] == ["avd"]
    assert "func" in by_name["alas_scheduler_start"]["inputSchema"]["properties"]
    assert by_name["alas_logs"]["inputSchema"]["properties"]["limit"]["minimum"] == 1
    assert by_name["alas_logs"]["inputSchema"]["properties"]["limit"]["maximum"] == 500


def _stub_call_json(monkeypatch: pytest.MonkeyPatch) -> list[tuple[str, str, Any]]:
    calls: list[tuple[str, str, Any]] = []

    def fake_call_json(
        self: mcp.McpServer,
        method: str,
        path: str,
        body: dict[str, Any] | None = None,
        *,
        timeout: float | None = None,
    ) -> tuple[bool, str]:
        calls.append((method, path, body))
        return True, "OK"

    monkeypatch.setattr(mcp.McpServer, "_call_json", fake_call_json)
    return calls


def test_call_tool_simple_get(monkeypatch: pytest.MonkeyPatch) -> None:
    calls = _stub_call_json(monkeypatch)
    server = mcp.McpServer(runtime_json="/nonexistent/runtime.json")
    assert server.call_tool("alas_health", {}) == (True, "OK")
    assert calls[-1] == ("GET", "/health", None)
    assert server.call_tool("alas_instances", {}) == (True, "OK")
    assert calls[-1] == ("GET", "/instances", None)
    assert server.call_tool("alas_scheduler_status", {"name": " alas "}) == (True, "OK")
    assert calls[-1] == ("GET", "/instances/alas/scheduler", None)
    assert server.call_tool("alas_scheduler_status", {"name": ""}) == (False, "missing required argument: name")
    assert server.call_tool("alas_scheduler_status", {"name": "   "}) == (False, "missing required argument: name")
    assert server.call_tool("alas_scheduler_status", {}) == (False, "missing required argument: name")


def test_call_tool_start_stop(monkeypatch: pytest.MonkeyPatch) -> None:
    calls = _stub_call_json(monkeypatch)
    server = mcp.McpServer(runtime_json="/nonexistent/runtime.json")
    assert server.call_tool("alas_scheduler_start", {"name": "alas"}) == (True, "OK")
    assert calls[-1] == ("POST", "/instances/alas/start", {"instance": "alas"})
    assert server.call_tool("alas_scheduler_start", {"name": "alas", "func": " Daemon "}) == (True, "OK")
    assert calls[-1] == ("POST", "/instances/alas/start", {"instance": "alas", "func": "Daemon"})
    assert server.call_tool("alas_scheduler_start", {"name": "alas", "func": "   "}) == (True, "OK")
    assert calls[-1] == ("POST", "/instances/alas/start", {"instance": "alas"})
    assert server.call_tool("alas_scheduler_stop", {"name": " a b/c ", "func": "Daemon"}) == (True, "OK")
    assert calls[-1] == ("POST", "/instances/a%20b%2Fc/stop", {"instance": "a b/c", "func": "Daemon"})
    assert server.call_tool("alas_scheduler_stop", {"name": "alas"}) == (True, "OK")
    assert calls[-1] == ("POST", "/instances/alas/stop", {"instance": "alas"})
    for tool in ("alas_scheduler_start", "alas_scheduler_stop"):
        assert server.call_tool(tool, {}) == (False, "missing required argument: name")
        assert server.call_tool(tool, {"name": "  "}) == (False, "missing required argument: name")
    assert len(calls) == 5


def test_call_tool_notify(monkeypatch: pytest.MonkeyPatch) -> None:
    calls = _stub_call_json(monkeypatch)
    server = mcp.McpServer(runtime_json="/nonexistent/runtime.json")
    assert server.call_tool("alas_notify", {"content": "  hello  "}) == (True, "OK")
    assert calls[-1] == ("POST", "/notify", {"title": "MCP", "content": "hello"})
    assert server.call_tool("alas_notify", {"content": "hi", "title": "Custom"}) == (True, "OK")
    assert calls[-1] == ("POST", "/notify", {"title": "Custom", "content": "hi"})
    assert server.call_tool("alas_notify", {"content": "hi", "instance": " maa1 "}) == (True, "OK")
    assert calls[-1] == ("POST", "/notify", {"title": "MCP", "content": "hi", "instance": "maa1"})
    assert server.call_tool("alas_notify", {"content": "hi", "instance": "  "}) == (True, "OK")
    assert calls[-1] == ("POST", "/notify", {"title": "MCP", "content": "hi"})
    assert server.call_tool("alas_notify", {"content": "  "}) == (False, "missing required argument: content")
    assert server.call_tool("alas_notify", {}) == (False, "missing required argument: content")
    assert len(calls) == 4


def test_call_tool_schema(monkeypatch: pytest.MonkeyPatch) -> None:
    calls = _stub_call_json(monkeypatch)
    server = mcp.McpServer(runtime_json="/nonexistent/runtime.json")
    assert server.call_tool("alas_schema", {}) == (True, "OK")
    assert calls[-1] == ("GET", "/schema", None)
    assert server.call_tool("alas_schema", {"mod": "maa"}) == (True, "OK")
    assert calls[-1] == ("GET", "/schema/maa", None)
    assert server.call_tool("alas_schema", {"mod": "a/b"}) == (True, "OK")
    assert calls[-1] == ("GET", "/schema/a%2Fb", None)
    assert server.call_tool("alas_schema", {"mod": " alas ", "server": " CN "}) == (True, "OK")
    assert calls[-1] == ("GET", "/schema/alas?server=cn", None)
    assert server.call_tool("alas_schema", {"instance": "my inst"}) == (True, "OK")
    assert calls[-1] == ("GET", "/schema?instance=my+inst", None)
    assert server.call_tool("alas_schema", {"server": "jp", "instance": "alas"}) == (True, "OK")
    assert calls[-1] == ("GET", "/schema?server=jp&instance=alas", None)
    assert server.call_tool("alas_schema", {"server": "bad server!"}) == (False, "invalid server: bad server!")
    assert server.call_tool("alas_schema", {"server": "x" * 33}) == (False, f"invalid server: {'x' * 33}")
    assert server.call_tool("alas_schema", {"server": " zh-cn_1.2-3 "}) == (True, "OK")
    assert calls[-1] == ("GET", "/schema?server=zh-cn_1.2-3", None)
    assert len(calls) == 7


def test_call_tool_logs(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(
        mcp.McpServer,
        "endpoint",
        lambda self: mcp.Endpoint(port=34567, token="tok"),
    )
    recorded: list[dict[str, Any]] = []

    def fake_tail_logs(
        endpoint: mcp.Endpoint,
        name: str,
        *,
        limit: int = 50,
        timeout: float = 2.0,
    ) -> tuple[bool, str]:
        recorded.append({"endpoint": endpoint, "name": name, "limit": limit, "timeout": timeout})
        return True, '{"count": 0}'

    monkeypatch.setattr(mcp, "tail_logs", fake_tail_logs)
    server = mcp.McpServer(runtime_json="/nonexistent/runtime.json")

    assert server.call_tool("alas_logs", {"name": " alas "}) == (True, '{"count": 0}')
    assert recorded[-1]["endpoint"] == mcp.Endpoint(port=34567, token="tok")
    assert recorded[-1]["name"] == "alas"
    assert recorded[-1]["limit"] == 50
    assert recorded[-1]["timeout"] == 2.0

    assert server.call_tool("alas_logs", {"name": "alas", "limit": 3, "timeout": "0.5"}) == (True, '{"count": 0}')
    assert recorded[-1]["limit"] == 3
    assert recorded[-1]["timeout"] == 0.5

    assert server.call_tool("alas_logs", {"name": "maa1", "limit": "abc", "timeout": "zz"}) == (True, '{"count": 0}')
    assert recorded[-1]["name"] == "maa1"
    assert recorded[-1]["limit"] == 50
    assert recorded[-1]["timeout"] == 2.0

    # Legacy alias accepted by call_tool.
    assert server.call_tool("alas_logs_tail", {"name": "alas"}) == (True, '{"count": 0}')
    assert len(recorded) == 4

    assert server.call_tool("alas_logs", {}) == (False, "missing required argument: name")
    assert server.call_tool("alas_logs", {"name": "  "}) == (False, "missing required argument: name")
    assert server.call_tool("alas_logs_tail", {}) == (False, "missing required argument: name")


def test_call_tool_unknown(monkeypatch: pytest.MonkeyPatch) -> None:
    _stub_call_json(monkeypatch)
    server = mcp.McpServer(runtime_json="/nonexistent/runtime.json")
    assert server.call_tool("nope", {}) == (False, "unknown tool: nope")
    assert server.call_tool("", {}) == (False, "unknown tool: ")


def test_call_json_wires_http_json(monkeypatch: pytest.MonkeyPatch, tmp_path: Path) -> None:
    path = _write_runtime(tmp_path / "runtime.json", {"port": 23456, "token": "tok"})
    server = mcp.McpServer(runtime_json=path, http_timeout=1.5)
    seen: list[dict[str, Any]] = []
    result: tuple[int, Any] = (200, {"ok": True})
    response: list[tuple[int, Any]] = [result]

    def fake_http_json(
        endpoint: mcp.Endpoint,
        method: str,
        path_: str,
        body: dict[str, Any] | None = None,
        *,
        timeout: float = mcp.DEFAULT_TIMEOUT,
    ) -> tuple[int, Any]:
        seen.append(
            {
                "endpoint": endpoint,
                "method": method,
                "path": path_,
                "body": body,
                "timeout": timeout,
            }
        )
        return response[0]

    monkeypatch.setattr(mcp, "http_json", fake_http_json)

    assert server._call_json("GET", "/health") == (True, '{"ok": true}')
    assert seen[-1]["endpoint"] == mcp.Endpoint(port=23456, token="tok")
    assert seen[-1]["timeout"] == 1.5
    assert seen[-1]["method"] == "GET"
    assert seen[-1]["path"] == "/health"
    assert seen[-1]["body"] is None

    assert server._call_json("POST", "/notify", {"content": "x"}, timeout=0.25) == (True, '{"ok": true}')
    assert seen[-1]["timeout"] == 0.25
    assert seen[-1]["body"] == {"content": "x"}

    response[0] = (404, {"detail": "nope"})
    assert server._call_json("GET", "/health") == (False, 'HTTP 404: {"detail": "nope"}')

    response[0] = (0, "connection failed: refused")
    assert server._call_json("GET", "/health") == (False, "connection failed: refused")

    response[0] = (200, "plain")
    assert server._call_json("GET", "/health") == (True, "plain")


# ---------------------------------------------------------------------------
# JSON-RPC dispatch
# ---------------------------------------------------------------------------


def test_handle_initialize_ping_and_notifications() -> None:
    server = mcp.McpServer(runtime_json="/nonexistent/runtime.json")
    init = server.handle({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {}})
    assert init is not None
    assert init["jsonrpc"] == "2.0"
    assert init["id"] == 1
    result = init["result"]
    assert result["protocolVersion"] == mcp.PROTOCOL_VERSION
    assert result["capabilities"] == {"tools": {}}
    assert result["serverInfo"] == mcp.SERVER_INFO

    string_id = server.handle({"jsonrpc": "2.0", "id": "abc", "method": "initialize"})
    assert string_id is not None
    assert string_id["id"] == "abc"

    assert server.handle({"jsonrpc": "2.0", "id": 2, "method": "ping"}) == {
        "jsonrpc": "2.0",
        "id": 2,
        "result": {},
    }
    assert server.handle({"jsonrpc": "2.0", "method": "notifications/initialized"}) is None
    assert server.handle({"jsonrpc": "2.0", "id": None, "method": "notifications/cancelled"}) is None
    assert server.handle({"jsonrpc": "2.0", "method": "notifications/anything/else"}) is None
    assert server.handle({"jsonrpc": "2.0", "id": 9, "method": "notifications/custom"}) is None


def test_handle_invalid_requests() -> None:
    server = mcp.McpServer(runtime_json="/nonexistent/runtime.json")
    for bad in ([1, 2], "text", 42, None):
        resp = server.handle(bad)  # type: ignore[arg-type]
        assert resp == {
            "jsonrpc": "2.0",
            "id": None,
            "error": {"code": -32600, "message": "Invalid Request"},
        }


def test_handle_tools_list() -> None:
    server = mcp.McpServer(runtime_json="/nonexistent/runtime.json")
    resp = server.handle({"jsonrpc": "2.0", "id": 3, "method": "tools/list"})
    assert resp is not None
    assert resp["id"] == 3
    assert resp["result"] == {"tools": mcp.TOOLS}
    names = {tool["name"] for tool in resp["result"]["tools"]}
    assert len(resp["result"]["tools"]) == 12
    assert {
        "alas_emulators",
        "alas_emulator_start",
        "alas_emulator_stop",
        "alas_emulator_restart",
    }.issubset(names)


def test_handle_tools_call_validation_and_errors(monkeypatch: pytest.MonkeyPatch) -> None:
    server = mcp.McpServer(runtime_json="/nonexistent/runtime.json")

    bad_params = server.handle(
        {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": [1]}
    )
    assert bad_params == {
        "jsonrpc": "2.0",
        "id": 1,
        "error": {"code": -32602, "message": "Invalid params"},
    }

    bad_args = server.handle(
        {
            "jsonrpc": "2.0",
            "id": 2,
            "method": "tools/call",
            "params": {"name": "alas_health", "arguments": [1]},
        }
    )
    assert bad_args == {
        "jsonrpc": "2.0",
        "id": 2,
        "error": {"code": -32602, "message": "Invalid params: arguments must be an object"},
    }

    unknown = server.handle(
        {
            "jsonrpc": "2.0",
            "id": 3,
            "method": "tools/call",
            "params": {"name": "nope", "arguments": {}},
        }
    )
    assert unknown is not None
    assert unknown["result"] == {
        "content": [{"type": "text", "text": "unknown tool: nope"}],
        "isError": True,
    }

    ok = server.handle(
        {
            "jsonrpc": "2.0",
            "id": 4,
            "method": "tools/call",
            "params": {"name": "alas_health"},  # arguments omitted -> {}
        }
    )
    assert ok is not None
    assert ok["result"]["isError"] is True
    assert ok["result"]["content"][0]["text"].startswith("bridge bearer token unavailable")

    def raise_runtime_error(name: str, args: dict[str, Any]) -> tuple[bool, str]:
        raise mcp.RuntimeConfigError("runtime exploded")

    monkeypatch.setattr(server, "call_tool", raise_runtime_error)
    resp = server.handle(
        {
            "jsonrpc": "2.0",
            "id": 5,
            "method": "tools/call",
            "params": {"name": "alas_health", "arguments": {}},
        }
    )
    assert resp is not None
    assert resp["result"] == {
        "content": [{"type": "text", "text": "runtime exploded"}],
        "isError": True,
    }

    def raise_generic(name: str, args: dict[str, Any]) -> tuple[bool, str]:
        raise ValueError("kaboom")

    monkeypatch.setattr(server, "call_tool", raise_generic)
    resp = server.handle(
        {
            "jsonrpc": "2.0",
            "id": 6,
            "method": "tools/call",
            "params": {"name": "alas_health", "arguments": {}},
        }
    )
    assert resp is not None
    assert resp["result"] == {
        "content": [{"type": "text", "text": "tool failed: kaboom"}],
        "isError": True,
    }


def test_handle_tools_call_success(monkeypatch: pytest.MonkeyPatch) -> None:
    _stub_call_json(monkeypatch)
    server = mcp.McpServer(runtime_json="/nonexistent/runtime.json")
    resp = server.handle(
        {
            "jsonrpc": "2.0",
            "id": 7,
            "method": "tools/call",
            "params": {"name": "alas_health", "arguments": {}},
        }
    )
    assert resp == {
        "jsonrpc": "2.0",
        "id": 7,
        "result": {"content": [{"type": "text", "text": "OK"}], "isError": False},
    }


def test_handle_unknown_method() -> None:
    server = mcp.McpServer(runtime_json="/nonexistent/runtime.json")
    resp = server.handle({"jsonrpc": "2.0", "id": 8, "method": "resources/list"})
    assert resp == {
        "jsonrpc": "2.0",
        "id": 8,
        "error": {"code": -32601, "message": "Method not found: resources/list"},
    }
    assert server.handle({"jsonrpc": "2.0", "method": "resources/list"}) is None
    assert server.handle({"jsonrpc": "2.0", "id": None, "method": "resources/list"}) is None
    resp = server.handle({"jsonrpc": "2.0", "id": 9})
    assert resp == {
        "jsonrpc": "2.0",
        "id": 9,
        "error": {"code": -32601, "message": "Method not found: "},
    }


def test_module_level_handle() -> None:
    assert mcp.handle({"jsonrpc": "2.0", "id": 1, "method": "ping"}) == {
        "jsonrpc": "2.0",
        "id": 1,
        "result": {},
    }
    server = mcp.McpServer(runtime_json="/nonexistent/runtime.json")
    assert mcp.handle({"jsonrpc": "2.0", "id": 2, "method": "ping"}, server) == {
        "jsonrpc": "2.0",
        "id": 2,
        "result": {},
    }
    # Legacy handle(port, message) ordering.
    assert mcp.handle(23456, {"jsonrpc": "2.0", "id": 3, "method": "ping"}) == {
        "jsonrpc": "2.0",
        "id": 3,
        "result": {},
    }
    # Non-dict message -> Invalid Request.
    assert mcp.handle(cast(Any, "nope")) == {
        "jsonrpc": "2.0",
        "id": None,
        "error": {"code": -32600, "message": "Invalid Request"},
    }
    assert mcp.handle(123) == {
        "jsonrpc": "2.0",
        "id": None,
        "error": {"code": -32600, "message": "Invalid Request"},
    }


# ---------------------------------------------------------------------------
# stdio main loop
# ---------------------------------------------------------------------------


def _run_main(
    monkeypatch: pytest.MonkeyPatch,
    argv: list[str],
    stdin_text: str,
) -> tuple[int, list[dict[str, Any]], str]:
    stdin = io.StringIO(stdin_text)
    stdout = io.StringIO()
    stderr = io.StringIO()
    monkeypatch.setattr(mcp.sys, "stdin", stdin)
    monkeypatch.setattr(mcp.sys, "stdout", stdout)
    monkeypatch.setattr(mcp.sys, "stderr", stderr)
    rc = mcp.main(argv)
    raw = stdout.getvalue()
    lines = [json.loads(line) for line in raw.splitlines() if line.strip()]
    return rc, lines, raw


def test_main_stdio_loop(monkeypatch: pytest.MonkeyPatch) -> None:
    requests = [
        "",
        "   ",
        "{not json",
        json.dumps({"jsonrpc": "2.0", "id": 1, "method": "ping"}),
        json.dumps({"jsonrpc": "2.0", "method": "notifications/initialized"}),
        json.dumps({"jsonrpc": "2.0", "id": 2, "method": "tools/list"}),
        json.dumps({"jsonrpc": "2.0", "id": 3, "method": "bogus"}),
        json.dumps(
            {
                "jsonrpc": "2.0",
                "id": 4,
                "method": "tools/call",
                "params": {"name": "nope", "arguments": {}},
            }
        ),
    ]
    rc, lines, raw = _run_main(monkeypatch, [], "\n".join(requests) + "\n")
    assert rc == 0
    assert raw.endswith("\n")
    assert len(lines) == 5
    assert lines[0] == {
        "jsonrpc": "2.0",
        "id": None,
        "error": {"code": -32700, "message": "Parse error"},
    }
    assert lines[1] == {"jsonrpc": "2.0", "id": 1, "result": {}}
    assert lines[2]["id"] == 2
    assert len(lines[2]["result"]["tools"]) == 12
    assert lines[3] == {
        "jsonrpc": "2.0",
        "id": 3,
        "error": {"code": -32601, "message": "Method not found: bogus"},
    }
    assert lines[4] == {
        "jsonrpc": "2.0",
        "id": 4,
        "result": {"content": [{"type": "text", "text": "unknown tool: nope"}], "isError": True},
    }


def test_main_passes_cli_options(monkeypatch: pytest.MonkeyPatch) -> None:
    created: list[dict[str, Any]] = []

    class FakeServer:
        def __init__(self, **kwargs: Any) -> None:
            created.append(kwargs)

        def handle(self, msg: dict[str, Any]) -> dict[str, Any]:
            return {"jsonrpc": "2.0", "id": msg.get("id"), "result": {"fake": True}}

    monkeypatch.setattr(mcp, "McpServer", FakeServer)
    ping = json.dumps({"jsonrpc": "2.0", "id": 1, "method": "ping"}) + "\n"

    rc, lines, _ = _run_main(
        monkeypatch,
        [
            "--runtime-json",
            "/tmp/x/runtime.json",
            "--shell-control-json",
            "/tmp/x/shell_control.json",
            "--port",
            "9999",
            "--http-timeout",
            "3.5",
        ],
        ping,
    )
    assert rc == 0
    assert created == [
        {
            "runtime_json": "/tmp/x/runtime.json",
            "shell_control_json": "/tmp/x/shell_control.json",
            "port_override": 9999,
            "http_timeout": 3.5,
        }
    ]
    assert lines == [{"jsonrpc": "2.0", "id": 1, "result": {"fake": True}}]

    created.clear()
    rc, lines, _ = _run_main(monkeypatch, [], ping)
    assert rc == 0
    assert created == [
        {
            "runtime_json": None,
            "shell_control_json": None,
            "port_override": None,
            "http_timeout": mcp.DEFAULT_TIMEOUT,
        }
    ]
    assert lines[0]["id"] == 1


def test_main_internal_error(monkeypatch: pytest.MonkeyPatch) -> None:
    class ExplodingServer:
        def __init__(self, **kwargs: Any) -> None:
            self.kwargs = kwargs

        def handle(self, msg: dict[str, Any]) -> dict[str, Any]:
            raise RuntimeError("kaboom")

    monkeypatch.setattr(mcp, "McpServer", ExplodingServer)
    requests = [
        json.dumps({"jsonrpc": "2.0", "id": 7, "method": "ping"}),
        json.dumps({"jsonrpc": "2.0", "method": "notifications/whatever"}),
    ]
    rc, lines, _ = _run_main(monkeypatch, [], "\n".join(requests) + "\n")
    assert rc == 0
    assert lines == [
        {
            "jsonrpc": "2.0",
            "id": 7,
            "error": {"code": -32603, "message": "Internal error: kaboom"},
        }
    ]


# ---------------------------------------------------------------------------
# Integration-lite: MCP server against the live bridge on an ephemeral port
# ---------------------------------------------------------------------------


def _tool_call(server: mcp.McpServer, name: str, arguments: dict[str, Any]) -> tuple[bool, str]:
    resp = server.handle(
        {
            "jsonrpc": "2.0",
            "id": 1,
            "method": "tools/call",
            "params": {"name": name, "arguments": arguments},
        }
    )
    assert resp is not None
    result = resp["result"]
    return bool(result["isError"]), str(result["content"][0]["text"])


def test_mcp_against_live_bridge(live_bridge: LiveBridge) -> None:
    runtime = live_bridge.runtime_root / "runtime.json"
    runtime.write_text(json.dumps({"port": live_bridge.port, "token": live_bridge.token}), encoding="utf-8")
    server = mcp.McpServer(runtime_json=runtime)

    # tools/call -> GET /health
    is_error, text = _tool_call(server, "alas_health", {})
    assert is_error is False
    health = json.loads(text)
    assert health["bridge_pid"] == os.getpid()
    assert health["upstream_sha"] == "test-sha"
    assert health["ocr_backend"] == "cpu"
    assert "instances_summary" in health

    # tools/call -> GET /instances
    is_error, text = _tool_call(server, "alas_instances", {})
    assert is_error is False
    instances = json.loads(text)["instances"]
    names = {item["name"] for item in instances}
    assert "alas" in names

    # tools/call -> GET /instances/alas/scheduler
    is_error, text = _tool_call(server, "alas_scheduler_status", {"name": "alas"})
    assert is_error is False
    snapshot = json.loads(text)
    assert isinstance(snapshot["pending"], list)

    # tools/call -> GET /schema/maa (read-only mod schema)
    is_error, text = _tool_call(server, "alas_schema", {"mod": "maa"})
    assert is_error is False
    schema = json.loads(text)
    assert schema["read_only"] is True

    # tools/call -> SSE /events tail of a published log line.
    live_bridge.ctx.hub.publish_log("alas", "\x1b[31mhello\x1b[0m red", ts="2026-01-01 00:00:00")
    is_error, text = _tool_call(server, "alas_logs", {"name": "alas", "limit": 1, "timeout": 0.5})
    assert is_error is False
    payload = json.loads(text)
    assert payload["instance"] == "alas"
    assert payload["count"] == 1
    line = payload["lines"][0]
    assert line["text"] == "hello red"
    assert "\x1b[31m" in line["ansi"]
    assert line["seq"] == 1

    # Missing required argument never hits the network.
    is_error, text = _tool_call(server, "alas_scheduler_status", {})
    assert (is_error, text) == (True, "missing required argument: name")


def test_mcp_against_live_bridge_auth_failure_and_missing_runtime(
    live_bridge: LiveBridge, tmp_path: Path
) -> None:
    bad_runtime = _write_runtime(tmp_path / "bad-runtime.json", {"port": live_bridge.port, "token": "wrong-token"})
    bad_server = mcp.McpServer(runtime_json=bad_runtime)
    is_error, text = _tool_call(bad_server, "alas_health", {})
    assert is_error is True
    assert text.startswith("HTTP 401:")

    missing_server = mcp.McpServer(runtime_json=tmp_path / "missing-runtime.json")
    is_error, text = _tool_call(missing_server, "alas_health", {})
    assert is_error is True
    assert text.startswith("bridge bearer token unavailable (runtime config not found:")

    is_error, text = _tool_call(missing_server, "alas_logs", {"name": "alas"})
    assert is_error is True
    assert text.startswith("bridge bearer token unavailable (runtime config not found:")


# ---------------------------------------------------------------------------
# Launcher shell_control.sock + MCP emulator tools
# ---------------------------------------------------------------------------


def test_shell_control_json_path_precedence(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    rt = tmp_path / "state" / "runtime.json"
    assert mcp.shell_control_json_path(runtime_path=rt) == tmp_path / "state" / "shell_control.json"
    env_path = tmp_path / "env-control.json"
    monkeypatch.setenv("ALAS_SHELL_CONTROL_JSON", f"  {env_path}  ")
    assert mcp.shell_control_json_path(runtime_path=rt) == env_path
    explicit = tmp_path / "explicit-control.json"
    assert mcp.shell_control_json_path(explicit, runtime_path=rt) == explicit


def test_resolve_shell_control_validation(tmp_path: Path) -> None:
    good = _write_runtime(
        tmp_path / "shell_control.json",
        {"socket": "/tmp/alas.sock", "token": "  tok  ", "pid": 123},
    )
    ep = mcp.resolve_shell_control(good)
    assert ep == mcp.ShellControlEndpoint(socket_path="/tmp/alas.sock", token="tok")

    missing = tmp_path / "missing.json"
    with pytest.raises(mcp.RuntimeConfigError, match="launcher control config not found"):
        mcp.resolve_shell_control(missing)

    bad_json = _write_runtime(tmp_path / "bad.json", "{nope")
    with pytest.raises(mcp.RuntimeConfigError, match="is not valid JSON"):
        mcp.resolve_shell_control(bad_json)

    not_obj = _write_runtime(tmp_path / "arr.json", "[1]")
    with pytest.raises(mcp.RuntimeConfigError, match="must be a JSON object"):
        mcp.resolve_shell_control(not_obj)

    incomplete = _write_runtime(tmp_path / "inc.json", {"socket": "/tmp/a.sock"})
    with pytest.raises(mcp.RuntimeConfigError, match="missing 'socket' or 'token'"):
        mcp.resolve_shell_control(incomplete)


def test_call_tool_emulators_validation_and_dispatch(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    recorded: list[tuple[str, dict[str, Any] | None, float | None]] = []

    def fake_call_shell(
        self: mcp.McpServer,
        action: str,
        params: dict[str, Any] | None = None,
        *,
        timeout: float | None = None,
    ) -> tuple[bool, str]:
        recorded.append((action, params, timeout))
        return True, '{"ok": true}'

    monkeypatch.setattr(mcp.McpServer, "_call_shell", fake_call_shell)
    server = mcp.McpServer(runtime_json="/nonexistent/runtime.json", http_timeout=3.5)

    assert server.call_tool("alas_emulators", {}) == (True, '{"ok": true}')
    assert recorded[-1] == ("emulators.list", None, 3.5)

    assert server.call_tool("alas_emulator_start", {"avd": " Azurelane "}) == (True, '{"ok": true}')
    assert recorded[-1] == ("emulators.start", {"avd": "Azurelane"}, None)

    assert server.call_tool(
        "alas_emulator_start", {"avd": "Azurelane", "headless": True}
    ) == (True, '{"ok": true}')
    assert recorded[-1] == ("emulators.start", {"avd": "Azurelane", "headless": True}, None)

    assert server.call_tool("alas_emulator_stop", {"avd": "Azurelane"}) == (True, '{"ok": true}')
    assert recorded[-1] == ("emulators.stop", {"avd": "Azurelane"}, None)

    assert server.call_tool(
        "alas_emulator_restart", {"avd": "Azurelane", "headless": False}
    ) == (True, '{"ok": true}')
    assert recorded[-1] == ("emulators.restart", {"avd": "Azurelane", "headless": False}, None)

    for tool in ("alas_emulator_start", "alas_emulator_stop", "alas_emulator_restart"):
        assert server.call_tool(tool, {}) == (False, "missing required argument: avd")
        assert server.call_tool(tool, {"avd": "  "}) == (False, "missing required argument: avd")

    for tool in ("alas_emulator_start", "alas_emulator_restart"):
        assert server.call_tool(tool, {"avd": "Azurelane", "headless": "yes"}) == (
            False,
            "invalid argument: headless must be a boolean",
        )


def test_mcp_emulator_tools_against_live_unix_socket(tmp_path: Path) -> None:
    import socket as _socket
    import threading
    import uuid

    sock_path = f"/tmp/alas-mcp-{uuid.uuid4().hex[:8]}.sock"
    seen: list[dict[str, Any]] = []
    srv = _socket.socket(_socket.AF_UNIX, _socket.SOCK_STREAM)
    srv.bind(sock_path)
    srv.listen(4)

    def serve() -> None:
        for _ in range(3):
            conn, _ = srv.accept()
            with conn:
                raw = conn.recv(4096).decode("utf-8").strip()
                req = json.loads(raw)
                seen.append(req)
                if req.get("token") != "shell-secret":
                    resp = {"ok": False, "error": "unauthorized", "message": "invalid control token"}
                elif req.get("action") == "emulators.list":
                    resp = {
                        "ok": True,
                        "data": {
                            "tier": "manual",
                            "avds": [{"name": "Azurelane", "ownership": "external"}],
                        },
                    }
                else:
                    resp = {"ok": True, "data": {"avd": req.get("avd"), "pid": 4321}}
                conn.sendall((json.dumps(resp) + "\n").encode("utf-8"))

    thread = threading.Thread(target=serve, daemon=True)
    thread.start()
    try:
        state_dir = tmp_path / "state"
        rt_path = _write_runtime(state_dir / "runtime.json", {"port": 22267, "token": "bridge-tok"})
        _write_runtime(
            state_dir / "shell_control.json",
            {"socket": sock_path, "token": "shell-secret", "pid": os.getpid()},
        )
        server = mcp.McpServer(runtime_json=rt_path)

        is_error, text = _tool_call(server, "alas_emulators", {})
        assert is_error is False
        assert json.loads(text)["avds"][0]["ownership"] == "external"

        is_error, text = _tool_call(
            server, "alas_emulator_restart", {"avd": "Azurelane", "headless": True}
        )
        assert is_error is False
        assert json.loads(text) == {"avd": "Azurelane", "pid": 4321}
        assert seen[-1] == {
            "token": "shell-secret",
            "action": "emulators.restart",
            "avd": "Azurelane",
            "headless": True,
        }

        # Bad token in shell_control.json is surfaced as tool error.
        _write_runtime(
            state_dir / "shell_control.json",
            {"socket": sock_path, "token": "wrong", "pid": os.getpid()},
        )
        is_error, text = _tool_call(server, "alas_emulators", {})
        assert is_error is True
        assert "unauthorized" in text
    finally:
        thread.join(timeout=2.0)
        srv.close()
        if os.path.exists(sock_path):
            os.unlink(sock_path)

    # Missing socket reports a clear launcher-not-running error.
    ok, msg = mcp.unix_json(
        mcp.ShellControlEndpoint(socket_path=sock_path, token="t"),
        "emulators.list",
    )
    assert ok is False
    assert "launcher control socket not found" in str(msg)
