"""FastAPI application factory for the out-of-tree ALAS bridge.

Environment contract (see ``settings.py`` for the full list):

* ``ALAS_BRIDGE_TOKEN``      required bearer token for every request
* ``ALAS_BRIDGE_HOST``       loopback bind host, default ``127.0.0.1``
* ``ALAS_BRIDGE_PORT``       listen port, default ``22267`` (dev ``22367``)
* ``ALAS_OCR_BACKEND``       ``cpu`` (default) or ``ane``
* ``ALAS_OCR_MODEL_DIR``     OCR weights directory
* ``ALAS_UPSTREAM_SHA``      upstream commit SHA reported by ``/health``
* CWD is the runtime projection directory (``./config``, ``./log`` and the
  upstream tree reachable through symlinks); ``PYTHONPATH`` includes the
  upstream root and the parent directory of ``alas_bridge``.

Tests / embedders can build the app directly::

    app = create_app(BridgeSettings(token="test-token", port=22367, runtime_root=Path(tmp)))

All routes live under ``/api/v1``. Request bodies are validated by pydantic
models (``extra="forbid"``), errors share the ``{"detail": ...}`` shape, and
the security middleware rejects missing/wrong tokens (401) and non-loopback
``Host`` / ``Origin`` headers (403) before routing.
"""

from __future__ import annotations

import asyncio
import contextlib
import logging
import time
from collections.abc import AsyncIterator
from contextlib import asynccontextmanager
from typing import Any

from fastapi import FastAPI, Request
from fastapi.exceptions import RequestValidationError
from fastapi.responses import JSONResponse
from starlette.exceptions import HTTPException as StarletteHTTPException

from . import __version__
from .context import BridgeContext, status_payload
from .observer import ObserverError
from .paths import config_file
from .routers import config as config_router
from .routers import events as events_router
from .routers import health as health_router
from .routers import instances as instances_router
from .routers import notify as notify_router
from .routers import scheduler as scheduler_router
from .routers import schema as schema_router
from .runner import RunnerError
from .security import BridgeSecurityMiddleware
from .settings import BridgeSettings

API_PREFIX = "/api/v1"

_log = logging.getLogger("alas_bridge")


class _WatcherState:
    def __init__(self) -> None:
        self.last_sched: dict[str, tuple[float, int]] = {}


def _watcher_tick(ctx: BridgeContext, state: _WatcherState) -> None:
    now = time.monotonic()
    records = ctx.observer.list_instances()
    live_names = {record.name for record in records}
    known = set(state.last_sched) | ctx.hub.cached_instances() | set(ctx.manager.names())

    # External deletions / renames: stop orphan runners and purge caches so
    # ghost SSE frames from a removed instance cannot survive (audit M4).
    for stale in known - live_names:
        runner_exists = stale in ctx.manager.names()
        if not ctx.hub.is_blocked(stale) or runner_exists:
            ctx.manager.forget(stale)
        state.last_sched.pop(stale, None)

    for record in records:
        status = ctx.manager.status(record.name, record.mod)
        try:
            ctx.hub.publish_status(record.name, status_payload(status))
        except Exception:
            pass
        if status["alive"]:
            continue
        latest = ctx.hub.latest_scheduler(record.name)
        prev = state.last_sched.get(record.name)
        try:
            mtime = config_file(ctx.settings.runtime_root, record.name, record.mod).stat().st_mtime_ns
        except OSError:
            mtime = 0
        need = (
            latest is None
            or latest.get("current") is not None
            or prev is None
            or (now - prev[0] >= 30.0)
            or mtime != prev[1]
        )
        if not need:
            continue
        try:
            snapshot = ctx.observer.scheduler_snapshot(record.name)
            ctx.hub.publish_scheduler(record.name, snapshot)
        except ObserverError:
            pass
        except Exception:
            _log.exception("scheduler recompute failed for %s", record.name)
        state.last_sched[record.name] = (now, mtime)


async def _watch_loop(ctx: BridgeContext) -> None:
    state = _WatcherState()
    while True:
        try:
            await asyncio.to_thread(_watcher_tick, ctx, state)
        except asyncio.CancelledError:
            raise
        except Exception:
            _log.exception("bridge watcher tick failed")
        await asyncio.sleep(0.5)


def _validation_errors(exc: RequestValidationError) -> list[dict[str, Any]]:
    out: list[dict[str, Any]] = []
    for err in exc.errors():
        out.append(
            {
                "loc": [str(part) for part in err.get("loc", ())],
                "msg": str(err.get("msg", "")),
                "type": str(err.get("type", "")),
            }
        )
    return out


def create_app(settings: BridgeSettings | None = None) -> FastAPI:
    """Build the bridge FastAPI app (reads ``BridgeSettings.from_env()`` by default)."""

    if settings is None:
        settings = BridgeSettings.from_env()
    ctx = BridgeContext.build(settings)

    @asynccontextmanager
    async def lifespan(app: FastAPI) -> AsyncIterator[None]:
        # Make sure freshly discovered instances have status frames.
        try:
            await asyncio.to_thread(ctx.publish_statuses)
        except Exception:
            _log.exception("initial status publish failed")
        task = asyncio.create_task(_watch_loop(ctx), name="alas-bridge-watcher")
        try:
            yield
        finally:
            task.cancel()
            with contextlib.suppress(asyncio.CancelledError, Exception):
                await task
            try:
                await asyncio.to_thread(ctx.manager.shutdown)
            except Exception:
                _log.exception("engine shutdown failed")

    app = FastAPI(
        title="ALAS Bridge",
        version=__version__,
        description="Out-of-tree anti-corruption API for the ALAS engine.",
        lifespan=lifespan,
    )
    app.state.ctx = ctx

    # Security boundary runs before routing (pure ASGI so SSE is unbuffered).
    app.add_middleware(BridgeSecurityMiddleware, settings=settings)

    # Uniform error shape: {"detail": ...} (plus errors for validation).
    @app.exception_handler(ObserverError)
    async def _observer_error(request: Request, exc: ObserverError) -> JSONResponse:
        return JSONResponse(status_code=exc.status_code, content={"detail": exc.detail})

    @app.exception_handler(RunnerError)
    async def _runner_error(request: Request, exc: RunnerError) -> JSONResponse:
        return JSONResponse(status_code=exc.status_code, content={"detail": exc.detail})

    @app.exception_handler(StarletteHTTPException)
    async def _http_error(request: Request, exc: StarletteHTTPException) -> JSONResponse:
        headers = getattr(exc, "headers", None)
        return JSONResponse(status_code=exc.status_code, content={"detail": exc.detail}, headers=headers)

    @app.exception_handler(RequestValidationError)
    async def _validation_error(request: Request, exc: RequestValidationError) -> JSONResponse:
        return JSONResponse(
            status_code=400,
            content={"detail": "Invalid request", "errors": _validation_errors(exc)},
        )

    @app.exception_handler(Exception)
    async def _unhandled_error(request: Request, exc: Exception) -> JSONResponse:
        _log.exception("unhandled error on %s %s", request.method, request.url.path)
        return JSONResponse(status_code=500, content={"detail": "Internal server error"})

    app.include_router(health_router.router, prefix=API_PREFIX)
    app.include_router(instances_router.router, prefix=API_PREFIX)
    app.include_router(scheduler_router.router, prefix=API_PREFIX)
    app.include_router(config_router.router, prefix=API_PREFIX)
    app.include_router(schema_router.router, prefix=API_PREFIX)
    app.include_router(events_router.router, prefix=API_PREFIX)
    app.include_router(notify_router.router, prefix=API_PREFIX)

    return app
