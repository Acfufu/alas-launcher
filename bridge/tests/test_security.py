"""Security boundary tests: Host / Origin / Bearer token (audit H3 / §5.2)."""

from __future__ import annotations

import json
import re
from typing import Any

import pytest

from alas_bridge.security import (
    evaluate_request,
    extract_bearer,
    parse_host_header,
    secure_equals,
    validate_host,
    validate_origin,
)
from alas_bridge.settings import BridgeSettings
from support import TOKEN, SseStream, raw_http


def make_settings(port: int = 38123) -> BridgeSettings:
    return BridgeSettings(token=TOKEN, port=port)


# ---------------------------------------------------------------------------
# Pure validators
# ---------------------------------------------------------------------------


@pytest.mark.parametrize(
    ("raw", "expected"),
    [
        ("127.0.0.1:38123", ("127.0.0.1", 38123)),
        ("127.0.0.1", ("127.0.0.1", None)),
        ("LocalHost:38123", ("localhost", 38123)),
        ("[::1]:38123", ("::1", 38123)),
        ("[::1]", ("::1", None)),
        (" 127.0.0.1:38123 ", ("127.0.0.1", 38123)),
    ],
)
def test_parse_host_header_valid(raw: str, expected: tuple[str, int | None]) -> None:
    assert parse_host_header(raw) == expected


@pytest.mark.parametrize(
    "raw",
    [
        "",
        "   ",
        "http://127.0.0.1:38123",
        "127.0.0.1/path",
        "user@127.0.0.1",
        "127.0.0.1 :38123",
        "[::1",
        "[::1]x",
        "127.0.0.1:0",
        "127.0.0.1:65536",
        "127.0.0.1:abc",
        "a:b:c",
        ":38123",
    ],
)
def test_parse_host_header_invalid(raw: str) -> None:
    assert parse_host_header(raw) is None


def test_validate_host_accepts_loopback_and_matching_port() -> None:
    for host in ("127.0.0.1:38123", "localhost:38123", "[::1]:38123", "127.0.0.1", "localhost", "[::1]"):
        assert validate_host(host, 38123).allowed, host


@pytest.mark.parametrize(
    ("host", "detail"),
    [
        (None, "missing Host header"),
        ("evil.example:38123", "non-loopback Host rejected"),
        ("127.0.0.1.evil.example:38123", "non-loopback Host rejected"),
        ("0.0.0.0:38123", "non-loopback Host rejected"),
        ("127.0.0.1:9999", "Host port does not match bridge port"),
        ("http://127.0.0.1:38123", "invalid Host header"),
    ],
)
def test_validate_host_rejects(host: str | None, detail: str) -> None:
    decision = validate_host(host, 38123)
    assert not decision.allowed
    assert decision.status_code == 403
    assert decision.detail == detail


@pytest.mark.parametrize(
    "origin",
    [
        None,
        "",
        "http://127.0.0.1:38123",
        "http://localhost:38123",
        "https://127.0.0.1:38123",
        "http://[::1]:38123",
        "http://127.0.0.1:38123/",
    ],
)
def test_validate_origin_allows(origin: str | None) -> None:
    assert validate_origin(origin, 38123).allowed


@pytest.mark.parametrize(
    ("origin", "detail"),
    [
        ("null", "non-loopback Origin rejected"),
        ("   ", "non-loopback Origin rejected"),
        ("http://evil.example:38123", "non-loopback Origin rejected"),
        ("http://127.0.0.1:9999", "Origin port does not match bridge port"),
        ("http://127.0.0.1", "Origin port does not match bridge port"),
        ("http://127.0.0.1:38123/path", "invalid Origin"),
        ("http://127.0.0.1:38123?x=1", "invalid Origin"),
        ("file:///etc/passwd", "invalid Origin scheme"),
        ("ws://127.0.0.1:38123", "invalid Origin scheme"),
        ("http://[bad", "invalid Origin"),
    ],
)
def test_validate_origin_rejects(origin: str, detail: str) -> None:
    decision = validate_origin(origin, 38123)
    assert not decision.allowed
    assert decision.status_code == 403
    assert decision.detail == detail


@pytest.mark.parametrize(
    ("header", "expected"),
    [
        (None, None),
        ("", None),
        ("Bearer", None),
        ("Bearer ", None),
        ("Basic abc", None),
        ("Bearer abc", "abc"),
        ("bearer abc", "abc"),
        ("  Bearer   abc  ", "abc"),
        ("BEARER abc", "abc"),
    ],
)
def test_extract_bearer(header: str | None, expected: str | None) -> None:
    assert extract_bearer(header) == expected


def test_secure_equals() -> None:
    assert secure_equals("secret", "secret")
    assert not secure_equals("secret", "secre")
    assert not secure_equals("secret", "Secret")
    assert not secure_equals("secret", None)
    assert not secure_equals("secret", "")
    assert secure_equals("sécret", "sécret")


def test_evaluate_request_order_and_outcomes() -> None:
    settings = make_settings()
    good = {
        "method": "GET",
        "host": "127.0.0.1:38123",
        "origin": None,
        "authorization": f"Bearer {TOKEN}",
        "settings": settings,
    }
    assert evaluate_request(**good).allowed

    # Host is checked first: even a valid token cannot bypass it.
    decision = evaluate_request(**{**good, "host": "evil.example:38123"})
    assert decision.status_code == 403
    assert decision.detail == "non-loopback Host rejected"

    # Origin before auth.
    decision = evaluate_request(**{**good, "origin": "http://evil.example:38123"})
    assert decision.status_code == 403
    assert decision.detail == "non-loopback Origin rejected"

    # Missing / wrong token -> 401 with WWW-Authenticate hint.
    for auth in (None, "", "Bearer wrong", f"Basic {TOKEN}"):
        decision = evaluate_request(**{**good, "authorization": auth})
        assert not decision.allowed
        assert decision.status_code == 401
        assert decision.detail == "missing or invalid bearer token"
        assert ("www-authenticate", "Bearer") in decision.headers


# ---------------------------------------------------------------------------
# API-level auth on every /api/v1 route
# ---------------------------------------------------------------------------


def _api_routes(app: Any) -> list[tuple[str, str]]:
    routes: list[tuple[str, str]] = []
    for path, operations in app.openapi()["paths"].items():
        if not path.startswith("/api/v1"):
            continue
        for method in sorted(operations):
            if method.lower() in ("head", "options", "parameters"):
                continue
            routes.append((method.upper(), path))
    return routes


# Safe probes for each route: with a valid token they must get past security
# (any status except 401/403), without mutating real engine processes.
_VALID_PROBES: dict[tuple[str, str], dict[str, Any]] = {
    ("GET", "/api/v1/health"): {},
    ("GET", "/api/v1/instances"): {},
    ("POST", "/api/v1/instances"): {"json": {}},
    ("POST", "/api/v1/instances/{name}/rename"): {"json": {}},
    ("DELETE", "/api/v1/instances/{name}"): {},
    ("GET", "/api/v1/instances/{name}/export"): {},
    ("POST", "/api/v1/instances/{name}/import"): {"json": {}},
    ("GET", "/api/v1/instances/{name}/scheduler"): {},
    ("POST", "/api/v1/instances/{name}/start"): {"json": {"func": "BogusFunc"}},
    ("POST", "/api/v1/instances/{name}/stop"): {"json": {"func": "BogusFunc"}},
    ("GET", "/api/v1/instances/{name}/config"): {},
    ("PATCH", "/api/v1/instances/{name}/config"): {"json": {}},
    ("GET", "/api/v1/schema"): {},
    ("GET", "/api/v1/schema/{mod_name}"): {},
    ("GET", "/api/v1/i18n/{lang}"): {},
    ("GET", "/api/v1/events"): {},
    ("POST", "/api/v1/notify"): {"json": {"content": "hello"}},
}


def _concrete(path: str) -> str:
    return re.sub(r"\{[^}]+\}", "alas", path)


def test_probe_map_covers_every_api_route(bridge: Any) -> None:
    routes = _api_routes(bridge.app)
    assert routes, "no /api/v1 routes discovered"
    missing = [route for route in routes if route not in _VALID_PROBES]
    assert missing == [], f"routes without auth probe: {missing}"
    # The SSE route is the only one exercised separately (streaming).
    assert ("GET", "/api/v1/events") in routes


@pytest.mark.parametrize("auth_header", [None, "Bearer wrong-token", f"Basic {TOKEN}", "Bearer "])
def test_every_api_route_requires_bearer_token(bridge: Any, auth_header: str | None) -> None:
    headers: dict[str, str] = {}
    if auth_header is not None:
        headers["Authorization"] = auth_header
    for method, path in _api_routes(bridge.app):
        payload = {} if method in ("POST", "PATCH") else None
        resp = bridge.client.request(method, _concrete(path), headers=headers, json=payload)
        assert resp.status_code == 401, f"{method} {path} -> {resp.status_code}"
        assert resp.json() == {"detail": "missing or invalid bearer token"}
        assert resp.headers.get("www-authenticate") == "Bearer"
        assert resp.headers.get("cache-control") == "no-store"


def test_every_api_route_accepts_valid_token(bridge: Any) -> None:
    for (method, path), kwargs in _VALID_PROBES.items():
        if path == "/api/v1/events":
            continue  # streaming; covered by the live SSE tests
        resp = bridge.client.request(method, _concrete(path), headers=bridge.auth, **kwargs)
        assert resp.status_code not in (401, 403), f"{method} {path} -> {resp.status_code}: {resp.text}"


def test_docs_routes_are_protected_too(bridge: Any) -> None:
    assert bridge.client.get("/docs").status_code == 401
    assert bridge.client.get("/openapi.json").status_code == 401
    assert bridge.client.get("/docs", headers=bridge.auth).status_code == 200


def test_unknown_route_auth_precedes_routing(bridge: Any) -> None:
    resp = bridge.client.get("/api/v1/does-not-exist")
    assert resp.status_code == 401
    resp = bridge.client.get("/api/v1/does-not-exist", headers=bridge.auth)
    assert resp.status_code == 404
    assert resp.json() == {"detail": "Not Found"}


# ---------------------------------------------------------------------------
# Wire-level Host / Origin enforcement (real HTTP on an ephemeral port)
# ---------------------------------------------------------------------------


def test_live_server_auth_and_headers(live_bridge: Any) -> None:
    port = live_bridge.port
    status, headers, body = raw_http(port, "GET", "/api/v1/health")
    assert status == 401
    assert headers.get("www-authenticate") == "Bearer"
    assert headers.get("cache-control") == "no-store"
    assert json.loads(body) == {"detail": "missing or invalid bearer token"}

    status, headers, body = raw_http(port, "GET", "/api/v1/health", headers={"Authorization": "Bearer nope"})
    assert status == 401

    # Lowercase scheme is accepted; response carries no CORS wildcard.
    status, headers, body = raw_http(port, "GET", "/api/v1/health", headers={"Authorization": f"bearer {TOKEN}"})
    assert status == 200
    assert "access-control-allow-origin" not in headers
    assert json.loads(body)["status"] == "ok"


@pytest.mark.parametrize(
    ("host", "expected"),
    [
        ("127.0.0.1", 200),
        ("localhost", 200),
        ("[::1]", 200),
        ("evil.example", 403),
        ("127.0.0.1.evil.example", 403),
        ("127.0.0.1:1", 403),
        ("http://127.0.0.1", 403),
    ],
)
def test_live_server_host_policy(live_bridge: Any, host: str, expected: int) -> None:
    port = live_bridge.port
    status, _, _ = raw_http(
        port,
        "GET",
        "/api/v1/health",
        headers={"Host": host, "Authorization": f"Bearer {TOKEN}"},
    )
    assert status == expected


def test_live_server_missing_host_rejected(live_bridge: Any) -> None:
    # uvicorn itself refuses HTTP/1.1 without a Host header; the app-level
    # validator (unit-tested above) also rejects a missing Host with 403.
    status, _, _ = raw_http(
        live_bridge.port,
        "GET",
        "/api/v1/health",
        headers={"Authorization": f"Bearer {TOKEN}"},
        include_host=False,
    )
    assert status == 400
    decision = evaluate_request(
        method="GET",
        host=None,
        origin=None,
        authorization=f"Bearer {TOKEN}",
        settings=live_bridge.settings,
    )
    assert decision.status_code == 403
    assert decision.detail == "missing Host header"


@pytest.mark.parametrize(
    ("origin", "expected"),
    [
        ("http://127.0.0.1:{port}", 200),
        ("http://localhost:{port}", 200),
        ("http://evil.example", 403),
        ("null", 403),
        ("http://127.0.0.1:1", 403),
        ("http://127.0.0.1:{port}/x", 403),
        ("file:///tmp", 403),
    ],
)
def test_live_server_origin_policy(live_bridge: Any, origin: str, expected: int) -> None:
    port = live_bridge.port
    origin_value = origin.format(port=port)
    status, headers, _ = raw_http(
        port,
        "GET",
        "/api/v1/health",
        headers={"Origin": origin_value, "Authorization": f"Bearer {TOKEN}"},
    )
    assert status == expected
    if expected == 200:
        assert "access-control-allow-origin" not in headers


def test_live_server_host_origin_precede_auth(live_bridge: Any) -> None:
    port = live_bridge.port
    status, _, body = raw_http(port, "GET", "/api/v1/health", headers={"Host": "evil.example"})
    assert status == 403
    assert json.loads(body) == {"detail": "non-loopback Host rejected"}

    status, _, body = raw_http(port, "GET", "/api/v1/health", headers={"Origin": "http://evil.example"})
    assert status == 403
    assert json.loads(body) == {"detail": "non-loopback Origin rejected"}


def test_live_server_events_requires_auth(live_bridge: Any) -> None:
    # No token: raw request returns 401 before the stream can open.
    status, _, body = raw_http(live_bridge.port, "GET", "/api/v1/events")
    assert status == 401
    assert json.loads(body)["detail"] == "missing or invalid bearer token"

    with SseStream(live_bridge.port, token="wrong-token") as stream:
        assert stream.status == 401
        assert stream.error_payload == {"detail": "missing or invalid bearer token"}
