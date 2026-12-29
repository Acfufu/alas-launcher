"""Environment contract tests for `` alas_bridge.settings ``."""

from __future__ import annotations

import subprocess
from pathlib import Path

import pytest

from alas_bridge.settings import (
    DEFAULT_EVENT_RING,
    DEFAULT_HEARTBEAT_SECONDS,
    DEFAULT_HOST,
    DEFAULT_LOG_CACHE,
    DEFAULT_PORT,
    DEFAULT_STOP_GRACE_SECONDS,
    BridgeSettings,
    SettingsError,
    resolve_upstream_sha,
)
from support import TOKEN

_ENV_KEYS = (
    "ALAS_BRIDGE_TOKEN",
    "ALAS_BRIDGE_HOST",
    "ALAS_BRIDGE_PORT",
    "ALAS_OCR_BACKEND",
    "ALAS_OCR_MODEL_DIR",
    "ALAS_UPSTREAM_SHA",
    "ALAS_BRIDGE_HEARTBEAT_SECONDS",
    "ALAS_BRIDGE_STOP_GRACE_SECONDS",
    "ALAS_BRIDGE_LOG_CACHE",
    "ALAS_BRIDGE_EVENT_RING",
)


@pytest.fixture(autouse=True)
def _clean_env(monkeypatch: pytest.MonkeyPatch) -> None:
    for key in _ENV_KEYS:
        monkeypatch.delenv(key, raising=False)


def test_from_env_defaults(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("ALAS_BRIDGE_TOKEN", f"  {TOKEN}  ")
    settings = BridgeSettings.from_env()
    assert settings.token == TOKEN
    assert settings.host == DEFAULT_HOST
    assert settings.port == DEFAULT_PORT
    assert settings.ocr_backend == "cpu"
    assert settings.ocr_model_dir is None
    assert settings.upstream_sha is None
    assert settings.runtime_root == Path.cwd()
    assert settings.heartbeat_seconds == DEFAULT_HEARTBEAT_SECONDS
    assert settings.stop_grace_seconds == DEFAULT_STOP_GRACE_SECONDS
    assert settings.log_cache == DEFAULT_LOG_CACHE
    assert settings.event_ring == DEFAULT_EVENT_RING


def test_from_env_full_override(monkeypatch: pytest.MonkeyPatch, tmp_path: Path) -> None:
    monkeypatch.chdir(tmp_path)
    monkeypatch.setenv("ALAS_BRIDGE_TOKEN", TOKEN)
    monkeypatch.setenv("ALAS_BRIDGE_HOST", "LOCALHOST")
    monkeypatch.setenv("ALAS_BRIDGE_PORT", "39001")
    monkeypatch.setenv("ALAS_OCR_BACKEND", "ANE")
    monkeypatch.setenv("ALAS_OCR_MODEL_DIR", str(tmp_path / "models"))
    monkeypatch.setenv("ALAS_UPSTREAM_SHA", "abc1234")
    monkeypatch.setenv("ALAS_BRIDGE_HEARTBEAT_SECONDS", "2.5")
    monkeypatch.setenv("ALAS_BRIDGE_STOP_GRACE_SECONDS", "0")
    monkeypatch.setenv("ALAS_BRIDGE_LOG_CACHE", "10")
    monkeypatch.setenv("ALAS_BRIDGE_EVENT_RING", "20")
    settings = BridgeSettings.from_env()
    assert settings.host == "localhost"
    assert settings.port == 39001
    assert settings.ocr_backend == "ane"
    assert settings.ocr_model_dir == str(tmp_path / "models")
    assert settings.upstream_sha == "abc1234"
    assert settings.heartbeat_seconds == 2.5
    assert settings.stop_grace_seconds == 0.0
    assert settings.log_cache == 10
    assert settings.event_ring == 20
    assert settings.runtime_root == tmp_path


def test_from_env_accepts_ipv6_loopback(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("ALAS_BRIDGE_TOKEN", TOKEN)
    monkeypatch.setenv("ALAS_BRIDGE_HOST", "::1")
    assert BridgeSettings.from_env().host == "::1"


def test_from_env_blank_token_rejected(monkeypatch: pytest.MonkeyPatch) -> None:
    with pytest.raises(SettingsError, match="ALAS_BRIDGE_TOKEN"):
        BridgeSettings.from_env()
    monkeypatch.setenv("ALAS_BRIDGE_TOKEN", "   ")
    with pytest.raises(SettingsError, match="ALAS_BRIDGE_TOKEN"):
        BridgeSettings.from_env()


def test_from_env_non_loopback_host_rejected(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("ALAS_BRIDGE_TOKEN", TOKEN)
    for host in ("0.0.0.0", "192.168.1.10", "evil.example", "127.0.0.2"):
        monkeypatch.setenv("ALAS_BRIDGE_HOST", host)
        with pytest.raises(SettingsError, match="loopback"):
            BridgeSettings.from_env()


@pytest.mark.parametrize("raw", ["abc", "0", "-1", "65536", "12.5"])
def test_from_env_bad_port(monkeypatch: pytest.MonkeyPatch, raw: str) -> None:
    monkeypatch.setenv("ALAS_BRIDGE_TOKEN", TOKEN)
    monkeypatch.setenv("ALAS_BRIDGE_PORT", raw)
    with pytest.raises(SettingsError, match="ALAS_BRIDGE_PORT"):
        BridgeSettings.from_env()


@pytest.mark.parametrize("raw", ["gpu", "cuda", "auto", "ane2"])
def test_from_env_bad_ocr_backend(monkeypatch: pytest.MonkeyPatch, raw: str) -> None:
    monkeypatch.setenv("ALAS_BRIDGE_TOKEN", TOKEN)
    monkeypatch.setenv("ALAS_OCR_BACKEND", raw)
    with pytest.raises(SettingsError, match="ALAS_OCR_BACKEND"):
        BridgeSettings.from_env()


@pytest.mark.parametrize("raw", ["abc", "0", "-1"])
def test_from_env_bad_heartbeat(monkeypatch: pytest.MonkeyPatch, raw: str) -> None:
    monkeypatch.setenv("ALAS_BRIDGE_TOKEN", TOKEN)
    monkeypatch.setenv("ALAS_BRIDGE_HEARTBEAT_SECONDS", raw)
    with pytest.raises(SettingsError, match="ALAS_BRIDGE_HEARTBEAT_SECONDS"):
        BridgeSettings.from_env()


@pytest.mark.parametrize("raw", ["abc", "-0.1"])
def test_from_env_bad_stop_grace(monkeypatch: pytest.MonkeyPatch, raw: str) -> None:
    monkeypatch.setenv("ALAS_BRIDGE_TOKEN", TOKEN)
    monkeypatch.setenv("ALAS_BRIDGE_STOP_GRACE_SECONDS", raw)
    with pytest.raises(SettingsError, match="ALAS_BRIDGE_STOP_GRACE_SECONDS"):
        BridgeSettings.from_env()


@pytest.mark.parametrize("key", ["ALAS_BRIDGE_LOG_CACHE", "ALAS_BRIDGE_EVENT_RING"])
def test_from_env_bad_ring_sizes(monkeypatch: pytest.MonkeyPatch, key: str) -> None:
    monkeypatch.setenv("ALAS_BRIDGE_TOKEN", TOKEN)
    for raw in ("abc", "0", "-5"):
        monkeypatch.setenv(key, raw)
        with pytest.raises(SettingsError, match=key):
            BridgeSettings.from_env()


def test_direct_validation() -> None:
    with pytest.raises(SettingsError):
        BridgeSettings(token="")
    with pytest.raises(SettingsError):
        BridgeSettings(token=TOKEN, port=0)
    with pytest.raises(SettingsError):
        BridgeSettings(token=TOKEN, port=70000)
    with pytest.raises(SettingsError):
        BridgeSettings(token=TOKEN, host="evil.example")
    with pytest.raises(SettingsError):
        BridgeSettings(token=TOKEN, ocr_backend="gpu")
    with pytest.raises(SettingsError):
        BridgeSettings(token=TOKEN, heartbeat_seconds=0)
    with pytest.raises(SettingsError):
        BridgeSettings(token=TOKEN, stop_grace_seconds=-1)
    ok = BridgeSettings(token=TOKEN, port=39001)
    assert ok.port == 39001


def test_resolve_upstream_sha_prefers_explicit(tmp_path: Path) -> None:
    settings = BridgeSettings(token=TOKEN, runtime_root=tmp_path, upstream_sha="deadbeef")
    assert resolve_upstream_sha(settings) == "deadbeef"


def test_resolve_upstream_sha_without_git(tmp_path: Path) -> None:
    settings = BridgeSettings(token=TOKEN, runtime_root=tmp_path)
    assert resolve_upstream_sha(settings) is None


def test_resolve_upstream_sha_reads_git_head(tmp_path: Path) -> None:
    def git(*args: str) -> str:
        proc = subprocess.run(
            ["git", "-C", str(tmp_path), *args],
            capture_output=True,
            text=True,
            check=True,
        )
        return proc.stdout.strip()

    git("init", "-q")
    (tmp_path / "tracked.txt").write_text("x", encoding="utf-8")
    git("add", "tracked.txt")
    git("-c", "user.email=t@example.com", "-c", "user.name=t", "commit", "-q", "-m", "init")
    head = git("rev-parse", "HEAD")
    settings = BridgeSettings(token=TOKEN, runtime_root=tmp_path)
    assert resolve_upstream_sha(settings) == head


def test_resolve_upstream_sha_upstream_subdir(tmp_path: Path) -> None:
    upstream = tmp_path / "upstream"
    upstream.mkdir()
    (upstream / ".git").mkdir()  # not a real repo: git fails and None is returned
    settings = BridgeSettings(token=TOKEN, runtime_root=tmp_path)
    assert resolve_upstream_sha(settings) is None
