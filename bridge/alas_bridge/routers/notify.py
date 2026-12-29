"""Notification relay endpoint (one-push through the main instance's config).

Mirrors the legacy control API semantics:

* Reads ``Alas.Error.OnePushConfig`` from the main plain instance
  (``alas`` when present, else the first plain instance; an explicit
  ``instance`` may override this).
* ``title`` is truncated to 200 chars, ``content`` to 2000; empty content is
  rejected with HTTP 400.
* When the channel is unconfigured (empty or ``provider: null``) the endpoint
  returns an honest ``{"ok": true, "pushed": false, "configured": false}``
  without importing ``module.notify`` at all, matching the legacy "provider
  left unset -> log and skip, still return ok" contract.
* When configured, ``module.notify.handle_notify`` runs in a worker thread
  with stdout redirected to stderr (the upstream logger would otherwise
  print to the server's stdout) and the CWD restored after the import (the
  upstream logger chdirs at import time).
"""

from __future__ import annotations

import os
import re
import sys

from fastapi import APIRouter, HTTPException, Request
from starlette.concurrency import run_in_threadpool

from .. import __version__
from ..models import NotifyRequest
from ..observer import ObserverError
from ..paths import deep_get
from . import get_ctx

router = APIRouter(tags=["notify"])

_PROVIDER_RE = re.compile(r"^\s*provider\s*:\s*(.*?)\s*$", re.MULTILINE)
_UNSET_PROVIDERS = ("", "null", "none", "~")


def _onepush_configured(text: str | None) -> bool:
    if not isinstance(text, str) or not text.strip():
        return False
    last = None
    for match in _PROVIDER_RE.finditer(text):
        last = match
    if last is None:
        return False
    value = last.group(1).strip()
    value = value.split("#", 1)[0].strip().strip("\"'").strip()
    return value.lower() not in _UNSET_PROVIDERS


def _extract_one_push(raw: dict) -> str | None:
    value = deep_get(raw, "Alas.Error.OnePushConfig", default=None)
    return value if isinstance(value, str) else None


def _resolve_config_text(ctx, explicit_instance: str | None) -> tuple[str | None, str | None]:
    """Return ``(OnePushConfig text, instance name)`` for the main instance."""

    if explicit_instance:
        ctx.observer.require_instance(explicit_instance)
        try:
            raw = ctx.observer.raw_config(explicit_instance)
        except ObserverError:
            return None, explicit_instance
        return _extract_one_push(raw), explicit_instance
    records = ctx.observer.list_instances()
    plain = [record for record in records if record.mod is None]
    chosen = None
    for record in plain:
        if record.name == "alas":
            chosen = record
            break
    if chosen is None and plain:
        chosen = plain[0]
    if chosen is None:
        return None, None
    try:
        raw = ctx.observer.raw_config(chosen.name)
    except ObserverError:
        return None, chosen.name
    return _extract_one_push(raw), chosen.name


def _call_handle_notify(config_text: str, title: str, content: str) -> bool:
    original_cwd = os.getcwd()
    old_stdout = sys.stdout
    sys.stdout = sys.stderr
    try:
        try:
            from module.notify import handle_notify  # type: ignore
        finally:
            try:
                if os.path.abspath(os.getcwd()) != os.path.abspath(original_cwd):
                    os.chdir(original_cwd)
            except OSError:
                pass
        return bool(handle_notify(config_text, title=title, content=content))
    finally:
        sys.stdout = old_stdout


@router.post("/notify")
async def notify(request: Request, body: NotifyRequest) -> dict:
    ctx = get_ctx(request)
    title = str(body.title or "")[:200]
    content = str(body.content or "")[:2000]
    if not content.strip():
        raise HTTPException(status_code=400, detail="empty content")

    def _work() -> dict:
        config_text, instance_name = _resolve_config_text(ctx, body.instance)
        if not _onepush_configured(config_text):
            return {
                "ok": True,
                "pushed": False,
                "configured": False,
                "instance": instance_name,
                "version": __version__,
            }
        assert config_text is not None
        pushed = _call_handle_notify(config_text, title, content)
        return {
            "ok": True,
            "pushed": pushed,
            "configured": True,
            "instance": instance_name,
            "version": __version__,
        }

    try:
        return await run_in_threadpool(_work)
    except ObserverError:
        raise
    except Exception as exc:
        raise HTTPException(status_code=503, detail=f"notify backend unavailable: {exc}") from exc
