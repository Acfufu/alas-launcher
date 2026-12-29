"""Server-Sent Events stream (status / scheduler / log / heartbeat)."""

from __future__ import annotations

import asyncio

from fastapi import APIRouter, HTTPException, Request
from fastapi.responses import StreamingResponse

from ..eventbus import encode_heartbeat
from . import get_ctx

router = APIRouter(tags=["events"])


def _parse_cursor(raw: str | None) -> int | None:
    if raw is None:
        return None
    text = raw.strip()
    if text == "":
        return None
    try:
        value = int(text)
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=f"Invalid SSE cursor: {raw!r}") from exc
    if value < 0:
        raise HTTPException(status_code=400, detail=f"Invalid SSE cursor: {raw!r}")
    return value


@router.get("/events")
async def events(request: Request, cursor: str | None = None) -> StreamingResponse:
    ctx = get_ctx(request)
    # Reconnect cursor precedence: Last-Event-ID header, then ?cursor=
    header_cursor = request.headers.get("last-event-id")
    resume = _parse_cursor(header_cursor if header_cursor is not None else cursor)
    heartbeat = max(float(ctx.settings.heartbeat_seconds), 0.05)
    bridge_pid = ctx.bridge_pid

    # Subscribe before the response starts so errors surface as HTTP errors
    # and no event can slip between snapshot generation and subscription.
    sub, frames = ctx.hub.subscribe(resume, snapshot=ctx.build_event_snapshot)

    async def stream():
        try:
            if not frames:
                # Flush headers immediately when there is nothing cached.
                yield encode_heartbeat(bridge_pid)
            for frame in frames:
                yield frame.to_sse()
            while True:
                try:
                    event = await asyncio.wait_for(sub.queue.get(), timeout=heartbeat)
                except TimeoutError:
                    yield encode_heartbeat(bridge_pid)
                    continue
                yield event.to_sse()
                if sub.dropped:
                    # Slow consumer: force a reconnect so the ring replays.
                    break
        finally:
            ctx.hub.unsubscribe(sub)

    return StreamingResponse(
        stream(),
        media_type="text/event-stream",
        headers={
            "Cache-Control": "no-cache",
            "X-Accel-Buffering": "no",
        },
    )
