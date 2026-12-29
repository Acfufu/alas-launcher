"""Health and metadata endpoints."""

from __future__ import annotations

import time

from fastapi import APIRouter, Request

from .. import __version__
from . import get_ctx

router = APIRouter(tags=["health"])


@router.get("/health")
def health(request: Request) -> dict:
    ctx = get_ctx(request)
    settings = ctx.settings
    return {
        "status": "ok",
        "version": __version__,
        "bridge_pid": ctx.bridge_pid,
        "upstream_sha": ctx.upstream_sha,
        "ocr_backend": settings.ocr_backend,
        "ocr_model_dir": settings.ocr_model_dir,
        "port": settings.port,
        "uptime_seconds": round(max(time.time() - ctx.started_at, 0.0), 3),
        "instances_summary": ctx.instances_summary(),
    }
