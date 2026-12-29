"""Filesystem layout, instance-name validation and JSON helper tests."""

from __future__ import annotations

import json
from datetime import datetime
from pathlib import Path
from typing import Any, cast

import pytest

from alas_bridge import paths
from alas_bridge.paths import (
    atomic_write_json,
    config_file,
    deep_get,
    deep_iter,
    deep_merge,
    deep_set,
    i18n_file,
    instance_config_path,
    instance_mod,
    is_template_name,
    list_instances,
    mod_dict,
    mod_func_dict,
    schema_args_file,
    schema_menu_file,
    split_keys,
    template_file,
    to_server,
    valid_start_funcs,
    validate_instance_name,
)
from support import build_runtime_tree, build_template_config

# ---------------------------------------------------------------------------
# validate_instance_name (audit M3 / M6)
# ---------------------------------------------------------------------------


@pytest.mark.parametrize(
    "name",
    ["alas", "my-instance", "acc_1", "ALAS", "a", "行动", "x" * 64],
)
def test_validate_instance_name_accepts(name: str) -> None:
    assert validate_instance_name(name) is None


def test_validate_instance_name_rejects_empty_and_whitespace() -> None:
    assert validate_instance_name("") == "Empty name"
    assert validate_instance_name(" alas") == "Name must not have leading or trailing whitespace"
    assert validate_instance_name("alas ") == "Name must not have leading or trailing whitespace"
    assert validate_instance_name("alas\n") == "Name must not have leading or trailing whitespace"


@pytest.mark.parametrize("char", list('\\/:*?"<>|'))
def test_validate_instance_name_rejects_invalid_chars(char: str) -> None:
    error = validate_instance_name(f"bad{char}name")
    assert error is not None
    assert "Invalid characters" in error


@pytest.mark.parametrize(
    "name",
    [
        ".",
        "..",
        ".hidden",
        "a..b",
        "../escape",
        "sub/dir",
        "C:\\x",
        "a\x00b",
        "a\x1fb",
        "a\x7fb",
    ],
)
def test_validate_instance_name_rejects_traversal_and_control(name: str) -> None:
    assert validate_instance_name(name) is not None


@pytest.mark.parametrize("name", ["template", "template2", "template-", "template-maa", "templatefoo"])
def test_validate_instance_name_reserves_template(name: str) -> None:
    assert validate_instance_name(name) == "Reserved name: template"
    assert is_template_name(name)


@pytest.mark.parametrize("name", ["a.b", "alas.maa", "x.fpy"])
def test_validate_instance_name_rejects_dots(name: str) -> None:
    error = validate_instance_name(name)
    assert error is not None
    assert "Invalid characters" in error


def test_validate_instance_name_rejects_too_long() -> None:
    assert validate_instance_name("x" * 65) == "Name too long (max 64 characters)"
    assert validate_instance_name("x" * 64) is None



# ---------------------------------------------------------------------------
# Instance discovery
# ---------------------------------------------------------------------------


def test_list_and_mod_detection(tmp_path: Path) -> None:
    root = build_runtime_tree(
        tmp_path / "rt",
        instances={
            "second": build_template_config(),
            "maa1.maa": {"MaaCopilot": {}},
            "fpy1.fpy": {"Fpy": {}},
            "weird.unknown": {"X": {}},
            "both": {"Alas": {}},
            "both.maa": {"MaaCopilot": {}},
        },
    )
    (root / "config" / "backup.json.bak").write_text("{}", encoding="utf-8")
    (root / "config" / "notes.txt").write_text("x", encoding="utf-8")
    (root / "config" / "template.maa.json").write_text("{}", encoding="utf-8")

    assert list_instances(root) == ["alas", "both", "fpy1", "maa1", "second"]
    # A plain <name>.json always wins over <name>.<mod>.json.
    assert instance_mod(root, "both") is None
    assert instance_mod(root, "maa1") == "maa"
    assert instance_mod(root, "fpy1") == "fpy"
    assert instance_mod(root, "alas") is None
    assert instance_mod(root, "missing") is None
    # template-<mod> names resolve to the mod without a regular config file.
    assert instance_mod(root, "template-maa") == "maa"
    assert instance_mod(root, "template-nope") is None
    assert instance_mod(root, "template") is None


def test_list_instances_missing_config_dir(tmp_path: Path) -> None:
    assert list_instances(tmp_path / "empty") == []


def test_config_paths(tmp_path: Path) -> None:
    root = tmp_path
    assert config_file(root, "alas") == root / "config" / "alas.json"
    assert config_file(root, "maa1", "maa") == root / "config" / "maa1.maa.json"
    assert config_file(root, "alas", "alas") == root / "config" / "alas.json"
    assert template_file(root) == root / "config" / "template.json"
    assert template_file(root, "maa") == root / "config" / "template.maa.json"
    assert instance_config_path(root, "alas") == root / "config" / "alas.json"
    assert instance_config_path(root, "template") == root / "config" / "template.json"

    rt = build_runtime_tree(tmp_path / "rt", instances={"m1.maa": {}})
    assert instance_config_path(rt, "m1") == rt / "config" / "m1.maa.json"
    assert schema_args_file(rt) == rt / "module/config/argument/args.json"
    assert schema_menu_file(rt) == rt / "module/config/argument/menu.json"
    assert schema_args_file(rt, "maa") == rt / "submodule/AlasMaaBridge/module/config/argument/args.json"
    assert schema_args_file(rt, "nope") is None
    assert i18n_file(rt, "zh-CN") == rt / "module/config/i18n/zh-CN.json"
    assert i18n_file(rt, "zh-CN", "nope") is None


# ---------------------------------------------------------------------------
# Deep dict helpers / atomic IO
# ---------------------------------------------------------------------------


def test_split_keys() -> None:
    assert split_keys("Daily.Daily.Count") == ["Daily", "Daily", "Count"]
    assert split_keys("..a..b.") == ["a", "b"]
    assert split_keys(cast(Any, ["a", 1])) == ["a", "1"]


def test_deep_get_set() -> None:
    data: dict = {}
    deep_set(data, "Daily.Daily.Count", 5)
    assert data == {"Daily": {"Daily": {"Count": 5}}}
    assert deep_get(data, "Daily.Daily.Count") == 5
    assert deep_get(data, "Daily.Daily.Missing", "fallback") == "fallback"
    assert deep_get(data, "Daily.Daily.Count.Deep", "x") == "x"
    # Overwriting a non-dict intermediate resets it to a dict.
    deep_set(data, "Daily.Daily.Count.Sub", 1)
    assert data["Daily"]["Daily"]["Count"] == {"Sub": 1}
    assert deep_get({"a": [10, 20]}, "a.1") == 20
    assert deep_get({"a": [10]}, "a.5", "d") == "d"


def test_deep_iter_respects_depth() -> None:
    data = {"A": {"B": {"C": 1, "D": 2}}}
    leaves = {tuple(path): value for path, value in deep_iter(data, depth=3)}
    assert leaves == {("A", "B", "C"): 1, ("A", "B", "D"): 2}


def test_deep_merge() -> None:
    base = {"a": {"b": 1, "c": 2}, "x": 1}
    overlay = {"a": {"b": 3, "d": 4}, "y": {"z": 5}}
    merged = deep_merge(base, overlay)
    assert merged == {"a": {"b": 3, "c": 2, "d": 4}, "x": 1, "y": {"z": 5}}
    assert base == {"a": {"b": 1, "c": 2}, "x": 1}  # base untouched


def test_atomic_write_json(tmp_path: Path) -> None:
    target = tmp_path / "sub" / "config.json"
    atomic_write_json(target, {"名": "值", "when": datetime(2026, 1, 2, 3, 4, 5)})
    loaded = json.loads(target.read_text(encoding="utf-8"))
    assert loaded == {"名": "值", "when": "2026-01-02 03:04:05"}
    assert target.read_text(encoding="utf-8").startswith('{\n  "名"')
    assert [p.name for p in target.parent.iterdir()] == ["config.json"]
    atomic_write_json(target, {"replaced": True})
    assert json.loads(target.read_text(encoding="utf-8")) == {"replaced": True}


def test_read_json_helpers(tmp_path: Path) -> None:
    assert paths.read_json(tmp_path / "missing.json", "default") == "default"
    bad = tmp_path / "bad.json"
    bad.write_text("{not json", encoding="utf-8")
    assert paths.read_json(bad, "default") == "default"
    with pytest.raises(ValueError):
        paths.read_json_strict(bad)
    with pytest.raises(FileNotFoundError):
        paths.read_json_strict(tmp_path / "missing.json")


# ---------------------------------------------------------------------------
# Upstream lookups and fallbacks
# ---------------------------------------------------------------------------


def test_to_server_mappings() -> None:
    assert to_server("com.bilibili.azurlane") == "cn"
    assert to_server("com.YoStarEN.AzurLane") == "en"
    assert to_server("com.YoStarJP.AzurLane") == "jp"
    assert to_server("com.hkmanjuu.azurlane.gp") == "tw"
    assert to_server("com.bilibili.blhx.mi") == "cn"
    assert to_server("com.hkmanjuu.azurlane.gp.mc") == "tw"
    assert to_server("jp") == "jp"
    assert to_server("en") == "en"
    assert to_server("auto") == "cn"
    assert to_server("") == "cn"
    assert to_server("something-unknown") == "cn"


def test_fallback_constants_without_upstream() -> None:
    assert mod_dict() == {"maa": "AlasMaaBridge", "fpy": "AlasFpyBridge"}
    assert mod_func_dict()["MaaCopilot"] == "maa"
    funcs = valid_start_funcs()
    assert {"alas", "maa", "fpy", "MaaCopilot", "FpyBattle", "Daemon", "GameManager"} <= funcs


def test_upstream_lookup_uses_fake_module(fake_engine_tree: Path) -> None:
    # The fake upstream module tree overrides the fallbacks lazily.
    assert mod_dict() == {"maa": "AlasMaaBridge", "fpy": "AlasFpyBridge"}
    assert "Daemon" in valid_start_funcs()
    assert paths.available_funcs() == ("Daemon", "OpsiDaemon", "GameManager")
