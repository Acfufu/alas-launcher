"""Scheduler read-only snapshot and engine start/stop control."""

from __future__ import annotations

from fastapi import APIRouter, HTTPException, Request

from ..models import StartRequest, StopRequest
from ..paths import valid_start_funcs
from ..runner import InvalidFunc, resolve_start_target
from . import get_ctx

router = APIRouter(tags=["scheduler"])


@router.get("/instances/{name}/scheduler")
def get_scheduler(request: Request, name: str) -> dict:
    ctx = get_ctx(request)
    mod = ctx.observer.require_instance(name)
    status = ctx.manager.status(name, mod)
    snapshot = ctx.hub.latest_scheduler(name) if status["alive"] else None
    if snapshot is None:
        # Read-only on-disk schedule (audit H4): no config_override(), no disk
        # mutation, no force-enable / NextRun clamping.
        snapshot = ctx.observer.scheduler_snapshot(name)
    return {
        "name": name,
        "mod": mod,
        "alive": bool(status["alive"]),
        "state": status["state"],
        "running_func": status["running_func"],
        "pid": status["pid"],
        "current": snapshot["current"],
        "pending": snapshot["pending"],
        "waiting": snapshot["waiting"],
    }


@router.post("/instances/{name}/start")
def start_instance(request: Request, name: str, body: StartRequest | None = None) -> dict:
    ctx = get_ctx(request)
    if body is not None and body.instance is not None and body.instance != name:
        raise HTTPException(status_code=400, detail="Body instance does not match path instance")
    func = None if body is None else body.func
    target, mod = resolve_start_target(ctx.observer, name, func)
    result = ctx.manager.start(name, target, mod)
    return {
        "ok": True,
        "name": name,
        "pid": result["pid"],
        "running_func": result["running_func"],
        "alive": True,
        "state": result["state"],
    }


@router.post("/instances/{name}/stop")
def stop_instance(request: Request, name: str, body: StopRequest | None = None) -> dict:
    ctx = get_ctx(request)
    if body is not None and body.instance is not None and body.instance != name:
        raise HTTPException(status_code=400, detail="Body instance does not match path instance")
    func = None if body is None else body.func
    ctx.observer.require_instance(name)
    if func is not None:
        text = str(func).strip()
        if text == "":
            raise InvalidFunc("No function matched: ''")
        if text != "scheduler" and text not in valid_start_funcs():
            raise InvalidFunc(f"No function matched: {func}")
        func = text
    result = ctx.manager.stop(name, func)
    if result.get("stopped"):
        ctx.refresh_scheduler(name)
    return {
        "ok": True,
        "name": name,
        "alive": bool(result["alive"]),
        "stopped": bool(result["stopped"]),
        "running_func": result["running_func"],
    }
