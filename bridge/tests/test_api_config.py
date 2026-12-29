"""API tests for GET/PATCH /instances/{name}/config (audit M2/M6/M9)."""

from __future__ import annotations

import json
from typing import Any

import pytest

from support import build_instance_config


def _raw_file(harness, name: str) -> dict[str, Any]:
    path = harness.root / "config" / f"{name}.json"
    return json.loads(path.read_text(encoding="utf-8"))


# ---------------------------------------------------------------------------
# GET config
# ---------------------------------------------------------------------------


def test_get_config_plain_instance_returns_merged(make_bridge):
    harness = make_bridge()
    response = harness.get("/instances/alas/config")
    assert response.status_code == 200
    payload = response.json()
    assert payload["Alas"]["Emulator"]["Serial"] == "127.0.0.1:5555"
    assert payload["Daily"]["Daily"]["Count"] == 3
    assert payload["Event"]["Event"]["Stage"] == "A"
    assert "x-alas-read-only" not in {k.lower() for k in response.headers}
    assert "x-alas-mod" not in {k.lower() for k in response.headers}


def test_get_config_plain_merges_schema_defaults(make_bridge):
    # Raw config omits fields that exist in the schema; GET must merge defaults.
    harness = make_bridge(with_instance=False, instances={"minimal": {"Alas": {"Emulator": {"Serial": "x"}}}})
    payload = harness.get("/instances/minimal/config").json()
    assert payload["Alas"]["Emulator"]["Serial"] == "x"
    assert payload["Alas"]["Emulator"]["PackageName"] == "auto"
    assert payload["Daily"]["Daily"]["Count"] == 3


def test_get_config_template_is_read_only_headers(make_bridge):
    harness = make_bridge()
    response = harness.get("/instances/template/config")
    assert response.status_code == 200
    assert response.headers["x-alas-read-only"] == "true"
    assert response.headers["x-alas-mod"] == "template"
    payload = response.json()
    assert "Alas" in payload and "Daily" in payload


def test_get_config_mod_instance_read_only_headers(make_bridge):
    mod_cfg = {"MaaCopilot": {"Scheduler": {"Enable": True}, "MaaCopilot": {"Stage": "1-1"}}}
    harness = make_bridge(instances={"maa1.maa": mod_cfg})
    response = harness.get("/instances/maa1/config")
    assert response.status_code == 200
    assert response.headers["x-alas-read-only"] == "true"
    assert response.headers["x-alas-mod"] == "maa"
    assert response.json() == mod_cfg


def test_get_config_missing_instance_404(make_bridge):
    harness = make_bridge()
    response = harness.get("/instances/ghost/config")
    assert response.status_code == 404


# ---------------------------------------------------------------------------
# PATCH config — canonical + flat forms
# ---------------------------------------------------------------------------


def test_patch_canonical_valid_values_persist(make_bridge):
    harness = make_bridge()
    response = harness.patch(
        "/instances/alas/config",
        json={
            "value": {
                "Daily.Daily.Count": "4",
                "Daily.Daily.Rate": 2,
                "Daily.Daily.Test": "event",
                "Daily.Scheduler.Enable": True,
                "Daily.Scheduler.NextRun": "2030-01-02T03:04:05",
                "Alas.Emulator.ServerName": "jp",
            }
        },
    )
    assert response.status_code == 200
    payload = response.json()
    assert payload["invalid"] == []
    assert payload["errors"] == {}
    assert set(payload["valid"]) == {
        "Daily.Daily.Count",
        "Daily.Daily.Rate",
        "Daily.Daily.Test",
        "Daily.Scheduler.Enable",
        "Daily.Scheduler.NextRun",
        "Alas.Emulator.ServerName",
    }
    stored = _raw_file(harness, "alas")
    assert stored["Daily"]["Daily"]["Count"] == 4
    assert isinstance(stored["Daily"]["Daily"]["Count"], int)
    assert stored["Daily"]["Daily"]["Rate"] == 2.0
    assert isinstance(stored["Daily"]["Daily"]["Rate"], float)
    assert stored["Daily"]["Scheduler"]["Enable"] is True
    assert stored["Daily"]["Scheduler"]["NextRun"] == "2030-01-02 03:04:05"
    assert stored["Alas"]["Emulator"]["ServerName"] == "jp"
    # Unrelated keys untouched in raw file.
    assert stored["Alas"]["Emulator"]["Serial"] == "127.0.0.1:5555"


def test_patch_flat_map_form(make_bridge):
    harness = make_bridge()
    response = harness.patch(
        "/instances/alas/config",
        json={"Daily.Daily.Count": 9, "Event.Event.Stage": "B"},
    )
    assert response.status_code == 200
    payload = response.json()
    assert set(payload["valid"]) == {"Daily.Daily.Count", "Event.Event.Stage"}
    assert payload["invalid"] == []
    stored = _raw_file(harness, "alas")
    assert stored["Daily"]["Daily"]["Count"] == 9
    assert stored["Event"]["Event"]["Stage"] == "B"


def test_patch_mixed_valid_and_invalid_reports_detail_and_persists_only_valid(make_bridge):
    harness = make_bridge()
    path = harness.root / "config" / "alas.json"
    before = harness.get("/instances/alas/config").json()
    response = harness.patch(
        "/instances/alas/config",
        json={
            "value": {
                "Daily.Daily.Count": 8,
                "Daily.Daily.Rate": "not-a-number",
                "Daily.Daily.Flag": "maybe",
                "Daily.Daily.Test": "bogus",
                "Daily.Daily.Locked": "unlock",
                "Daily.Scheduler.NextRun": "not a datetime",
                "No.Such.Key": 1,
            }
        },
    )
    assert response.status_code == 200
    payload = response.json()
    assert payload["valid"] == ["Daily.Daily.Count"]
    assert set(payload["invalid"]) == {
        "Daily.Daily.Rate",
        "Daily.Daily.Flag",
        "Daily.Daily.Test",
        "Daily.Daily.Locked",
        "Daily.Scheduler.NextRun",
        "No.Such.Key",
    }
    errors = payload["errors"]
    assert errors["Daily.Daily.Rate"] == "expected a number"
    assert errors["Daily.Daily.Flag"] == "expected a boolean"
    assert errors["Daily.Daily.Test"] == "Value not in allowed options"
    assert errors["Daily.Daily.Locked"] == "Read-only argument"
    assert errors["Daily.Scheduler.NextRun"] == "Expected datetime 'YYYY-MM-DD HH:MM:SS'"
    assert errors["No.Such.Key"] == "Unknown argument"

    after = json.loads(path.read_text(encoding="utf-8"))
    assert after["Daily"]["Daily"]["Count"] == 8
    # Invalid updates did not touch disk.
    assert after["Daily"]["Daily"]["Rate"] == before["Daily"]["Daily"]["Rate"]
    assert after["Daily"]["Daily"]["Flag"] == before["Daily"]["Daily"]["Flag"]
    assert after["Daily"]["Daily"]["Test"] == before["Daily"]["Daily"]["Test"]
    assert after["Daily"]["Scheduler"]["NextRun"] == before["Daily"]["Scheduler"]["NextRun"]


def test_patch_all_invalid_does_not_write_file(make_bridge):
    harness = make_bridge()
    path = harness.root / "config" / "alas.json"
    before = path.read_bytes()
    response = harness.patch(
        "/instances/alas/config",
        json={"value": {"Daily.Daily.Count": "abc", "Alas.Emulator.Serial": {"nested": True}}},
    )
    assert response.status_code == 200
    payload = response.json()
    assert payload["valid"] == []
    assert set(payload["invalid"]) == {"Daily.Daily.Count", "Alas.Emulator.Serial"}
    assert payload["errors"]["Daily.Daily.Count"] == "expected an integer"
    assert payload["errors"]["Alas.Emulator.Serial"] == "expected a string"
    assert path.read_bytes() == before


@pytest.mark.parametrize(
    ("value", "expected_error"),
    [
        (True, "expected an integer"),
        (1.5, "expected an integer"),
        ("7", 7),
    ],
)
def test_patch_numeric_schema_validation_detail(make_bridge, value, expected_error):
    harness = make_bridge()
    response = harness.patch("/instances/alas/config", json={"value": {"Daily.Daily.Count": value}})
    assert response.status_code == 200
    payload = response.json()
    if isinstance(expected_error, str):
        assert payload["valid"] == []
        assert payload["invalid"] == ["Daily.Daily.Count"]
        assert payload["errors"] == {"Daily.Daily.Count": expected_error}
    else:
        assert payload["valid"] == ["Daily.Daily.Count"]
        assert payload["invalid"] == []
        assert payload["errors"] == {}
        assert _raw_file(harness, "alas")["Daily"]["Daily"]["Count"] == expected_error


def test_patch_option_reset_with_null_or_empty_string(make_bridge):
    harness = make_bridge()
    response = harness.patch(
        "/instances/alas/config",
        json={"value": {"Daily.Daily.Test": None, "Daily.Daily.Name": ""}},
    )
    assert response.status_code == 200
    payload = response.json()
    assert set(payload["valid"]) == {"Daily.Daily.Test", "Daily.Daily.Name"}
    stored = _raw_file(harness, "alas")
    assert stored["Daily"]["Daily"]["Test"] == "main"
    assert stored["Daily"]["Daily"]["Name"] == ""


def test_patch_hidden_and_command_fields_are_read_only(make_bridge):
    harness = make_bridge()
    path = harness.root / "config" / "alas.json"
    before = path.read_bytes()
    response = harness.patch(
        "/instances/alas/config",
        json={
            "value": {
                "Daily.Daily.Hidden": "custom",
                "Daily.Daily.Special": "stored",
                "Daily.Scheduler.Command": "OtherTask",
            }
        },
    )
    assert response.status_code == 200
    payload = response.json()
    assert payload["valid"] == []
    assert set(payload["invalid"]) == {
        "Daily.Daily.Hidden",
        "Daily.Daily.Special",
        "Daily.Scheduler.Command",
    }
    assert payload["errors"] == {
        "Daily.Daily.Hidden": "Read-only argument",
        "Daily.Daily.Special": "Read-only argument",
        "Daily.Scheduler.Command": "Read-only argument",
    }
    assert path.read_bytes() == before


def test_patch_refreshes_hub_scheduler_on_valid_only(make_bridge):
    harness = make_bridge()
    harness.ctx.refresh_scheduler("alas")
    before = harness.ctx.hub.latest_scheduler("alas")
    assert before is not None and before["pending"] == []

    invalid = harness.patch("/instances/alas/config", json={"value": {"Daily.Daily.Count": "nope"}})
    assert invalid.status_code == 200
    assert harness.ctx.hub.latest_scheduler("alas") == before

    valid = harness.patch(
        "/instances/alas/config",
        json={
            "value": {
                "Daily.Scheduler.Enable": True,
                "Daily.Scheduler.NextRun": "2020-01-01 00:00:00",
                "Daily.Scheduler.Command": "Daily",
            }
        },
    )
    assert valid.status_code == 200
    after = harness.ctx.hub.latest_scheduler("alas")
    assert after is not None
    assert after["pending"][0]["command"] == "Daily"


# ---------------------------------------------------------------------------
# PATCH errors
# ---------------------------------------------------------------------------


def test_patch_mixed_body_form_rejected_400(make_bridge):
    harness = make_bridge()
    response = harness.patch(
        "/instances/alas/config",
        json={"value": {"Daily.Daily.Count": 1}, "Event.Event.Stage": "B"},
    )
    assert response.status_code == 400
    assert response.json()["detail"] == "Body must be either {'value': {...}} or a flat path map, not both"


def test_patch_value_not_object_rejected_400(make_bridge):
    harness = make_bridge()
    response = harness.patch("/instances/alas/config", json={"value": [1, 2]})
    assert response.status_code == 400
    assert response.json()["detail"] == "Invalid request"


@pytest.mark.parametrize("body", [{}, {"value": {}}, {"value": None}])
def test_patch_empty_body_rejected_400(make_bridge, body):
    harness = make_bridge()
    response = harness.patch("/instances/alas/config", json=body)
    assert response.status_code == 400
    assert response.json()["detail"] == "No config values provided"


def test_patch_template_forbidden_403(make_bridge):
    harness = make_bridge()
    path = harness.root / "config" / "template.json"
    before = path.read_bytes()
    response = harness.patch("/instances/template/config", json={"value": {"Daily.Daily.Count": 5}})
    assert response.status_code == 403
    assert response.json()["detail"] == "template is read-only"
    assert path.read_bytes() == before


def test_patch_mod_instance_forbidden_403(make_bridge):
    mod_cfg = {"MaaCopilot": {"Scheduler": {"Enable": True}, "MaaCopilot": {"Stage": "1-1"}}}
    harness = make_bridge(instances={"maa1.maa": mod_cfg})
    response = harness.patch(
        "/instances/maa1/config",
        json={"value": {"MaaCopilot.MaaCopilot.Stage": "2-2"}},
    )
    assert response.status_code == 403
    assert response.json()["detail"] == "Mod instance maa1 is read-only"
    assert _raw_file(harness, "maa1.maa") == mod_cfg


def test_patch_missing_instance_404(make_bridge):
    harness = make_bridge()
    response = harness.patch("/instances/ghost/config", json={"value": {"Daily.Daily.Count": 1}})
    assert response.status_code == 404


def test_patch_preserves_raw_instance_config(make_bridge):
    harness = make_bridge()
    harness.patch("/instances/alas/config", json={"value": {"Daily.Daily.Count": 6}})
    merged = harness.get("/instances/alas/config").json()
    assert merged["Daily"]["Daily"]["Count"] == 6
    assert merged["Alas"]["Emulator"]["Serial"] == "127.0.0.1:5555"
    # Export roundtrip also reflects the persisted patch.
    exported = harness.get("/instances/alas/export").json()
    assert exported["Daily"]["Daily"]["Count"] == 6


def test_patch_instance_created_with_empty_serial(make_bridge):
    harness = make_bridge(with_instance=False)
    assert harness.post("/instances", json={"name": "fresh"}).status_code == 200
    response = harness.patch(
        "/instances/fresh/config",
        json={"value": {"Alas.Emulator.Serial": "127.0.0.1:5555"}},
    )
    assert response.status_code == 200
    assert response.json()["valid"] == ["Alas.Emulator.Serial"]
    assert _raw_file(harness, "fresh")["Alas"]["Emulator"]["Serial"] == "127.0.0.1:5555"


def test_patch_serial_survives_build_config_helper():
    # Sanity for the fixture used above: the serial is non-empty by default.
    assert build_instance_config()["Alas"]["Emulator"]["Serial"] == "127.0.0.1:5555"
