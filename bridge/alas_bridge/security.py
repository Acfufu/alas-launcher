"""Local-only security boundary for the bridge.

Three hard rules, enforced by a pure ASGI middleware on **every** request:

1. ``Host`` must name a loopback interface (``127.0.0.1``, ``localhost`` or
   ``[::1]``). When the header carries an explicit port it must equal the
   bridge's listening port (DNS-rebinding / cross-port defense).
2. ``Origin``, when present, must be a loopback origin on the bridge's port.
   No wildcard CORS headers are ever emitted.
3. ``Authorization: Bearer <ALAS_BRIDGE_TOKEN>`` is required on every route.
   Comparison is constant-time (``hmac.compare_digest``).

A pure ASGI middleware (instead of Starlette's ``BaseHTTPMiddleware``) is used
so Server-Sent Events streams are never buffered.
"""

from __future__ import annotations

import hmac
import json
from collections.abc import Awaitable, Callable
from dataclasses import dataclass
from typing import Any
from urllib.parse import urlsplit

from .settings import BridgeSettings

LOOPBACK_HOSTNAMES = frozenset({"127.0.0.1", "localhost", "::1"})
SECURE_SCHEME_DEFAULT_PORTS = {"http": 80, "https": 443}


@dataclass(frozen=True)
class SecurityDecision:
    allowed: bool
    status_code: int = 200
    detail: str | None = None
    headers: tuple[tuple[str, str], ...] = ()


def _allowed_response(status_code: int, detail: str, *, extra: dict[str, str] | None = None) -> SecurityDecision:
    headers = tuple((key.lower(), value) for key, value in (extra or {}).items())
    return SecurityDecision(allowed=False, status_code=status_code, detail=detail, headers=headers)


def parse_host_header(host_header: str) -> tuple[str, int | None] | None:
    """Split a ``Host`` header into ``(hostname, port)``; ``None`` if malformed."""

    value = host_header.strip()
    if not value:
        return None
    if "://" in value or "/" in value or "@" in value or " " in value:
        return None
    if value.startswith("["):
        close = value.find("]")
        if close == -1:
            return None
        hostname = value[1:close]
        rest = value[close + 1 :]
        if not rest:
            return hostname.lower(), None
        if not rest.startswith(":"):
            return None
        port_text = rest[1:]
    else:
        if value.count(":") > 1:
            return None
        if ":" in value:
            hostname, _, port_text = value.partition(":")
        else:
            hostname, port_text = value, ""
    if not hostname:
        return None
    if port_text:
        if not port_text.isdigit():
            return None
        port = int(port_text)
        if not (0 < port <= 65535):
            return None
    else:
        port = None
    return hostname.lower(), port


def validate_host(host_header: str | None, expected_port: int) -> SecurityDecision:
    if host_header is None:
        return _allowed_response(403, "missing Host header")
    parsed = parse_host_header(host_header)
    if parsed is None:
        return _allowed_response(403, "invalid Host header")
    hostname, port = parsed
    if hostname not in LOOPBACK_HOSTNAMES:
        return _allowed_response(403, "non-loopback Host rejected")
    if port is not None and int(port) != int(expected_port):
        return _allowed_response(403, "Host port does not match bridge port")
    return SecurityDecision(allowed=True)


def validate_origin(origin: str | None, expected_port: int) -> SecurityDecision:
    if origin is None or origin == "":
        return SecurityDecision(allowed=True)
    value = origin.strip()
    if not value or value.lower() == "null":
        return _allowed_response(403, "non-loopback Origin rejected")
    try:
        parts = urlsplit(value)
    except ValueError:
        return _allowed_response(403, "invalid Origin")
    scheme = (parts.scheme or "").lower()
    if scheme not in SECURE_SCHEME_DEFAULT_PORTS:
        return _allowed_response(403, "invalid Origin scheme")
    hostname = (parts.hostname or "").lower()
    if hostname not in LOOPBACK_HOSTNAMES:
        return _allowed_response(403, "non-loopback Origin rejected")
    try:
        port = parts.port
    except ValueError:
        return _allowed_response(403, "invalid Origin port")
    if port is None:
        port = SECURE_SCHEME_DEFAULT_PORTS[scheme]
    if int(port) != int(expected_port):
        return _allowed_response(403, "Origin port does not match bridge port")
    if parts.path not in ("", "/") or parts.query or parts.fragment:
        return _allowed_response(403, "invalid Origin")
    return SecurityDecision(allowed=True)


def extract_bearer(authorization: str | None) -> str | None:
    if not authorization:
        return None
    value = authorization.strip()
    scheme, sep, token = value.partition(" ")
    if not sep or scheme.lower() != "bearer":
        return None
    token = token.strip()
    return token or None


def secure_equals(expected: str, provided: str | None) -> bool:
    if provided is None:
        return False
    try:
        return hmac.compare_digest(expected.encode("utf-8"), provided.encode("utf-8"))
    except Exception:
        return False


def evaluate_request(
    *,
    method: str,
    host: str | None,
    origin: str | None,
    authorization: str | None,
    settings: BridgeSettings,
) -> SecurityDecision:
    """Evaluate the full security policy for one HTTP request."""

    decision = validate_host(host, settings.port)
    if not decision.allowed:
        return decision
    decision = validate_origin(origin, settings.port)
    if not decision.allowed:
        return decision
    token = extract_bearer(authorization)
    if token is None or not secure_equals(settings.token, token):
        return _allowed_response(
            401,
            "missing or invalid bearer token",
            extra={"www-authenticate": "Bearer"},
        )
    return SecurityDecision(allowed=True)


class BridgeSecurityMiddleware:
    """Pure ASGI middleware enforcing Host / Origin / Bearer policy."""

    def __init__(self, app: Callable[..., Awaitable[Any]], settings: BridgeSettings) -> None:
        self.app = app
        self.settings = settings

    async def __call__(
        self,
        scope: dict[str, Any],
        receive: Callable[..., Awaitable[Any]],
        send: Callable[..., Awaitable[Any]],
    ) -> None:
        if scope.get("type") != "http":
            await self.app(scope, receive, send)
            return

        headers: dict[str, str] = {}
        # Starlette exposes raw header tuples; keep the first occurrence of each
        # lower-cased header name, matching HTTP/1.1 Host semantics.
        for raw_name, raw_value in scope.get("headers", []):
            name = raw_name.decode("latin-1").lower()
            if name not in headers:
                headers[name] = raw_value.decode("latin-1")

        decision = evaluate_request(
            method=str(scope.get("method", "GET")),
            host=headers.get("host"),
            origin=headers.get("origin"),
            authorization=headers.get("authorization"),
            settings=self.settings,
        )
        if not decision.allowed:
            payload = json.dumps({"detail": decision.detail or "forbidden"}).encode("utf-8")
            response_headers = [
                (b"content-type", b"application/json"),
                (b"content-length", str(len(payload)).encode("latin-1")),
                (b"cache-control", b"no-store"),
            ]
            seen = {"content-type", "content-length", "cache-control"}
            if decision.status_code == 401:
                response_headers.append((b"www-authenticate", b"Bearer"))
                seen.add("www-authenticate")
            for key, value in decision.headers:
                if key not in seen:
                    response_headers.append((key.encode("latin-1"), value.encode("latin-1")))
                    seen.add(key)
            await send({"type": "http.response.start", "status": decision.status_code, "headers": response_headers})
            await send({"type": "http.response.body", "body": payload})
            return

        await self.app(scope, receive, send)
