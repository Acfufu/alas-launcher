"""Unit tests for the bridge watcher tick and loop (app._watcher_tick/_watch_loop)."""

from __future__ import annotations

import asyncio
import importlib
import os
import time

import pytest

from support import build_instance_config, write_json

app_module = importlib.import_module("alas_bridge.app")


def _enabled_daily_cfg():
    return build_instance_config(
        {
            "Alas.Emulator.Serial": "127.0.0.1:5555",
            "Daily.Scheduler.Enable": True,
            "Daily.Scheduler.Command": "Daily",
            "Daily.Scheduler.NextRun": "2020-01-01 00:00:00",
        }
    )


def test_ticks_publishes_status_and_scheduler_for_all_instances(make_bridge):
    harness = make_bridge(
        instances={
            "maa1.maa": {
                "MaaCopilot": {
                    "Scheduler": {"Enable": True, "NextRun": "2020-01-01 00:00:00", "Command": "MaaCopilot"},
                    "MaaCopilot": {"Stage": "1-1"},
                }
            }
        }
    )
    ctx = harness.ctx
    state = app_module._WatcherState()
    app_module._watcher_tick(ctx, state)
    hub = ctx.hub

    for name in ("alas", "maa1"):
        status = hub.latest_status(name)
        assert status is not None
        assert status["instance"] == name
        assert status["alive"] is False
        assert status["state"] == 2
        assert status["running_func"] is None
        assert status["pid"] is None
    assert hub.latest_status("maa1")["mod"] == "maa"
    assert hub.latest_status("alas")["mod"] is None

    maa_schedule = hub.latest_scheduler("maa1")
    assert maa_schedule is not None
    assert maa_schedule["pending"] == [{"command": "MaaCopilot", "next_run": "2020-01-01 00:00:00"}]

    alas_schedule = hub.latest_scheduler("alas")
    assert alas_schedule is not None
    assert alas_schedule["pending"] == []

    assert set(state.last_sched) == {"alas", "maa1"}
    for name in ("alas", "maa1"):
        timestamp, mtime = state.last_sched[name]
        assert isinstance(timestamp, float)
        assert mtime > 0


def test_second_tick_is_quiet_without_changes(make_bridge):
    harness = make_bridge()
    ctx = harness.ctx
    state = app_module._WatcherState()
    app_module._watcher_tick(ctx, state)
    first_max = ctx.hub.max_id
    first_state = dict(state.last_sched)
    assert first_max >= 2

    app_module._watcher_tick(ctx, state)
    assert ctx.hub.max_id == first_max
    assert state.last_sched == first_state


def test_tick_recomputes_when_latest_schedule_has_current(make_bridge):
    harness = make_bridge()
    ctx = harness.ctx
    state = app_module._WatcherState()
    app_module._watcher_tick(ctx, state)
    ctx.hub.publish_scheduler(
        "alas",
        {
            "current": {"command": "Daily", "next_run": "2020-01-01 00:00:00"},
            "pending": [],
            "waiting": [],
        },
    )
    after_manual = ctx.hub.max_id
    assert ctx.hub.latest_scheduler("alas")["current"] == {
        "command": "Daily",
        "next_run": "2020-01-01 00:00:00",
    }

    app_module._watcher_tick(ctx, state)
    assert ctx.hub.max_id == after_manual + 1
    assert ctx.hub.latest_scheduler("alas")["current"] is None


def test_tick_recomputes_when_config_mtime_changes(make_bridge):
    harness = make_bridge()
    ctx = harness.ctx
    state = app_module._WatcherState()
    app_module._watcher_tick(ctx, state)
    assert ctx.hub.latest_scheduler("alas")["pending"] == []

    write_json(harness.root / "config" / "alas.json", _enabled_daily_cfg())
    new_mtime = (harness.root / "config" / "alas.json").stat().st_mtime_ns
    assert new_mtime != state.last_sched["alas"][1]

    app_module._watcher_tick(ctx, state)
    assert ctx.hub.latest_scheduler("alas")["pending"] == [
        {"command": "Daily", "next_run": "2020-01-01 00:00:00"}
    ]
    assert state.last_sched["alas"][1] == new_mtime


def test_tick_recomputes_after_thirty_seconds(make_bridge, monkeypatch):
    harness = make_bridge()
    ctx = harness.ctx
    state = app_module._WatcherState()
    app_module._watcher_tick(ctx, state)
    calls = []
    original = ctx.observer.scheduler_snapshot

    def counting(name: str):
        calls.append(name)
        return original(name)

    monkeypatch.setattr(ctx.observer, "scheduler_snapshot", counting)
    started_at, mtime = state.last_sched["alas"]
    state.last_sched["alas"] = (started_at - 31.0, mtime)
    before = ctx.hub.max_id

    app_module._watcher_tick(ctx, state)
    assert calls == ["alas"]
    assert state.last_sched["alas"][0] > started_at - 31.0
    # Snapshot content is identical -> hub dedupe keeps the event count flat.
    assert ctx.hub.max_id == before


def test_tick_skips_scheduler_recompute_while_instance_alive(make_bridge, fake_engine, monkeypatch):
    harness = make_bridge()
    ctx = harness.ctx
    state = app_module._WatcherState()
    fake_engine.queue_process()
    started = harness.post("/instances/alas/start", json={})
    assert started.status_code == 200
    calls = []
    original = ctx.observer.scheduler_snapshot

    def counting(name: str):
        calls.append(name)
        return original(name)

    monkeypatch.setattr(ctx.observer, "scheduler_snapshot", counting)
    app_module._watcher_tick(ctx, state)
    assert calls == []
    assert state.last_sched == {}
    status = ctx.hub.latest_status("alas")
    assert status["alive"] is True
    assert status["running_func"] == "alas"
    assert status["state"] == 1
    assert ctx.hub.latest_scheduler("alas") is None

    harness.post("/instances/alas/stop", json={})
    calls.clear()
    app_module._watcher_tick(ctx, state)
    assert calls == ["alas"]
    assert ctx.hub.latest_scheduler("alas") is not None
    assert "alas" in state.last_sched


def test_tick_forgets_externally_deleted_instance_and_caches(make_bridge):
    harness = make_bridge()
    ctx = harness.ctx
    hub = ctx.hub
    state = app_module._WatcherState()
    app_module._watcher_tick(ctx, state)
    hub.publish_log("alas", "INFO cached log")
    hub.publish_status("alas", {"state": 2, "alive": False, "running_func": None, "pid": None, "mod": None})
    assert hub.latest_status("alas") is not None
    assert hub.latest_scheduler("alas") is not None
    assert hub.recent_logs("alas") != []

    # Simulate an external deletion (file removed outside the API).
    (harness.root / "config" / "alas.json").unlink()
    app_module._watcher_tick(ctx, state)

    assert hub.is_blocked("alas")
    assert hub.latest_status("alas") is None
    assert hub.latest_scheduler("alas") is None
    assert hub.recent_logs("alas") == []
    assert hub.cached_instances() == set()
    assert "alas" not in state.last_sched
    assert hub.publish_log("alas", "INFO late") is None
    # The stale status/scheduler must not be republished.
    assert hub.latest_status("alas") is None


def test_tick_forgets_external_rename_as_delete_plus_new(make_bridge):
    harness = make_bridge()
    ctx = harness.ctx
    hub = ctx.hub
    state = app_module._WatcherState()
    app_module._watcher_tick(ctx, state)

    old_path = harness.root / "config" / "alas.json"
    new_path = harness.root / "config" / "renamed.json"
    os.rename(old_path, new_path)
    app_module._watcher_tick(ctx, state)

    assert hub.is_blocked("alas")
    assert hub.latest_status("alas") is None
    assert hub.latest_scheduler("alas") is None
    assert hub.latest_status("renamed") is not None
    assert hub.latest_scheduler("renamed") is not None
    assert "alas" not in state.last_sched
    assert "renamed" in state.last_sched
    assert hub.cached_instances() == {"renamed"}


def test_tick_ignores_already_blocked_stale_instance_without_runner(make_bridge, monkeypatch):
    harness = make_bridge()
    ctx = harness.ctx
    state = app_module._WatcherState()
    app_module._watcher_tick(ctx, state)
    (harness.root / "config" / "alas.json").unlink()
    app_module._watcher_tick(ctx, state)
    assert ctx.hub.is_blocked("alas")

    calls = []
    original_forget = ctx.manager.forget

    def counting_forget(name: str) -> None:
        calls.append(name)
        original_forget(name)

    monkeypatch.setattr(ctx.manager, "forget", counting_forget)
    app_module._watcher_tick(ctx, state)
    assert calls == []


def test_tick_forgets_cached_instance_never_seen_before(make_bridge):
    harness = make_bridge()
    ctx = harness.ctx
    hub = ctx.hub
    state = app_module._WatcherState()
    # Seed hub caches with a ghost name that is not on disk.
    hub.publish_log("ghost", "INFO ghost line")
    assert hub.cached_instances() == {"ghost"}
    app_module._watcher_tick(ctx, state)
    assert hub.is_blocked("ghost")
    assert hub.recent_logs("ghost") == []
    # The ghost is purged; the real on-disk instance gets its status cached.
    assert "ghost" not in hub.cached_instances()
    assert hub.cached_instances() == {"alas"}


def test_tick_forgets_externally_deleted_instance_and_stops_runner(make_bridge, fake_engine):
    harness = make_bridge()
    ctx = harness.ctx
    state = app_module._WatcherState()
    proc = fake_engine.queue_process()
    started = harness.post("/instances/alas/start", json={})
    assert started.status_code == 200
    assert proc.is_alive() is True
    (harness.root / "config" / "alas.json").unlink()

    app_module._watcher_tick(ctx, state)
    assert ctx.manager.peek("alas") is None
    assert proc.is_alive() is False
    assert ctx.hub.is_blocked("alas")
    assert "alas" not in state.last_sched


def test_tick_survives_corrupt_config_json(make_bridge):
    harness = make_bridge()
    ctx = harness.ctx
    path = harness.root / "config" / "alas.json"
    path.write_text("{not valid json", encoding="utf-8")
    state = app_module._WatcherState()
    app_module._watcher_tick(ctx, state)  # must not raise
    status = ctx.hub.latest_status("alas")
    assert status is not None
    assert status["alive"] is False
    # The scheduler snapshot failed with ObserverError and stayed empty, but
    # the tick still recorded the attempt timestamp to avoid hot looping.
    assert "alas" in state.last_sched


def test_tick_continues_after_unexpected_snapshot_error(make_bridge, monkeypatch):
    harness = make_bridge(
        instances={
            "second": build_instance_config({"Daily.Scheduler.Enable": True, "Daily.Scheduler.Command": "Daily"})
        }
    )
    ctx = harness.ctx
    state = app_module._WatcherState()
    original = ctx.observer.scheduler_snapshot

    def flaky(name: str):
        if name == "alas":
            raise RuntimeError("boom")
        return original(name)

    monkeypatch.setattr(ctx.observer, "scheduler_snapshot", flaky)
    app_module._watcher_tick(ctx, state)  # must not raise

    assert "alas" in state.last_sched
    second = ctx.hub.latest_scheduler("second")
    assert second is not None
    assert second["pending"][0]["command"] == "Daily"


def test_tick_handles_scheduler_snapshot_observer_error(make_bridge, monkeypatch):
    harness = make_bridge()
    ctx = harness.ctx
    state = app_module._WatcherState()
    from alas_bridge.observer import SchemaNotFound

    def failing(name: str):
        raise SchemaNotFound("schema missing")

    monkeypatch.setattr(ctx.observer, "scheduler_snapshot", failing)
    app_module._watcher_tick(ctx, state)
    assert ctx.hub.latest_scheduler("alas") is None
    assert "alas" in state.last_sched


def test_watch_loop_publishes_and_cancels_cleanly(bridge):
    ctx = bridge.ctx

    async def run():
        task = asyncio.create_task(app_module._watch_loop(ctx), name="test-watcher")
        deadline = time.monotonic() + 3.0
        while time.monotonic() < deadline:
            if ctx.hub.latest_status("alas") is not None and ctx.hub.latest_scheduler("alas") is not None:
                break
            await asyncio.sleep(0.02)
        task.cancel()
        with pytest.raises(asyncio.CancelledError):
            await task
        assert task.done()

    asyncio.run(run())
    assert ctx.hub.latest_status("alas") is not None
    assert ctx.hub.latest_scheduler("alas") is not None


def test_watch_loop_survives_tick_exceptions(bridge, monkeypatch):
    ctx = bridge.ctx
    calls = []

    def flaky_tick(_ctx, _state):
        calls.append(1)
        if len(calls) == 1:
            raise RuntimeError("transient failure")

    monkeypatch.setattr(app_module, "_watcher_tick", flaky_tick)

    async def run():
        task = asyncio.create_task(app_module._watch_loop(ctx))
        deadline = time.monotonic() + 3.0
        while len(calls) < 3 and time.monotonic() < deadline:
            await asyncio.sleep(0.01)
        task.cancel()
        with pytest.raises(asyncio.CancelledError):
            await task

    asyncio.run(run())
    assert len(calls) >= 3


def test_validation_errors_shape_unit():
    from pydantic import BaseModel, ValidationError

    class Model(BaseModel):
        name: str

    try:
        Model(name=123)  # type: ignore[arg-type]
    except ValidationError as exc:
        errors = exc.errors()
        assert errors
    # Exercise the helper via a RequestValidationError wrapper.
    from fastapi.exceptions import RequestValidationError

    request_error = RequestValidationError(
        [
            {
                "loc": ("body", "name"),
                "msg": "Input should be a valid string",
                "type": "string_type",
            }
        ]
    )
    out = app_module._validation_errors(request_error)
    assert out == [
        {
            "loc": ["body", "name"],
            "msg": "Input should be a valid string",
            "type": "string_type",
        }
    ]


def test_invalid_json_body_returns_validation_error_shape(make_bridge):
    harness = make_bridge()
    response = harness.post(
        "/instances",
        content=b"{not json",
        headers={"Content-Type": "application/json"},
    )
    assert response.status_code == 400
    payload = response.json()
    assert payload["detail"] == "Invalid request"
    assert payload["errors"]
    assert set(payload["errors"][0]) == {"loc", "msg", "type"}
    assert all(isinstance(part, str) for part in payload["errors"][0]["loc"])
