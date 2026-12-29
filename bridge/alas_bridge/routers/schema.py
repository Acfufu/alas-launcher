"""Schema and i18n endpoints."""

from __future__ import annotations

from fastapi import APIRouter, HTTPException, Request

from ..paths import (
    VALID_CHANNEL_PACKAGE_FALLBACK,
    VALID_PACKAGE_FALLBACK,
    VALID_SERVERS,
)
from . import get_ctx

router = APIRouter(tags=["schema"])


def _validate_server(server: str) -> str:
    token = server.strip()
    if not token:
        raise HTTPException(status_code=400, detail="server must not be empty")
    if token in VALID_SERVERS or token == "auto":
        return token
    if token in VALID_PACKAGE_FALLBACK or token in VALID_CHANNEL_PACKAGE_FALLBACK:
        return token
    raise HTTPException(status_code=400, detail=f"Unknown server: {server}")


def _schema_for(ctx, mod_name: str, server: str | None, instance: str | None) -> dict:
    if server is not None:
        server = _validate_server(server)
    return ctx.observer.schema(mod_name, server=server, instance=instance)


@router.get("/schema")
def get_default_schema(request: Request, server: str | None = None, instance: str | None = None) -> dict:
    return _schema_for(get_ctx(request), "alas", server, instance)


@router.get("/schema/{mod_name}")
def get_schema(
    request: Request,
    mod_name: str = "alas",
    server: str | None = None,
    instance: str | None = None,
) -> dict:
    return _schema_for(get_ctx(request), mod_name, server, instance)


@router.get("/i18n/{lang}")
def get_i18n(request: Request, lang: str) -> dict:
    return get_ctx(request).observer.i18n(lang)
