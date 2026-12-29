"""API tests for /health and /api/v1/notify endpoints."""

from __future__ import annotations

import os
import sys
from typing import Any, cast

import pytest

from support import build_instance_config


def _proc(fake_engine, pid: int):
    return next(proc for proc in fake_engine.processes if proc.pid == pid)


# ---------------------------------------------------------------------------
# /health
# ---------------------------------------------------------------------------


def test_health_fields(make_bridge):
    import alas_bridge

    harness = make_bridge(upstream_sha="deadbeef", ocr_backend="ane", ocr_model_dir="/models/dir")
    response = harness.get("/health")
    assert response.status_code == 200
    payload = response.json()
    assert payload["status"] == "ok"
    assert payload["version"] == alas_bridge.__version__
    assert payload["bridge_pid"] == os.getpid()
    assert payload["upstream_sha"] == "deadbeef"
    assert payload["ocr_backend"] == "ane"
    assert payload["ocr_model_dir"] == "/models/dir"
    assert payload["port"] == harness.settings.port
    assert isinstance(payload["uptime_seconds"], float | int)
    assert payload["uptime_seconds"] >= 0
    summary = payload["instances_summary"]
    assert summary["total"] == 1
    assert summary["running"] == 0
    assert summary["instances"] == [{"name": "alas", "mod": None, "alive": False}]


def test_health_defaults_and_no_instances(make_bridge):
    harness = make_bridge(with_instance=False, ocr_backend="cpu")
    payload = harness.get("/health").json()
    assert payload["upstream_sha"] == "test-sha"
    assert payload["ocr_backend"] == "cpu"
    assert payload["ocr_model_dir"] is None
    assert payload["instances_summary"] == {"total": 0, "running": 0, "instances": []}


def test_health_instances_summary_tracks_running(make_bridge, fake_engine):
    harness = make_bridge(
        instances={"maa1.maa": {"MaaCopilot": {"Scheduler": {"Enable": True}, "MaaCopilot": {"Stage": "1"}}}}
    )
    summary = harness.get("/health").json()["instances_summary"]
    assert summary["total"] == 2
    assert summary["running"] == 0
    by_name = {item["name"]: item for item in summary["instances"]}
    assert by_name["alas"] == {"name": "alas", "mod": None, "alive": False}
    assert by_name["maa1"] == {"name": "maa1", "mod": "maa", "alive": False}

    fake_engine.queue_process()
    started = harness.post("/instances/alas/start", json={})
    assert started.status_code == 200
    summary = harness.get("/health").json()["instances_summary"]
    assert summary["running"] == 1
    by_name = {item["name"]: item for item in summary["instances"]}
    assert by_name["alas"]["alive"] is True
    assert by_name["maa1"]["alive"] is False

    pid = started.json()["pid"]
    stopped = harness.post("/instances/alas/stop", json={})
    assert stopped.status_code == 200
    assert _proc(fake_engine, pid).is_alive() is False
    summary = harness.get("/health").json()["instances_summary"]
    assert summary["running"] == 0
    assert all(item["alive"] is False for item in summary["instances"])


# ---------------------------------------------------------------------------
# /notify
# ---------------------------------------------------------------------------


def test_notify_unconfigured_provider_null_returns_honest_ok(make_bridge):
    harness = make_bridge()
    assert "module.notify" not in sys.modules
    response = harness.post("/notify", json={"title": "Hi", "content": "hello"})
    assert response.status_code == 200
    assert "module.notify" not in sys.modules
    import alas_bridge

    assert response.json() == {
        "ok": True,
        "pushed": False,
        "configured": False,
        "instance": "alas",
        "version": alas_bridge.__version__,
    }


@pytest.mark.parametrize(
    "one_push",
    [
        "",
        "   ",
        "provider: null",
        "provider: NULL",
        "provider: None",
        "provider: ~",
        'provider: ""',
        "provider: ''",
        "# provider: custom",
        "foo: bar",
    ],
)
def test_notify_unconfigured_variants_do_not_import_backend(make_bridge, one_push):
    cfg = build_instance_config({"Alas.Error.OnePushConfig": one_push})
    harness = make_bridge(with_instance=False, instances={"solo": cfg})
    response = harness.post("/notify", json={"content": "hello", "instance": "solo"})
    assert response.status_code == 200
    payload = response.json()
    assert payload["ok"] is True
    assert payload["pushed"] is False
    assert payload["configured"] is False
    assert payload["instance"] == "solo"
    assert "module.notify" not in sys.modules


def test_notify_no_plain_instance_returns_configured_false(make_bridge):
    harness = make_bridge(with_instance=False)
    response = harness.post("/notify", json={"content": "hello"})
    assert response.status_code == 200
    payload = response.json()
    assert payload["configured"] is False
    assert payload["pushed"] is False
    assert payload["instance"] is None


def test_notify_prefers_alas_instance_over_other_plain(make_bridge):
    configured = build_instance_config({"Alas.Error.OnePushConfig": "provider: custom"})
    harness = make_bridge(instances={"aaa": configured})
    # "alas" exists (default unconfigured) and is preferred over "aaa".
    response = harness.post("/notify", json={"content": "hello"})
    payload = response.json()
    assert payload["configured"] is False
    assert payload["instance"] == "alas"


def test_notify_uses_first_plain_when_alas_absent(make_bridge):
    configured = build_instance_config({"Alas.Error.OnePushConfig": "provider: null"})
    harness = make_bridge(with_instance=False, instances={"zzz": configured})
    response = harness.post("/notify", json={"content": "hello"})
    payload = response.json()
    assert payload["configured"] is False
    assert payload["instance"] == "zzz"


def test_notify_explicit_missing_instance_returns_404(make_bridge):
    harness = make_bridge()
    response = harness.post("/notify", json={"content": "hello", "instance": "ghost"})
    assert response.status_code == 404


def test_notify_configured_instance_without_onepush_field_is_unconfigured(make_bridge):
    harness = make_bridge(with_instance=False, instances={"bare": {"Alas": {"Emulator": {}}}})
    response = harness.post("/notify", json={"content": "hello", "instance": "bare"})
    assert response.status_code == 200
    assert response.json()["configured"] is False
    assert "module.notify" not in sys.modules


@pytest.mark.parametrize("content", ["", "   ", "\n\t "])
def test_notify_empty_content_400(make_bridge, content):
    harness = make_bridge()
    response = harness.post("/notify", json={"content": content})
    assert response.status_code == 400
    assert response.json()["detail"] == "empty content"


def test_notify_missing_title_defaults_and_missing_content_400(make_bridge):
    harness = make_bridge()
    ok = harness.post("/notify", json={"content": "hello"})
    assert ok.status_code == 200
    bad = harness.post("/notify", json={"title": "only title"})
    assert bad.status_code == 400
    assert bad.json()["detail"] == "Invalid request"
    extra = harness.post("/notify", json={"content": "x", "bogus": 1})
    assert extra.status_code == 400


def test_notify_configured_pushes_and_redirects_stdout(make_bridge, fake_engine_tree, capsys):
    config_text = "provider: custom\nmarkdown: true"
    cfg = build_instance_config({"Alas.Error.OnePushConfig": config_text})
    harness = make_bridge(with_instance=False, instances={"custom": cfg})
    cwd_before = os.getcwd()
    long_title = "T" * 250
    long_content = "C" * 2100

    response = harness.post(
        "/notify",
        json={"title": long_title, "content": long_content, "instance": "custom"},
    )
    assert response.status_code == 200
    payload = response.json()
    assert payload["ok"] is True
    assert payload["pushed"] is True
    assert payload["configured"] is True
    assert payload["instance"] == "custom"

    notify_module = cast(Any, sys.modules["module.notify"])

    assert notify_module.CALLS == [
        {"config": config_text, "title": "T" * 200, "content": "C" * 2000},
    ]
    # The fake notify import chdirs to "/" and prints on import/call; the
    # endpoint restores cwd and keeps stdout clean (routed to stderr).
    assert os.getcwd() == cwd_before
    captured = capsys.readouterr()
    assert "FAKE-NOTIFY-PRINT-STDOUT" not in captured.out
    assert "FAKE-NOTIFY-IMPORT-STDOUT" not in captured.out
    assert "FAKE-NOTIFY-PRINT-STDOUT" in captured.err


def test_notify_configured_failure_reports_pushed_false(make_bridge, fake_engine_tree):
    config_text = "provider: custom\nmessage: fail"
    cfg = build_instance_config({"Alas.Error.OnePushConfig": config_text})
    harness = make_bridge(with_instance=False, instances={"custom": cfg})
    response = harness.post("/notify", json={"content": "hello", "instance": "custom"})
    assert response.status_code == 200
    payload = response.json()
    assert payload["ok"] is True
    assert payload["pushed"] is False
    assert payload["configured"] is True
    notify_module = cast(Any, sys.modules["module.notify"])

    assert notify_module.CALLS[-1]["content"] == "hello"


def test_notify_backend_import_failure_returns_503(make_bridge):
    cfg = build_instance_config({"Alas.Error.OnePushConfig": "provider: custom"})
    harness = make_bridge(with_instance=False, instances={"custom": cfg})
    assert "module" not in sys.modules or "module.notify" not in sys.modules
    response = harness.post("/notify", json={"content": "hello", "instance": "custom"})
    assert response.status_code == 503
    assert response.json()["detail"].startswith("notify backend unavailable:")


def test_notify_explicit_instance_wins_over_alas(make_bridge, fake_engine_tree):
    cfg = build_instance_config({"Alas.Error.OnePushConfig": "provider: custom"})
    harness = make_bridge(instances={"other": cfg})
    response = harness.post("/notify", json={"content": "hello", "instance": "other"})
    assert response.status_code == 200
    payload = response.json()
    assert payload["configured"] is True
    assert payload["instance"] == "other"


def test_onepush_config_parser_unit():
    from alas_bridge.routers.notify import _onepush_configured

    assert _onepush_configured("provider: custom") is True
    assert _onepush_configured("provider: 'custom'") is True
    assert _onepush_configured("provider: custom # comment") is True
    assert _onepush_configured("provider: null\nprovider: custom") is True
    assert _onepush_configured("provider: custom\nprovider: null") is False
    assert _onepush_configured("provider: custom\nprovider: none") is False
    assert _onepush_configured(None) is False
    assert _onepush_configured("") is False
    assert _onepush_configured("no provider line") is False


def test_notify_observer_error_propagates_404(make_bridge):
    harness = make_bridge()
    # Template is not an instance; explicit instance template -> 404.
    response = harness.post("/notify", json={"content": "x", "instance": "template"})
    assert response.status_code == 404
