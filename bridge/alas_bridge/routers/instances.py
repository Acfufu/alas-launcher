"""Instance management endpoints (create/rename/delete/export/import)."""

from __future__ import annotations

import os

from fastapi import APIRouter, HTTPException, Request

from ..models import ImportConfigRequest, NewInstanceRequest, RenameInstanceRequest
from ..observer import ModReadOnly, ObserverError, TemplateReadOnly
from ..paths import atomic_write_json, config_file, is_template_name, validate_instance_name
from . import get_ctx

router = APIRouter(tags=["instances"])


def _write_config_file(ctx, name: str, mod: str | None, config: dict) -> None:
    target = config_file(ctx.settings.runtime_root, name, mod)
    atomic_write_json(target, config)


@router.get("/instances")
def list_instances(request: Request) -> dict:
    ctx = get_ctx(request)
    records = ctx.observer.list_instances()
    items = []
    for record in records:
        status = ctx.manager.status(record.name, record.mod)
        items.append(
            {
                "name": record.name,
                "mod": record.mod,
                "modified": record.modified,
                "state": status["state"],
                "alive": status["alive"],
                "running_func": status["running_func"],
                "pid": status["pid"],
            }
        )
    return {"instances": items}


@router.post("/instances")
def create_instance(request: Request, body: NewInstanceRequest) -> dict:
    ctx = get_ctx(request)
    name = body.name.strip()
    error = validate_instance_name(name)
    if error is not None:
        raise HTTPException(status_code=400, detail=error)
    if ctx.observer.has_instance(name):
        raise HTTPException(status_code=409, detail=f"Instance {name} already exists")
    origin = (body.origin or "template").strip() or "template"
    if origin != "template":
        ctx.observer.require_instance(origin)
    config = ctx.observer.build_new_instance_config(origin)
    _write_config_file(ctx, name, None, config)
    ctx.hub.unblock_instance(name)
    ctx.refresh_scheduler(name)
    return {"ok": True, "name": name}


@router.post("/instances/{name}/rename")
def rename_instance(request: Request, name: str, body: RenameInstanceRequest) -> dict:
    ctx = get_ctx(request)
    if name == "template":
        raise TemplateReadOnly("template is read-only")
    mod = ctx.observer.require_instance(name)
    new_name = body.new_name.strip()
    error = validate_instance_name(new_name)
    if error is not None:
        raise HTTPException(status_code=400, detail=error)
    if ctx.observer.has_instance(new_name):
        raise HTTPException(status_code=409, detail=f"Instance {new_name} already exists")
    root = ctx.settings.runtime_root
    old_path = config_file(root, name, mod)
    new_path = config_file(root, new_name, mod)
    if new_path.exists():
        raise HTTPException(status_code=409, detail=f"Instance {new_name} already exists")
    if not old_path.is_file():
        raise HTTPException(status_code=404, detail=f"Instance {name} not found")
    # Stop the engine and drop all bookkeeping under the old name (audit M4).
    ctx.manager.forget(name)
    try:
        os.rename(old_path, new_path)
    except OSError as exc:
        raise HTTPException(status_code=500, detail=f"Failed to rename instance: {exc}") from exc
    ctx.hub.unblock_instance(new_name)
    ctx.refresh_scheduler(new_name)
    return {"ok": True, "name": new_name, "mod": mod}


@router.delete("/instances/{name}")
def delete_instance(request: Request, name: str) -> dict:
    ctx = get_ctx(request)
    if name == "template":
        raise TemplateReadOnly("template is read-only")
    mod = ctx.observer.require_instance(name)
    path = config_file(ctx.settings.runtime_root, name, mod)
    # Stop the engine and purge _processes + SSE caches + replay ring (M4).
    ctx.manager.forget(name)
    try:
        path.unlink()
    except FileNotFoundError as exc:
        raise HTTPException(status_code=404, detail=f"Instance {name} not found") from exc
    except OSError as exc:
        raise HTTPException(status_code=500, detail=f"Failed to delete instance: {exc}") from exc
    return {"ok": True, "deleted": name}


@router.get("/instances/{name}/export")
def export_instance(request: Request, name: str) -> dict:
    ctx = get_ctx(request)
    try:
        return ctx.observer.export_config(name)
    except ObserverError:
        raise


@router.post("/instances/{name}/import")
def import_instance(request: Request, name: str, body: ImportConfigRequest) -> dict:
    ctx = get_ctx(request)
    if is_template_name(name):
        raise TemplateReadOnly("template is read-only")
    error = validate_instance_name(name)
    if error is not None:
        raise HTTPException(status_code=400, detail=error)
    existed = ctx.observer.has_instance(name)
    if existed:
        existing_mod = ctx.observer.instance_mod(name)
        if existing_mod is not None:
            raise ModReadOnly(f"Mod instance {name} is read-only")
        if not body.overwrite:
            raise HTTPException(
                status_code=409,
                detail=f"Instance {name} already exists; set overwrite=true to replace it",
            )
        ctx.manager.forget(name)
    prepared = ctx.observer.prepare_import_config(body.config, keep_serial=not body.clear_serial)
    _write_config_file(ctx, name, None, prepared)
    ctx.hub.unblock_instance(name)
    ctx.refresh_scheduler(name)
    return {"ok": True, "name": name, "overwritten": existed}
