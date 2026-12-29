"""API tests for scheduler snapshot and start/stop control (audit H1/H2/H4/M9)."""

from __future__ import annotations

import os
import signal
import time

import pytest

from support import build_instance_config


def _proc(fake_engine, pid: int):
    return next(proc for proc in fake_engine.processes if proc.pid == pid)


def _enabled_schedule_config():
    return build_instance_config(
        {
            "Daily.Scheduler.Enable": True,
            "Daily.Scheduler.Command": "Daily",
            "Daily.Scheduler.NextRun": "2020-01-01 00:00:00",
            "Event.Scheduler.Enable": True,
            "Event.Scheduler.Command": "Event",
            "Event.Scheduler.NextRun": "2099-01-01 00:00:00",
        }
    )


# ---------------------------------------------------------------------------
# GET /instances/{name}/scheduler
# ---------------------------------------------------------------------------


def test_scheduler_snapshot_shape(make_bridge):
    harness = make_bridge(with_instance=False, instances={"alas": _enabled_schedule_config()})
    response = harness.get("/instances/alas/scheduler")
    assert response.status_code == 200
    payload = response.json()
    assert set(payload) == {
        "name",
        "mod",
        "alive",
        "state",
        "running_func",
        "pid",
        "current",
        "pending",
        "waiting",
    }
    assert payload["name"] == "alas"
    assert payload["mod"] is None
    assert payload["alive"] is False
    assert payload["state"] == 2
    assert payload["running_func"] is None
    assert payload["pid"] is None
    assert payload["current"] is None
    assert payload["pending"] == [{"command": "Daily", "next_run": "2020-01-01 00:00:00"}]
    assert payload["waiting"] == [{"command": "Event", "next_run": "2099-01-01 00:00:00"}]


def test_scheduler_snapshot_is_read_only_on_disk(make_bridge):
    harness = make_bridge(with_instance=False, instances={"alas": _enabled_schedule_config()})
    path = harness.root / "config" / "alas.json"
    before = path.read_bytes()
    before_entries = sorted(p.name for p in (harness.root / "config").iterdir())
    for _ in range(2):
        response = harness.get("/instances/alas/scheduler")
        assert response.status_code == 200
    assert path.read_bytes() == before
    assert sorted(p.name for p in (harness.root / "config").iterdir()) == before_entries


def test_scheduler_snapshot_h4_disabled_excluded_and_past_preserved(make_bridge):
    cfg = build_instance_config(
        {
            # Disabled task must never show up (H4: no config_override force-enable).
            "Daily.Scheduler.Enable": False,
            "Daily.Scheduler.NextRun": "2020-01-01 00:00:00",
            # Stale NextRun far in the past is reported verbatim, not clamped.
            "Event.Scheduler.Enable": True,
            "Event.Scheduler.Command": "Event",
            "Event.Scheduler.NextRun": "2001-02-03 04:05:06",
            # TaskHoardingDuration pushes Main into waiting.
            "Alas.Optimization.TaskHoardingDuration": 0,
            "Main.Scheduler.Enable": True,
            "Main.Scheduler.Command": "Main",
            "Main.Scheduler.NextRun": "2099-12-31 23:59:59",
        }
    )
    harness = make_bridge(with_instance=False, instances={"alas": cfg})
    payload = harness.get("/instances/alas/scheduler").json()
    commands_pending = [item["command"] for item in payload["pending"]]
    commands_waiting = [item["command"] for item in payload["waiting"]]
    assert commands_pending == ["Event"]
    assert payload["pending"][0]["next_run"] == "2001-02-03 04:05:06"
    assert commands_waiting == ["Main"]
    assert "Daily" not in commands_pending + commands_waiting


def test_scheduler_snapshot_hoarding_moves_recent_task_to_waiting(make_bridge):
    from datetime import datetime, timedelta

    recent = (datetime.now() - timedelta(minutes=5)).strftime("%Y-%m-%d %H:%M:%S")
    hoarded_cfg = build_instance_config(
        {
            "Alas.Optimization.TaskHoardingDuration": 30,
            "Daily.Scheduler.Enable": True,
            "Daily.Scheduler.Command": "Daily",
            "Daily.Scheduler.NextRun": recent,
        }
    )
    normal_cfg = build_instance_config(
        {
            "Alas.Optimization.TaskHoardingDuration": 0,
            "Daily.Scheduler.Enable": True,
            "Daily.Scheduler.Command": "Daily",
            "Daily.Scheduler.NextRun": recent,
        }
    )
    hoarded = make_bridge(with_instance=False, instances={"alas": hoarded_cfg}, root_name="hoarded")
    normal = make_bridge(with_instance=False, instances={"alas": normal_cfg}, root_name="normal")
    hoarded_payload = hoarded.get("/instances/alas/scheduler").json()
    normal_payload = normal.get("/instances/alas/scheduler").json()
    assert normal_payload["pending"] == [{"command": "Daily", "next_run": recent}]
    assert normal_payload["waiting"] == []
    assert hoarded_payload["pending"] == []
    assert hoarded_payload["waiting"] == [{"command": "Daily", "next_run": recent}]


def test_scheduler_snapshot_mod_instance(make_bridge):
    mod_cfg = {
        "MaaCopilot": {
            "Scheduler": {
                "Enable": True,
                "NextRun": "2020-01-01 00:00:00",
                "Command": "MaaCopilot",
            },
            "MaaCopilot": {"Stage": "1-1"},
        }
    }
    harness = make_bridge(instances={"maa1.maa": mod_cfg})
    payload = harness.get("/instances/maa1/scheduler").json()
    assert payload["name"] == "maa1"
    assert payload["mod"] == "maa"
    assert payload["pending"] == [{"command": "MaaCopilot", "next_run": "2020-01-01 00:00:00"}]
    assert payload["waiting"] == []


def test_scheduler_snapshot_missing_instance_404(make_bridge):
    harness = make_bridge()
    response = harness.get("/instances/ghost/scheduler")
    assert response.status_code == 404


def test_scheduler_reflects_patch_after_valid_update(make_bridge):
    harness = make_bridge()
    patch = harness.patch(
        "/instances/alas/config",
        json={
            "value": {
                "Daily.Scheduler.Enable": True,
                "Daily.Scheduler.NextRun": "2020-01-01 00:00:00",
            }
        },
    )
    assert patch.status_code == 200
    assert set(patch.json()["valid"]) == {
        "Daily.Scheduler.Enable",
        "Daily.Scheduler.NextRun",
    }
    assert patch.json()["invalid"] == []
    payload = harness.get("/instances/alas/scheduler").json()
    assert payload["pending"] == [{"command": "Daily", "next_run": "2020-01-01 00:00:00"}]


def test_scheduler_snapshot_prefers_live_hub_while_alive(make_bridge, fake_engine):
    harness = make_bridge(with_instance=False, instances={"alas": _enabled_schedule_config()})
    fake_engine.queue_process()
    started = harness.post("/instances/alas/start", json={})
    assert started.status_code == 200
    live = {
        "current": {"command": "Commission", "next_run": "2026-12-28 04:04:25"},
        "pending": [{"command": "Reward", "next_run": "2026-12-28 03:00:00"}],
        "waiting": [{"command": "Dorm", "next_run": "2026-12-28 06:21:21"}],
    }
    harness.ctx.hub.publish_scheduler("alas", live)
    payload = harness.get("/instances/alas/scheduler").json()
    assert payload["alive"] is True
    assert payload["current"] == live["current"]
    assert payload["pending"] == live["pending"]
    assert payload["waiting"] == live["waiting"]


def test_scheduler_snapshot_alive_without_hub_falls_back_to_disk(make_bridge, fake_engine):
    harness = make_bridge(with_instance=False, instances={"alas": _enabled_schedule_config()})
    fake_engine.queue_process()
    assert harness.post("/instances/alas/start", json={}).status_code == 200
    assert harness.ctx.hub.latest_scheduler("alas") is None
    payload = harness.get("/instances/alas/scheduler").json()
    assert payload["alive"] is True
    assert payload["current"] is None
    assert payload["pending"] == [{"command": "Daily", "next_run": "2020-01-01 00:00:00"}]
    assert payload["waiting"] == [{"command": "Event", "next_run": "2099-01-01 00:00:00"}]


def test_scheduler_snapshot_dead_ignores_stale_hub_current(make_bridge):
    harness = make_bridge(with_instance=False, instances={"alas": _enabled_schedule_config()})
    harness.ctx.hub.publish_scheduler(
        "alas",
        {
            "current": {"command": "Commission", "next_run": "2026-12-28 04:04:25"},
            "pending": [{"command": "Reward", "next_run": "2026-12-28 03:00:00"}],
            "waiting": [],
        },
    )
    payload = harness.get("/instances/alas/scheduler").json()
    assert payload["alive"] is False
    assert payload["current"] is None
    assert payload["pending"] == [{"command": "Daily", "next_run": "2020-01-01 00:00:00"}]
    assert payload["waiting"] == [{"command": "Event", "next_run": "2099-01-01 00:00:00"}]


# ---------------------------------------------------------------------------
# POST /instances/{name}/start (audit H1)
# ---------------------------------------------------------------------------


def test_start_default_starts_main_loop_with_fake_engine(make_bridge, fake_engine):
    harness = make_bridge()
    proc = fake_engine.queue_process()
    response = harness.post("/instances/alas/start", json={})
    assert response.status_code == 200
    payload = response.json()
    assert payload == {
        "ok": True,
        "name": "alas",
        "pid": proc.pid,
        "running_func": "alas",
        "alive": True,
        "state": 1,
    }
    assert proc.started is True
    assert proc.is_alive() is True
    assert proc.name == "alas-engine-alas"
    assert proc.daemon is False
    # Child args: (config_name, func, log_queue, scheduler_queue, parent_pid)
    assert len(proc.args) == 5
    assert proc.args[0] == "alas"
    assert proc.args[1] == "alas"
    assert isinstance(proc.args[2], type(fake_engine.queues[0]))
    assert isinstance(proc.args[3], type(fake_engine.queues[0]))
    assert proc.args[4] == os.getpid()
    assert proc.args[2] is not proc.args[3]

    status = harness.ctx.manager.status("alas", None)
    assert status["alive"] is True
    assert status["running_func"] == "alas"
    assert status["state"] == 1
    assert status["pid"] == proc.pid
    listed = harness.get("/instances").json()["instances"][0]
    assert listed["alive"] is True
    assert listed["running_func"] == "alas"
    assert listed["state"] == 1
    assert listed["pid"] == proc.pid


def test_start_without_body_is_accepted(make_bridge, fake_engine):
    harness = make_bridge()
    proc = fake_engine.queue_process()
    response = harness.post("/instances/alas/start")
    assert response.status_code == 200
    assert response.json()["running_func"] == "alas"
    assert response.json()["pid"] == proc.pid


def test_start_scheduler_alias_and_alas_func(make_bridge, fake_engine):
    harness = make_bridge()
    fake_engine.queue_process()
    response = harness.post("/instances/alas/start", json={"func": "scheduler"})
    assert response.status_code == 200
    assert response.json()["running_func"] == "alas"
    harness.post("/instances/alas/stop", json={})

    fake_engine.queue_process()
    response = harness.post("/instances/alas/start", json={"func": "alas"})
    assert response.status_code == 200
    assert response.json()["running_func"] == "alas"


def test_start_tool_func_whitelisted(make_bridge, fake_engine):
    harness = make_bridge()
    proc = fake_engine.queue_process()
    response = harness.post("/instances/alas/start", json={"func": "Daemon"})
    assert response.status_code == 200
    payload = response.json()
    assert payload["running_func"] == "Daemon"
    assert payload["pid"] == proc.pid
    assert proc.args[1] == "Daemon"


@pytest.mark.parametrize("func", ["scheduler", "Daemon", "MaaCopilot", "maa", "FpyBattle", "GameManager", "Benchmark"])
def test_start_accepts_whitelisted_funcs(make_bridge, fake_engine, func):
    harness = make_bridge()
    fake_engine.queue_process()
    response = harness.post("/instances/alas/start", json={"func": func})
    assert response.status_code == 200
    expected = "alas" if func == "scheduler" else func
    assert response.json()["running_func"] == expected


@pytest.mark.parametrize("func", ["Bogus", "scheduler2", "../alas", "Daemon;rm", "MAACOPILOT"])
def test_start_rejects_invalid_func(make_bridge, fake_engine, func):
    harness = make_bridge()
    response = harness.post("/instances/alas/start", json={"func": func})
    assert response.status_code == 400
    assert response.json()["detail"] == f"No function matched: {func}"
    assert fake_engine.processes == []
    assert harness.ctx.manager.peek("alas") is None


def test_start_blank_func_means_scheduler_loop(make_bridge, fake_engine):
    harness = make_bridge()
    fake_engine.queue_process()
    response = harness.post("/instances/alas/start", json={"func": "   "})
    assert response.status_code == 200
    assert response.json()["running_func"] == "alas"


def test_start_missing_instance_404(make_bridge):
    harness = make_bridge()
    response = harness.post("/instances/ghost/start", json={})
    assert response.status_code == 404


def test_start_body_instance_mismatch_400(make_bridge):
    harness = make_bridge()
    response = harness.post("/instances/alas/start", json={"instance": "other"})
    assert response.status_code == 400
    assert response.json()["detail"] == "Body instance does not match path instance"


def test_start_body_instance_matches(make_bridge, fake_engine):
    harness = make_bridge()
    proc = fake_engine.queue_process()
    response = harness.post("/instances/alas/start", json={"instance": "alas", "func": "Daemon"})
    assert response.status_code == 200
    assert response.json()["pid"] == proc.pid


def test_start_validation_extra_field_400(make_bridge):
    harness = make_bridge()
    response = harness.post("/instances/alas/start", json={"func": "Daemon", "bogus": True})
    assert response.status_code == 400
    assert response.json()["detail"] == "Invalid request"
    assert response.json()["errors"]


def test_start_double_start_rejected_409(make_bridge, fake_engine):
    harness = make_bridge()
    first_proc = fake_engine.queue_process()
    first = harness.post("/instances/alas/start", json={})
    assert first.status_code == 200
    second = harness.post("/instances/alas/start", json={})
    assert second.status_code == 409
    assert second.json()["detail"] == "Instance alas is already running (running_func=alas)"
    assert len(fake_engine.processes) == 1
    assert _proc(fake_engine, first_proc.pid).is_alive() is True
    # A different requested func on a running instance still reports AlreadyRunning.
    third = harness.post("/instances/alas/start", json={"func": "Daemon"})
    assert third.status_code == 409
    assert "already running" in third.json()["detail"]
    assert len(fake_engine.processes) == 1


def test_start_mod_instance_main_loop_dispatch(make_bridge, fake_engine):
    mod_cfg = {
        "MaaCopilot": {
            "Scheduler": {"Enable": True, "NextRun": "2020-01-01 00:00:00", "Command": "MaaCopilot"},
            "MaaCopilot": {"Stage": "1-1"},
        }
    }
    harness = make_bridge(instances={"maa1.maa": mod_cfg})
    proc = fake_engine.queue_process()
    response = harness.post("/instances/maa1/start", json={})
    assert response.status_code == 200
    payload = response.json()
    assert payload["name"] == "maa1"
    assert payload["running_func"] == "maa"
    assert payload["pid"] == proc.pid
    assert proc.args[0] == "maa1"
    assert proc.args[1] == "maa"
    status = harness.ctx.manager.status("maa1", "maa")
    assert status["running_func"] == "maa"
    assert status["alive"] is True


def test_start_mod_instance_mod_func_dispatch(make_bridge, fake_engine):
    mod_cfg = {"Fpy": {"Scheduler": {"Enable": True}, "FpyBattle": {"Count": 1}}}
    harness = make_bridge(instances={"fpy1.fpy": mod_cfg})
    proc = fake_engine.queue_process()
    response = harness.post("/instances/fpy1/start", json={"func": "FpyBattle"})
    assert response.status_code == 200
    assert response.json()["running_func"] == "FpyBattle"
    assert proc.args[0] == "fpy1"
    assert proc.args[1] == "FpyBattle"


# ---------------------------------------------------------------------------
# POST /instances/{name}/stop (audit H2)
# ---------------------------------------------------------------------------


def test_stop_running_engine_and_watch_finalize(make_bridge, fake_engine):
    harness = make_bridge()
    proc = fake_engine.queue_process()
    harness.post("/instances/alas/start", json={})
    response = harness.post("/instances/alas/stop", json={})
    assert response.status_code == 200
    payload = response.json()
    assert payload["ok"] is True
    assert payload["name"] == "alas"
    assert payload["stopped"] is True
    assert payload["alive"] is False
    assert payload["running_func"] == "alas"
    assert proc.is_alive() is False
    assert any(sig == signal.SIGTERM and pid == proc.pid for _pgid, pid, sig in fake_engine.signals)
    status = harness.ctx.manager.status("alas", None)
    assert status["state"] == 2
    assert status["alive"] is False
    assert status["running_func"] is None
    assert status["pid"] is None
    assert harness.ctx.manager.peek("alas") is not None  # runner object retained, idle


def test_stop_without_body_and_idempotent_when_idle(make_bridge):
    harness = make_bridge()
    first = harness.post("/instances/alas/stop")
    assert first.status_code == 200
    assert first.json() == {
        "ok": True,
        "name": "alas",
        "alive": False,
        "stopped": False,
        "running_func": None,
    }
    second = harness.post("/instances/alas/stop", json={})
    assert second.status_code == 200
    assert second.json()["stopped"] is False


def test_stop_h2_tool_stop_cannot_kill_main_loop(make_bridge, fake_engine):
    harness = make_bridge()
    proc = fake_engine.queue_process()
    harness.post("/instances/alas/start", json={})
    response = harness.post("/instances/alas/stop", json={"func": "Daemon"})
    assert response.status_code == 409
    assert response.json()["detail"] == "Instance alas is running `alas`, not `Daemon`"
    assert proc.is_alive() is True
    assert harness.ctx.manager.status("alas", None)["running_func"] == "alas"
    # The real stop then succeeds.
    ok = harness.post("/instances/alas/stop", json={"func": "scheduler"})
    assert ok.status_code == 200
    assert ok.json()["stopped"] is True


def test_stop_h2_tool_running_rejects_scheduler_stop(make_bridge, fake_engine):
    harness = make_bridge()
    proc = fake_engine.queue_process()
    harness.post("/instances/alas/start", json={"func": "Daemon"})
    blocked = harness.post("/instances/alas/stop", json={"func": "scheduler"})
    assert blocked.status_code == 409
    assert blocked.json()["detail"] == "Instance alas is running `Daemon`, not `scheduler`"
    assert proc.is_alive() is True
    wrong_tool = harness.post("/instances/alas/stop", json={"func": "EventStory"})
    assert wrong_tool.status_code == 409
    assert wrong_tool.json()["detail"] == "Instance alas is running `Daemon`, not `EventStory`"
    # Matching tool func stops it.
    ok = harness.post("/instances/alas/stop", json={"func": "Daemon"})
    assert ok.status_code == 200
    assert ok.json()["stopped"] is True
    assert ok.json()["running_func"] == "Daemon"
    assert proc.is_alive() is False


def test_stop_h2_mod_loop_scheduler_alias_matches(make_bridge, fake_engine):
    mod_cfg = {"Fpy": {"Scheduler": {"Enable": True}, "FpyBattle": {"Count": 1}}}
    harness = make_bridge(instances={"fpy1.fpy": mod_cfg})
    proc = fake_engine.queue_process()
    harness.post("/instances/fpy1/start", json={})
    blocked = harness.post("/instances/fpy1/stop", json={"func": "FpyBattle"})
    assert blocked.status_code == 409
    assert blocked.json()["detail"] == "Instance fpy1 is running `fpy`, not `FpyBattle`"
    assert proc.is_alive() is True
    ok = harness.post("/instances/fpy1/stop", json={"func": "scheduler"})
    assert ok.status_code == 200
    assert ok.json()["stopped"] is True


def test_stop_h2_mod_func_running_rejects_mod_loop_stop(make_bridge, fake_engine):
    mod_cfg = {"Fpy": {"Scheduler": {"Enable": True}, "FpyBattle": {"Count": 1}}}
    harness = make_bridge(instances={"fpy1.fpy": mod_cfg})
    proc = fake_engine.queue_process()
    harness.post("/instances/fpy1/start", json={"func": "FpyBattle"})
    blocked = harness.post("/instances/fpy1/stop", json={"func": "scheduler"})
    assert blocked.status_code == 409
    assert blocked.json()["detail"] == "Instance fpy1 is running `FpyBattle`, not `scheduler`"
    assert proc.is_alive() is True
    ok = harness.post("/instances/fpy1/stop", json={"func": "FpyBattle"})
    assert ok.status_code == 200
    assert ok.json()["stopped"] is True


def test_stop_none_func_stops_whatever_runs(make_bridge, fake_engine):
    harness = make_bridge()
    proc = fake_engine.queue_process()
    harness.post("/instances/alas/start", json={"func": "EventStory"})
    response = harness.post("/instances/alas/stop", json={"instance": "alas"})
    assert response.status_code == 200
    assert response.json()["stopped"] is True
    assert response.json()["running_func"] == "EventStory"
    assert proc.is_alive() is False


@pytest.mark.parametrize("func", ["Bogus", "MAACOPILOT", "scheduler2"])
def test_stop_invalid_func_400(make_bridge, fake_engine, func):
    harness = make_bridge()
    response = harness.post("/instances/alas/stop", json={"func": func})
    assert response.status_code == 400
    assert response.json()["detail"] == f"No function matched: {func}"
    assert fake_engine.signals == []


def test_stop_empty_func_400(make_bridge):
    harness = make_bridge()
    response = harness.post("/instances/alas/stop", json={"func": "  "})
    assert response.status_code == 400
    assert response.json()["detail"] == "No function matched: ''"


def test_stop_missing_instance_404(make_bridge):
    harness = make_bridge()
    response = harness.post("/instances/ghost/stop", json={})
    assert response.status_code == 404


def test_stop_body_instance_mismatch_400(make_bridge):
    harness = make_bridge()
    response = harness.post("/instances/alas/stop", json={"instance": "other"})
    assert response.status_code == 400
    assert response.json()["detail"] == "Body instance does not match path instance"


def test_stop_validation_extra_field_400(make_bridge):
    harness = make_bridge()
    response = harness.post("/instances/alas/stop", json={"func": "Daemon", "bogus": 1})
    assert response.status_code == 400
    assert response.json()["detail"] == "Invalid request"


def test_stop_refreshes_scheduler_snapshot_in_hub(make_bridge, fake_engine):
    harness = make_bridge(with_instance=False, instances={"alas": _enabled_schedule_config()})
    harness.ctx.refresh_scheduler("alas")
    fake_engine.queue_process()
    started = harness.post("/instances/alas/start", json={})
    assert started.status_code == 200
    before = harness.ctx.hub.latest_scheduler("alas")
    assert before is not None
    assert before["pending"][0]["command"] == "Daily"
    stop = harness.post("/instances/alas/stop", json={})
    assert stop.status_code == 200
    # Let the watcher finalize status publishing.
    deadline = time.monotonic() + 3.0
    while harness.ctx.hub.latest_status("alas")["alive"] is not False and time.monotonic() < deadline:
        time.sleep(0.02)
    after = harness.ctx.hub.latest_scheduler("alas")
    assert after is not None
    assert after["pending"][0]["command"] == "Daily"
