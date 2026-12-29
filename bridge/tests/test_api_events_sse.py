"""Wire-level SSE tests against a live bridge on an ephemeral port.

Covers incremental cursors, Last-Event-ID reconnect, snapshot resync,
event types (status/scheduler/log/heartbeat) and the M4 purge on delete.
"""

from __future__ import annotations

import os

from support import TOKEN, SseFrame, SseStream, raw_http


def _drain_until_heartbeat(stream: SseStream) -> tuple[list[SseFrame], SseFrame]:
    """Read frames until the first heartbeat (marks end of snapshot/replay)."""

    events: list[SseFrame] = []
    for _ in range(1000):
        frame = stream.read_frame()
        if frame.event == "heartbeat":
            return events, frame
        events.append(frame)
    raise AssertionError("no heartbeat received")


def _read_events(stream: SseStream, count: int) -> list[SseFrame]:
    events: list[SseFrame] = []
    for _ in range(count * 20):
        frame = stream.read_frame()
        if frame.event == "heartbeat":
            continue
        events.append(frame)
        if len(events) == count:
            return events
    raise AssertionError(f"expected {count} events, got {len(events)}")


# ---------------------------------------------------------------------------
# Snapshot + heartbeat
# ---------------------------------------------------------------------------


def test_sse_headers_and_fresh_snapshot_with_heartbeat(make_live):
    live = make_live()
    hub = live.ctx.hub
    hub.publish_log("alas", "INFO cached line")
    assert hub.max_id == 1

    with SseStream(live.port) as stream:
        assert stream.status == 200
        headers = {key.lower(): value for key, value in stream.resp.getheaders()}
        assert headers["content-type"].startswith("text/event-stream")
        assert headers["cache-control"] == "no-cache"
        assert headers["x-accel-buffering"] == "no"

        events, heartbeat = _drain_until_heartbeat(stream)

    types = [frame.event for frame in events]
    assert types == ["status", "scheduler", "log"]
    assert all(frame.id == 1 for frame in events)

    status = events[0].data
    assert status["instance"] == "alas"
    assert status["state"] == 2
    assert status["alive"] is False
    assert status["running_func"] is None
    assert status["pid"] is None
    assert status["mod"] is None

    scheduler = events[1].data
    assert scheduler["instance"] == "alas"
    assert scheduler["current"] is None
    assert scheduler["pending"] == []
    assert scheduler["waiting"] == []

    log = events[2].data
    assert log["instance"] == "alas"
    assert log["seq"] == 1
    assert log["ansi"] == "INFO cached line"
    assert log["level"] == "INFO"
    assert log["error_dir"] is None
    assert isinstance(log["ts"], str)

    # Heartbeat frames carry no id (they must not move Last-Event-ID) and the
    # bridge pid/ts/iso payload.
    assert heartbeat.id is None
    assert heartbeat.data["bridge_pid"] == os.getpid()
    assert isinstance(heartbeat.data["ts"], float)
    assert isinstance(heartbeat.data["iso"], str)


def test_sse_heartbeat_only_when_no_instances(make_live):
    live = make_live(with_instance=False)
    with SseStream(live.port) as stream:
        assert stream.status == 200
        events, heartbeat = _drain_until_heartbeat(stream)
    assert events == []
    assert heartbeat.event == "heartbeat"
    assert heartbeat.id is None
    assert heartbeat.data["bridge_pid"] == os.getpid()


# ---------------------------------------------------------------------------
# Live incremental events + cursor reconnect
# ---------------------------------------------------------------------------


def test_sse_live_events_four_types_and_cursor_resume(make_live):
    live = make_live()
    hub = live.ctx.hub

    stream1 = SseStream(live.port)
    assert stream1.status == 200
    snapshot, hb = _drain_until_heartbeat(stream1)
    assert [frame.event for frame in snapshot] == ["status", "scheduler"]
    assert all(frame.id == 0 for frame in snapshot)
    assert hb.id is None

    # Publish live events while subscribed.
    hub.publish_log("alas", "INFO live-a")
    hub.publish_scheduler("alas", {"current": None, "pending": [{"command": "Daily"}], "waiting": []})
    hub.publish_status("alas", {"state": 1, "alive": True, "running_func": "alas", "pid": 4242, "mod": None})
    hub.publish_log("alas", "WARNING live-b")

    live_frames = _read_events(stream1, 4)
    stream1.close()

    assert [frame.id for frame in live_frames] == [1, 2, 3, 4]
    assert [frame.event for frame in live_frames] == ["log", "scheduler", "status", "log"]
    assert live_frames[0].data["ansi"] == "INFO live-a"
    assert live_frames[0].data["seq"] == 1
    assert live_frames[0].data["level"] == "INFO"
    assert live_frames[1].data["pending"] == [{"command": "Daily"}]
    assert live_frames[2].data["alive"] is True
    assert live_frames[2].data["running_func"] == "alas"
    assert live_frames[2].data["pid"] == 4242
    assert live_frames[3].data["level"] == "WARNING"
    assert live_frames[3].data["seq"] == 2

    # Reconnect with Last-Event-ID=2: no duplicate id 2, no loss of 3/4.
    with SseStream(live.port, headers={"Last-Event-ID": "2"}) as resumed:
        events, hb = _drain_until_heartbeat(resumed)
    assert [frame.id for frame in events] == [3, 4]
    assert [frame.event for frame in events] == ["status", "log"]
    assert hb.id is None

    # Reconnect with cursor query param=1: replay 2, 3, 4.
    with SseStream(live.port, path="/api/v1/events?cursor=1") as resumed_query:
        events, _ = _drain_until_heartbeat(resumed_query)
    assert [frame.id for frame in events] == [2, 3, 4]
    assert [frame.event for frame in events] == ["scheduler", "status", "log"]

    # Last-Event-ID wins over cursor query param.
    with SseStream(
        live.port,
        path="/api/v1/events?cursor=0",
        headers={"Last-Event-ID": "3"},
    ) as resumed_header:
        events, _ = _drain_until_heartbeat(resumed_header)
    assert [frame.id for frame in events] == [4]

    # Cursor at max id: no replay, just heartbeat.
    with SseStream(live.port, path="/api/v1/events?cursor=4") as at_head:
        events, hb = _drain_until_heartbeat(at_head)
    assert events == []
    assert hb.event == "heartbeat"


def test_sse_scheduler_event_carries_object_current(make_live):
    live = make_live()
    hub = live.ctx.hub
    first = {
        "current": {"command": "Commission", "next_run": "2026-12-28 04:04:25"},
        "pending": [{"command": "Reward", "next_run": "2026-12-28 03:00:00"}],
        "waiting": [{"command": "Dorm", "next_run": "2026-12-28 06:21:21"}],
    }
    hub.publish_scheduler("alas", first)

    # Fresh connection snapshot carries the cached live scheduler object.
    with SseStream(live.port) as stream:
        events, _ = _drain_until_heartbeat(stream)
        scheduler_frames = [frame for frame in events if frame.event == "scheduler"]
        assert len(scheduler_frames) == 1
        assert scheduler_frames[0].data["current"] == first["current"]
        assert scheduler_frames[0].data["pending"] == first["pending"]
        assert scheduler_frames[0].data["waiting"] == first["waiting"]

        # Live update keeps object shape for current.
        second = {
            "current": {"command": "Dorm", "next_run": "2026-12-28 06:21:21"},
            "pending": [],
            "waiting": [],
        }
        hub.publish_scheduler("alas", second)
        live_frames = _read_events(stream, 1)
    assert live_frames[0].event == "scheduler"
    assert live_frames[0].data["current"] == second["current"]


# ---------------------------------------------------------------------------
# Invalid / ahead cursors and ring overflow resync
# ---------------------------------------------------------------------------


def test_sse_invalid_cursor_returns_400(make_live):
    live = make_live()
    with SseStream(live.port, path="/api/v1/events?cursor=nope") as bad:
        assert bad.status == 400
        assert bad.error_payload == {"detail": "Invalid SSE cursor: 'nope'"}

    with SseStream(live.port, headers={"Last-Event-ID": "abc"}) as bad_header:
        assert bad_header.status == 400
        assert bad_header.error_payload == {"detail": "Invalid SSE cursor: 'abc'"}

    with SseStream(live.port, path="/api/v1/events?cursor=-1") as negative:
        assert negative.status == 400
        assert negative.error_payload == {"detail": "Invalid SSE cursor: '-1'"}
    # Invalid cursor beats valid query param when Last-Event-ID header is bad.
    with SseStream(live.port, path="/api/v1/events?cursor=0", headers={"Last-Event-ID": "x"}) as bad_precedence:
        assert bad_precedence.status == 400


def test_sse_ahead_cursor_resyncs_full_snapshot(make_live):
    live = make_live()
    hub = live.ctx.hub
    hub.publish_log("alas", "INFO one")
    hub.publish_log("alas", "INFO two")
    assert hub.max_id == 2

    with SseStream(live.port, path="/api/v1/events?cursor=999") as stream:
        assert stream.status == 200
        events, hb = _drain_until_heartbeat(stream)

    assert [frame.event for frame in events] == ["status", "scheduler", "log", "log"]
    assert all(frame.id == 2 for frame in events)
    assert [frame.data.get("seq") for frame in events[-2:]] == [1, 2]
    assert hb.id is None


def test_sse_ring_overflow_resyncs_snapshot(make_live):
    live = make_live(event_ring=2, root_name="overflow-runtime")
    hub = live.ctx.hub
    for i in range(5):
        hub.publish_log("alas", f"INFO line {i}")
    assert hub.max_id == 5

    # Ring holds only ids 4,5; cursor 1 is too old -> full snapshot tagged 5.
    with SseStream(live.port, path="/api/v1/events?cursor=1") as overflow:
        events, hb = _drain_until_heartbeat(overflow)

    assert all(frame.id == 5 for frame in events)
    assert [frame.event for frame in events[:2]] == ["status", "scheduler"]
    log_frames = [frame for frame in events if frame.event == "log"]
    assert [frame.data["seq"] for frame in log_frames] == [1, 2, 3, 4, 5]
    assert hb.id is None

    # Cursor inside the surviving ring window replays without duplicates.
    with SseStream(live.port, path="/api/v1/events?cursor=3") as replay:
        events, _ = _drain_until_heartbeat(replay)
    assert [frame.id for frame in events] == [4, 5]
    assert [frame.event for frame in events] == ["log", "log"]


def test_sse_cursor_replay_does_not_duplicate_after_new_events(make_live):
    live = make_live()
    hub = live.ctx.hub
    hub.publish_log("alas", "INFO 1")
    hub.publish_log("alas", "INFO 2")

    with SseStream(live.port, path="/api/v1/events?cursor=1") as stream:
        first, _ = _drain_until_heartbeat(stream)
        assert [frame.id for frame in first] == [2]
        hub.publish_log("alas", "INFO 3")
        live_frames = _read_events(stream, 1)
        assert [frame.id for frame in live_frames] == [3]
        assert live_frames[0].data["seq"] == 3

    with SseStream(live.port, headers={"Last-Event-ID": "3"}) as resumed:
        events, _ = _drain_until_heartbeat(resumed)
    assert events == []


# ---------------------------------------------------------------------------
# M4: delete purges SSE state and blocks late events
# ---------------------------------------------------------------------------


def test_sse_delete_instance_purges_state_and_blocks_late_events(make_live):
    live = make_live()
    hub = live.ctx.hub
    hub.publish_log("alas", "INFO before delete")
    hub.publish_status("alas", {"state": 2, "alive": False, "running_func": None, "pid": None, "mod": None})
    assert hub.max_id == 2

    status, _headers, body = raw_http(
        live.port,
        "DELETE",
        "/api/v1/instances/alas",
        headers={"Authorization": f"Bearer {TOKEN}"},
    )
    assert status == 200
    assert body

    assert hub.is_blocked("alas")
    assert hub.latest_status("alas") is None
    assert hub.latest_scheduler("alas") is None
    assert hub.recent_logs("alas") == []
    # Late publishes for the deleted name are dropped (no new ids allocated).
    assert hub.publish_log("alas", "INFO late") is None
    assert hub.publish_status("alas", {"state": 2, "alive": False}) is None
    assert hub.max_id == 2

    # A fresh connection sees no trace of the deleted instance.
    with SseStream(live.port) as stream:
        events, hb = _drain_until_heartbeat(stream)
    assert events == []
    assert hb.event == "heartbeat"

    # An old cursor replays only surviving events (none for alas); the ring
    # was purged so cursor 1 resyncs through the empty snapshot.
    with SseStream(live.port, path="/api/v1/events?cursor=1") as old:
        events, _ = _drain_until_heartbeat(old)
    assert events == []
