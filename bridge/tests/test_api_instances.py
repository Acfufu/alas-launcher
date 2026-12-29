"""API tests for /api/v1/instances lifecycle endpoints (audit M3/M4/M6/M10)."""

from __future__ import annotations

import asyncio
import json
from typing import Any

import pytest

from support import build_instance_config, build_template_config


def _proc(fake_engine, pid: int):
    return next(proc for proc in fake_engine.processes if proc.pid == pid)


def _config_of(harness, name: str, mod: str | None = None) -> dict[str, Any]:
    from alas_bridge.paths import config_file

    path = config_file(harness.root, name, mod)
    return json.loads(path.read_text(encoding="utf-8"))


# ---------------------------------------------------------------------------
# GET /instances
# ---------------------------------------------------------------------------


def test_list_instances_empty(make_bridge):
    harness = make_bridge(with_instance=False)
    response = harness.get("/instances")
    assert response.status_code == 200
    assert response.json() == {"instances": []}


def test_list_instances_fields(make_bridge):
    harness = make_bridge(
        instances={
            "maa1.maa": {"MaaCopilot": {"Scheduler": {"Enable": True}, "MaaCopilot": {"Stage": "1-1"}}},
        }
    )
    response = harness.get("/instances")
    assert response.status_code == 200
    items = {item["name"]: item for item in response.json()["instances"]}
    assert set(items) == {"alas", "maa1"}
    alas = items["alas"]
    assert set(alas) == {"name", "mod", "modified", "state", "alive", "running_func", "pid"}
    assert alas["mod"] is None
    assert alas["state"] == 2
    assert alas["alive"] is False
    assert alas["running_func"] is None
    assert alas["pid"] is None
    maa = items["maa1"]
    assert maa["name"] == "maa1"
    assert maa["mod"] == "maa"
    assert maa["alive"] is False


# ---------------------------------------------------------------------------
# POST /instances (create)
# ---------------------------------------------------------------------------


def test_create_instance_from_template_clears_serial(make_bridge):
    harness = make_bridge(with_instance=False)
    response = harness.post("/instances", json={"name": "fresh"})
    assert response.status_code == 200
    assert response.json() == {"ok": True, "name": "fresh"}
    stored = _config_of(harness, "fresh")
    template = build_template_config()
    assert stored["Alas"]["Emulator"]["Serial"] == ""
    # Other template values are preserved.
    assert stored["Alas"]["Emulator"]["PackageName"] == template["Alas"]["Emulator"]["PackageName"]
    assert stored["Daily"]["Daily"]["Test"] == "main"


def test_create_instance_origin_copies_without_serial(make_bridge):
    harness = make_bridge()
    source = _config_of(harness, "alas")
    assert source["Alas"]["Emulator"]["Serial"] != ""
    response = harness.post("/instances", json={"name": "copy", "origin": "alas"})
    assert response.status_code == 200
    stored = _config_of(harness, "copy")
    assert stored["Alas"]["Emulator"]["Serial"] == ""
    assert stored["Daily"]["Daily"]["Test"] == source["Daily"]["Daily"]["Test"]


def test_create_instance_origin_template_explicit(make_bridge):
    harness = make_bridge()
    response = harness.post("/instances", json={"name": "tpl", "origin": "template"})
    assert response.status_code == 200
    assert _config_of(harness, "tpl")["Alas"]["Emulator"]["Serial"] == ""


def test_create_instance_origin_missing_returns_404(make_bridge):
    harness = make_bridge()
    response = harness.post("/instances", json={"name": "copy", "origin": "ghost"})
    assert response.status_code == 404
    assert "ghost" in response.json()["detail"]


@pytest.mark.parametrize(
    "name",
    [
        "",
        "   ",
        "bad/name",
        "bad\\name",
        "a:b",
        "a*b",
        "a?b",
        'a"b',
        "a<b",
        "a>b",
        "a|b",
        "..",
        ".hidden",
        "template",
        "template2",
        "a\nb",
    ],
)
def test_create_instance_invalid_name_rejected(make_bridge, name):
    harness = make_bridge()
    response = harness.post("/instances", json={"name": name})
    assert response.status_code == 400
    assert response.json()["detail"]


def test_create_instance_does_not_write_file_on_invalid_name(make_bridge):
    harness = make_bridge(with_instance=False)
    response = harness.post("/instances", json={"name": "bad/name"})
    assert response.status_code == 400
    assert list((harness.root / "config").glob("*.json")) == [harness.root / "config" / "template.json"]


def test_create_instance_duplicate_returns_409(make_bridge):
    harness = make_bridge()
    response = harness.post("/instances", json={"name": "alas"})
    assert response.status_code == 409
    assert "already exists" in response.json()["detail"]


def test_create_instance_conflicts_with_mod_instance_base_name(make_bridge):
    harness = make_bridge(
        instances={"maa1.maa": {"MaaCopilot": {"Scheduler": {"Enable": True}, "MaaCopilot": {"Stage": "1"}}}}
    )
    # Mod instance "maa1.maa" reserves the base name "maa1".
    conflict = harness.post("/instances", json={"name": "maa1"})
    assert conflict.status_code == 409
    # Dotted names are never legal.
    dotted = harness.post("/instances", json={"name": "maa1.maa"})
    assert dotted.status_code == 400
    # A different legal name is accepted.
    ok = harness.post("/instances", json={"name": "maa9"})
    assert ok.status_code == 200


def test_create_instance_extra_field_rejected(make_bridge):
    harness = make_bridge()
    response = harness.post("/instances", json={"name": "fresh", "bogus": 1})
    assert response.status_code == 400
    assert response.json()["detail"] == "Invalid request"


def test_create_instance_missing_name_rejected(make_bridge):
    harness = make_bridge()
    response = harness.post("/instances", json={})
    assert response.status_code == 400
    assert response.json()["errors"]


def test_create_instance_unblocks_hub_and_refreshes_scheduler(make_bridge):
    harness = make_bridge(with_instance=False)
    hub = harness.ctx.hub
    hub.forget_instance("fresh")
    assert hub.is_blocked("fresh")
    response = harness.post("/instances", json={"name": "fresh"})
    assert response.status_code == 200
    assert not hub.is_blocked("fresh")
    snap = hub.latest_scheduler("fresh")
    assert snap is not None
    assert snap["instance"] == "fresh"
    assert snap["pending"] == []


# ---------------------------------------------------------------------------
# Rename
# ---------------------------------------------------------------------------


def test_rename_instance_moves_config_and_refreshes(make_bridge):
    harness = make_bridge()
    before = _config_of(harness, "alas")
    response = harness.post("/instances/alas/rename", json={"new_name": "renamed"})
    assert response.status_code == 200
    assert response.json() == {"ok": True, "name": "renamed", "mod": None}
    assert not (harness.root / "config" / "alas.json").exists()
    assert _config_of(harness, "renamed") == before
    assert harness.ctx.hub.latest_scheduler("renamed") is not None
    names = [item["name"] for item in harness.get("/instances").json()["instances"]]
    assert names == ["renamed"]


def test_rename_mod_instance_preserves_mod_suffix(make_bridge):
    harness = make_bridge(
        instances={"maa1.maa": {"MaaCopilot": {"Scheduler": {"Enable": True}, "MaaCopilot": {"Stage": "1"}}}}
    )
    response = harness.post("/instances/maa1/rename", json={"new_name": "maa2"})
    assert response.status_code == 200
    assert response.json() == {"ok": True, "name": "maa2", "mod": "maa"}
    assert (harness.root / "config" / "maa2.maa.json").is_file()
    assert not (harness.root / "config" / "maa1.maa.json").exists()


def test_rename_template_forbidden(make_bridge):
    harness = make_bridge()
    response = harness.post("/instances/template/rename", json={"new_name": "other"})
    assert response.status_code == 403
    assert "read-only" in response.json()["detail"].lower()
    assert (harness.root / "config" / "template.json").is_file()


def test_rename_missing_instance_404(make_bridge):
    harness = make_bridge()
    response = harness.post("/instances/ghost/rename", json={"new_name": "other"})
    assert response.status_code == 404


def test_rename_invalid_new_name_400(make_bridge):
    harness = make_bridge()
    for bad in ["bad/name", "", "template", "template-x", "a*b"]:
        response = harness.post("/instances/alas/rename", json={"new_name": bad})
        assert response.status_code == 400, bad
        assert response.json()["detail"]
    assert (harness.root / "config" / "alas.json").is_file()


def test_rename_to_existing_409(make_bridge):
    harness = make_bridge(instances={"other": build_instance_config()})
    response = harness.post("/instances/alas/rename", json={"new_name": "other"})
    assert response.status_code == 409
    assert "already exists" in response.json()["detail"]
    assert (harness.root / "config" / "alas.json").is_file()


def test_rename_syncs_stops_old_runner_and_forgets_old_name(make_bridge, fake_engine):
    harness = make_bridge()
    fake_engine.queue_process()
    started = harness.post("/instances/alas/start", json={})
    assert started.status_code == 200
    pid = started.json()["pid"]
    hub = harness.ctx.hub
    hub.publish_log("alas", "INFO before rename")
    assert harness.ctx.manager.peek("alas") is not None

    response = harness.post("/instances/alas/rename", json={"new_name": "renamed"})
    assert response.status_code == 200
    # Old runner was stopped and forgotten.
    assert harness.ctx.manager.peek("alas") is None
    assert _proc(fake_engine, pid).is_alive() is False
    # Old SSE state is purged and blocked; new name is unblocked.
    assert hub.is_blocked("alas")
    assert hub.latest_scheduler("alas") is None
    assert hub.recent_logs("alas") == []
    assert not hub.is_blocked("renamed")
    assert hub.latest_scheduler("renamed") is not None


# ---------------------------------------------------------------------------
# DELETE
# ---------------------------------------------------------------------------


def test_delete_instance_removes_file_and_clears_runner_and_sse(make_bridge, fake_engine):
    harness = make_bridge()
    fake_engine.queue_process()
    started = harness.post("/instances/alas/start", json={})
    assert started.status_code == 200
    pid = started.json()["pid"]
    hub = harness.ctx.hub
    hub.publish_log("alas", "INFO hello")
    hub.publish_scheduler("alas", {"pending": [{"command": "X"}], "waiting": [], "current": None})
    assert harness.ctx.manager.peek("alas") is not None
    assert hub.latest_scheduler("alas") is not None

    response = harness.delete("/instances/alas")
    assert response.status_code == 200
    assert response.json() == {"ok": True, "deleted": "alas"}
    assert not (harness.root / "config" / "alas.json").exists()
    # M4: runner removed + stopped, SSE caches cleared, name blocked.
    assert harness.ctx.manager.peek("alas") is None
    assert _proc(fake_engine, pid).is_alive() is False
    assert hub.is_blocked("alas")
    assert hub.latest_status("alas") is None
    assert hub.latest_scheduler("alas") is None
    assert hub.recent_logs("alas") == []
    assert hub.publish_log("alas", "INFO late") is None


def test_delete_instance_purges_replay_ring(make_bridge):
    harness = make_bridge()
    hub = harness.ctx.hub
    hub.publish_log("alas", "INFO one")
    hub.publish_log("other", "INFO keep")
    harness.delete("/instances/alas")

    async def collect(cursor):
        sub, frames = hub.subscribe(cursor, snapshot=[])
        hub.unsubscribe(sub)
        return frames

    # If the "alas" event (id 1) survived in the ring, cursor 0 would replay
    # [1, 2]; with the purge the ring only holds id 2 and cursor 0 resyncs
    # through the (empty) snapshot.
    assert asyncio.run(collect(0)) == []
    # Cursor 1 still yields the surviving "other" event and never "alas".
    frames = asyncio.run(collect(1))
    assert [frame.id for frame in frames] == [2]
    assert frames[0].data["instance"] == "other"
    assert hub.recent_logs("alas") == []


def test_delete_template_forbidden(make_bridge):
    harness = make_bridge()
    response = harness.delete("/instances/template")
    assert response.status_code == 403
    assert (harness.root / "config" / "template.json").is_file()


def test_delete_missing_instance_404(make_bridge):
    harness = make_bridge()
    response = harness.delete("/instances/ghost")
    assert response.status_code == 404


# ---------------------------------------------------------------------------
# GET export
# ---------------------------------------------------------------------------


def test_export_plain_instance_returns_merged_config(make_bridge):
    harness = make_bridge()
    response = harness.get("/instances/alas/export")
    assert response.status_code == 200
    payload = response.json()
    assert payload["Alas"]["Emulator"]["Serial"] == "127.0.0.1:5555"
    assert payload["Daily"]["Daily"]["Test"] == "main"


def test_export_template_returns_template(make_bridge):
    harness = make_bridge()
    response = harness.get("/instances/template/export")
    assert response.status_code == 200
    payload = response.json()
    assert payload["Alas"]["Emulator"]["Serial"] == build_template_config()["Alas"]["Emulator"]["Serial"]


def test_export_mod_instance_returns_raw(make_bridge):
    mod_cfg = {"MaaCopilot": {"Scheduler": {"Enable": True}, "MaaCopilot": {"Stage": "1-1"}}}
    harness = make_bridge(instances={"maa1.maa": mod_cfg})
    response = harness.get("/instances/maa1/export")
    assert response.status_code == 200
    assert response.json() == mod_cfg


def test_export_missing_instance_404(make_bridge):
    harness = make_bridge()
    response = harness.get("/instances/ghost/export")
    assert response.status_code == 404


# ---------------------------------------------------------------------------
# POST import
# ---------------------------------------------------------------------------


def test_import_default_clears_serial(make_bridge):
    harness = make_bridge(with_instance=False)
    payload = build_instance_config()
    assert payload["Alas"]["Emulator"]["Serial"] != ""
    response = harness.post(
        "/instances/imported/import",
        json={"config": payload},
    )
    assert response.status_code == 200
    assert response.json() == {"ok": True, "name": "imported", "overwritten": False}
    stored = _config_of(harness, "imported")
    assert stored["Alas"]["Emulator"]["Serial"] == ""
    # Caller payload is not mutated.
    assert payload["Alas"]["Emulator"]["Serial"] == "127.0.0.1:5555"


def test_import_clear_serial_false_keeps_serial(make_bridge):
    harness = make_bridge(with_instance=False)
    payload = build_instance_config()
    response = harness.post(
        "/instances/kept/import",
        json={"config": payload, "clear_serial": False},
    )
    assert response.status_code == 200
    assert _config_of(harness, "kept")["Alas"]["Emulator"]["Serial"] == "127.0.0.1:5555"


def test_import_existing_requires_overwrite(make_bridge):
    harness = make_bridge()
    payload = build_instance_config()
    payload["Daily"]["Daily"]["Count"] = 42
    response = harness.post("/instances/alas/import", json={"config": payload})
    assert response.status_code == 409
    assert "overwrite=true" in response.json()["detail"]
    assert harness.get("/instances/alas/export").json()["Daily"]["Daily"]["Count"] == 3


def test_import_overwrite_replaces_and_forgets_runner(make_bridge, fake_engine):
    harness = make_bridge()
    fake_engine.queue_process()
    started = harness.post("/instances/alas/start", json={})
    assert started.status_code == 200
    pid = started.json()["pid"]
    payload = build_instance_config()
    payload["Daily"]["Daily"]["Count"] = 42
    response = harness.post("/instances/alas/import", json={"config": payload, "overwrite": True})
    assert response.status_code == 200
    assert response.json() == {"ok": True, "name": "alas", "overwritten": True}
    stored = _config_of(harness, "alas")
    assert stored["Daily"]["Daily"]["Count"] == 42
    assert stored["Alas"]["Emulator"]["Serial"] == ""
    assert harness.ctx.manager.peek("alas") is None
    assert not harness.ctx.hub.is_blocked("alas")
    assert _proc(fake_engine, pid).is_alive() is False


def test_import_template_forbidden(make_bridge):
    harness = make_bridge()
    response = harness.post("/instances/template/import", json={"config": build_instance_config()})
    assert response.status_code == 403


def test_import_template_prefixed_name_forbidden(make_bridge):
    harness = make_bridge()
    response = harness.post("/instances/template-maa/import", json={"config": build_instance_config()})
    assert response.status_code == 403


def test_import_mod_instance_read_only(make_bridge):
    mod_cfg = {"MaaCopilot": {"Scheduler": {"Enable": True}, "MaaCopilot": {"Stage": "1-1"}}}
    harness = make_bridge(instances={"maa1.maa": mod_cfg})
    response = harness.post(
        "/instances/maa1/import",
        json={"config": build_instance_config(), "overwrite": True},
    )
    assert response.status_code == 403
    assert "read-only" in response.json()["detail"].lower()
    assert _config_of(harness, "maa1", "maa") == mod_cfg


@pytest.mark.parametrize("bad_name", ["a:b", "a*b", ".hidden", "template"])
def test_import_invalid_instance_name_400(make_bridge, bad_name):
    harness = make_bridge()
    response = harness.post(f"/instances/{bad_name}/import", json={"config": build_instance_config()})
    assert response.status_code in (400, 403)
    assert response.json()["detail"]


@pytest.mark.parametrize(
    "payload",
    [{}, {"Alas": 1}, {"": {}}, {"Alas": {}, "bad": "scalar"}],
)
def test_import_bad_config_payload_400(make_bridge, payload):
    harness = make_bridge(with_instance=False)
    response = harness.post("/instances/fresh/import", json={"config": payload})
    assert response.status_code == 400
    assert response.json()["detail"]


def test_import_missing_config_field_400(make_bridge):
    harness = make_bridge(with_instance=False)
    response = harness.post("/instances/fresh/import", json={})
    assert response.status_code == 400
    assert response.json()["detail"] == "Invalid request"
    assert response.json()["errors"]


def test_import_unblocks_and_refreshes_scheduler(make_bridge):
    harness = make_bridge(with_instance=False)
    hub = harness.ctx.hub
    hub.forget_instance("fresh")
    assert hub.is_blocked("fresh")
    response = harness.post("/instances/fresh/import", json={"config": build_instance_config()})
    assert response.status_code == 200
    assert not hub.is_blocked("fresh")
    assert hub.latest_scheduler("fresh") is not None
