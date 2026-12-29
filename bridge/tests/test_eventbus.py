"""Unit tests for alas_bridge.eventbus."""

from __future__ import annotations

import asyncio
import json

import pytest

from alas_bridge.ansi import strip_ansi
from alas_bridge.eventbus import (
    EVENT_TYPES,
    Event,
    EventHub,
    encode_heartbeat,
    encode_sse,
)


def _parse_sse(text: str) -> dict[str, object]:
    fields: dict[str, object] = {}
    data_lines: list[str] = []
    for line in text.splitlines():
        if line.startswith("data:"):
            data_lines.append(line[len("data:") :].lstrip() if line[len("data:") :].startswith(" ") else line[5:])
        elif ":" in line:
            key, _, value = line.partition(":")
            fields[key] = value.lstrip(" ") if value.startswith(" ") else value
    fields["data"] = json.loads("\n".join(data_lines)) if data_lines else None
    return fields


def test_event_types_constant():
    assert EVENT_TYPES == ("status", "scheduler", "log", "heartbeat")


def test_encode_sse_with_id_and_json():
    text = encode_sse(7, "status", {"instance": "alas", "alive": True, "note": "中文"})
    assert text.startswith("id: 7\n")
    assert "event: status\n" in text
    assert text.endswith("\n\n")
    parsed = _parse_sse(text)
    assert parsed["id"] == "7"
    assert parsed["event"] == "status"
    assert parsed["data"] == {"instance": "alas", "alive": True, "note": "中文"}


def test_encode_sse_without_id_omits_id_line():
    text = encode_sse(None, "heartbeat", {"ts": 1})
    assert "id:" not in text
    parsed = _parse_sse(text)
    assert parsed["event"] == "heartbeat"
    assert parsed["data"] == {"ts": 1}


def test_encode_heartbeat_has_no_id_and_expected_fields():
    text = encode_heartbeat(bridge_pid=1234, ts=1700000000.5)
    assert "id:" not in text
    assert "event: heartbeat" in text
    parsed = _parse_sse(text)
    data = parsed["data"]
    assert isinstance(data, dict)
    assert data["bridge_pid"] == 1234
    assert data["ts"] == 1700000000.5
    assert "iso" in data and isinstance(data["iso"], str)


def test_encode_heartbeat_defaults():
    text = encode_heartbeat()
    assert "id:" not in text
    data = _parse_sse(text)["data"]
    assert isinstance(data, dict)
    assert "ts" in data and "iso" in data
    assert "bridge_pid" in data


def test_event_to_sse_matches_encode_sse():
    event = Event(id=3, type="log", data={"text": "hi"})
    assert event.to_sse() == encode_sse(3, "log", {"text": "hi"})


def test_publish_assigns_monotonic_ids():
    hub = EventHub()
    e1 = hub.publish_status("alas", {"alive": False})
    e2 = hub.publish_scheduler("alas", {"pending": []})
    e3 = hub.publish_log("alas", "INFO hello")
    assert e1 is not None and e2 is not None and e3 is not None
    assert [e1.id, e2.id, e3.id] == [1, 2, 3]
    assert (e1.type, e2.type, e3.type) == ("status", "scheduler", "log")
    assert hub.max_id == 3


def test_publish_status_dedupes_identical_payload():
    hub = EventHub()
    first = hub.publish_status("alas", {"alive": False, "state": 2})
    second = hub.publish_status("alas", {"alive": False, "state": 2})
    changed = hub.publish_status("alas", {"alive": True, "state": 1})
    assert first is not None
    assert second is None
    assert changed is not None
    assert changed.id == first.id + 1
    assert hub.latest_status("alas") == {"instance": "alas", "alive": True, "state": 1}


def test_publish_scheduler_dedupes_and_drops_when_blocked():
    hub = EventHub()
    snap = {"pending": ["Daily"], "waiting": [], "current": None}
    first = hub.publish_scheduler("alas", snap)
    assert first is not None
    assert hub.publish_scheduler("alas", dict(snap)) is None
    latest = hub.latest_scheduler("alas")
    assert latest is not None
    assert latest["pending"] == ["Daily"]

    hub.forget_instance("alas")
    assert hub.is_blocked("alas")
    assert hub.publish_scheduler("alas", {"pending": ["Event"], "waiting": [], "current": None}) is None
    assert hub.publish_status("alas", {"alive": True}) is None
    assert hub.publish_log("alas", "INFO after forget") is None
    # Cached scheduler was cleared on forget.
    assert hub.latest_scheduler("alas") is None

    hub.unblock_instance("alas")
    assert not hub.is_blocked("alas")
    assert hub.publish_scheduler("alas", {"pending": ["Event"], "waiting": [], "current": None}) is not None


def test_publish_log_parses_metadata_and_caches_with_seq():
    hub = EventHub(log_cache=3)
    raw = "\x1b[31mERROR\x1b[0m screenshot at log/error/1700000000"
    event = hub.publish_log("alas", raw, ts="2026-01-01T00:00:00Z")
    assert event is not None
    data = event.data
    assert data["instance"] == "alas"
    assert data["seq"] == 1
    assert data["level"] == "ERROR"
    assert data["error_dir"] == "log/error/1700000000"
    assert data["ts"] == "2026-01-01T00:00:00Z"
    assert data["ansi"] == raw
    assert "\x1b[" in data["ansi"]
    assert strip_ansi(data["ansi"]) == "ERROR screenshot at log/error/1700000000"

    for i in range(2, 6):
        hub.publish_log("alas", f"INFO line {i}")
    logs = hub.recent_logs("alas")
    assert len(logs) == 3
    assert [entry["seq"] for entry in logs] == [3, 4, 5]
    assert hub.log_count("alas") == 3
    assert all(strip_ansi(entry["ansi"]) == f"INFO line {i}" for entry, i in zip(logs, [3, 4, 5], strict=True))


def test_log_seq_per_instance():
    hub = EventHub()
    hub.publish_log("a", "INFO a1")
    hub.publish_log("b", "INFO b1")
    second = hub.publish_log("a", "INFO a2")
    assert second is not None
    assert second.data["seq"] == 2


def test_ring_is_bounded_to_event_ring():
    hub = EventHub(log_cache=10, event_ring=3)
    events = [hub.publish_log("alas", f"INFO {i}") for i in range(5)]
    assert all(e is not None for e in events)
    assert [e.id for e in events if e is not None] == [1, 2, 3, 4, 5]
    assert hub.max_id == 5


def test_forget_instance_clears_caches_and_ring_and_blocks_late_frames():
    hub = EventHub()
    hub.publish_status("alas", {"alive": True})
    hub.publish_scheduler("alas", {"pending": [], "waiting": [], "current": None})
    hub.publish_log("alas", "INFO one")
    hub.publish_log("other", "INFO keep")
    hub.publish_status("other", {"alive": False})

    hub.forget_instance("alas")
    assert hub.is_blocked("alas")
    assert hub.latest_status("alas") is None
    assert hub.latest_scheduler("alas") is None
    assert hub.recent_logs("alas") == []
    assert hub.cached_instances() == {"other"}
    # Late frames from the vanished instance are dropped.
    assert hub.publish_log("alas", "INFO late") is None
    assert hub.publish_status("alas", {"alive": False}) is None
    assert hub.recent_logs("alas") == []


def test_forget_instance_removes_ring_events_for_instance(monkeypatch):
    hub = EventHub()
    hub.publish_log("alas", "INFO one")
    hub.publish_log("other", "INFO two")
    hub.forget_instance("alas")

    async def collect():
        sub, frames = hub.subscribe(None, snapshot=[])
        hub.unsubscribe(sub)
        return frames

    frames = asyncio.run(collect())
    assert frames == []


def test_subscribe_fresh_returns_snapshot_tagged_with_max_id():
    hub = EventHub()
    hub.publish_status("alas", {"alive": False})
    hub.publish_log("alas", "INFO welcome")
    hub.publish_status("other", {"alive": True})

    async def run():
        sub, frames = hub.subscribe(None)
        hub.unsubscribe(sub)
        return frames

    frames = asyncio.run(run())
    assert hub.max_id == 3
    assert all(frame.id == 3 for frame in frames)
    types = [frame.type for frame in frames]
    assert "status" in types and "log" in types
    assert {"instance": "alas", "alive": False} in [frame.data for frame in frames]


def test_subscribe_custom_snapshot_callable():
    hub = EventHub()
    hub.publish_log("alas", "INFO seed")
    calls = []

    def build():
        calls.append(True)
        return [("scheduler", {"instance": "alas", "pending": []})]

    async def run():
        sub, frames = hub.subscribe(None, snapshot=build)
        hub.unsubscribe(sub)
        return frames

    frames = asyncio.run(run())
    assert calls == [True]
    assert len(frames) == 1
    assert frames[0].type == "scheduler"
    assert frames[0].id == hub.max_id


def test_subscribe_cursor_replays_without_duplicates_or_loss():
    hub = EventHub()
    hub.publish_log("alas", "INFO 1")
    hub.publish_log("alas", "INFO 2")
    hub.publish_log("alas", "INFO 3")

    async def run():
        sub, frames = hub.subscribe(1, snapshot=[])
        hub.unsubscribe(sub)
        return frames

    frames = asyncio.run(run())
    assert [frame.id for frame in frames] == [2, 3]


def test_subscribe_cursor_at_max_replays_nothing():
    hub = EventHub()
    hub.publish_log("alas", "INFO 1")

    async def run():
        sub, frames = hub.subscribe(1, snapshot=[])
        hub.unsubscribe(sub)
        return frames

    assert asyncio.run(run()) == []


def test_subscribe_cursor_before_oldest_resyncs_with_snapshot():
    hub = EventHub(event_ring=2)
    for i in range(4):
        hub.publish_log("alas", f"INFO {i}")
    # Ring now holds ids 3 and 4; cursor 1 is too old to replay.

    async def run():
        sub, frames = hub.subscribe(1, snapshot=[("status", {"instance": "alas", "alive": False})])
        hub.unsubscribe(sub)
        return frames

    frames = asyncio.run(run())
    assert len(frames) == 1
    assert frames[0].type == "status"
    assert frames[0].id == 4


def test_subscribe_cursor_just_before_oldest_replays_available_events():
    hub = EventHub(event_ring=2)
    for i in range(4):
        hub.publish_log("alas", f"INFO {i}")
    # oldest id is 3; cursor 2 can be served (events 3, 4 follow).

    async def run():
        sub, frames = hub.subscribe(2, snapshot=[])
        hub.unsubscribe(sub)
        return frames

    frames = asyncio.run(run())
    assert [frame.id for frame in frames] == [3, 4]


@pytest.mark.parametrize("cursor", [-1, 999])
def test_subscribe_invalid_or_ahead_cursor_resyncs(cursor):
    hub = EventHub()
    hub.publish_log("alas", "INFO 1")

    async def run():
        sub, frames = hub.subscribe(cursor, snapshot=[("status", {"instance": "alas"})])
        hub.unsubscribe(sub)
        return frames

    frames = asyncio.run(run())
    assert [frame.type for frame in frames] == ["status"]
    assert frames[0].id == hub.max_id


def test_subscribe_live_delivery_and_unsubscribe():
    hub = EventHub()

    async def run():
        sub, frames = hub.subscribe(0, snapshot=[])
        assert frames == []
        assert hub.subscriber_count() == 1
        event = hub.publish_log("alas", "INFO live")
        assert event is not None
        delivered = await asyncio.wait_for(sub.queue.get(), timeout=1.0)
        hub.publish_log("alas", "INFO live 2")
        await asyncio.wait_for(sub.queue.get(), timeout=1.0)
        hub.unsubscribe(sub)
        assert hub.subscriber_count() == 0
        return delivered

    delivered = asyncio.run(run())
    assert delivered.id == 1
    assert strip_ansi(delivered.data["ansi"]) == "INFO live"


def test_slow_subscriber_is_flagged_dropped(monkeypatch):
    import alas_bridge.eventbus as eventbus

    monkeypatch.setattr(eventbus, "_SUBSCRIBER_QUEUE_MAX", 2)
    hub = EventHub()

    async def run():
        sub, _ = hub.subscribe(0, snapshot=[])
        for i in range(5):
            hub.publish_log("alas", f"INFO {i}")
        # Let call_soon_threadsafe callbacks run.
        await asyncio.sleep(0)
        dropped = sub.dropped
        hub.unsubscribe(sub)
        return dropped

    assert asyncio.run(run()) is True


def test_subscribe_requires_running_loop():
    hub = EventHub()
    with pytest.raises(RuntimeError):
        hub.subscribe(None)
