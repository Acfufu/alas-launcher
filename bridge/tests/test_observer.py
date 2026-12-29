"""ReadOnlyConfigObserver tests: merge, H4 scheduler math, M2 patch, M8 server."""

from __future__ import annotations

import copy
import json
from datetime import datetime, timedelta
from pathlib import Path
from typing import Any

import pytest

from alas_bridge.observer import (
    ConfigCorrupt,
    InstanceNotFound,
    LanguageNotFound,
    ModReadOnly,
    ObserverError,
    ReadOnlyConfigObserver,
    SchemaNotFound,
    TemplateReadOnly,
    _parse_priority,
    to_jsonable,
)
from support import build_instance_config, build_runtime_tree, set_path, write_json


@pytest.fixture
def root(tmp_path: Path) -> Path:
    return build_runtime_tree(
        tmp_path / "runtime",
        instances={
            "maa1.maa": {"MaaCopilot": {"Scheduler": {"Enable": True, "Command": "MaaCopilot"}}},
            "custom": build_instance_config(
                {
                    "Alas.Emulator.Serial": "emulator-5554",
                    "Alas.Emulator.PackageName": "com.YoStarEN.AzurLane",
                    "Daily.Daily.Count": 9,
                }
            ),
        },
    )


@pytest.fixture
def observer(root: Path) -> ReadOnlyConfigObserver:
    return ReadOnlyConfigObserver(root)


def _raw(path: Path) -> Any:
    return json.loads(path.read_text(encoding="utf-8"))


# ---------------------------------------------------------------------------
# Instance discovery / validation
# ---------------------------------------------------------------------------


def test_require_instance_and_errors(observer: ReadOnlyConfigObserver) -> None:
    assert observer.require_instance("alas") is None
    assert observer.require_instance("maa1") == "maa"
    for bad in ("missing", "template", "bad/name", "..", "a.b", "template-maa"):
        with pytest.raises(InstanceNotFound):
            observer.require_instance(bad)
    assert observer.has_instance("alas")
    assert not observer.has_instance("template")
    assert not observer.has_instance("missing")
    records = {rec.name: rec for rec in observer.list_instances()}
    assert set(records) == {"alas", "custom", "maa1"}
    assert records["maa1"].mod == "maa"
    assert records["alas"].mod is None
    assert records["alas"].modified


# ---------------------------------------------------------------------------
# load_config merge semantics
# ---------------------------------------------------------------------------


def test_load_config_merges_defaults_and_preserves_unknown(root: Path, observer: ReadOnlyConfigObserver) -> None:
    raw = {
        "Alas": {"Emulator": {"Serial": "abc", "CustomKey": 1}},
        "Daily": {"Scheduler": {"Enable": True}},
        "Extra": {"X": 1},
    }
    write_json(root / "config" / "partial.json", raw)
    before = (root / "config" / "partial.json").read_bytes()
    merged = observer.load_config("partial")
    assert (root / "config" / "partial.json").read_bytes() == before
    assert merged["Alas"]["Emulator"]["Serial"] == "abc"
    assert merged["Alas"]["Emulator"]["PackageName"] == "auto"
    assert merged["Alas"]["Emulator"]["CustomKey"] == 1
    assert merged["Extra"] == {"X": 1}
    assert merged["Daily"]["Scheduler"]["Enable"] is True
    assert merged["Daily"]["Daily"]["Count"] == 3
    assert merged["Daily"]["Scheduler"]["Command"] == "Daily"
    jsonable = to_jsonable(merged)
    assert jsonable["Daily"]["Scheduler"]["NextRun"] == "2020-01-01 00:00:00"


def test_load_config_coerces_string_values(root: Path, observer: ReadOnlyConfigObserver) -> None:
    write_json(
        root / "config" / "typed.json",
        {
            "Alas": {"Emulator": {"Serial": 123, "ServerName": "bogus"}},
            "Daily": {
                "Scheduler": {"Command": "Hack", "SuccessInterval": 999, "Enable": True},
                "Daily": {"Count": "7", "Rate": "2.5", "Flag": True, "Name": "hi", "Test": "bogus"},
            },
            "Event": {"Event": {"Stage": "B"}},
            "Main": {"Main": {"Stage": "2"}},
        },
    )
    merged = observer.load_config("typed")
    assert merged["Alas"]["Emulator"]["Serial"] == "123"
    assert merged["Alas"]["Emulator"]["ServerName"] == "disabled"
    daily = merged["Daily"]["Daily"]
    assert daily["Count"] == 7
    assert daily["Rate"] == 2.5
    assert daily["Flag"] is True
    assert daily["Name"] == "hi"
    assert daily["Test"] == "main"
    assert daily["Locked"] == "locked"
    assert daily["Hidden"] == "hidden"
    assert daily["Special"] == "x"
    assert merged["Daily"]["Scheduler"]["Command"] == "Daily"
    assert merged["Daily"]["Scheduler"]["SuccessInterval"] == 0
    assert merged["Daily"]["Scheduler"]["Enable"] is True
    assert merged["Event"]["Event"]["Stage"] == "B"


def test_load_config_empty_and_none_reset_to_defaults(root: Path, observer: ReadOnlyConfigObserver) -> None:
    write_json(
        root / "config" / "resets.json",
        {
            "Daily": {
                "Daily": {"Count": "", "Test": None, "Flag": "false"},
                "Scheduler": {"Command": "TotallyDifferent"},
            }
        },
    )
    merged = observer.load_config("resets")
    assert merged["Daily"]["Daily"]["Count"] == 3
    assert merged["Daily"]["Daily"]["Test"] == "main"
    assert merged["Daily"]["Daily"]["Flag"] is False
    assert merged["Daily"]["Scheduler"]["Command"] == "Daily"


def test_load_config_stored_hidden_keeps_value(root: Path, observer: ReadOnlyConfigObserver) -> None:
    write_json(root / "config" / "stored.json", {"Daily": {"Daily": {"Special": "custom"}}})
    merged = observer.load_config("stored")
    assert merged["Daily"]["Daily"]["Special"] == "custom"


def test_load_config_mod_instance_is_raw(observer: ReadOnlyConfigObserver) -> None:
    assert observer.load_config("maa1") == {
        "MaaCopilot": {"Scheduler": {"Enable": True, "Command": "MaaCopilot"}}
    }
    assert "Alas" not in observer.load_config("maa1")


def test_load_config_template(observer: ReadOnlyConfigObserver, root: Path) -> None:
    merged = observer.load_config("template")
    raw = _raw(root / "config" / "template.json")
    assert merged["Alas"]["Emulator"]["Serial"] == raw["Alas"]["Emulator"]["Serial"]
    assert merged["Daily"]["Daily"]["Count"] == 3
    assert merged["Alas"]["Emulator"]["ScreenshotMethod"] == "auto"


def test_load_config_corrupt_and_missing(root: Path, observer: ReadOnlyConfigObserver) -> None:
    (root / "config" / "broken.json").write_text("{oops", encoding="utf-8")
    with pytest.raises(ConfigCorrupt):
        observer.load_config("broken")
    (root / "config" / "list.json").write_text("[1,2]", encoding="utf-8")
    with pytest.raises(ConfigCorrupt):
        observer.load_config("list")
    with pytest.raises(InstanceNotFound):
        observer.load_config("ghost")


# ---------------------------------------------------------------------------
# H4 scheduler snapshot (read-only scheduling math)
# ---------------------------------------------------------------------------


def test_scheduler_snapshot_three_columns(root: Path, observer: ReadOnlyConfigObserver) -> None:
    cfg = build_instance_config(
        {
            "Daily.Scheduler.Enable": True,
            "Daily.Scheduler.NextRun": "2020-01-01 00:00:00",
            "Event.Scheduler.Enable": True,
            "Event.Scheduler.NextRun": "2099-01-01 00:00:00",
        }
    )
    write_json(root / "config" / "sched.json", cfg)
    before = (root / "config" / "sched.json").read_bytes()
    snapshot = observer.scheduler_snapshot("sched")
    assert (root / "config" / "sched.json").read_bytes() == before
    assert snapshot == {
        "current": None,
        "pending": [{"command": "Daily", "next_run": "2020-01-01 00:00:00"}],
        "waiting": [{"command": "Event", "next_run": "2099-01-01 00:00:00"}],
    }


def test_scheduler_snapshot_does_not_mutate_disk_or_clamp(root: Path, observer: ReadOnlyConfigObserver) -> None:
    """H4: no config_override(), no force-enable, no NextRun clamping."""

    cfg = build_instance_config(
        {
            "Daily.Scheduler.Enable": False,  # disabled stays excluded
            "Daily.Scheduler.NextRun": "2020-01-01 00:00:00",
            "Main.Scheduler.Enable": True,
            "Main.Scheduler.NextRun": "2020-01-01 00:00:00",  # stale, must not be clamped
        }
    )
    path = root / "config" / "h4.json"
    write_json(path, cfg)
    before = path.read_bytes()
    snapshot = observer.scheduler_snapshot("h4")
    assert path.read_bytes() == before
    assert snapshot["pending"] == [{"command": "Main", "next_run": "2020-01-01 00:00:00"}]
    assert snapshot["waiting"] == []


def test_scheduler_snapshot_priority_order_and_unmatched_dropped(
    root: Path, observer: ReadOnlyConfigObserver
) -> None:
    # Priority omits Main: enabled Main is filtered out like upstream Filter.
    (root / "module/config/config_manual.py").write_text(
        'SCHEDULER_PRIORITY = """\n    Daily > Event\n"""\n', encoding="utf-8"
    )
    cfg = build_instance_config(
        {
            "Main.Scheduler.Enable": True,
            "Main.Scheduler.NextRun": "2020-01-01 00:00:00",
            "Event.Scheduler.Enable": True,
            "Event.Scheduler.NextRun": "2020-01-01 00:00:00",
            "Daily.Scheduler.Enable": True,
            "Daily.Scheduler.NextRun": "2020-01-01 00:00:00",
        }
    )
    write_json(root / "config" / "prio.json", cfg)
    snapshot = observer.scheduler_snapshot("prio")
    assert [item["command"] for item in snapshot["pending"]] == ["Daily", "Event"]
    assert snapshot["waiting"] == []


def test_scheduler_snapshot_waiting_sorted_by_next_run(root: Path, observer: ReadOnlyConfigObserver) -> None:
    cfg = build_instance_config(
        {
            "Daily.Scheduler.Enable": True,
            "Daily.Scheduler.NextRun": "2030-01-01 00:00:00",
            "Event.Scheduler.Enable": True,
            "Event.Scheduler.NextRun": "2029-01-01 00:00:00",
            "Main.Scheduler.Enable": True,
            "Main.Scheduler.NextRun": "2031-01-01 00:00:00",
        }
    )
    write_json(root / "config" / "wait.json", cfg)
    snapshot = observer.scheduler_snapshot("wait")
    assert snapshot["pending"] == []
    assert [item["command"] for item in snapshot["waiting"]] == ["Event", "Daily", "Main"]
    assert [item["next_run"] for item in snapshot["waiting"]] == [
        "2029-01-01 00:00:00",
        "2030-01-01 00:00:00",
        "2031-01-01 00:00:00",
    ]


def test_scheduler_snapshot_hoarding_duration(root: Path, observer: ReadOnlyConfigObserver) -> None:
    recent = (datetime.now() - timedelta(minutes=30)).strftime("%Y-%m-%d %H:%M:%S")
    cfg = build_instance_config(
        {
            "Daily.Scheduler.Enable": True,
            "Daily.Scheduler.NextRun": recent,
            "Alas.Optimization.TaskHoardingDuration": 0,
        }
    )
    write_json(root / "config" / "hoard.json", cfg)
    assert [item["command"] for item in observer.scheduler_snapshot("hoard")["pending"]] == ["Daily"]

    set_path(cfg, "Alas.Optimization.TaskHoardingDuration", 60)
    write_json(root / "config" / "hoard.json", cfg)
    snap = observer.scheduler_snapshot("hoard")
    assert snap["pending"] == []
    assert [item["command"] for item in snap["waiting"]] == ["Daily"]


def test_scheduler_snapshot_bad_datetime_goes_pending_first(
    root: Path, observer: ReadOnlyConfigObserver
) -> None:
    cfg = build_instance_config(
        {
            "Main.Scheduler.Enable": True,
            "Main.Scheduler.NextRun": "2020-01-01 00:00:00",
            "Daily.Scheduler.Enable": True,
            "Daily.Scheduler.NextRun": "not-a-date",
        }
    )
    write_json(root / "config" / "badtime.json", cfg)
    snap = observer.scheduler_snapshot("badtime")
    assert snap["pending"][0] == {"command": "Daily", "next_run": "not-a-date"}
    assert snap["pending"][1] == {"command": "Main", "next_run": "2020-01-01 00:00:00"}


def test_scheduler_snapshot_fallback_priority(root: Path, observer: ReadOnlyConfigObserver) -> None:
    (root / "module/config/config_manual.py").unlink()
    cfg = build_instance_config(
        {
            "Main.Scheduler.Enable": True,
            "Main.Scheduler.NextRun": "2020-01-01 00:00:00",
            "Daily.Scheduler.Enable": True,
            "Daily.Scheduler.NextRun": "2020-01-01 00:00:00",
        }
    )
    write_json(root / "config" / "fallback.json", cfg)
    snap = observer.scheduler_snapshot("fallback")
    assert [item["command"] for item in snap["pending"]] == ["Daily", "Main"]


def test_parse_priority_normalises_lookalikes() -> None:
    groups = _parse_priority("A ＞ B – C\n> D-E")  # noqa: RUF001 (intentional look-alike separators)
    # look-alike > splits groups; look-alike dash joins commands in one group.
    assert groups == [("a",), ("b", "c"), ("d", "e")]
    assert _parse_priority("  >  > ") == []


def test_scheduler_snapshot_mod_instance(root: Path, observer: ReadOnlyConfigObserver) -> None:
    snap = observer.scheduler_snapshot("maa1")
    assert set(snap) == {"current", "pending", "waiting"}
    assert snap["current"] is None
    assert snap["pending"][0]["command"] == "MaaCopilot"
    assert snap["waiting"] == []
    with pytest.raises(InstanceNotFound):
        observer.scheduler_snapshot("missing")


# ---------------------------------------------------------------------------
# M8 server resolution
# ---------------------------------------------------------------------------


def test_resolve_server_precedence(observer: ReadOnlyConfigObserver) -> None:
    assert observer.resolve_server() == "cn"
    assert observer.resolve_server(server="jp") == "jp"
    assert observer.resolve_server(server="en") == "en"
    assert observer.resolve_server(server="bogus") == "cn"
    # custom has PackageName com.YoStarEN.AzurLane
    assert observer.resolve_server(instance="custom") == "en"
    assert observer.resolve_server(instance="custom", server="jp") == "jp"
    assert observer.resolve_server(instance="alas") == "cn"
    with pytest.raises(InstanceNotFound):
        observer.resolve_server(instance="ghost")


def test_resolve_server_channel_package(root: Path, observer: ReadOnlyConfigObserver) -> None:
    cfg = build_instance_config({"Alas.Emulator.PackageName": "com.hkmanjuu.azurlane.gp.mc"})
    write_json(root / "config" / "tw.json", cfg)
    assert observer.resolve_server(instance="tw") == "tw"


def test_resolve_server_uses_upstream_lookup_when_available(
    root: Path, observer: ReadOnlyConfigObserver, fake_engine_tree: Path
) -> None:
    # Fake upstream module.config.server maps both YoStar packages explicitly.
    cfg = build_instance_config({"Alas.Emulator.PackageName": "com.YoStarJP.AzurLane"})
    write_json(root / "config" / "jp.json", cfg)
    assert observer.resolve_server(instance="jp") == "jp"


def test_schema_server_resolution(observer: ReadOnlyConfigObserver) -> None:
    default = observer.schema("alas")
    assert set(default) == {"args", "menu", "mod", "server", "read_only"}
    assert default["mod"] == "alas"
    assert default["server"] == "cn"
    assert default["read_only"] is False
    assert default["args"]["Alas"]["Emulator"]["PackageName"]["option"] == [
        "auto",
        "com.bilibili.azurlane",
        "com.bilibili.blhx.mi",
    ]
    assert default["args"]["Alas"]["Emulator"]["ServerName"]["option"] == ["disabled", "cn"]
    assert default["args"]["Alas"]["Emulator"]["ScreenshotMethod"]["type"] == "select"

    en = observer.schema("alas", server="en")
    assert en["server"] == "en"
    assert en["args"]["Alas"]["Emulator"]["PackageName"]["option"] == ["auto", "com.YoStarEN.AzurLane"]
    assert en["args"]["Alas"]["Emulator"]["ServerName"]["option"] == ["disabled", "en"]
    shot = en["args"]["Alas"]["Emulator"]["ScreenshotMethod"]
    assert shot["option"] == ["a"]
    assert shot["type"] == "state"

    by_instance = observer.schema("alas", instance="custom")
    assert by_instance["server"] == "en"
    assert by_instance["args"]["Alas"]["Emulator"]["PackageName"]["option"] == [
        "auto",
        "com.YoStarEN.AzurLane",
    ]

    jp = observer.schema("alas", server="jp")
    assert jp["args"]["Alas"]["Emulator"]["PackageName"]["option"] == ["auto", "com.YoStarJP.AzurLane"]
    tw = observer.schema("alas", server="tw")
    assert tw["args"]["Alas"]["Emulator"]["PackageName"]["option"] == ["auto", "com.hkmanjuu.azurlane.gp"]
    assert tw["args"]["Alas"]["Emulator"]["ServerName"]["option"] == ["disabled", "cn", "en", "jp", "tw"]


def test_schema_mod_and_errors(observer: ReadOnlyConfigObserver, root: Path) -> None:
    maa = observer.schema("maa")
    assert maa["mod"] == "maa"
    assert maa["read_only"] is True
    assert "MaaCopilot" in maa["args"]
    with pytest.raises(SchemaNotFound):
        observer.schema("nope")
    with pytest.raises(SchemaNotFound):
        observer.schema_args("nope")

    (root / "module/config/argument/args.json").write_text("{bad", encoding="utf-8")
    observer._schema_cache.clear()
    with pytest.raises(ConfigCorrupt):
        observer.schema("alas")


def test_schema_cache_returns_copies_and_invalidates(root: Path, observer: ReadOnlyConfigObserver) -> None:
    first = observer.schema("alas")
    first["args"]["Alas"]["Emulator"]["Serial"]["value"] = "MUTATED"
    second = observer.schema("alas")
    assert second["args"]["Alas"]["Emulator"]["Serial"]["value"] == "auto"

    changed = copy.deepcopy(json.loads((root / "module/config/argument/args.json").read_text(encoding="utf-8")))
    changed["Alas"]["Extra"] = {"X": {"type": "input", "value": "1", "valuetype": "str"}}
    write_json(root / "module/config/argument/args.json", changed)
    third = observer.schema("alas")
    assert "Extra" in third["args"]["Alas"]


def test_schema_missing_menu(root: Path, observer: ReadOnlyConfigObserver) -> None:
    (root / "module/config/argument/menu.json").unlink()
    with pytest.raises(SchemaNotFound):
        observer.schema("alas")


# ---------------------------------------------------------------------------
# i18n
# ---------------------------------------------------------------------------


def test_i18n(observer: ReadOnlyConfigObserver, root: Path) -> None:
    assert observer.i18n("zh-CN") == {"Alas": {"Emulator": {"Serial": "模拟器"}}}
    assert observer.i18n("en-US") == {"Alas": {"Emulator": {"Serial": "Emulator"}}}
    for bad in ("fr-FR", "../zh-CN", "en US", "x" * 33, ""):
        with pytest.raises(LanguageNotFound):
            observer.i18n(bad)
    (root / "module/config/i18n/broken.json").write_text("{nope", encoding="utf-8")
    with pytest.raises(ConfigCorrupt):
        observer.i18n("broken")


# ---------------------------------------------------------------------------
# M2 strongly-typed patch
# ---------------------------------------------------------------------------


def test_apply_config_patch_valid_persists_merged_config(root: Path, observer: ReadOnlyConfigObserver) -> None:
    result = observer.apply_config_patch(
        "alas",
        {
            "Daily.Daily.Count": "4",
            "Daily.Scheduler.Enable": "true",
            "Daily.Daily.Rate": 2,
            "Daily.Daily.Test": "event",
            "Alas.Emulator.ServerName": "jp",
            "Daily.Scheduler.NextRun": "2030-01-02T03:04:05",
            "Emotion.Emotion.Value": 5,
        },
    )
    assert result["invalid"] == []
    assert result["errors"] == {}
    assert "Daily.Daily.Count" in result["valid"]
    assert "Emotion.Emotion.Value" in result["valid"]
    assert "Emotion.Emotion.Record" in result["valid"]

    stored = _raw(root / "config" / "alas.json")
    assert stored["Daily"]["Daily"]["Count"] == 4
    assert isinstance(stored["Daily"]["Daily"]["Count"], int)
    assert stored["Daily"]["Scheduler"]["Enable"] is True
    assert stored["Daily"]["Daily"]["Rate"] == 2.0
    assert stored["Daily"]["Daily"]["Test"] == "event"
    assert stored["Alas"]["Emulator"]["ServerName"] == "jp"
    assert stored["Daily"]["Scheduler"]["NextRun"] == "2030-01-02 03:04:05"
    assert stored["Alas"]["Emulator"]["Serial"] == "127.0.0.1:5555"
    assert isinstance(stored["Emotion"]["Emotion"]["Record"], str)
    assert stored["Emotion"]["Emotion"]["Record"]


def test_apply_config_patch_reports_invalid_detail(root: Path, observer: ReadOnlyConfigObserver) -> None:
    before = (root / "config" / "alas.json").read_bytes()
    payload = {
        "Daily.Daily.Nope": 1,
        "Daily.Daily.Count": "abc",
        "Daily.Daily.Rate": "x",
        "Daily.Daily.Flag": "maybe",
        "Daily.Daily.Test": "nope",
        "Daily.Scheduler.SuccessInterval": 1,
        "Daily.Scheduler.Command": "Hack",
        "Daily.Daily.Locked": "y",
        "Daily.Scheduler.NextRun": "tomorrow",
        "Daily.Daily": {"x": 1},
        "Alas.Emulator.PackageName": True,
    }
    result = observer.apply_config_patch("alas", payload)
    assert result["valid"] == []
    assert set(result["invalid"]) == set(payload)
    errors = result["errors"]
    assert errors["Daily.Daily.Nope"] == "Unknown argument"
    assert errors["Daily.Daily.Count"] == "expected an integer"
    assert errors["Daily.Daily.Rate"] == "expected a number"
    assert errors["Daily.Daily.Flag"] == "expected a boolean"
    assert errors["Daily.Daily.Test"] == "Value not in allowed options"
    assert errors["Daily.Scheduler.SuccessInterval"] == "Read-only argument"
    assert errors["Daily.Scheduler.Command"] == "Read-only argument"
    assert errors["Daily.Daily.Locked"] == "Read-only argument"
    assert errors["Daily.Scheduler.NextRun"] == "Expected datetime 'YYYY-MM-DD HH:MM:SS'"
    assert errors["Daily.Daily"] == "Unknown argument"
    assert errors["Alas.Emulator.PackageName"] == "expected a string"
    assert (root / "config" / "alas.json").read_bytes() == before


def test_apply_config_patch_partial_validity(root: Path, observer: ReadOnlyConfigObserver) -> None:
    result = observer.apply_config_patch(
        "alas", {"Daily.Daily.Count": 9, "Daily.Daily.Bogus": 1}
    )
    assert result["valid"] == ["Daily.Daily.Count"]
    assert result["invalid"] == ["Daily.Daily.Bogus"]
    assert result["errors"] == {"Daily.Daily.Bogus": "Unknown argument"}
    stored = _raw(root / "config" / "alas.json")
    assert stored["Daily"]["Daily"]["Count"] == 9
    assert "Bogus" not in stored["Daily"]["Daily"]


def test_apply_config_patch_empty_value_resets_to_default(observer: ReadOnlyConfigObserver) -> None:
    observer.apply_config_patch("alas", {"Daily.Daily.Count": 8, "Daily.Daily.Test": "event"})
    result = observer.apply_config_patch("alas", {"Daily.Daily.Count": None, "Daily.Daily.Test": ""})
    assert result["invalid"] == []
    merged = observer.load_config("alas")
    assert merged["Daily"]["Daily"]["Count"] == 3
    assert merged["Daily"]["Daily"]["Test"] == "main"


def test_apply_config_patch_bool_and_option_strictness(observer: ReadOnlyConfigObserver) -> None:
    result = observer.apply_config_patch(
        "alas",
        {
            "Daily.Daily.Count": True,
            "Daily.Scheduler.Enable": 1,
            "Daily.Daily.Flag": 1,
            "Daily.Daily.Rate": 1,
        },
    )
    assert result["invalid"] == ["Daily.Daily.Count"]
    assert result["errors"] == {"Daily.Daily.Count": "expected an integer"}
    assert set(result["valid"]) == {
        "Daily.Scheduler.Enable",
        "Daily.Daily.Flag",
        "Daily.Daily.Rate",
    }
    merged = observer.load_config("alas")
    assert merged["Daily"]["Scheduler"]["Enable"] is True
    assert merged["Daily"]["Daily"]["Flag"] is True
    assert merged["Daily"]["Daily"]["Rate"] == 1.0
    bad = observer.apply_config_patch("alas", {"Daily.Scheduler.Enable": 2})
    assert bad["errors"]["Daily.Scheduler.Enable"] == "expected a boolean"


def test_apply_config_patch_resets_stale_next_run(root: Path, observer: ReadOnlyConfigObserver) -> None:
    cfg = build_instance_config(
        {
            "Daily.Scheduler.Enable": True,
            "Daily.Scheduler.NextRun": "2099-01-01 00:00:00",
            "Main.Scheduler.Enable": True,
            "Main.Scheduler.NextRun": (datetime.now() + timedelta(days=10)).strftime("%Y-%m-%d %H:%M:%S"),
        }
    )
    write_json(root / "config" / "stale.json", cfg)
    result = observer.apply_config_patch("stale", {"Daily.Daily.Count": 5})
    assert result["valid"] == ["Daily.Daily.Count"]
    stored = _raw(root / "config" / "stale.json")
    assert stored["Daily"]["Scheduler"]["NextRun"] == ""
    assert stored["Main"]["Scheduler"]["NextRun"] != ""
    # Reloading treats the blank NextRun as the schema default.
    merged = observer.load_config("stale")
    assert to_jsonable(merged)["Daily"]["Scheduler"]["NextRun"] == "2020-01-01 00:00:00"


def test_apply_config_patch_protected_targets(root: Path, observer: ReadOnlyConfigObserver) -> None:
    with pytest.raises(TemplateReadOnly):
        observer.apply_config_patch("template", {"Daily.Daily.Count": 1})
    with pytest.raises(ModReadOnly):
        observer.apply_config_patch("maa1", {"MaaCopilot.MaaCopilot.Stage": "1-2"})
    with pytest.raises(InstanceNotFound):
        observer.apply_config_patch("ghost", {"Daily.Daily.Count": 1})
    bad: Any = ["not", "a", "dict"]
    with pytest.raises(ObserverError) as excinfo:
        observer.apply_config_patch("alas", bad)
    assert excinfo.value.status_code == 400


# ---------------------------------------------------------------------------
# Export / import / create helpers
# ---------------------------------------------------------------------------


def test_export_config(observer: ReadOnlyConfigObserver) -> None:
    exported = observer.export_config("alas")
    assert exported["Alas"]["Emulator"]["Serial"] == "127.0.0.1:5555"
    assert exported["Daily"]["Scheduler"]["NextRun"] == "2020-01-01 00:00:00"
    assert isinstance(exported["Daily"]["Scheduler"]["NextRun"], str)
    assert observer.export_config("template")["Daily"]["Daily"]["Count"] == 3
    assert observer.export_config("maa1") == {
        "MaaCopilot": {"Scheduler": {"Enable": True, "Command": "MaaCopilot"}}
    }
    with pytest.raises(InstanceNotFound):
        observer.export_config("ghost")


def test_prepare_import_config_clears_serial(observer: ReadOnlyConfigObserver) -> None:
    payload = {
        "Alas": {"Emulator": {"Serial": "emulator-5554", "PackageName": "auto"}},
        "Daily": {"Daily": {"Count": 5}},
    }
    original = copy.deepcopy(payload)
    prepared = observer.prepare_import_config(payload)
    assert payload == original  # input is not mutated
    assert prepared["Alas"]["Emulator"]["Serial"] == ""
    assert prepared["Alas"]["Emulator"]["PackageName"] == "auto"
    assert prepared["Daily"]["Daily"]["Count"] == 5

    kept = observer.prepare_import_config(payload, keep_serial=True)
    assert kept["Alas"]["Emulator"]["Serial"] == "emulator-5554"


def test_prepare_import_config_rejects_bad_payloads(observer: ReadOnlyConfigObserver) -> None:
    with pytest.raises(ObserverError) as excinfo:
        observer.prepare_import_config({})
    assert excinfo.value.status_code == 400
    with pytest.raises(ObserverError) as excinfo:
        observer.prepare_import_config({"Alas": 1})
    assert excinfo.value.status_code == 400
    with pytest.raises(ObserverError) as excinfo:
        observer.prepare_import_config({"": {}})
    assert excinfo.value.status_code == 400


def test_build_new_instance_config_clears_serial(observer: ReadOnlyConfigObserver) -> None:
    from_template = observer.build_new_instance_config()
    assert from_template["Alas"]["Emulator"]["Serial"] == ""
    assert from_template["Daily"]["Daily"]["Count"] == 3
    assert from_template["Daily"]["Scheduler"]["NextRun"] == "2020-01-01 00:00:00"

    from_custom = observer.build_new_instance_config("custom")
    assert from_custom["Alas"]["Emulator"]["Serial"] == ""
    assert from_custom["Alas"]["Emulator"]["PackageName"] == "com.YoStarEN.AzurLane"
    assert from_custom["Daily"]["Daily"]["Count"] == 9

    # Explicit "template" and whitespace fall back to the template.
    assert observer.build_new_instance_config("template") == from_template
    assert observer.build_new_instance_config("   ") == from_template

    with pytest.raises(InstanceNotFound):
        observer.build_new_instance_config("ghost")
