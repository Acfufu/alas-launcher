"""Unit + fake-engine lifecycle tests for alas_bridge.runner."""

from __future__ import annotations

import os
import queue
import signal
import subprocess
import sys
import threading
import time
from datetime import datetime
from pathlib import Path
from types import SimpleNamespace
from typing import Any

import pytest

from alas_bridge import runner
from alas_bridge.observer import InstanceRecord
from support import TOKEN, free_port


def _wait_for(predicate: Any, *, timeout: float = 10.0, interval: float = 0.02) -> bool:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if predicate():
            return True
        time.sleep(interval)
    return bool(predicate())


def _settings(tmp_path: Path, **overrides: Any) -> Any:
    from alas_bridge.settings import BridgeSettings

    kwargs: dict[str, Any] = {
        "token": TOKEN,
        "port": free_port(),
        "runtime_root": tmp_path,
        "stop_grace_seconds": 2.0,
    }
    kwargs.update(overrides)
    return BridgeSettings(**kwargs)


def _hub() -> Any:
    from alas_bridge.eventbus import EventHub

    return EventHub()


def _runner(tmp_path: Path, *, name: str = "alas", mod: str | None = None, **settings_kwargs: Any) -> Any:
    return runner.InstanceRunner(name, mod, _settings(tmp_path, **settings_kwargs), _hub())


# ---------------------------------------------------------------------------
# Pure helpers
# ---------------------------------------------------------------------------


def test_state_and_error_constants():
    assert (runner.STATE_RUNNING, runner.STATE_IDLE, runner.STATE_ERROR, runner.STATE_UPDATE) == (1, 2, 3, 4)
    assert runner.AlreadyRunning.status_code == 409
    assert runner.FuncMismatch.status_code == 409
    assert runner.InvalidFunc.status_code == 400
    err = runner.RunnerError("boom")
    assert err.detail == "boom"
    assert err.status_code == 500
    custom = runner.RunnerError("nope", 418)
    assert custom.status_code == 418


@pytest.mark.parametrize(
    ("name", "expected"),
    [
        ("alas", "alas"),
        ("Daemon", "daemon"),
        ("MaaCopilot", "maa_copilot"),
        ("FpyBattle", "fpy_battle"),
        ("EventStory", "event_story"),
    ],
)
def test_snake_case(name, expected):
    assert runner._snake_case(name) == expected


def test_format_next_run():
    assert runner._format_next_run(datetime(2030, 1, 2, 3, 4, 5)) == "2030-01-02 03:04:05"
    assert runner._format_next_run("already str") == "already str"
    assert runner._format_next_run(123) == "123"


def test_snapshot_config():
    config = SimpleNamespace(
        pending_task=[SimpleNamespace(command="Daily", next_run=datetime(2020, 1, 1, 0, 0, 0))],
        waiting_task=[SimpleNamespace(command="Event", next_run="2099-01-01 00:00:00")],
        task=SimpleNamespace(command="Main"),
    )
    snapshot = runner._snapshot_config(config, SimpleNamespace(command="Daily"))
    assert snapshot == {
        "current": {"command": "Daily", "next_run": ""},
        "pending": [{"command": "Daily", "next_run": "2020-01-01 00:00:00"}],
        "waiting": [{"command": "Event", "next_run": "2099-01-01 00:00:00"}],
    }
    assert runner._snapshot_config(config, None)["current"] is None
    assert runner._snapshot_config(config, "Name")["current"] == {"command": "Name", "next_run": ""}
    empty = runner._snapshot_config(SimpleNamespace(), None)
    assert empty == {"current": None, "pending": [], "waiting": []}
    # Items that are plain strings still serialise via getattr default.
    plain = runner._snapshot_config(SimpleNamespace(pending_task=["Daily"], waiting_task=["Event"]), None)
    assert plain["pending"] == [{"command": "Daily", "next_run": ""}]


def test_bridged_alas_wait_until_publishes_no_current(monkeypatch):
    class FakeBase:
        def __init__(self):
            upcoming = SimpleNamespace(command="Commission", next_run=datetime(2099, 1, 1, 0, 0, 0))
            self.config = SimpleNamespace(pending_task=[], waiting_task=[upcoming], task=upcoming)

        def get_next_task(self):
            return "Commission"

        def wait_until(self, future):
            return True

    monkeypatch.setattr(runner, "_load_base_alas", lambda: FakeBase)
    monkeypatch.setattr(runner, "_BRIDGED_CLASSES", {})
    snapshots: queue.Queue = queue.Queue()
    BridgedAlas = runner._load_bridged_alas(snapshots, logger=None, parent_pid=os.getpid())
    app = BridgedAlas()

    # Upstream binds config.task to the upcoming task before sleeping; the
    # wait snapshot must still report nothing running.
    assert app.wait_until(datetime(2099, 1, 1, 0, 0, 0)) is True
    waiting_snapshot = snapshots.get_nowait()
    assert waiting_snapshot["current"] is None
    assert waiting_snapshot["pending"] == []
    assert waiting_snapshot["waiting"] == [{"command": "Commission", "next_run": "2099-01-01 00:00:00"}]

    assert app.get_next_task() == "Commission"
    running_snapshot = snapshots.get_nowait()
    assert running_snapshot["current"] == {"command": "Commission", "next_run": ""}


def test_plain_tail_strips_ansi():
    long_tail = "x" * 300 + " tail"
    text = "\x1b[31mERROR\x1b[0m " + long_tail
    plain = runner._plain_tail(text)
    assert "\x1b[" not in plain
    assert plain == "ERROR " + long_tail
    assert runner._plain_tail("  plain \n") == "plain"


# ---------------------------------------------------------------------------
# resolve_start_target (audit H1)
# ---------------------------------------------------------------------------


class _StubObserver:
    def __init__(self, mods: dict[str, str | None]):
        self.mods = mods

    def require_instance(self, name: str) -> str | None:
        if name not in self.mods:
            raise runner.InvalidFunc(f"Instance {name} not found")
        return self.mods[name]


def test_resolve_start_target_valid():
    observer = _StubObserver({"alas": None, "maa1": "maa"})
    assert runner.resolve_start_target(observer, "alas", None) == ("alas", None)
    assert runner.resolve_start_target(observer, "alas", "") == ("alas", None)
    assert runner.resolve_start_target(observer, "alas", "  ") == ("alas", None)
    assert runner.resolve_start_target(observer, "alas", "scheduler") == ("alas", None)
    assert runner.resolve_start_target(observer, "alas", "alas") == ("alas", None)
    assert runner.resolve_start_target(observer, "alas", " Daemon ") == ("Daemon", None)
    assert runner.resolve_start_target(observer, "maa1", None) == ("maa", "maa")
    assert runner.resolve_start_target(observer, "maa1", "scheduler") == ("maa", "maa")
    assert runner.resolve_start_target(observer, "maa1", "MaaCopilot") == ("MaaCopilot", "maa")
    assert runner.resolve_start_target(observer, "maa1", "FpyBattle") == ("FpyBattle", "maa")


@pytest.mark.parametrize("func", ["Bogus", "daemon", "MAACOPILOT", "alas2", "../alas", "Daemon;x"])
def test_resolve_start_target_invalid_func(func):
    observer = _StubObserver({"alas": None})
    with pytest.raises(runner.InvalidFunc) as excinfo:
        runner.resolve_start_target(observer, "alas", func)
    assert excinfo.value.status_code == 400
    assert excinfo.value.detail == f"No function matched: {func}"


def test_resolve_start_target_missing_instance_propagates():
    observer = _StubObserver({})
    with pytest.raises(runner.InvalidFunc):
        runner.resolve_start_target(observer, "ghost", None)


# ---------------------------------------------------------------------------
# _func_matches (audit H2)
# ---------------------------------------------------------------------------


@pytest.mark.parametrize(
    ("mod", "running", "expected", "matches"),
    [
        # Main loop on a plain instance.
        (None, "alas", None, True),
        (None, "alas", "scheduler", True),
        (None, "alas", "alas", True),
        (None, "alas", "Daemon", False),
        # Tool on a plain instance.
        (None, "Daemon", None, True),
        (None, "Daemon", "Daemon", True),
        (None, "Daemon", "scheduler", False),
        (None, "Daemon", "alas", False),
        (None, "Daemon", "EventStory", False),
        # Mod main loop.
        ("maa", "maa", "scheduler", True),
        ("maa", "maa", "alas", True),
        ("maa", "maa", "maa", True),
        ("maa", "maa", "MaaCopilot", False),
        # Mod tool function.
        ("maa", "MaaCopilot", "MaaCopilot", True),
        ("maa", "MaaCopilot", "scheduler", False),
        ("maa", "MaaCopilot", "maa", False),
        ("fpy", "FpyBattle", "FpyBattle", True),
        ("fpy", "FpyBattle", "scheduler", False),
    ],
)
def test_func_matches_matrix(tmp_path, mod, running, expected, matches):
    instance = _runner(tmp_path, mod=mod)
    instance._running_func = running
    assert instance._func_matches(expected) is matches


# ---------------------------------------------------------------------------
# InstanceRunner with injected FakeEngine
# ---------------------------------------------------------------------------


def test_runner_initial_state(tmp_path):
    instance = _runner(tmp_path)
    assert instance.alive is False
    assert instance.running_func is None
    assert instance.pid is None
    assert instance.state == runner.STATE_IDLE
    assert instance.status_payload() == {
        "state": runner.STATE_IDLE,
        "alive": False,
        "running_func": None,
        "pid": None,
        "mod": None,
    }
    assert instance.stop() == {"ok": True, "alive": False, "stopped": False, "running_func": None}


def test_runner_start_stop_lifecycle(tmp_path, fake_engine):
    hub = _hub()
    instance = runner.InstanceRunner("alas", None, _settings(tmp_path), hub)
    proc = fake_engine.queue_process()

    result = instance.start("alas")
    assert result == {
        "ok": True,
        "alive": True,
        "pid": proc.pid,
        "running_func": "alas",
        "state": runner.STATE_RUNNING,
    }
    assert instance.alive is True
    assert instance.running_func == "alas"
    assert instance.pid == proc.pid
    assert instance.state == runner.STATE_RUNNING
    assert proc.target is runner._child_entry
    assert proc.args[0] == "alas"
    assert proc.args[1] == "alas"
    assert proc.args[4] == os.getpid()
    assert proc.name == "alas-engine-alas"
    assert proc.daemon is False
    assert hub.latest_status("alas") == {
        "instance": "alas",
        "state": runner.STATE_RUNNING,
        "alive": True,
        "running_func": "alas",
        "pid": proc.pid,
        "mod": None,
    }

    stopped = instance.stop()
    assert stopped == {"ok": True, "alive": False, "stopped": True, "running_func": "alas"}
    assert fake_engine.signals == [(None, proc.pid, signal.SIGTERM)]
    assert proc.is_alive() is False
    assert instance.alive is False
    assert instance.running_func is None
    assert instance.pid is None
    assert instance.state == runner.STATE_IDLE
    assert hub.latest_status("alas")["alive"] is False
    assert hub.latest_status("alas")["state"] == runner.STATE_IDLE
    # Manual stop synthesised an exit-reason line (engine emitted none).
    logs = hub.recent_logs("alas")
    assert any("exited. Reason: Manual stop" in entry["ansi"] for entry in logs)

    # Idempotent stop.
    again = instance.stop()
    assert again == {"ok": True, "alive": False, "stopped": False, "running_func": None}
    assert len(fake_engine.signals) == 1


def test_runner_start_rejects_double_start(tmp_path, fake_engine):
    instance = _runner(tmp_path)
    proc = fake_engine.queue_process()
    instance.start("Daemon")
    with pytest.raises(runner.AlreadyRunning) as excinfo:
        instance.start("Daemon")
    assert excinfo.value.status_code == 409
    assert excinfo.value.detail == "Instance alas is already running (running_func=Daemon)"
    assert len(fake_engine.processes) == 1
    assert fake_engine.processes[0] is proc


def test_runner_stop_func_mismatch_raises_without_signalling(tmp_path, fake_engine):
    instance = _runner(tmp_path, mod=None)
    proc = fake_engine.queue_process()
    instance.start("Daemon")
    with pytest.raises(runner.FuncMismatch) as excinfo:
        instance.stop("scheduler")
    assert excinfo.value.status_code == 409
    assert excinfo.value.detail == "Instance alas is running `Daemon`, not `scheduler`"
    assert fake_engine.signals == []
    assert proc.is_alive() is True
    assert instance.running_func == "Daemon"
    # Matching stop still works.
    assert instance.stop("Daemon")["stopped"] is True
    assert proc.is_alive() is False


def test_runner_stop_escalates_sigterm_to_sigkill(tmp_path, fake_engine):
    hub = _hub()
    instance = runner.InstanceRunner("alas", None, _settings(tmp_path, stop_grace_seconds=0.05), hub)
    proc = fake_engine.queue_process(ignore_sigterm=True)
    instance.start("alas")
    assert proc.is_alive() is True

    started = time.monotonic()
    result = instance.stop()
    elapsed = time.monotonic() - started
    assert result["stopped"] is True
    assert proc.is_alive() is False
    assert len(fake_engine.signals) == 2
    assert fake_engine.signals[0] == (None, proc.pid, signal.SIGTERM)
    assert fake_engine.signals[1] == (None, proc.pid, signal.SIGKILL)
    assert elapsed >= 0.04
    assert instance.alive is False
    # A requested stop always finalises as an intentional Manual stop (idle),
    # even when the child had to be SIGKILLed after the grace period.
    assert hub.latest_status("alas")["state"] == runner.STATE_IDLE
    assert any("Reason: Manual stop" in entry["ansi"] for entry in hub.recent_logs("alas"))


def test_runner_stop_does_not_deadlock_when_watcher_slow(tmp_path, fake_engine):
    instance = _runner(tmp_path, stop_grace_seconds=1.0)
    proc = fake_engine.queue_process()
    instance.start("alas")
    result_holder: list[dict[str, Any]] = []

    def do_stop() -> None:
        result_holder.append(instance.stop())

    thread = threading.Thread(target=do_stop, daemon=True)
    thread.start()
    thread.join(timeout=3.0)
    assert not thread.is_alive()
    assert result_holder and result_holder[0]["stopped"] is True
    assert proc.is_alive() is False


def test_runner_stop_sigterm_then_other_exit_is_idle(tmp_path, fake_engine):
    instance = _runner(tmp_path)
    proc = fake_engine.queue_process()
    instance.start("alas")
    # Externally finish the process with a Finish reason queued beforehand.
    log_queue, scheduler_queue = fake_engine.queues[-2], fake_engine.queues[-1]
    log_queue.put_nowait({"ansi": "[alas] exited. Reason: Finish"})
    proc.terminate(exitcode=0)
    assert _wait_for(lambda: instance.alive is False, timeout=2.0)
    assert _wait_for(lambda: instance.state == runner.STATE_IDLE, timeout=2.0)
    # Wait for watcher finalize to drain.
    assert _wait_for(lambda: instance._watcher is None or not instance._watcher.is_alive(), timeout=2.0)
    assert scheduler_queue.items == []


# ---------------------------------------------------------------------------
# Exit reasons and states via watcher finalize
# ---------------------------------------------------------------------------


def _start_and_finish(tmp_path, fake_engine, *, exitcode: int, logs: list[Any] | None = None):
    hub = _hub()
    instance = runner.InstanceRunner("alas", None, _settings(tmp_path), hub)
    proc = fake_engine.queue_process()
    instance.start("alas")
    log_queue = fake_engine.queues[-2]
    for entry in logs or []:
        log_queue.put_nowait(entry)
    proc.terminate(exitcode=exitcode)
    assert _wait_for(lambda: not instance.alive, timeout=2.0)
    assert _wait_for(
        lambda: hub.latest_status("alas") is not None and hub.latest_status("alas")["alive"] is False,
        timeout=2.0,
    )
    assert _wait_for(lambda: instance._watcher is None or not instance._watcher.is_alive(), timeout=2.0)
    return instance, hub


def test_finalize_finish_reason_keeps_idle_and_no_synthetic_duplicate(tmp_path, fake_engine):
    instance, hub = _start_and_finish(
        tmp_path,
        fake_engine,
        exitcode=0,
        logs=[{"ansi": "INFO | [alas] exited. Reason: Finish"}],
    )
    assert instance.state == runner.STATE_IDLE
    logs = hub.recent_logs("alas")
    assert [entry["level"] for entry in logs] == ["INFO"]
    assert "exited. Reason: Finish" in logs[0]["ansi"]


def test_finalize_update_reason_sets_update_state(tmp_path, fake_engine):
    instance, hub = _start_and_finish(
        tmp_path,
        fake_engine,
        exitcode=0,
        logs=[{"ansi": "INFO | [alas] exited. Reason: Update", "ts": "2030-01-01T00:00:00"}],
    )
    asyncio_free_wait = _wait_for(
        lambda: hub.latest_status("alas")["state"] == runner.STATE_UPDATE, timeout=1.0
    )
    assert asyncio_free_wait
    assert instance.state == runner.STATE_UPDATE


def test_finalize_manual_stop_reason_sets_idle(tmp_path, fake_engine):
    instance, _hub = _start_and_finish(
        tmp_path,
        fake_engine,
        exitcode=0,
        logs=[{"ansi": "INFO | [alas] exited. Reason: Manual stop"}],
    )
    assert instance.state == runner.STATE_IDLE


def test_finalize_error_synthesizes_reason_and_error_state(tmp_path, fake_engine):
    instance, hub = _start_and_finish(
        tmp_path,
        fake_engine,
        exitcode=3,
        logs=[{"ansi": "INFO | starting up"}],
    )
    assert instance.state == runner.STATE_ERROR
    status = hub.latest_status("alas")
    assert status["alive"] is False
    assert status["state"] == runner.STATE_ERROR
    texts = [entry["ansi"] for entry in hub.recent_logs("alas")]
    assert any("exited. Reason: Error (exit code 3)" in text for text in texts)


def test_finalize_error_prefers_last_reason_from_ansi_line(tmp_path, fake_engine):
    instance, hub = _start_and_finish(
        tmp_path,
        fake_engine,
        exitcode=1,
        logs=[{"ansi": "\x1b[32mINFO\x1b[0m [alas] exited. Reason: Update"}, {"ansi": "INFO trailing"}],
    )
    assert instance.state == runner.STATE_UPDATE
    assert not any("Error (exit code 1)" in entry["ansi"] for entry in hub.recent_logs("alas"))


# ---------------------------------------------------------------------------
# _drain_once
# ---------------------------------------------------------------------------


def test_drain_once_publishes_logs_and_schedulers(tmp_path):
    from support import FakeQueue

    hub = _hub()
    instance = runner.InstanceRunner("alas", None, _settings(tmp_path), hub)
    log_queue = FakeQueue()
    scheduler_queue = FakeQueue()
    log_queue.items = [
        {"ansi": "\x1b[31mERROR\x1b[0m failed log/error/1700000000", "ts": "t1"},
        "plain string entry",
        {"other": "ignored"},
        {"ansi": ""},
    ]
    scheduler_queue.items = [
        {
            "current": {"command": "Daily", "next_run": "2020-01-01 00:00:00"},
            "pending": [{"command": "Daily"}],
            "waiting": [],
        },
        {"not_scheduler": True},
        "garbage",
    ]
    drained = instance._drain_once(log_queue, scheduler_queue)
    # log_queue: 3 actionable entries? dict with ansi (1), plain str (1),
    # {"other"} ignored (still counted as read?), {"ansi": ""} skipped.
    assert drained >= 4
    logs = hub.recent_logs("alas")
    assert len(logs) == 2
    assert logs[0]["level"] == "ERROR"
    assert logs[0]["error_dir"] == "log/error/1700000000"
    assert isinstance(logs[0]["ts"], str) and logs[0]["ts"]
    assert logs[1]["ansi"] == "plain string entry"
    assert logs[1]["level"] is None
    scheduler = hub.latest_scheduler("alas")
    assert scheduler is not None
    assert scheduler["current"] == {"command": "Daily", "next_run": "2020-01-01 00:00:00"}
    assert scheduler["pending"] == [{"command": "Daily"}]


def test_drain_once_respects_limit(tmp_path):
    from support import FakeQueue

    hub = _hub()
    instance = runner.InstanceRunner("alas", None, _settings(tmp_path), hub)
    log_queue = FakeQueue()
    scheduler_queue = FakeQueue()
    for i in range(6):
        log_queue.items.append({"ansi": f"INFO line {i}"})
    instance._drain_once(log_queue, scheduler_queue, limit=2)
    assert len(log_queue.items) == 4
    assert len(hub.recent_logs("alas")) == 2


# ---------------------------------------------------------------------------
# _safe_target / _send_signal
# ---------------------------------------------------------------------------


def test_safe_target_none_and_invalid(monkeypatch):
    assert runner.InstanceRunner._safe_target(None, None) == (None, None)
    assert runner.InstanceRunner._safe_target(None, 0) == (None, None)

    def raise_missing(pid: int) -> int:
        raise ProcessLookupError(pid)

    monkeypatch.setattr(os, "getpgid", raise_missing)
    assert runner.InstanceRunner._safe_target(None, 424242) == (None, None)


def test_safe_target_never_targets_own_group_or_non_leader(monkeypatch):
    monkeypatch.setattr(os, "getpid", lambda: 5000)
    monkeypatch.setattr(os, "getpgrp", lambda: 5000)
    # pid is our own pid -> never signal.
    monkeypatch.setattr(os, "getpgid", lambda pid: 4000)
    assert runner.InstanceRunner._safe_target(None, 5000) == (None, 5000)
    # pgid != pid (not a session leader) -> per-pid signal only.
    assert runner.InstanceRunner._safe_target(None, 4001) == (None, 4001)
    # pgid would be our own group -> per-pid signal only.
    monkeypatch.setattr(os, "getpgid", lambda pid: 5000)
    assert runner.InstanceRunner._safe_target(None, 4001) == (None, 4001)
    # pid <= 1 never allowed.
    monkeypatch.setattr(os, "getpid", lambda: 9000)
    monkeypatch.setattr(os, "getpgrp", lambda: 9000)
    monkeypatch.setattr(os, "getpgid", lambda pid: 1)
    assert runner.InstanceRunner._safe_target(None, 1) == (None, 1)
    # Legit session leader in its own group -> group + pid.
    monkeypatch.setattr(os, "getpgid", lambda pid: pid)
    assert runner.InstanceRunner._safe_target(None, 6000) == (6000, 6000)


def test_safe_target_real_session_leader_subprocess():
    proc = subprocess.Popen(
        [sys.executable, "-c", "import time; time.sleep(30)"],
        start_new_session=True,
    )
    try:
        assert _wait_for(lambda: proc.pid is not None, timeout=1.0)
        assert os.getpgid(proc.pid) == proc.pid
        assert runner.InstanceRunner._safe_target(None, proc.pid) == (proc.pid, proc.pid)
        # Our own PID is never a group target.
        group, pid = runner.InstanceRunner._safe_target(None, os.getpid())
        assert pid == os.getpid()
        assert group is None
    finally:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        proc.wait(timeout=5)


def test_send_signal_group_and_fallbacks(monkeypatch):
    calls: list[tuple[str, Any]] = []

    def fake_killpg(pgid: int, sig: int) -> None:
        calls.append(("killpg", (pgid, sig)))
        raise PermissionError("denied")

    def fake_kill(pid: int, sig: int) -> None:
        calls.append(("kill", (pid, sig)))

    monkeypatch.setattr(os, "killpg", fake_killpg)
    monkeypatch.setattr(os, "kill", fake_kill)

    # PermissionError on killpg falls through to per-pid kill.
    runner.InstanceRunner._send_signal(1234, 1234, signal.SIGTERM)
    assert calls == [("killpg", (1234, signal.SIGTERM)), ("kill", (1234, signal.SIGTERM))]

    calls.clear()

    def missing_killpg(pgid: int, sig: int) -> None:
        calls.append(("killpg", (pgid, sig)))
        raise ProcessLookupError

    monkeypatch.setattr(os, "killpg", missing_killpg)
    runner.InstanceRunner._send_signal(1234, 1234, signal.SIGKILL)
    assert calls == [("killpg", (1234, signal.SIGKILL))]

    calls.clear()
    runner.InstanceRunner._send_signal(None, 4321, signal.SIGTERM)
    assert calls == [("kill", (4321, signal.SIGTERM))]

    calls.clear()
    runner.InstanceRunner._send_signal(None, None, signal.SIGTERM)
    assert calls == []

    # Missing target ignored.
    def raising_kill(pid: int, sig: int) -> None:
        raise ProcessLookupError

    monkeypatch.setattr(os, "kill", raising_kill)
    runner.InstanceRunner._send_signal(None, 4321, signal.SIGTERM)


# ---------------------------------------------------------------------------
# ProcessManager with FakeEngine
# ---------------------------------------------------------------------------


def test_process_manager_idle_status_and_unknown_stop(tmp_path):
    hub = _hub()
    manager = runner.ProcessManager(_settings(tmp_path), hub)
    assert manager.names() == []
    assert manager.peek("alas") is None
    assert manager.status("alas", None) == {
        "name": "alas",
        "state": runner.STATE_IDLE,
        "alive": False,
        "running_func": None,
        "pid": None,
        "mod": None,
    }
    assert manager.stop("alas") == {"ok": True, "alive": False, "stopped": False, "running_func": None}
    manager.shutdown()  # no-op


def test_process_manager_start_status_stop_and_forget(tmp_path, fake_engine):
    hub = _hub()
    manager = runner.ProcessManager(_settings(tmp_path), hub)
    hub.forget_instance("alas")
    assert hub.is_blocked("alas")

    proc = fake_engine.queue_process()
    started = manager.start("alas", "alas", None)
    assert started["pid"] == proc.pid
    assert not hub.is_blocked("alas")
    assert manager.names() == ["alas"]
    status = manager.status("alas", None)
    assert status["name"] == "alas"
    assert status["alive"] is True
    assert status["running_func"] == "alas"
    assert status["pid"] == proc.pid
    assert status["mod"] is None
    records = [InstanceRecord(name="alas", mod=None, modified="")]
    assert manager.all_statuses(records) == [status]

    hub.publish_log("alas", "INFO hello")
    hub.publish_scheduler("alas", {"current": None, "pending": [], "waiting": []})
    manager.forget("alas")
    assert manager.peek("alas") is None
    assert manager.names() == []
    assert proc.is_alive() is False
    assert hub.is_blocked("alas")
    assert hub.recent_logs("alas") == []
    assert hub.latest_scheduler("alas") is None
    # Forget is idempotent.
    manager.forget("alas")


def test_process_manager_shutdown_stops_all_runners(tmp_path, fake_engine):
    hub = _hub()
    manager = runner.ProcessManager(_settings(tmp_path), hub)
    p1 = fake_engine.queue_process()
    p2 = fake_engine.queue_process()
    manager.start("a", "alas", None)
    manager.start("b", "maa", "maa")
    assert sorted(manager.names()) == ["a", "b"]
    assert p1.is_alive() and p2.is_alive()

    manager.shutdown()
    assert p1.is_alive() is False
    assert p2.is_alive() is False
    assert {pid for _g, pid, _s in fake_engine.signals} == {p1.pid, p2.pid}
    assert manager.status("a", None)["alive"] is False
    assert manager.status("b", "maa")["alive"] is False
    assert manager.status("a", None)["state"] == runner.STATE_IDLE


def test_manager_runner_mod_updated_on_restart_after_mod_change(tmp_path, fake_engine):
    hub = _hub()
    manager = runner.ProcessManager(_settings(tmp_path), hub)
    fake_engine.queue_process()
    manager.start("x", "maa", "maa")
    peeked = manager.peek("x")
    assert peeked is not None
    assert peeked.mod == "maa"
    manager.stop("x")
    fake_engine.queue_process()
    manager.start("x", "alas", None)
    peeked = manager.peek("x")
    assert peeked is not None
    assert peeked.mod is None
    assert manager.status("x", None)["running_func"] == "alas"


# ---------------------------------------------------------------------------
# Real spawn child process tests (fake upstream tree; no real engine)
# ---------------------------------------------------------------------------


def test_child_entry_real_spawn_loop_and_stop(tmp_path, fake_engine_tree, monkeypatch):
    runtime = tmp_path / "child-runtime"
    (runtime / "config").mkdir(parents=True)
    (runtime / "log").mkdir(parents=True)
    monkeypatch.chdir(runtime)

    hub = _hub()
    settings = _settings(runtime, stop_grace_seconds=3.0)
    manager = runner.ProcessManager(settings, hub)
    started = manager.start("alas", "alas", None)
    pid = started["pid"]
    try:
        assert _wait_for(
            lambda: any("fake loop started" in entry["ansi"] for entry in hub.recent_logs("alas")),
            timeout=15.0,
        )
        assert _wait_for(lambda: hub.latest_scheduler("alas") is not None, timeout=5.0)
        assert hub.latest_status("alas")["alive"] is True
        assert hub.latest_status("alas")["running_func"] == "alas"
        assert hub.latest_status("alas")["pid"] == pid
        # The wait snapshot reports nothing running (upstream binds
        # config.task to the upcoming task before sleeping).
        expected_pending = [{"command": "Daily", "next_run": "2020-01-01 00:00:00"}]
        expected_waiting = [{"command": "Event", "next_run": "2099-01-01 00:00:00"}]
        assert _wait_for(
            lambda: (hub.latest_scheduler("alas") or {}).get("current") is None
            and (hub.latest_scheduler("alas") or {}).get("pending") == expected_pending,
            timeout=5.0,
        )
        snapshot = hub.latest_scheduler("alas")
        assert snapshot["current"] is None
        assert snapshot["pending"] == expected_pending
        assert snapshot["waiting"] == expected_waiting

        stopped = manager.stop("alas")
        assert stopped["stopped"] is True
        assert stopped["running_func"] == "alas"
        assert stopped["alive"] is False
        # Child reaped (no zombie) and no longer addressable.
        assert _wait_for(lambda: _pid_gone(pid), timeout=3.0)
        status = manager.status("alas", None)
        assert status["alive"] is False
        assert status["state"] == runner.STATE_IDLE
        assert status["running_func"] is None
        assert status["pid"] is None
        # _finalize clears the live current task while keeping the queue.
        final_scheduler = hub.latest_scheduler("alas")
        assert final_scheduler is not None
        assert final_scheduler["current"] is None
        assert final_scheduler["pending"] == [{"command": "Daily", "next_run": "2020-01-01 00:00:00"}]
        assert final_scheduler["waiting"] == [{"command": "Event", "next_run": "2099-01-01 00:00:00"}]
        from alas_bridge.ansi import strip_ansi

        logs = [strip_ansi(entry["ansi"]) for entry in hub.recent_logs("alas")]
        assert any("exited. Reason: Finish" in line for line in logs)
        assert any("exited (exit code 0)" in line for line in logs)
        # Rich renders at width 120 and may hard-wrap the long tmp path.
        joined = "".join(logs).replace("\n", "")
        assert f"fake loop cwd {runtime.resolve()}" in joined
    finally:
        manager.shutdown()


def _pid_gone(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return True
    except PermissionError:
        return False
    return False


def test_child_entry_real_spawn_tool_func(tmp_path, fake_engine_tree, monkeypatch):
    runtime = tmp_path / "child-runtime"
    (runtime / "config").mkdir(parents=True)
    (runtime / "log").mkdir(parents=True)
    monkeypatch.chdir(runtime)

    hub = _hub()
    manager = runner.ProcessManager(_settings(runtime), hub)
    started = manager.start("alas", "Daemon", None)
    try:
        assert started["running_func"] == "Daemon"
        assert _wait_for(
            lambda: any("fake run daemon" in entry["ansi"] for entry in hub.recent_logs("alas")),
            timeout=15.0,
        )
        assert _wait_for(
            lambda: hub.latest_status("alas")["alive"] is False
            and hub.latest_status("alas")["state"] == runner.STATE_IDLE,
            timeout=5.0,
        )
        logs = [entry["ansi"] for entry in hub.recent_logs("alas")]
        assert any("exited. Reason: Finish" in line for line in logs)
        assert _wait_for(lambda: _pid_gone(started["pid"]), timeout=3.0)
    finally:
        manager.shutdown()


def test_child_entry_real_spawn_unknown_func_reports_error(tmp_path, fake_engine_tree, monkeypatch):
    runtime = tmp_path / "child-runtime"
    (runtime / "config").mkdir(parents=True)
    (runtime / "log").mkdir(parents=True)
    monkeypatch.chdir(runtime)

    hub = _hub()
    manager = runner.ProcessManager(_settings(runtime), hub)
    started = manager.start("alas", "BogusFunc", None)
    try:
        assert _wait_for(
            lambda: any("No function matched: BogusFunc" in entry["ansi"] for entry in hub.recent_logs("alas")),
            timeout=15.0,
        )
        assert _wait_for(
            lambda: hub.latest_status("alas")["alive"] is False
            and hub.latest_status("alas")["state"] == runner.STATE_ERROR,
            timeout=5.0,
        )
        assert _wait_for(lambda: _pid_gone(started["pid"]), timeout=3.0)
    finally:
        manager.shutdown()
