"""Shared helpers and fakes for the ALAS bridge test suite.

Nothing in this module imports the real ALAS engine: unit tests run against a
throwaway runtime-projection tree built from the fixture builders below, the
engine child process is faked through an injected ``multiprocessing`` context,
and the handful of tests that exercise real subprocesses use a tiny fake
``module`` package tree written into ``tmp_path``.
"""

from __future__ import annotations

import copy
import http.client
import json
import queue
import signal
import socket
import threading
import time
from dataclasses import dataclass
from pathlib import Path
from types import SimpleNamespace
from typing import Any

# Token used by in-process fixtures. Live servers get their own per-test port.
TOKEN = "test-token-4f9c2a7b8e1d6035"

# The user's live legacy ALAS and the concurrent gate worker own these ports:
# tests must never bind them.
FORBIDDEN_PORTS = frozenset({22267, 22367})


def free_port() -> int:
    """Allocate an OS-assigned free loopback port, never a forbidden one."""

    for _ in range(10):
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
            sock.bind(("127.0.0.1", 0))
            port = int(sock.getsockname()[1])
        if port not in FORBIDDEN_PORTS:
            return port
    raise RuntimeError("could not allocate a free port outside FORBIDDEN_PORTS")


# ---------------------------------------------------------------------------
# Runtime projection fixtures (schema / config files only, no upstream code)
# ---------------------------------------------------------------------------


def write_json(path: Path, data: Any) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(data, ensure_ascii=False, indent=2), encoding="utf-8")


def set_path(cfg: dict[str, Any], path: str, value: Any) -> None:
    keys = path.split(".")
    node: Any = cfg
    for key in keys[:-1]:
        node = node.setdefault(key, {})
    node[keys[-1]] = value


def scheduler_block(command: str) -> dict[str, Any]:
    return {
        "Enable": {"type": "checkbox", "value": False, "option": [True, False]},
        "NextRun": {"type": "datetime", "value": "2020-01-01 00:00:00", "validate": "datetime"},
        "Command": {"type": "input", "value": command, "display": "hide"},
        "SuccessInterval": {"type": "input", "value": 0, "display": "hide"},
        "FailureInterval": {"type": "input", "value": 0, "display": "hide"},
        "ServerUpdate": {"type": "input", "value": "04:00", "display": "hide"},
    }


def build_schema_args() -> dict[str, Any]:
    """Schema mirroring the real ALAS args.json shape for the tested tasks."""

    return {
        "Alas": {
            "Emulator": {
                "Serial": {"type": "input", "value": "auto", "valuetype": "str"},
                "PackageName": {
                    "type": "select",
                    "value": "auto",
                    "option": [
                        "auto",
                        "com.bilibili.azurlane",
                        "com.YoStarEN.AzurLane",
                        "com.YoStarJP.AzurLane",
                        "com.hkmanjuu.azurlane.gp",
                    ],
                    "option_cn": ["auto", "com.bilibili.azurlane", "com.bilibili.blhx.mi"],
                    "option_en": ["auto", "com.YoStarEN.AzurLane"],
                    "option_jp": ["auto", "com.YoStarJP.AzurLane"],
                    "option_tw": ["auto", "com.hkmanjuu.azurlane.gp"],
                },
                "ServerName": {
                    "type": "select",
                    "value": "disabled",
                    "option": ["disabled", "cn", "en", "jp", "tw"],
                    "option_cn": ["disabled", "cn"],
                    "option_en": ["disabled", "en"],
                },
                "ScreenshotMethod": {
                    "type": "select",
                    "value": "auto",
                    "option": ["auto", "a", "b"],
                    "option_en": ["a"],
                    "option_bold": ["a"],
                },
            },
            "Optimization": {
                "TaskHoardingDuration": {"type": "input", "value": 0, "valuetype": "int"},
            },
            "Error": {
                "OnePushConfig": {"type": "textarea", "value": "provider: null", "valuetype": "str"},
                "HandleError": {"type": "checkbox", "value": True, "option": [True, False]},
            },
        },
        "Daily": {
            "Scheduler": scheduler_block("Daily"),
            "Daily": {
                "Test": {"type": "select", "value": "main", "option": ["main", "event"]},
                "Count": {"type": "input", "value": 3, "valuetype": "int"},
                "Rate": {"type": "input", "value": 1.5, "valuetype": "float"},
                "Flag": {"type": "checkbox", "value": False, "option": [True, False]},
                "Name": {"type": "input", "value": "", "valuetype": "str"},
                "Locked": {"type": "lock", "value": "locked"},
                "Hidden": {"type": "input", "value": "hidden", "display": "hide"},
                "Special": {"type": "stored", "value": "x", "display": "hide"},
            },
        },
        "Event": {
            "Scheduler": scheduler_block("Event"),
            "Event": {"Stage": {"type": "select", "value": "A", "option": ["A", "B"]}},
        },
        "Main": {
            "Scheduler": scheduler_block("Main"),
            "Main": {"Stage": {"type": "select", "value": "1", "option": ["1", "2"]}},
        },
        "Emotion": {
            "Emotion": {"Value": {"type": "input", "value": 0, "valuetype": "int"}},
        },
    }


def build_schema_menu() -> dict[str, Any]:
    return {
        "Alas": {"Emulator": "Emulator", "Optimization": "Optimization", "Error": "Error"},
        "Daily": {"Scheduler": "Scheduler", "Daily": "Daily"},
        "Event": {"Scheduler": "Scheduler", "Event": "Event"},
        "Main": {"Scheduler": "Scheduler", "Main": "Main"},
        "Emotion": {"Emotion": "Emotion"},
    }


def build_mod_schema_args(mod: str) -> dict[str, Any]:
    if mod == "maa":
        return {
            "MaaCopilot": {
                "Scheduler": scheduler_block("MaaCopilot"),
                "MaaCopilot": {"Stage": {"type": "input", "value": "", "valuetype": "str"}},
            }
        }
    return {
        "Fpy": {
            "Scheduler": scheduler_block("FpyBattle"),
            "FpyBattle": {"Count": {"type": "input", "value": 1, "valuetype": "int"}},
        }
    }


def build_mod_config(mod: str) -> dict[str, Any]:
    if mod == "maa":
        return {
            "MaaCopilot": {
                "Scheduler": {"Enable": True, "NextRun": "2020-01-01 00:00:00", "Command": "MaaCopilot"},
                "MaaCopilot": {"Stage": "1-1"},
            }
        }
    return {
        "Fpy": {
            "Scheduler": {"Enable": True, "NextRun": "2020-01-01 00:00:00", "Command": "FpyBattle"},
            "FpyBattle": {"Count": 2},
        }
    }


def build_template_config() -> dict[str, Any]:
    return {
        "Alas": {
            "Emulator": {
                "Serial": "emulator-5554",
                "PackageName": "auto",
                "ServerName": "disabled",
            },
            "Optimization": {"TaskHoardingDuration": 0},
            "Error": {"OnePushConfig": "provider: null", "HandleError": True},
        },
        "Daily": {
            "Scheduler": {"Enable": False, "NextRun": "2020-01-01 00:00:00"},
            "Daily": {"Test": "main", "Count": 3},
        },
        "Event": {
            "Scheduler": {"Enable": False, "NextRun": "2020-01-01 00:00:00"},
            "Event": {"Stage": "A"},
        },
        "Main": {
            "Scheduler": {"Enable": False, "NextRun": "2020-01-01 00:00:00"},
            "Main": {"Stage": "1"},
        },
    }


def build_instance_config(overrides: dict[str, Any] | None = None) -> dict[str, Any]:
    cfg = copy.deepcopy(build_template_config())
    set_path(cfg, "Alas.Emulator.Serial", "127.0.0.1:5555")
    set_path(cfg, "Alas.Error.OnePushConfig", "provider: null")
    for path, value in (overrides or {}).items():
        set_path(cfg, path, value)
    return cfg


def build_runtime_tree(
    root: Path,
    *,
    instances: dict[str, dict[str, Any]] | None = None,
    with_instance: bool = True,
) -> Path:
    """Create a runtime projection tree with schema/config fixtures under ``root``."""

    root.mkdir(parents=True, exist_ok=True)
    write_json(root / "module/config/argument/args.json", build_schema_args())
    write_json(root / "module/config/argument/menu.json", build_schema_menu())
    write_json(root / "module/config/i18n/zh-CN.json", {"Alas": {"Emulator": {"Serial": "模拟器"}}})
    write_json(root / "module/config/i18n/en-US.json", {"Alas": {"Emulator": {"Serial": "Emulator"}}})
    priority = root / "module/config/config_manual.py"
    priority.parent.mkdir(parents=True, exist_ok=True)
    priority.write_text('SCHEDULER_PRIORITY = """\n    Daily > Event > Main\n"""\n', encoding="utf-8")
    for mod, mod_dir in (("maa", "AlasMaaBridge"), ("fpy", "AlasFpyBridge")):
        base = root / f"submodule/{mod_dir}/module/config/argument"
        write_json(base / "args.json", build_mod_schema_args(mod))
        write_json(base / "menu.json", {"task": {"Scheduler": "Scheduler"}})
    write_json(root / "config/template.json", build_template_config())
    (root / "log").mkdir(parents=True, exist_ok=True)
    if with_instance:
        write_json(root / "config/alas.json", build_instance_config())
    for name, cfg in (instances or {}).items():
        write_json(root / "config" / f"{name}.json", cfg)
    return root


# ---------------------------------------------------------------------------
# Fake upstream package tree (only for tests that must exercise imports)
# ---------------------------------------------------------------------------


def fake_upstream_files() -> dict[str, str]:
    return {
        "alas.py": (
            "from module.alas import AzurLaneAutoScript\n"
            "__all__ = ['AzurLaneAutoScript']\n"
        ),
        "module/__init__.py": "",
        "module/logger.py": '''\
import os
import threading

# Mirror upstream module.logger, which chdirs to the Alas root at import time.
os.chdir(os.path.join(os.path.dirname(__file__), ".."))

_LOCK = threading.Lock()
_func_logger = None
_file_logger = None


class _Logger:
    def __init__(self):
        self.handlers = []
        self.lines = []

    def _record(self, level, msg):
        line = f"{level} | {msg}"
        with _LOCK:
            self.lines.append(line)
        if _func_logger is not None:
            try:
                _func_logger(line)
            except Exception:
                pass

    def info(self, msg):
        self._record("INFO", msg)

    def warning(self, msg):
        self._record("WARNING", msg)

    def error(self, msg):
        self._record("ERROR", msg)

    def critical(self, msg):
        self._record("CRITICAL", msg)

    def exception(self, exc):
        self._record("ERROR", repr(exc))


logger = _Logger()


def set_func_logger(func):
    global _func_logger
    _func_logger = func


def set_file_logger(name=None, **kwargs):
    global _file_logger
    _file_logger = name
    return name
''',
        "deploy/__init__.py": "",
        "deploy/logger.py": '''\
import os

# Mirror upstream deploy.logger, which chdirs to the Alas root at import time.
os.chdir(os.path.join(os.path.dirname(__file__), ".."))
''',
        "module/webui/__init__.py": '''\
import deploy.logger  # noqa: F401
''',
        "module/base/__init__.py": "",
        "module/base/base.py": '''\
import module.webui  # noqa: F401
''',
        "module/alas.py": '''\
import os
import threading

import module.base.base  # noqa: F401


class _Task:
    def __init__(self, command="Task", next_run="2020-01-01 00:00:00"):
        self.command = command
        self.next_run = next_run


class _Config:
    def __init__(self):
        self.task = _Task("Main")
        self.pending_task = [_Task("Daily")]
        self.waiting_task = [_Task("Event", "2099-01-01 00:00:00")]


class AzurLaneAutoScript:
    stop_event = threading.Event()

    def __init__(self, config_name="alas"):
        self.config_name = config_name
        self.config = _Config()
        self.calls = []

    def get_next_task(self):
        self.calls.append("get_next_task")
        return _Task("Daily")

    def wait_until(self, future):
        self.calls.append("wait_until")

    def loop(self):
        from module.logger import logger
        logger.info("fake loop started")
        logger.info("fake loop cwd %s" % os.getcwd())
        self.get_next_task()
        self.wait_until(None)
        self.stop_event.wait(timeout=10.0)
        logger.info("[%s] exited. Reason: Finish" % self.config_name)

    def run(self, func, skip_first_screenshot=True):
        from module.logger import logger
        logger.info("fake run %s" % func)
''',
        "module/config/__init__.py": "",
        "module/config/config.py": '''\
scheduler_publisher = None


class AzurLaneConfig:
    stop_event = None


def set_scheduler_publisher(fn):
    global scheduler_publisher
    scheduler_publisher = fn
''',
        "module/config/server.py": '''\
_MAP = {"com.YoStarJP.AzurLane": "jp", "com.YoStarEN.AzurLane": "en"}


def to_server(value):
    return _MAP.get(str(value), "cn")
''',
        "module/submodule/__init__.py": "",
        "module/submodule/utils.py": '''\
MOD_DICT = {"maa": "AlasMaaBridge", "fpy": "AlasFpyBridge"}
MOD_FUNC_DICT = {"MaaCopilot": "maa", "FpyBattle": "fpy", "FpyBenchmark": "fpy", "FpyCall": "fpy"}


def get_available_func():
    return ["Daemon", "OpsiDaemon", "GameManager"]
''',
        "module/submodule/submodule.py": '''\
class _Mod:
    def __init__(self):
        self.calls = []

    def set_stop_event(self, ev):
        self.calls.append(("stop_event", ev))

    def loop(self, config_name):
        self.calls.append(("loop", config_name))

    def maa_copilot(self, config_name):
        self.calls.append(("maa_copilot", config_name))

    def fpy_battle(self, config_name):
        self.calls.append(("fpy_battle", config_name))


_mod = _Mod()


def load_mod(name):
    return _mod
''',
        "module/notify.py": '''\
import os

# Mirror upstream module.logger, which chdirs at import time.
os.chdir("/")
print("FAKE-NOTIFY-IMPORT-STDOUT")

CALLS = []


def handle_notify(config_text, title=None, content=None):
    CALLS.append({"config": config_text, "title": title, "content": content})
    print("FAKE-NOTIFY-PRINT-STDOUT")
    return "fail" not in config_text
''',
    }


def write_fake_upstream(root: Path) -> Path:
    for rel, content in fake_upstream_files().items():
        path = root / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content, encoding="utf-8")
    return root


def link_upstream_tree(upstream: Path, runtime: Path) -> Path:
    """Symlink every upstream entry except ``config``/``log``/``.git`` into runtime."""

    runtime.mkdir(parents=True, exist_ok=True)
    for entry in upstream.iterdir():
        if entry.name in ("config", "log", ".git", "runtime"):
            continue
        target = runtime / entry.name
        if target.exists() or target.is_symlink():
            continue
        target.symlink_to(entry)
    (runtime / "config").mkdir(parents=True, exist_ok=True)
    (runtime / "log").mkdir(parents=True, exist_ok=True)
    return runtime


# ---------------------------------------------------------------------------
# Fake multiprocessing context for runner / ProcessManager tests
# ---------------------------------------------------------------------------


class FakeQueue:
    def __init__(self) -> None:
        self.items: list[Any] = []
        self.closed = False
        self.joined = False
        self.cancelled = False

    def put_nowait(self, item: Any) -> None:
        self.items.append(item)

    def get_nowait(self) -> Any:
        if not self.items:
            raise queue.Empty
        return self.items.pop(0)

    def close(self) -> None:
        self.closed = True

    def join_thread(self) -> None:
        self.joined = True

    def cancel_join_thread(self) -> None:
        self.cancelled = True


class FakeProcess:
    """In-process stand-in for a ``multiprocessing.Process`` engine child."""

    def __init__(self, pid: int, *, ignore_sigterm: bool = False) -> None:
        self.pid = pid
        self.ignore_sigterm = ignore_sigterm
        self.name: str | None = ""
        self.daemon: bool | None = False
        self.target: Any = None
        self.args: tuple[Any, ...] = ()
        self.exitcode: int | None = None
        self.started = False
        self._alive = False
        self._done = threading.Event()

    def start(self) -> None:
        self.started = True
        self._alive = True

    def is_alive(self) -> bool:
        return self._alive

    def join(self, timeout: float | None = None) -> None:
        if self._alive:
            self._done.wait(timeout)

    def terminate(self, exitcode: int = 0) -> None:
        self._alive = False
        self.exitcode = exitcode
        self._done.set()


class FakeEngine:
    """Injected ``multiprocessing`` context + signal router for the runner."""

    def __init__(self) -> None:
        self._pending: list[FakeProcess] = []
        self.processes: list[FakeProcess] = []
        self.queues: list[FakeQueue] = []
        self.signals: list[tuple[int | None, int | None, int]] = []
        self._next_pid = 410000
        self.multiprocessing = SimpleNamespace(get_context=lambda method="spawn": self)

    def queue_process(self, *, ignore_sigterm: bool = False) -> FakeProcess:
        pid = self._next_pid
        self._next_pid += 1
        proc = FakeProcess(pid=pid, ignore_sigterm=ignore_sigterm)
        self._pending.append(proc)
        return proc

    # -- multiprocessing context API -----------------------------------
    def Queue(self) -> FakeQueue:
        q = FakeQueue()
        self.queues.append(q)
        return q

    def Process(self, *, target: Any = None, args: tuple[Any, ...] = (), name: str | None = None,
                daemon: bool | None = None, **kwargs: Any) -> FakeProcess:
        if not self._pending:
            raise AssertionError("FakeEngine: no queued process for this start()")
        proc = self._pending.pop(0)
        proc.target = target
        proc.args = args
        proc.name = name
        proc.daemon = daemon
        self.processes.append(proc)
        return proc

    # -- signal routing -------------------------------------------------
    def send_signal(self, pgid: int | None, pid: int | None, sig: int) -> None:
        self.signals.append((pgid, pid, sig))
        proc = next((p for p in self.processes if p.pid == pid and p.started), None)
        if proc is None:
            return
        if sig == signal.SIGTERM and not proc.ignore_sigterm:
            proc.terminate(exitcode=0)
        elif sig == signal.SIGKILL:
            proc.terminate(exitcode=-signal.SIGKILL)

    def live_processes(self) -> list[FakeProcess]:
        return [p for p in self.processes if p.is_alive()]


# ---------------------------------------------------------------------------
# SSE streaming client (raw http.client against a live ephemeral-port server)
# ---------------------------------------------------------------------------


@dataclass
class SseFrame:
    id: int | None
    event: str | None
    data: Any
    raw: list[str]


class SseStream:
    """Minimal Server-Sent-Events reader for tests."""

    def __init__(
        self,
        port: int,
        token: str = TOKEN,
        *,
        path: str = "/api/v1/events",
        headers: dict[str, str] | None = None,
        timeout: float = 5.0,
    ) -> None:
        self.conn = http.client.HTTPConnection("127.0.0.1", port, timeout=timeout)
        req_headers = {
            "Authorization": f"Bearer {token}",
            "Host": f"127.0.0.1:{port}",
            "Accept": "text/event-stream",
        }
        if headers:
            req_headers.update(headers)
        self.conn.request("GET", path, headers=req_headers)
        self.resp = self.conn.getresponse()
        self.status = self.resp.status
        self.error_payload: Any = None
        if self.status != 200:
            body = self.resp.read().decode("utf-8", "replace")
            try:
                self.error_payload = json.loads(body)
            except ValueError:
                self.error_payload = body
        self._event: str | None = None
        self._id: int | None = None
        self._data: list[str] = []
        self._raw: list[str] = []

    def read_frame(self) -> SseFrame:
        while True:
            line_bytes = self.resp.readline()
            if not line_bytes:
                raise EOFError("SSE stream closed by server")
            line = line_bytes.decode("utf-8", "replace").rstrip("\r\n")
            if line == "":
                if self._event is not None or self._data or self._raw:
                    frame = SseFrame(self._id, self._event, self._parse_data(), self._raw)
                    self._event = None
                    self._id = None
                    self._data = []
                    self._raw = []
                    return frame
                continue
            self._raw.append(line)
            if line.startswith(":"):
                continue
            field_name, _, value = line.partition(":")
            if value.startswith(" "):
                value = value[1:]
            if field_name == "event":
                self._event = value
            elif field_name == "id":
                self._id = int(value) if value.isdigit() else None
            elif field_name == "data":
                self._data.append(value)

    def _parse_data(self) -> Any:
        text = "\n".join(self._data)
        if not text:
            return None
        try:
            return json.loads(text)
        except ValueError:
            return text

    def read_frame_of(self, event_type: str, *, max_frames: int = 200) -> SseFrame:
        for _ in range(max_frames):
            frame = self.read_frame()
            if frame.event == event_type:
                return frame
        raise AssertionError(f"no {event_type!r} frame within {max_frames} frames")

    def close(self) -> None:
        try:
            self.resp.close()
        except Exception:
            pass
        try:
            self.conn.close()
        except Exception:
            pass

    def __enter__(self) -> SseStream:
        return self

    def __exit__(self, *exc: Any) -> None:
        self.close()


def raw_http(
    port: int,
    method: str,
    path: str,
    *,
    headers: dict[str, str] | None = None,
    json_body: Any = None,
    body: bytes | None = None,
    timeout: float = 5.0,
    include_host: bool = True,
) -> tuple[int, dict[str, str], bytes]:
    """One raw HTTP/1.1 request with full control over Host/Origin headers."""

    hdrs: dict[str, str] = dict(headers or {})
    payload = body
    if json_body is not None:
        payload = json.dumps(json_body).encode("utf-8")
        if not any(k.lower() == "content-type" for k in hdrs):
            hdrs["Content-Type"] = "application/json"
    if payload is not None and not any(k.lower() == "content-length" for k in hdrs):
        hdrs["Content-Length"] = str(len(payload))
    if include_host and not any(k.lower() == "host" for k in hdrs):
        hdrs["Host"] = f"127.0.0.1:{port}"
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=timeout)
    try:
        conn.putrequest(method, path, skip_host=True, skip_accept_encoding=True)
        for key, value in hdrs.items():
            conn.putheader(key, value)
        conn.endheaders(payload)
        resp = conn.getresponse()
        data = resp.read()
        out_headers = {key.lower(): value for key, value in resp.getheaders()}
        return resp.status, out_headers, data
    finally:
        conn.close()


# ---------------------------------------------------------------------------
# Live bridge server on an ephemeral port (for SSE and wire-level tests)
# ---------------------------------------------------------------------------


class LiveBridge:
    def __init__(
        self,
        runtime_root: Path,
        *,
        token: str = TOKEN,
        heartbeat_seconds: float = 0.05,
        stop_grace_seconds: float = 0.2,
        upstream_sha: str | None = "test-sha",
        ocr_backend: str = "cpu",
        ocr_model_dir: str | None = None,
        log_cache: int = 500,
        event_ring: int = 4000,
        settings_overrides: dict[str, Any] | None = None,
    ) -> None:
        import uvicorn

        from alas_bridge.app import create_app
        from alas_bridge.settings import BridgeSettings

        self.runtime_root = Path(runtime_root)
        sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        sock.bind(("127.0.0.1", 0))
        sock.listen(32)
        port = int(sock.getsockname()[1])
        if port in FORBIDDEN_PORTS:  # pragma: no cover - OS-assigned ephemeral port
            sock.close()
            raise RuntimeError(f"OS assigned forbidden port {port}")
        self.sock = sock
        self.port = port
        self.token = token
        kwargs: dict[str, Any] = {
            "token": token,
            "port": port,
            "runtime_root": self.runtime_root,
            "heartbeat_seconds": heartbeat_seconds,
            "stop_grace_seconds": stop_grace_seconds,
            "upstream_sha": upstream_sha,
            "ocr_backend": ocr_backend,
            "ocr_model_dir": ocr_model_dir,
            "log_cache": log_cache,
            "event_ring": event_ring,
        }
        if settings_overrides:
            kwargs.update(settings_overrides)
        self.settings = BridgeSettings(**kwargs)
        self.app = create_app(self.settings)
        self.ctx = self.app.state.ctx
        config = uvicorn.Config(self.app, log_level="warning", access_log=False, lifespan="off")
        self.server = uvicorn.Server(config)
        self._thread = threading.Thread(
            target=self.server.run,
            kwargs={"sockets": [sock]},
            name="test-live-bridge",
            daemon=True,
        )
        self._thread.start()
        deadline = time.monotonic() + 10.0
        while not self.server.started and time.monotonic() < deadline:
            if not self._thread.is_alive():
                raise RuntimeError("uvicorn thread exited before startup")
            time.sleep(0.01)
        if not self.server.started:
            self.stop()
            raise RuntimeError("uvicorn did not start in time")

    def stop(self) -> None:
        self.server.should_exit = True
        self._thread.join(timeout=5.0)
        try:
            self.sock.close()
        except OSError:
            pass

    def __enter__(self) -> LiveBridge:
        return self

    def __exit__(self, *exc: Any) -> bool:
        self.stop()
        return False
