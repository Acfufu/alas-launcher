"""Instance config read and strongly-typed PATCH."""

from __future__ import annotations

from fastapi import APIRouter, HTTPException, Request, Response

from ..models import ConfigPatchRequest
from ..observer import to_jsonable
from . import get_ctx

router = APIRouter(tags=["config"])


@router.get("/instances/{name}/config")
def get_config(request: Request, response: Response, name: str) -> dict:
    ctx = get_ctx(request)
    if name == "template":
        # template stays readable but never writable (audit M6).
        config = ctx.observer.load_config("template")
        response.headers["X-Alas-Read-Only"] = "true"
        response.headers["X-Alas-Mod"] = "template"
        return to_jsonable(config)
    mod = ctx.observer.require_instance(name)
    config = ctx.observer.load_config(name)
    if mod is not None:
        # Mod instances (maa/fpy) are read-only in the bridge (audit M9).
        response.headers["X-Alas-Read-Only"] = "true"
        response.headers["X-Alas-Mod"] = mod
    return to_jsonable(config)


@router.patch("/instances/{name}/config")
def patch_config(request: Request, name: str, body: ConfigPatchRequest) -> dict:
    ctx = get_ctx(request)
    try:
        modified = body.extract_modified()
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc)) from exc
    if not modified:
        raise HTTPException(status_code=400, detail="No config values provided")
    result = ctx.observer.apply_config_patch(name, modified)
    if result["valid"]:
        ctx.refresh_scheduler(name)
    return result
