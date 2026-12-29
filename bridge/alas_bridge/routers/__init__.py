"""API routers for the bridge (all mounted under ``/api/v1``)."""

from __future__ import annotations

from fastapi import HTTPException, Request

from ..context import BridgeContext


def get_ctx(request: Request) -> BridgeContext:
    ctx = getattr(request.app.state, "ctx", None)
    if ctx is None:  # pragma: no cover - create_app always sets it eagerly
        raise HTTPException(status_code=500, detail="Bridge context not initialised")
    return ctx


def raise_api_error(status_code: int, detail: str) -> None:
    raise HTTPException(status_code=status_code, detail=detail)
