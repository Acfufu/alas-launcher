"""Runtime filesystem layout helpers for the bridge.

Everything the bridge reads or writes is relative to the runtime projection
directory (process CWD, ``settings.runtime_root``):

* ``./config/<name>.json``              plain instance config
* ``./config/<name>.<mod>.json``        mod-bridge instance config (maa / fpy)
* ``./config/template.json``            template used for new instances
* ``./module/config/argument/*.json``   schema (menu / args) for plain instances
* ``./submodule/<ModDir>/module/config/argument/*.json`` schema for mods
* ``./module/config/i18n/<lang>.json``  translations
* ``./log/``                            engine logs (symlinked to Logs/Alas)

Upstream helpers such as ``module.config.utils.read_file`` print to stdout and
``module.logger`` chdirs at import time; the bridge therefore keeps its own
pure stdlib file IO here and never imports upstream modules at module import
time. Upstream lookups (``MOD_DICT``, ``to_server``) are attempted lazily and
fall back to mirrored constants so the bridge stays testable in isolation.
"""

from __future__ import annotations

import json
import os
import re
import tempfile
from collections.abc import Iterable, Iterator
from pathlib import Path
from typing import Any

# ---------------------------------------------------------------------------
# Mirrored upstream constants (fallbacks when the upstream tree is not on
# sys.path, e.g. unit tests without the ALAS checkout).
# ---------------------------------------------------------------------------

MOD_DICT_FALLBACK: dict[str, str] = {
    "maa": "AlasMaaBridge",
    "fpy": "AlasFpyBridge",
}

MOD_FUNC_DICT_FALLBACK: dict[str, str] = {
    "MaaCopilot": "maa",
    "FpyBattle": "fpy",
    "FpyBenchmark": "fpy",
    "FpyCall": "fpy",
}

AVAILABLE_FUNCS_FALLBACK: tuple[str, ...] = (
    "Daemon",
    "OpsiDaemon",
    "EventStory",
    "IslandProductionPlanner",
    "AzurLaneUncensored",
    "Benchmark",
    "GameManager",
)

VALID_SERVERS: tuple[str, ...] = ("cn", "en", "jp", "tw")

VALID_PACKAGE_FALLBACK: dict[str, str] = {
    "com.bilibili.azurlane": "cn",
    "com.YoStarEN.AzurLane": "en",
    "com.YoStarJP.AzurLane": "jp",
    "com.hkmanjuu.azurlane.gp": "tw",
}

VALID_CHANNEL_PACKAGE_FALLBACK: dict[str, tuple[str, str]] = {
    "com.bilibili.blhx.huawei": ("cn", "华为"),
    "com.bilibili.blhx.honor": ("cn", "荣耀"),
    "com.bilibili.blhx.mi": ("cn", "小米"),
    "com.tencent.tmgp.bilibili.blhx": ("cn", "腾讯应用宝"),
    "com.bilibili.blhx.baidu": ("cn", "百度"),
    "com.bilibili.blhx.qihoo": ("cn", "360"),
    "com.bilibili.blhx.nearme.gamecenter": ("cn", "oppo"),
    "com.bilibili.blhx.vivo": ("cn", "vivo"),
    "com.bilibili.blhx.mz": ("cn", "魅族"),
    "com.bilibili.blhx.dl": ("cn", "当乐"),
    "com.bilibili.blhx.lenovo": ("cn", "联想"),
    "com.bilibili.blhx.uc": ("cn", "UC九游"),
    "com.bilibili.blhx.mzw": ("cn", "拇指玩"),
    "com.yiwu.blhx.yx15": ("cn", "一五游戏"),
    "com.bilibili.blhx.m4399": ("cn", "4399"),
    "com.bilibili.blhx.bilibiliMove": ("cn", "迁移"),
    "com.hkmanjuu.azurlane.gp.mc": ("tw", "MyCard"),
}


# ---------------------------------------------------------------------------
# Upstream lookups (lazy, never raise)
# ---------------------------------------------------------------------------


def mod_dict() -> dict[str, str]:
    """Instance-mod name -> submodule directory (upstream ``MOD_DICT``)."""

    try:
        from module.submodule import utils as upstream_utils  # type: ignore

        value = getattr(upstream_utils, "MOD_DICT", None)
        if isinstance(value, dict) and value:
            return dict(value)
    except Exception:
        pass
    return dict(MOD_DICT_FALLBACK)


def mod_func_dict() -> dict[str, str]:
    try:
        from module.submodule import utils as upstream_utils  # type: ignore

        value = getattr(upstream_utils, "MOD_FUNC_DICT", None)
        if isinstance(value, dict) and value:
            return dict(value)
    except Exception:
        pass
    return dict(MOD_FUNC_DICT_FALLBACK)


def available_funcs() -> tuple[str, ...]:
    try:
        from module.submodule import utils as upstream_utils  # type: ignore

        value = upstream_utils.get_available_func()
        if value:
            return tuple(str(v) for v in value)
    except Exception:
        pass
    return AVAILABLE_FUNCS_FALLBACK


def valid_start_funcs() -> set[str]:
    """Whitelist of explicit ``func`` values accepted by ``/start`` (H1)."""

    return {"alas"} | set(available_funcs()) | set(mod_dict()) | set(mod_func_dict())


def to_server(package_or_server: str) -> str:
    """Map a package name or server key to ``cn``/``en``/``jp``/``tw`` (M8)."""

    value = package_or_server or ""
    try:
        from module.config.server import to_server as upstream_to_server  # type: ignore

        result = upstream_to_server(value)
        if result in VALID_SERVERS:
            return result
    except Exception:
        pass
    if value in VALID_SERVERS:
        return value
    if value in VALID_PACKAGE_FALLBACK:
        return VALID_PACKAGE_FALLBACK[value]
    if value in VALID_CHANNEL_PACKAGE_FALLBACK:
        return VALID_CHANNEL_PACKAGE_FALLBACK[value][0]
    return "cn"


# ---------------------------------------------------------------------------
# Paths
# ---------------------------------------------------------------------------


def config_dir(root: Path) -> Path:
    return Path(root) / "config"


def log_dir(root: Path) -> Path:
    return Path(root) / "log"


def config_file(root: Path, name: str, mod: str | None = None) -> Path:
    """Config file backing ``name``: plain or ``.<mod>`` suffixed."""

    if mod and mod != "alas":
        return config_dir(root) / f"{name}.{mod}.json"
    return config_dir(root) / f"{name}.json"


def template_file(root: Path, mod: str | None = None) -> Path:
    return config_file(root, "template", mod)


def schema_root(root: Path, mod_name: str = "alas") -> Path | None:
    """Directory containing ``config/`` for a schema mod (``alas``/``maa``/``fpy``)."""

    if mod_name == "alas":
        return Path(root) / "module"
    mod = mod_dict().get(mod_name)
    if mod is None:
        return None
    return Path(root) / "submodule" / mod / "module"


def schema_args_file(root: Path, mod_name: str = "alas") -> Path | None:
    base = schema_root(root, mod_name)
    return None if base is None else base / "config" / "argument" / "args.json"


def schema_menu_file(root: Path, mod_name: str = "alas") -> Path | None:
    base = schema_root(root, mod_name)
    return None if base is None else base / "config" / "argument" / "menu.json"


def i18n_file(root: Path, lang: str, mod_name: str = "alas") -> Path | None:
    base = schema_root(root, mod_name)
    return None if base is None else base / "config" / "i18n" / f"{lang}.json"


def priority_source_file(root: Path) -> Path:
    return Path(root) / "module" / "config" / "config_manual.py"


# ---------------------------------------------------------------------------
# Atomic JSON IO
# ---------------------------------------------------------------------------


def read_json(path: os.PathLike[str] | str, default: Any = None) -> Any:
    """Read a JSON file; return ``default`` when missing or unreadable."""

    try:
        with open(path, encoding="utf-8") as fh:
            return json.load(fh)
    except (FileNotFoundError, IsADirectoryError):
        return default
    except (json.JSONDecodeError, UnicodeDecodeError, OSError):
        return default


def read_json_strict(path: os.PathLike[str] | str) -> Any:
    """Read a JSON file, raising ``ValueError`` on any problem."""

    try:
        with open(path, encoding="utf-8") as fh:
            return json.load(fh)
    except FileNotFoundError:
        raise
    except (json.JSONDecodeError, UnicodeDecodeError) as exc:
        raise ValueError(f"invalid JSON in {path}: {exc}") from exc


def atomic_write_text(path: os.PathLike[str] | str, content: str) -> None:
    """Write ``content`` to ``path`` atomically (same-dir tmp + fsync + replace)."""

    target = Path(path)
    target.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=f".{target.name}.", suffix=".tmp", dir=str(target.parent))
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(content)
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp_name, target)
    except BaseException:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise


def atomic_write_json(path: os.PathLike[str] | str, data: Any) -> None:
    """Serialize ``data`` exactly like upstream ``write_file`` and persist atomically."""

    content = json.dumps(data, indent=2, ensure_ascii=False, sort_keys=False, default=str)
    atomic_write_text(path, content)


# ---------------------------------------------------------------------------
# Deep dict helpers (path = "Task.Group.Arg" or list of keys)
# ---------------------------------------------------------------------------


def split_keys(keys: str | Iterable[str]) -> list[str]:
    if isinstance(keys, str):
        return [part for part in keys.split(".") if part != ""]
    return [str(part) for part in keys]


def deep_get(data: Any, keys: str | Iterable[str], default: Any = None) -> Any:
    node = data
    for key in split_keys(keys):
        if isinstance(node, dict) and key in node:
            node = node[key]
        elif isinstance(node, list):
            try:
                node = node[int(key)]
            except (ValueError, IndexError):
                return default
        else:
            return default
    return node


def deep_set(data: dict[str, Any], keys: str | Iterable[str], value: Any) -> None:
    parts = split_keys(keys)
    if not parts:
        return
    node: Any = data
    for key in parts[:-1]:
        if not isinstance(node, dict):
            return
        child = node.get(key)
        if not isinstance(child, dict):
            child = {}
            node[key] = child
        node = child
    if isinstance(node, dict):
        node[parts[-1]] = value


def deep_iter(data: Any, depth: int = 3) -> Iterator[tuple[list[str], Any]]:
    """Yield ``(path_list, value)`` for leaves up to ``depth`` levels deep."""

    def walk(node: Any, path: list[str]) -> Iterator[tuple[list[str], Any]]:
        if len(path) >= depth or not isinstance(node, dict):
            yield path, node
            return
        for key, value in node.items():
            yield from walk(value, [*path, key])

    yield from walk(data, [])


def deep_merge(base: dict[str, Any], overlay: dict[str, Any]) -> dict[str, Any]:
    """Recursively merge ``overlay`` onto a copy of ``base`` (overlay wins)."""

    out: dict[str, Any] = {}
    for key, value in base.items():
        out[key] = deep_merge(value, {}) if isinstance(value, dict) else value
    for key, value in overlay.items():
        if isinstance(value, dict) and isinstance(out.get(key), dict):
            out[key] = deep_merge(out[key], value)
        elif isinstance(value, dict):
            out[key] = deep_merge(value, {})
        else:
            out[key] = value
    return out


# ---------------------------------------------------------------------------
# Instance names and discovery
# ---------------------------------------------------------------------------

_INVALID_NAME_CHARS = re.compile(r'[\\/:*?"<>|\x00-\x1f\x7f]')
MAX_NAME_LENGTH = 64


def is_template_name(name: str) -> bool:
    return name == "template" or name.startswith("template")


def validate_instance_name(name: str) -> str | None:
    """Return an error message when ``name`` is not a legal instance name.

    Mirrors the audit M3/M6 fix (``[\\/:*?"<>|]`` rejected) and tightens it:
    path traversal (``.``/``..``/leading dot), template names, control
    characters, dotted names (which would collide with the ``<name>.<mod>``
    mod-bridge file layout) and over-long names are all refused.
    """

    if not name:
        return "Empty name"
    if name != name.strip():
        return "Name must not have leading or trailing whitespace"
    if _INVALID_NAME_CHARS.search(name):
        return f"Invalid characters in name: {name}"
    if name in (".", "..") or name.startswith(".") or ".." in name:
        return f"Invalid instance name: {name}"
    if is_template_name(name):
        return "Reserved name: template"
    if "." in name:
        return f"Invalid characters in name: {name}"
    if len(name) > MAX_NAME_LENGTH:
        return f"Name too long (max {MAX_NAME_LENGTH} characters)"
    return None


def instance_mod(root: Path, name: str) -> str | None:
    """Mod backing an instance (``maa``/``fpy``), or ``None`` for plain ones.

    A plain ``<name>.json`` always wins over a ``<name>.<mod>.json`` bridge
    file (same discrimination as the payload M9 fix).
    """

    if name.startswith("template-"):
        mod = name[len("template-") :]
        return mod if mod in mod_dict() else None
    cfg = config_dir(root)
    if (cfg / f"{name}.json").is_file():
        return None
    for mod in mod_dict():
        if (cfg / f"{name}.{mod}.json").is_file():
            return mod
    return None


def list_instances(root: Path) -> list[str]:
    """List instance names (audit L5: unknown dotted suffixes are not instances).

    Mirrors upstream ``alas_instance()`` minus backup files and without the
    phantom ``alas`` fallback: an empty runtime lists zero instances.
    """

    cfg = config_dir(root)
    out: list[str] = []
    try:
        entries = sorted(cfg.iterdir())
    except (FileNotFoundError, NotADirectoryError, PermissionError):
        return []
    known_mods = mod_dict()
    for entry in entries:
        if not entry.is_file() or entry.suffix != ".json":
            continue
        stem = entry.stem
        base, dot, suffix = stem.partition(".")
        if is_template_name(base):
            continue
        if dot:
            if suffix in known_mods:
                out.append(base)
        elif base:
            out.append(base)
    return list(dict.fromkeys(out))


def instance_config_path(root: Path, name: str) -> Path:
    """Config file for an existing instance (mod-aware)."""

    if name == "template":
        return template_file(root)
    mod = instance_mod(root, name)
    return config_file(root, name, mod)
