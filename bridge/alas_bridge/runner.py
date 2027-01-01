"""Engine child-process runner for the out-of-tree bridge.

Environment contract (see also ``settings.py``): ``ALAS_BRIDGE_TOKEN`` and
friends configure the bridge process; each engine child inherits the bridge
environment (``ALAS_OCR_BACKEND``, ``ALAS_OCR_MODEL_DIR`` ...), runs with the
runtime projection directory as its working directory (upstream imports such
as ``module.logger`` and ``deploy.logger`` chdir at import time; we pre-import
them and restore the original CWD afterwards) and reaches the engine through
``PYTHONPATH`` (upstream root + the parent directory of ``alas_bridge``).

Process model
-------------
* Every engine instance runs in a ``spawn`` child process that calls
  ``os.setsid()`` immediately, becoming the leader of its own session and
  process group. This lets a stop signal reach the whole engine tree (adb /
  uiautomator helpers etc.) without ever touching the bridge's own group.
* Stop is graceful then forceful: ``SIGTERM`` -> the child's signal handler
  sets the ALAS ``stop_event`` (so ``wait_until``/``loop`` exit cleanly) ->
  after ``ALAS_BRIDGE_STOP_GRACE_SECONDS`` the group gets ``SIGKILL``.
  Group signals are only issued when ``os.getpgid(pid) == pid`` and the pgid
  is neither our own group nor PID <= 1, so a stop can never kill the wrong
  process even if the child died before calling ``setsid``.
* A per-run watcher thread drains the log and scheduler queues, waits for
  the child (reaping zombies via ``join``), synthesises an exit-reason log
  line if the engine did not emit one, and publishes the final status/state.
* Child queues carry only picklable strings/dicts: Rich renderables are
  rendered to ANSI inside the child (``ansi.render_ansi``) before queueing.
* ``BridgedAlas`` subclasses the engine's ``AzurLaneAutoScript`` (fork layout
  ``module.alas`` first, upstream ``alas`` second) and overrides
  ``get_next_task()`` / ``wait_until()`` to push ``{current, pending,
  waiting}`` scheduler snapshots on every transition (architecture §5.1).
* ``ProcessManager`` is the per-app runtime owner. Double starts raise a 409
  (honest "already running"), ``stop()`` is idempotent and can be guarded by
  the expected ``running_func`` so a tool-page Stop cannot kill the main loop
  (audit H2).
"""

from __future__ import annotations

import multiprocessing
import os
import queue
import re
import signal
import sys
import threading
import time
from datetime import datetime
from typing import Any

from . import ansi
from .eventbus import EventHub
from .observer import InstanceRecord
from .paths import available_funcs, mod_dict, mod_func_dict, valid_start_funcs
from .settings import BridgeSettings

STATE_RUNNING = 1
STATE_IDLE = 2
STATE_ERROR = 3
STATE_UPDATE = 4

_REASON_RE = re.compile(r"Reason:\s*(Manual stop|Finish|Update)")


class RunnerError(Exception):
    status_code = 500

    def __init__(self, detail: str, status_code: int | None = None):
        super().__init__(detail)
        self.detail = detail
        if status_code is not None:
            self.status_code = status_code


class AlreadyRunning(RunnerError):
    status_code = 409


class FuncMismatch(RunnerError):
    status_code = 409


class InvalidFunc(RunnerError):
    status_code = 400


def _snake_case(name: str) -> str:
    try:
        import inflection  # type: ignore

        return inflection.underscore(name)  # type: ignore[no-any-return]
    except Exception:
        return re.sub(r"(?<!^)(?=[A-Z])", "_", name).lower()


def _format_next_run(value: Any) -> str:
    if isinstance(value, datetime):
        return value.strftime("%Y-%m-%d %H:%M:%S")
    return str(value)


def _snapshot_config(config: Any, current: Any) -> dict[str, Any]:
    pending_task = getattr(config, "pending_task", []) or []
    waiting_task = getattr(config, "waiting_task", []) or []

    def dump(func: Any) -> dict[str, str]:
        return {
            "command": str(getattr(func, "command", func)),
            "next_run": _format_next_run(getattr(func, "next_run", "")),
        }

    return {
        "current": None if current is None else dump(current),
        "pending": [dump(func) for func in pending_task],
        "waiting": [dump(func) for func in waiting_task],
    }


def _restore_cwd(original_cwd: str) -> None:
    try:
        if os.path.abspath(os.getcwd()) != os.path.abspath(original_cwd):
            os.chdir(original_cwd)
    except OSError:
        pass


# ---------------------------------------------------------------------------
# Child-process side
# ---------------------------------------------------------------------------


def _load_base_alas():
    """Import the engine's ``AzurLaneAutoScript`` (fork layout first)."""

    try:
        from module.alas import AzurLaneAutoScript  # type: ignore

        return AzurLaneAutoScript
    except Exception:
        from alas import AzurLaneAutoScript  # type: ignore

        return AzurLaneAutoScript


_BRIDGED_CLASSES: dict[int, type] = {}
_ALAS_CLASSES: list[type] = []


def _load_bridged_alas(scheduler_queue: Any, logger: Any, parent_pid: int):
    """Build ``BridgedAlas(AzurLaneAutoScript)`` lazily in the child."""

    key = id(scheduler_queue)
    if key in _BRIDGED_CLASSES:
        return _BRIDGED_CLASSES[key]
    Base = _load_base_alas()

    class BridgedAlas(Base):  # type: ignore[misc, valid-type]
        def _publish_snapshot(self, current: Any) -> None:
            try:
                snapshot = _snapshot_config(self.config, current)
                scheduler_queue.put_nowait(snapshot)
            except Exception:
                pass

        def get_next_task(self):
            task = super().get_next_task()
            self._publish_snapshot(task)
            return task

        def wait_until(self, future):
            # get_next() has already computed pending_task/waiting_task and
            # bound ``config.task`` to the *upcoming* task; nothing runs while
            # the loop sleeps until ``future``, so current must stay None
            # (clients read a non-null current as "task running").
            self._publish_snapshot(None)
            return super().wait_until(future)

    BridgedAlas.__name__ = "BridgedAlas"
    BridgedAlas.__qualname__ = "BridgedAlas"
    _BRIDGED_CLASSES[key] = BridgedAlas
    _ALAS_CLASSES.append(BridgedAlas)
    return BridgedAlas


def _stop_event_targets(stop_event: threading.Event) -> None:
    """Attach ``stop_event`` to every loaded engine class/struct."""

    for cls in list(_ALAS_CLASSES):
        try:
            cls.stop_event = stop_event
        except Exception:
            pass
    try:
        from module.config.config import AzurLaneConfig  # type: ignore

        AzurLaneConfig.stop_event = stop_event
    except Exception:
        pass
    try:
        import module.config.config as config_module  # type: ignore

        config_module.AzurLaneConfig.stop_event = stop_event
    except Exception:
        pass


def _child_entry(config_name: str, func: str, log_queue: Any, scheduler_queue: Any, parent_pid: int) -> None:
    """Child process entry point (must stay importable under ``spawn``)."""

    # Own session/process group so stop signals reach the engine's children
    # without ever touching the bridge's group.
    try:
        os.setsid()
    except OSError:
        pass

    # Never write to stdout: anything the engine prints goes to stderr so the
    # bridge's stdout (if any) is not polluted.
    try:
        sys.stdout = sys.stderr
    except Exception:
        pass
    try:
        os.dup2(2, 1)
    except OSError:
        pass

    stop_event = threading.Event()
    parent_pgid = None
    try:
        parent_pgid = os.getpgrp()
    except OSError:
        pass

    def _handle_signal(signum: int, frame: Any) -> None:
        stop_event.set()
        try:
            _stop_event_targets(stop_event)
        except Exception:
            pass

    for sig in (signal.SIGTERM, signal.SIGINT):
        try:
            signal.signal(sig, _handle_signal)
        except (ValueError, OSError):
            pass

    # Parent watchdog: if the bridge dies abruptly, stop instead of becoming
    # an orphaned engine process.
    def _watch_parent() -> None:
        while True:
            time.sleep(1.0)
            try:
                ppid = os.getppid()
            except OSError:
                ppid = 0
            if ppid != parent_pid:
                stop_event.set()
                try:
                    _stop_event_targets(stop_event)
                except Exception:
                    pass
                time.sleep(5.0)
                try:
                    pgid = os.getpgrp()
                    if pgid == os.getpid() and pgid > 1 and pgid != parent_pgid:
                        os.killpg(pgid, signal.SIGKILL)
                    else:
                        os.kill(os.getpid(), signal.SIGKILL)
                except Exception:
                    os._exit(1)
                return

    threading.Thread(target=_watch_parent, name="alas-bridge-parent-watch", daemon=True).start()

    exit_code = 0
    reason_logged = False
    logger = None
    try:
        # Upstream imports chdir to the Alas root at import time (module.logger
        # and deploy.logger, pulled in via module.webui on the first
        # module.base.base import). Pre-import both, then restore CWD so
        # relative paths stay anchored to the runtime root.
        original_cwd = os.getcwd()
        from module.logger import logger as _logger  # type: ignore[import-not-found]
        from module.logger import set_file_logger, set_func_logger  # type: ignore[import-not-found]

        logger = _logger
        _restore_cwd(original_cwd)
        try:
            import deploy.logger  # type: ignore[import-not-found]  # noqa: F401
        except Exception:
            pass
        _restore_cwd(original_cwd)

        # Replace upstream stdout/file handlers with: (1) the runtime log
        # file for this instance, (2) ANSI renderables streamed to the parent.
        try:
            logger.handlers = []
        except Exception:
            pass
        try:
            set_file_logger(name=config_name)
        except Exception:
            pass

        render_console = ansi.make_console()

        def _emit(renderable: Any) -> None:
            text = ansi.render_ansi(renderable, console=render_console)
            if not text:
                return
            try:
                log_queue.put_nowait({"ansi": text})
            except Exception:
                pass

        set_func_logger(_emit)

        # Upstream fork hook (when present) publishes scheduler snapshots on
        # task transitions; our BridgedAlas overrides do the same on upstream.
        try:
            from module.config.config import set_scheduler_publisher  # type: ignore

            set_scheduler_publisher(lambda snapshot: scheduler_queue.put_nowait(snapshot))
        except Exception:
            pass

        _stop_event_targets(stop_event)

        logger.info(f"Bridge runner starting instance `{config_name}` func `{func}`")

        if func == "alas" or func in available_funcs():
            BridgedAlas = _load_bridged_alas(scheduler_queue, logger, parent_pid)
            _stop_event_targets(stop_event)
            app = BridgedAlas(config_name=config_name)
            try:
                app.stop_event = stop_event
            except Exception:
                pass
            if func == "alas":
                app.loop()
            else:
                app.run(_snake_case(func), skip_first_screenshot=True)
        elif func in mod_dict():
            from module.submodule.submodule import load_mod  # type: ignore

            mod = load_mod(func)
            if mod is None:
                raise RuntimeError(f"Cannot load submodule '{func}'")
            if hasattr(mod, "set_stop_event"):
                mod.set_stop_event(stop_event)
            mod.loop(config_name)
        elif func in mod_func_dict():
            mod_name = mod_func_dict()[func]
            from module.submodule.submodule import load_mod  # type: ignore

            mod = load_mod(mod_name)
            if mod is None:
                raise RuntimeError(f"Cannot load submodule '{mod_name}'")
            getattr(mod, _snake_case(func))(config_name)
        else:
            logger.critical(f"No function matched: {func}")
            exit_code = 1

        if exit_code == 0 and logger is not None and not reason_logged:
            logger.info(f"[{config_name}] exited. Reason: Finish")
    except SystemExit as exc:
        code = exc.code
        if code is None:
            exit_code = 0
        elif isinstance(code, int):
            exit_code = code
        else:
            exit_code = 1
    except BaseException as exc:
        exit_code = 1
        try:
            if logger is not None:
                logger.exception(exc)
                logger.critical(f"[{config_name}] exited. Reason: Error")
            else:
                print(f"[{config_name}] crashed: {exc!r}", file=sys.stderr)
        except Exception:
            pass
    finally:
        try:
            if logger is not None:
                logger.info(f"[{config_name}] exited (exit code {exit_code})")
        except Exception:
            pass
        for q in (log_queue, scheduler_queue):
            try:
                q.close()
                q.join_thread()
            except Exception:
                pass
        if exit_code:
            sys.exit(exit_code)


# ---------------------------------------------------------------------------
# Parent-process side
# ---------------------------------------------------------------------------


def _plain_tail(ansi_text: str) -> str:
    return ansi.strip_ansi(ansi_text).strip()


class InstanceRunner:
    """Lifecycle of one engine child process and its queues."""

    def __init__(self, name: str, mod: str | None, settings: BridgeSettings, hub: EventHub):
        self.name = name
        self.mod = mod
        self.settings = settings
        self.hub = hub
        self._lock = threading.RLock()
        self._process: Any = None
        self._log_queue: Any = None
        self._scheduler_queue: Any = None
        self._watcher: threading.Thread | None = None
        self._exited: threading.Event | None = None
        self._running_func: str | None = None
        self._state = STATE_IDLE
        self._stop_requested = False
        self._last_log_plain = ""
        self._last_reason: str | None = None
        self._started_at: float | None = None

    # -- properties -----------------------------------------------------

    @property
    def alive(self) -> bool:
        process = self._process
        if process is None:
            return False
        try:
            return bool(process.is_alive())
        except Exception:
            return False

    @property
    def running_func(self) -> str | None:
        with self._lock:
            if not self.alive:
                return None
            return self._running_func

    @property
    def pid(self) -> int | None:
        with self._lock:
            if not self.alive:
                return None
            return self._process.pid

    @property
    def state(self) -> int:
        with self._lock:
            if self.alive:
                return STATE_RUNNING
            return self._state

    def status_payload(self) -> dict[str, Any]:
        with self._lock:
            alive = self.alive
            return {
                "state": STATE_RUNNING if alive else self._state,
                "alive": alive,
                "running_func": self._running_func if alive else None,
                "pid": self._process.pid if alive and self._process is not None else None,
                "mod": self.mod,
            }

    def _publish_status(self) -> None:
        try:
            self.hub.publish_status(self.name, self.status_payload())
        except Exception:
            pass

    # -- start / stop ---------------------------------------------------

    def _func_matches(self, expected: str | None) -> bool:
        if expected is None:
            return True
        if expected in ("scheduler", "alas"):
            # Main-loop alias: "alas" on plain instances, the mod name on mod
            # instances (payload fork starts get_config_mod(config_name)).
            if self._running_func == "alas":
                return True
            return self.mod is not None and self._running_func == self.mod
        return expected == self._running_func

    def start(self, target: str) -> dict[str, Any]:
        with self._lock:
            if self.alive:
                raise AlreadyRunning(
                    f"Instance {self.name} is already running (running_func={self._running_func})"
                )
            old_process = self._process
            old_watcher = self._watcher
            if old_process is not None:
                try:
                    old_process.join(timeout=0.5)
                except Exception:
                    pass
            if old_watcher is not None and old_watcher.is_alive() and old_watcher is not threading.current_thread():
                old_watcher.join(timeout=1.0)
            self._process = None
            self._log_queue = None
            self._scheduler_queue = None
            self._watcher = None

            ctx = multiprocessing.get_context("spawn")
            log_queue = ctx.Queue()
            scheduler_queue = ctx.Queue()
            exited = threading.Event()
            process = ctx.Process(
                target=_child_entry,
                args=(self.name, target, log_queue, scheduler_queue, os.getpid()),
                name=f"alas-engine-{self.name}",
                daemon=False,
            )
            process.start()
            self._log_queue = log_queue
            self._scheduler_queue = scheduler_queue
            self._process = process
            self._exited = exited
            self._running_func = target
            self._state = STATE_RUNNING
            self._stop_requested = False
            self._last_log_plain = ""
            self._last_reason = None
            self._started_at = time.time()
            watcher = threading.Thread(
                target=self._watch,
                args=(process, log_queue, scheduler_queue, exited),
                name=f"alas-watch-{self.name}",
                daemon=True,
            )
            self._watcher = watcher
            watcher.start()
            payload = self.status_payload()
        self._publish_status()
        return {"ok": True, "alive": True, "pid": payload["pid"], "running_func": target, "state": STATE_RUNNING}

    def stop(self, expected_func: str | None = None) -> dict[str, Any]:
        with self._lock:
            if expected_func is not None and not self._func_matches(expected_func):
                raise FuncMismatch(
                    f"Instance {self.name} is running `{self._running_func}`, not `{expected_func}`"
                )
            process = self._process
            exited = self._exited
            if process is None or not self.alive:
                return {"ok": True, "alive": False, "stopped": False, "running_func": None}
            self._stop_requested = True
            running_func = self._running_func
            pid = process.pid

        target_group, target_pid = self._safe_target(process, pid)
        self._send_signal(target_group, target_pid, signal.SIGTERM)
        deadline = time.monotonic() + max(self.settings.stop_grace_seconds, 0.0)
        while time.monotonic() < deadline:
            if exited is not None and exited.wait(timeout=0.05):
                break
            time.sleep(0.02)
        if exited is not None and not exited.is_set():
            self._send_signal(target_group, target_pid, signal.SIGKILL)
            exited.wait(timeout=5.0)
        with self._lock:
            if self._process is process and process.is_alive():
                # Watcher may still be reaping; give it one more moment.
                try:
                    process.join(timeout=1.0)
                except Exception:
                    pass
        return {
            "ok": True,
            "alive": self.alive,
            "stopped": True,
            "running_func": running_func,
        }

    @staticmethod
    def _safe_target(process: Any, pid: int | None) -> tuple[int | None, int | None]:
        if not pid:
            return None, None
        pgid = None
        try:
            pgid = os.getpgid(pid)
        except ProcessLookupError:
            return None, None
        except OSError:
            pgid = None
        safe_group = None
        try:
            own_pid = os.getpid()
            own_pgid = os.getpgrp()
        except OSError:
            own_pid, own_pgid = -1, -1
        # Only signal the process group when the child is its leader and the
        # group is not ours (never kill the bridge or an unrelated process).
        if pgid == pid and pid > 1 and pid != own_pid and pgid != own_pgid:
            safe_group = pgid
        return safe_group, pid

    @staticmethod
    def _send_signal(pgid: int | None, pid: int | None, sig: int) -> None:
        if pgid is not None:
            try:
                os.killpg(pgid, sig)
                return
            except ProcessLookupError:
                return
            except PermissionError:
                pass
        if pid:
            try:
                os.kill(pid, sig)
            except (ProcessLookupError, PermissionError):
                pass

    # -- watcher / queues ----------------------------------------------

    def _drain_once(self, log_queue: Any, scheduler_queue: Any, limit: int = 200) -> int:
        count = 0
        for _ in range(limit):
            try:
                item = log_queue.get_nowait()
            except (queue.Empty, OSError, ValueError):
                break
            except Exception:
                break
            count += 1
            text = item.get("ansi") if isinstance(item, dict) else str(item)
            if not text:
                continue
            plain = _plain_tail(text)
            self._last_log_plain = plain
            match = _REASON_RE.search(plain)
            if match is not None:
                self._last_reason = match.group(1)
            try:
                self.hub.publish_log(self.name, text)
            except Exception:
                pass
        for _ in range(limit):
            try:
                snapshot = scheduler_queue.get_nowait()
            except (queue.Empty, OSError, ValueError):
                break
            except Exception:
                break
            count += 1
            if isinstance(snapshot, dict) and "pending" in snapshot:
                try:
                    self.hub.publish_scheduler(self.name, snapshot)
                except Exception:
                    pass
        return count

    def _watch(self, process: Any, log_queue: Any, scheduler_queue: Any, exited: threading.Event) -> None:
        try:
            while True:
                self._drain_once(log_queue, scheduler_queue)
                try:
                    process.join(timeout=0.1)
                except Exception:
                    time.sleep(0.1)
                if not process.is_alive():
                    break
            # Final drain: the child's queue feeder thread flushes on exit;
            # give it a bounded window to deliver the last lines.
            quiet = 0
            deadline = time.monotonic() + 2.0
            while time.monotonic() < deadline:
                got = self._drain_once(log_queue, scheduler_queue)
                if got:
                    quiet = 0
                else:
                    quiet += 1
                    if quiet >= 4:
                        break
                time.sleep(0.05)
            try:
                exitcode = process.exitcode
            except Exception:
                exitcode = None
            self._finalize(process, exitcode)
        finally:
            for q in (log_queue, scheduler_queue):
                try:
                    q.close()
                except Exception:
                    pass
                try:
                    q.cancel_join_thread()
                except Exception:
                    pass
            exited.set()

    def _finalize(self, process: Any, exitcode: int | None) -> None:
        with self._lock:
            if self._process is not process:
                return
            stop_requested = self._stop_requested
            last_plain = self._last_log_plain
            last_reason = self._last_reason
            name = self.name
        reason_match: Any = last_reason
        if last_reason:
            reason = last_reason
        else:
            match = _REASON_RE.search(last_plain)
            if match is not None:
                reason_match = match.group(1)
                reason = match.group(1)
            elif stop_requested:
                reason = "Manual stop"
            elif exitcode == 0:
                reason = "Finish"
            else:
                reason = f"Error (exit code {exitcode})"
        if reason_match is None:
            try:
                self.hub.publish_log(name, f"[{name}] exited. Reason: {reason}")
            except Exception:
                pass
        if reason == "Update":
            state = STATE_UPDATE
        elif reason in ("Manual stop", "Finish"):
            state = STATE_IDLE
        else:
            state = STATE_ERROR
        with self._lock:
            if self._process is not process:
                return
            self._state = state
            self._process = None
            self._running_func = None
            self._log_queue = None
            self._scheduler_queue = None
            self._watcher = None
            self._started_at = None
            self._stop_requested = False
        try:
            latest = self.hub.latest_scheduler(name)
            if latest is not None and latest.get("current") is not None:
                self.hub.publish_scheduler(
                    name,
                    {
                        "current": None,
                        "pending": latest.get("pending", []),
                        "waiting": latest.get("waiting", []),
                    },
                )
        except Exception:
            pass
        self._publish_status()


class ProcessManager:
    """Per-app runtime map of :class:`InstanceRunner` objects."""

    def __init__(self, settings: BridgeSettings, hub: EventHub):
        self.settings = settings
        self.hub = hub
        self._lock = threading.RLock()
        self._runners: dict[str, InstanceRunner] = {}

    def _runner(self, name: str, mod: str | None) -> InstanceRunner:
        with self._lock:
            runner = self._runners.get(name)
            if runner is None:
                runner = InstanceRunner(name, mod, self.settings, self.hub)
                self._runners[name] = runner
            else:
                runner.mod = mod
            return runner

    def peek(self, name: str) -> InstanceRunner | None:
        with self._lock:
            return self._runners.get(name)

    def names(self) -> list[str]:
        with self._lock:
            return list(self._runners)

    def start(self, name: str, target: str, mod: str | None) -> dict[str, Any]:
        runner = self._runner(name, mod)
        self.hub.unblock_instance(name)
        return runner.start(target)

    def stop(self, name: str, expected_func: str | None = None) -> dict[str, Any]:
        runner = self.peek(name)
        if runner is None:
            return {"ok": True, "alive": False, "stopped": False, "running_func": None}
        return runner.stop(expected_func)

    def forget(self, name: str) -> None:
        """Stop and drop all bookkeeping for a deleted/renamed instance (M4)."""

        with self._lock:
            runner = self._runners.pop(name, None)
        if runner is not None:
            try:
                runner.stop(None)
            except Exception:
                pass
        self.hub.forget_instance(name)

    def status(self, name: str, mod: str | None) -> dict[str, Any]:
        runner = self.peek(name)
        if runner is None:
            return {
                "name": name,
                "state": STATE_IDLE,
                "alive": False,
                "running_func": None,
                "pid": None,
                "mod": mod,
            }
        payload = runner.status_payload()
        payload["name"] = name
        return payload

    def all_statuses(self, records: list[InstanceRecord]) -> list[dict[str, Any]]:
        return [self.status(record.name, record.mod) for record in records]

    def shutdown(self) -> None:
        with self._lock:
            runners = list(self._runners.values())
        for runner in runners:
            try:
                runner.stop(None)
            except Exception:
                pass


def resolve_start_target(observer: Any, name: str, func: str | None) -> tuple[str, str | None]:
    """Validate an instance/func start request (audit H1).

    Returns ``(target, mod)`` where ``target`` is the concrete runner func
    (``"alas"``, the mod name for a mod main loop, or a whitelisted tool).
    Raises :class:`InstanceNotFound` (404) or :class:`InvalidFunc` (400).
    """

    mod = observer.require_instance(name)
    if func is None:
        return (mod or "alas"), mod
    text = str(func).strip()
    if text == "" or text == "scheduler":
        return (mod or "alas"), mod
    valid = valid_start_funcs()
    if text not in valid:
        raise InvalidFunc(f"No function matched: {func}")
    return text, mod
