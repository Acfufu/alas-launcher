"""Pytest configuration and shared fixtures for the ALAS bridge tests."""

from __future__ import annotations

import os
import sys
import threading
import time
from collections.abc import Callable, Iterator
from dataclasses import dataclass
from pathlib import Path
from typing import Any

import pytest

BRIDGE_ROOT = Path(__file__).resolve().parents[1]
TESTS_DIR = Path(__file__).resolve().parent
REPO_ROOT = BRIDGE_ROOT.parent

for entry in (str(TESTS_DIR), str(BRIDGE_ROOT)):
    if entry not in sys.path:
        sys.path.insert(0, entry)

from support import (  # noqa: E402
    FORBIDDEN_PORTS,
    TOKEN,
    FakeEngine,
    LiveBridge,
    build_runtime_tree,
    free_port,
    write_fake_upstream,
)


def pytest_configure(config: pytest.Config) -> None:
    config.addinivalue_line(
        "markers",
        "integration: needs the patched upstream checkout and/or OCR models (auto-skips when absent)",
    )


# Sanity: the forbidden-port guard used by support.free_port is intact.
assert {22267, 22367} == set(FORBIDDEN_PORTS)


@dataclass
class BridgeHarness:
    root: Path
    settings: Any
    app: Any
    client: Any
    token: str = TOKEN

    @property
    def ctx(self) -> Any:
        return self.app.state.ctx

    @property
    def auth(self) -> dict[str, str]:
        return {"Authorization": f"Bearer {self.token}"}

    def url(self, path: str) -> str:
        return f"/api/v1{path}"

    def request(self, method: str, path: str, **kwargs: Any) -> Any:
        headers = dict(self.auth)
        headers.update(kwargs.pop("headers", {}) or {})
        return self.client.request(method, self.url(path), headers=headers, **kwargs)

    def get(self, path: str, **kwargs: Any) -> Any:
        return self.request("GET", path, **kwargs)

    def post(self, path: str, **kwargs: Any) -> Any:
        return self.request("POST", path, **kwargs)

    def patch(self, path: str, **kwargs: Any) -> Any:
        return self.request("PATCH", path, **kwargs)

    def delete(self, path: str, **kwargs: Any) -> Any:
        return self.request("DELETE", path, **kwargs)

    def close(self) -> None:
        try:
            self.client.close()
        except Exception:
            pass


@pytest.fixture
def make_bridge(tmp_path: Path) -> Iterator[Callable[..., BridgeHarness]]:
    from fastapi.testclient import TestClient

    from alas_bridge.app import create_app
    from alas_bridge.settings import BridgeSettings

    created: list[BridgeHarness] = []

    def _make(
        *,
        instances: dict[str, dict[str, Any]] | None = None,
        with_instance: bool = True,
        root_name: str = "runtime",
        **settings_kwargs: Any,
    ) -> BridgeHarness:
        root = build_runtime_tree(
            tmp_path / root_name,
            instances=instances,
            with_instance=with_instance,
        )
        port = free_port()
        kwargs: dict[str, Any] = {
            "token": TOKEN,
            "port": port,
            "runtime_root": root,
            "upstream_sha": "test-sha",
            "heartbeat_seconds": 0.2,
            "stop_grace_seconds": 0.2,
        }
        kwargs.update(settings_kwargs)
        settings = BridgeSettings(**kwargs)
        app = create_app(settings)
        client = TestClient(app, base_url=f"http://127.0.0.1:{port}")
        harness = BridgeHarness(root=root, settings=settings, app=app, client=client, token=settings.token)
        created.append(harness)
        return harness

    yield _make
    for harness in created:
        harness.close()


@pytest.fixture
def bridge(make_bridge: Callable[..., BridgeHarness]) -> BridgeHarness:
    return make_bridge()


@pytest.fixture
def make_live(tmp_path: Path) -> Iterator[Callable[..., LiveBridge]]:
    created: list[LiveBridge] = []

    def _make(
        *,
        instances: dict[str, dict[str, Any]] | None = None,
        with_instance: bool = True,
        root_name: str = "live-runtime",
        **kwargs: Any,
    ) -> LiveBridge:
        root = build_runtime_tree(
            tmp_path / root_name,
            instances=instances,
            with_instance=with_instance,
        )
        live = LiveBridge(root, **kwargs)
        created.append(live)
        return live

    yield _make
    for live in created:
        live.stop()


@pytest.fixture
def live_bridge(make_live: Callable[..., LiveBridge]) -> LiveBridge:
    return make_live()


@pytest.fixture
def fake_engine(monkeypatch: pytest.MonkeyPatch) -> Iterator[FakeEngine]:
    """Inject a fake multiprocessing context + signal router into the runner."""

    from alas_bridge import runner

    engine = FakeEngine()
    monkeypatch.setattr(runner, "multiprocessing", engine.multiprocessing)
    monkeypatch.setattr(
        runner.InstanceRunner,
        "_safe_target",
        staticmethod(lambda process, pid: (None, pid)),
    )
    monkeypatch.setattr(
        runner.InstanceRunner,
        "_send_signal",
        staticmethod(engine.send_signal),
    )
    yield engine
    for proc in engine.processes:
        if proc.is_alive():
            proc.terminate(exitcode=-9)
    deadline = time.monotonic() + 3.0
    while time.monotonic() < deadline:
        watchers = [t for t in threading.enumerate() if t.name.startswith("alas-watch-")]
        if not watchers:
            break
        time.sleep(0.02)


@pytest.fixture
def fake_engine_tree(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Iterator[Path]:
    """A fake upstream ``module`` package tree importable in-process."""

    root = write_fake_upstream(tmp_path / "fake-upstream")
    original_cwd = os.getcwd()

    def _is_fake_module(name: str) -> bool:
        return any(name == prefix or name.startswith(prefix + ".") for prefix in ("module", "deploy"))

    saved = {name: mod for name, mod in sys.modules.items() if _is_fake_module(name)}
    for name in list(saved):
        del sys.modules[name]
    monkeypatch.syspath_prepend(str(root))
    try:
        yield root
    finally:
        for name in [n for n in sys.modules if _is_fake_module(n)]:
            del sys.modules[name]
        sys.modules.update(saved)
        os.chdir(original_cwd)
