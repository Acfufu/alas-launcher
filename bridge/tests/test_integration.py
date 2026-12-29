"""Real-upstream integration tests (auto-skip when sandbox/models are absent).

These tests exercise the patched AzurLaneAutoScript checkout and/or OCR model
weights. They are marked ``integration`` and skip cleanly on hosts (such as
CI) without the sandbox or models.

Environment overrides
---------------------
``ALAS_BRIDGE_TEST_SANDBOX``
    Patched upstream checkout root (default ``/tmp/alas-p0-verify/upstream``).
``ALAS_OCR_MODEL_DIR``
    OCR weights directory (default
    ``/Applications/AzurLaneAutoScript.app/Contents/AzurLaneAutoScript/bin/cnocr_models``).

The sandbox and model directory are treated as read-only: tests build a
runtime projection under pytest's temporary directory with real directories
and symlinked upstream files so upstream import-time ``os.chdir`` calls land
inside the projection, never in the sandbox.
"""

from __future__ import annotations

import json
import os
import secrets
import shutil
import subprocess
import sys
import time
from pathlib import Path
from typing import Any

import pytest

from support import FORBIDDEN_PORTS, free_port, raw_http

pytestmark = pytest.mark.integration

DEFAULT_SANDBOX = Path("/tmp/alas-p0-verify/upstream")
DEFAULT_MODELS_DIR = Path(
    "/Applications/AzurLaneAutoScript.app/Contents/AzurLaneAutoScript/bin/cnocr_models"
)
BRIDGE_ROOT = Path(__file__).resolve().parents[1]


# ---------------------------------------------------------------------------
# Sandbox / models discovery and runtime projection
# ---------------------------------------------------------------------------


def _resolve_sandbox() -> tuple[Path | None, str]:
    raw = os.environ.get("ALAS_BRIDGE_TEST_SANDBOX", "").strip()
    explicit = bool(raw)
    candidate = Path(raw).expanduser() if explicit else DEFAULT_SANDBOX
    source = "ALAS_BRIDGE_TEST_SANDBOX" if explicit else "default sandbox path"
    if not candidate.is_dir():
        return None, f"patched upstream sandbox not found: {candidate} ({source})"
    missing = [
        rel
        for rel in ("alas.py", "module/ocr/al_ocr.py")
        if not (candidate / rel).is_file()
    ]
    if missing:
        return None, f"sandbox {candidate} is missing {', '.join(missing)}"
    return candidate, ""


def _resolve_models_dir() -> tuple[Path | None, str]:
    raw = os.environ.get("ALAS_OCR_MODEL_DIR", "").strip()
    explicit = bool(raw)
    candidate = Path(raw).expanduser() if explicit else DEFAULT_MODELS_DIR
    source = "ALAS_OCR_MODEL_DIR" if explicit else "default models path"
    if not candidate.is_dir():
        return None, f"OCR model directory not found: {candidate} ({source})"
    nested = candidate / "azur_lane" / "azur_lane.onnx"
    flat = candidate / "azur_lane.onnx"
    if not nested.is_file() and not flat.is_file():
        return None, (
            f"OCR model directory {candidate} has no azur_lane.onnx "
            f"(checked {nested} and {flat})"
        )
    return candidate, ""


@pytest.fixture(scope="session")
def sandbox() -> Path:
    path, reason = _resolve_sandbox()
    if path is None:
        pytest.skip(reason)
    return path


@pytest.fixture(scope="session")
def models_dir() -> Path:
    path, reason = _resolve_models_dir()
    if path is None:
        pytest.skip(reason)
    return path


def _project_runtime(upstream: Path, runtime: Path) -> Path:
    """Create a runtime projection: real dirs, symlinked files, own config/log.

    Symlinking only leaf files (never directories) keeps any upstream
    ``os.chdir(os.path.dirname(__file__) / '..')`` inside ``runtime``.
    """

    runtime.mkdir(parents=True, exist_ok=True)
    config_src = upstream / "config"
    config_dst = runtime / "config"
    if config_src.is_dir():
        shutil.copytree(config_src, config_dst, symlinks=False, dirs_exist_ok=True)
    else:
        config_dst.mkdir(parents=True, exist_ok=True)
    (runtime / "log").mkdir(exist_ok=True)

    skip_top = {".git", "config", "log", "__pycache__", "runtime"}
    for root, dirs, files in os.walk(upstream):
        root_path = Path(root)
        rel_root = root_path.relative_to(upstream)
        if rel_root.parts and rel_root.parts[0] in skip_top:
            dirs[:] = []
            continue
        if rel_root.parts == ():
            dirs[:] = [name for name in dirs if name not in skip_top]
        else:
            dirs[:] = [name for name in dirs if name != "__pycache__"]
        for name in dirs:
            (runtime / rel_root / name).mkdir(parents=True, exist_ok=True)
        for name in files:
            if name.endswith(".pyc"):
                continue
            src = root_path / name
            dst = runtime / rel_root / name
            if dst.exists() or dst.is_symlink():
                continue
            dst.parent.mkdir(parents=True, exist_ok=True)
            dst.symlink_to(src)

    template = config_dst / "template.json"
    if template.is_file() and not (config_dst / "alas.json").exists():
        shutil.copyfile(template, config_dst / "alas.json")
    return runtime


@pytest.fixture(scope="session")
def runtime_projection(sandbox: Path, tmp_path_factory: pytest.TempPathFactory) -> Path:
    runtime = tmp_path_factory.mktemp("alas-runtime-projection")
    return _project_runtime(sandbox, runtime)


def _readonly_signature(root: Path) -> tuple[Any, ...]:
    entries: list[tuple[str, int, int]] = []
    for sub in ("config", "log"):
        base = root / sub
        if not base.is_dir():
            continue
        for path in sorted(base.rglob("*")):
            if path.is_file():
                stat = path.stat()
                entries.append((str(path.relative_to(root)), stat.st_size, stat.st_mtime_ns))
    pyc = sorted(str(p.relative_to(root)) for p in root.rglob("*.pyc"))
    return (tuple(entries), tuple(pyc))


def _subprocess_env(
    runtime: Path,
    *,
    models: Path | None = None,
    ocr_backend: str = "cpu",
) -> dict[str, str]:
    env = os.environ.copy()
    for key in (
        "ALAS_RUNTIME_JSON",
        "ALAS_BRIDGE_TOKEN",
        "ALAS_BRIDGE_PORT",
        "ALAS_BRIDGE_HOST",
        "ALAS_UPSTREAM_SHA",
        "ALAS_OCR_MODEL_DIR",
        "ALAS_OCR_BACKEND",
    ):
        env.pop(key, None)
    env["PYTHONPATH"] = os.pathsep.join([str(BRIDGE_ROOT), str(runtime)])
    env["PYTHONDONTWRITEBYTECODE"] = "1"
    env["ALAS_OCR_BACKEND"] = ocr_backend
    if models is not None:
        env["ALAS_OCR_MODEL_DIR"] = str(models)
    return env


def _tail(text: str, limit: int = 2000) -> str:
    if len(text) <= limit:
        return text
    return text[-limit:]


# ---------------------------------------------------------------------------
# Patched upstream import smoke
# ---------------------------------------------------------------------------


def test_patched_upstream_import_smoke(sandbox: Path, runtime_projection: Path) -> None:
    before = _readonly_signature(sandbox)
    env = _subprocess_env(runtime_projection)
    code = (
        "import alas\n"
        "import module.ocr.al_ocr as al_ocr\n"
        "assert al_ocr.AlOcr is not None\n"
        "print('IMPORT_OK', al_ocr.AlOcr.__name__)\n"
    )
    proc = subprocess.run(
        [sys.executable, "-B", "-c", code],
        cwd=runtime_projection,
        env=env,
        capture_output=True,
        text=True,
        timeout=120,
    )
    assert proc.returncode == 0, (
        f"import failed rc={proc.returncode}\nrc={proc.returncode}\n"
        f"stdout tail:\n{_tail(proc.stdout)}\nstderr tail:\n{_tail(proc.stderr)}"
    )
    assert "IMPORT_OK AlOcr" in proc.stdout, _tail(proc.stdout)
    assert _readonly_signature(sandbox) == before, "sandbox was modified by upstream import"


# ---------------------------------------------------------------------------
# Single ONNX OCR inference contract (CPU required, ANE optional)
# ---------------------------------------------------------------------------

_OCR_CODE = """
import numpy as np
from module.ocr.al_ocr import AlOcr

ocr = AlOcr(
    model_name='densenet-lite-gru',
    model_epoch=15,
    root='./bin/cnocr_models/azur_lane',
    context='{context}',
    name='azur_lane',
)
img = np.full((32, 64), 255, dtype=np.uint8)
res = ocr.ocr_for_single_lines([img])
assert isinstance(res, list) and len(res) == 1, res
line = res[0]
assert isinstance(line, list) and all(isinstance(ch, str) for ch in line), line
providers = list(ocr._session.get_providers())
static_width = ocr._static_width
print('OCR_RESULT', len(line), providers, static_width)
print('OCR_OK')
"""


def test_cpu_onnx_ocr_inference_contract(
    sandbox: Path, runtime_projection: Path, models_dir: Path
) -> None:
    before = _readonly_signature(sandbox)
    env = _subprocess_env(runtime_projection, models=models_dir, ocr_backend="cpu")
    proc = subprocess.run(
        [sys.executable, "-B", "-c", _OCR_CODE.format(context="cpu")],
        cwd=runtime_projection,
        env=env,
        capture_output=True,
        text=True,
        timeout=180,
    )
    assert proc.returncode == 0, (
        f"CPU OCR failed rc={proc.returncode}\nstdout tail:\n{_tail(proc.stdout)}\n"
        f"stderr tail:\n{_tail(proc.stderr)}"
    )
    assert "OCR_OK" in proc.stdout, _tail(proc.stdout)
    result_lines = [line for line in proc.stdout.splitlines() if line.startswith("OCR_RESULT")]
    assert result_lines, _tail(proc.stdout)
    parts = result_lines[-1].split(" ", 2)
    assert "CPUExecutionProvider" in parts[2] and "CoreMLExecutionProvider" not in parts[2]
    assert parts[2].rstrip().endswith("None"), parts[2]
    assert _readonly_signature(sandbox) == before, "sandbox was modified by OCR inference"


def _ane_skip_reason(models: Path) -> str | None:
    if sys.platform != "darwin":
        return "ANE/CoreML requires macOS"
    # Probe in a child process: importing onnxruntime in the pytest process
    # leaves CoreML loader state whose C++ teardown aborts the interpreter at
    # exit once other tests have run.
    probe = subprocess.run(
        [
            sys.executable,
            "-B",
            "-c",
            "import onnxruntime\nprint('|'.join(onnxruntime.get_available_providers()))\n",
        ],
        capture_output=True,
        text=True,
        timeout=60,
    )
    if probe.returncode != 0:
        return f"onnxruntime not importable: {_tail(probe.stderr.strip() or probe.stdout.strip())}"
    lines = [line for line in probe.stdout.splitlines() if line.strip()]
    providers = lines[-1].split("|") if lines else []
    if "CoreMLExecutionProvider" not in providers:
        return f"CoreMLExecutionProvider unavailable (providers={providers})"
    nested = models / "azur_lane" / "azur_lane_staticn_w640.onnx"
    flat = models / "azur_lane_staticn_w640.onnx"
    if not nested.is_file() and not flat.is_file():
        return f"static-width model azur_lane_staticn_w640.onnx not found under {models}"
    return None


def test_ane_ocr_inference_optional(
    sandbox: Path, runtime_projection: Path, models_dir: Path
) -> None:
    reason = _ane_skip_reason(models_dir)
    if reason is not None:
        pytest.skip(reason)
    env = _subprocess_env(runtime_projection, models=models_dir, ocr_backend="ane")
    code = (
        "import numpy as np\n"
        "from module.ocr.al_ocr import AlOcr\n"
        "try:\n"
        "    ocr = AlOcr(model_name='densenet-lite-gru', model_epoch=15,\n"
        "                root='./bin/cnocr_models/azur_lane', context='ane', name='azur_lane')\n"
        "    img = np.full((32, 64), 255, dtype=np.uint8)\n"
        "    res = ocr.ocr_for_single_lines([img])\n"
        "    assert isinstance(res, list) and len(res) == 1 and isinstance(res[0], list), res\n"
        "    print('OCR_STATIC', ocr._static_width, list(ocr._session.get_providers()))\n"
        "    print('OCR_OK')\n"
        "except Exception as exc:\n"
        "    print('OCR_ANE_FAILED', type(exc).__name__, exc)\n"
        "    raise SystemExit(3)\n"
    )
    proc = subprocess.run(
        [sys.executable, "-B", "-c", code],
        cwd=runtime_projection,
        env=env,
        capture_output=True,
        text=True,
        timeout=180,
    )
    if proc.returncode != 0:
        combined = f"{proc.stdout}\n{proc.stderr}"
        if "OCR_ANE_FAILED" in proc.stdout and any(
            token in combined.lower() for token in ("coreml", "mlprogram", "neural", "ane")
        ):
            failed = [
                line for line in proc.stdout.splitlines() if line.startswith("OCR_ANE_FAILED")
            ]
            pytest.skip(f"ANE backend unavailable on this host: {failed[-1] if failed else 'init failed'}")
        pytest.fail(
            f"ANE OCR failed rc={proc.returncode}\nstdout tail:\n{_tail(proc.stdout)}\n"
            f"stderr tail:\n{_tail(proc.stderr)}"
        )
    assert "OCR_OK" in proc.stdout, _tail(proc.stdout)
    static_lines = [line for line in proc.stdout.splitlines() if line.startswith("OCR_STATIC")]
    assert static_lines, _tail(proc.stdout)
    assert " 640 " in static_lines[-1] or static_lines[-1].startswith("OCR_STATIC 640"), static_lines[-1]


# ---------------------------------------------------------------------------
# Live bridge subprocess roundtrip on an ephemeral port
# ---------------------------------------------------------------------------


def _wait_for_bridge(proc: subprocess.Popen[str], port: int, token: str, timeout: float = 25.0) -> Any:
    deadline = time.monotonic() + timeout
    headers = {"Authorization": f"Bearer {token}"}
    while time.monotonic() < deadline:
        if proc.poll() is not None:
            out, err = proc.communicate(timeout=5)
            pytest.fail(
                f"bridge exited before becoming ready rc={proc.returncode}\n"
                f"stdout tail:\n{_tail(out)}\nstderr tail:\n{_tail(err)}"
            )
        try:
            status, _headers, body = raw_http(
                port, "GET", "/api/v1/health", headers=headers, timeout=1.0
            )
        except OSError:
            time.sleep(0.1)
            continue
        if status == 200:
            return json.loads(body.decode("utf-8"))
        time.sleep(0.1)
    pytest.fail(f"bridge did not become ready on port {port} within {timeout}s")


def _api_get(port: int, token: str, path: str) -> tuple[int, Any]:
    status, _headers, body = raw_http(
        port,
        "GET",
        path,
        headers={"Authorization": f"Bearer {token}"},
        timeout=10.0,
    )
    try:
        payload: Any = json.loads(body.decode("utf-8"))
    except ValueError:
        payload = body.decode("utf-8", "replace")
    return status, payload


def test_live_bridge_schema_and_instances_roundtrip(
    runtime_projection: Path,
) -> None:
    port = free_port()
    assert port not in FORBIDDEN_PORTS
    token = secrets.token_urlsafe(24)
    models, _reason = _resolve_models_dir()
    env = _subprocess_env(
        runtime_projection,
        models=models,
        ocr_backend="cpu",
    )
    env.update(
        {
            "ALAS_BRIDGE_TOKEN": token,
            "ALAS_BRIDGE_HOST": "127.0.0.1",
            "ALAS_BRIDGE_PORT": str(port),
            "ALAS_BRIDGE_HEARTBEAT_SECONDS": "0.2",
            "ALAS_BRIDGE_STOP_GRACE_SECONDS": "0.5",
            "ALAS_UPSTREAM_SHA": "itest-upstream-sha",
        }
    )

    proc = subprocess.Popen(
        [sys.executable, "-B", "-m", "alas_bridge"],
        cwd=runtime_projection,
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    logs: tuple[str, str] | None = None
    try:
        health = _wait_for_bridge(proc, port, token)

        assert health["status"] == "ok"
        assert health["bridge_pid"] == proc.pid
        assert health["upstream_sha"] == "itest-upstream-sha"
        assert health["ocr_backend"] == "cpu"
        assert health["port"] == port
        if models is not None:
            assert health["ocr_model_dir"] == str(models)
        summary = health["instances_summary"]
        assert summary["total"] >= 1
        assert summary["running"] == 0
        assert any(item["name"] == "alas" for item in summary["instances"])

        # Auth is enforced before routing.
        status, _headers, _body = raw_http(port, "GET", "/api/v1/health", timeout=5.0)
        assert status == 401
        status, _headers, _body = raw_http(
            port,
            "GET",
            "/api/v1/health",
            headers={"Authorization": f"Bearer wrong-{token}"},
            timeout=5.0,
        )
        assert status == 401

        # GET /api/v1/instances roundtrip
        status, payload = _api_get(port, token, "/api/v1/instances")
        assert status == 200, payload
        names = {item["name"]: item for item in payload["instances"]}
        assert "alas" in names
        assert names["alas"]["mod"] is None
        assert names["alas"]["alive"] is False
        assert names["alas"]["pid"] is None

        # GET /api/v1/schema/alas roundtrip (real upstream args.json/menu.json)
        status, schema = _api_get(port, token, "/api/v1/schema/alas")
        assert status == 200, schema
        assert set(schema) == {"menu", "args", "mod", "server", "read_only"}
        assert schema["mod"] == "alas"
        assert schema["server"] == "cn"
        assert schema["read_only"] is False
        assert schema["menu"]
        package_name = schema["args"]["Alas"]["Emulator"]["PackageName"]
        assert package_name["type"] == "select"
        assert "auto" in package_name["option"]
        assert package_name["value"] == "auto"

        status, schema_en = _api_get(port, token, "/api/v1/schema/alas?server=en")
        assert status == 200, schema_en
        assert schema_en["server"] == "en"
        assert "auto" in schema_en["args"]["Alas"]["Emulator"]["PackageName"]["option"]

        # Read-only mod schema (M9) reads the real submodule schema.
        status, mod_schema = _api_get(port, token, "/api/v1/schema/maa")
        assert status == 200, mod_schema
        assert mod_schema["mod"] == "maa"
        assert mod_schema["read_only"] is True
        assert mod_schema["args"]

        # Scheduler snapshot is computed read-only from the real config.
        status, snapshot = _api_get(port, token, "/api/v1/instances/alas/scheduler")
        assert status == 200, snapshot
        assert set(snapshot) == {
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
        assert snapshot["name"] == "alas"
        assert snapshot["mod"] is None
        assert snapshot["alive"] is False
        assert snapshot["state"] == 2
        assert snapshot["running_func"] is None
        assert snapshot["pid"] is None
        assert snapshot["current"] is None
        assert isinstance(snapshot["pending"], list)
        assert isinstance(snapshot["waiting"], list)
    finally:
        if proc.poll() is None:
            proc.terminate()
            try:
                logs = proc.communicate(timeout=10)
            except subprocess.TimeoutExpired:
                proc.kill()
                logs = proc.communicate(timeout=5)
        elif logs is None:
            try:
                logs = proc.communicate(timeout=5)
            except (ValueError, subprocess.TimeoutExpired):
                logs = ("", "")
    assert proc.returncode is not None
