"""Read-only config observer and scheduling math for the bridge.

``ReadOnlyConfigObserver`` is the anti-corruption layer's view of the ALAS
runtime directory. It never imports the upstream ``AzurLaneConfig`` (which
pulls in pywebio and mutates config in memory through ``config_override()``)
and never mutates disk while reading:

* ``load_config`` reproduces upstream ``ConfigUpdater.config_update`` — schema
  defaults merged with the on-disk file, ``lock``/``state`` fields reset to
  their schema default, option membership coerced exactly like
  ``module.config.utils.parse_value`` — and preserves unrecognised keys.
* ``scheduler_snapshot`` reproduces ``AzurLaneConfig.load()`` +
  ``get_next_task()`` in read-only mode (audit **H4**): the three-column
  ``{current, pending, waiting}`` view is computed from the merged disk
  config without ``config_override()``'s force-enable and NextRun clamping.
* ``apply_config_patch`` implements the audit **M2** strong-typed save:
  every key must exist in the schema and not be read-only; values are coerced
  against the schema default/option types, invalid keys are reported in
  ``invalid`` with reasons in ``errors``, and the merged config is persisted
  atomically only when something was valid.
"""

from __future__ import annotations

import copy
import os
import re
from dataclasses import dataclass
from datetime import datetime, timedelta
from pathlib import Path
from typing import Any

from .paths import (
    atomic_write_json,
    config_file,
    deep_get,
    deep_iter,
    deep_set,
    i18n_file,
    instance_config_path,
    instance_mod,
    list_instances,
    mod_dict,
    priority_source_file,
    read_json_strict,
    schema_args_file,
    schema_menu_file,
    split_keys,
    template_file,
    to_server,
    validate_instance_name,
)

# Default scheduler priority, mirrored from module/config/config_manual.py so
# the observer still works without an upstream checkout on sys.path.
SCHEDULER_PRIORITY_FALLBACK = """
    Restart
    > OpsiCrossMonth
    > Commission > Tactical > Research
    > Exercise
    > Dorm > Meowfficer > Guild > Gacha
    > Reward
    > ShopFrequent > EventShop > ShopOnce > Shipyard > Freebies
    > PrivateQuarters
    > OpsiExplore
    > Minigame > Awaken
    > OpsiAshBeacon
    > OpsiDaily > OpsiShop > OpsiVoucher
    > OpsiAbyssal > OpsiStronghold > OpsiObscure > OpsiArchive
    > IslandFreebie > IslandCollect
    > IslandBusiness > IslandSeasonTask
    > IslandOrder > IslandTransport
    > Daily > Hard > OpsiAshBeacon > OpsiAshAssist > OpsiMonthBoss
    > Sos > EventSp > EventA > EventB > EventC > EventD
    > RaidDaily > CoalitionSp > WarArchives > MaritimeEscort
    > Event > Event2 > Raid > Hospital > Coalition > Main > Main2 > Main3
    > IslandProduction
    > OpsiMeowficerFarming
    > GemsFarming
    > OpsiHazard1Leveling
""".replace("OpsiMeowficerFarming", "OpsiMeowfficerFarming")

_PRIORITY_BLOCK_RE = re.compile(r"SCHEDULER_PRIORITY\s*=\s*\"\"\"(.*?)\"\"\"", re.DOTALL)
_LANG_RE = re.compile(r"^[A-Za-z0-9_-]{1,32}$")
_UNICODE_GT = str.maketrans({c: ">" for c in "＞﹥›˃ᐳ❯"})  # noqa: RUF001 - lookalike table
_UNICODE_DASH = str.maketrans({c: "-" for c in "‐‑‒–—―−－﹣﹘⁃"})  # noqa: RUF001 - lookalike table


class ObserverError(Exception):
    """Base error with an HTTP status code used by routers."""

    status_code = 500

    def __init__(self, detail: str, status_code: int | None = None):
        super().__init__(detail)
        self.detail = detail
        if status_code is not None:
            self.status_code = status_code


class InstanceNotFound(ObserverError):
    status_code = 404


class SchemaNotFound(ObserverError):
    status_code = 404


class LanguageNotFound(ObserverError):
    status_code = 404


class TemplateReadOnly(ObserverError):
    status_code = 403


class ModReadOnly(ObserverError):
    status_code = 403


class ConfigCorrupt(ObserverError):
    status_code = 409


@dataclass(frozen=True)
class InstanceRecord:
    name: str
    mod: str | None
    modified: str


def _parse_value(value: Any, data: dict[str, Any]) -> Any:
    """Reproduce upstream ``module.config.utils.parse_value``."""

    if "option" in data:
        option = data.get("option")
        if isinstance(option, list) and value not in option:
            return data.get("value")
    if data.get("valuetype") == "str":
        return str(value)
    if isinstance(value, str):
        if value == "":
            return None
        if value == "true" or value == "True":
            return True
        if value == "false" or value == "False":
            return False
        if "." in value:
            try:
                return float(value)
            except ValueError:
                pass
        else:
            try:
                return int(value)
            except ValueError:
                pass
        try:
            return datetime.fromisoformat(value)
        except ValueError:
            pass
    return value


def to_jsonable(value: Any) -> Any:
    """Convert datetime leaves to ``YYYY-MM-DD HH:MM:SS`` strings for JSON."""

    if isinstance(value, datetime):
        return value.strftime("%Y-%m-%d %H:%M:%S")
    if isinstance(value, dict):
        return {key: to_jsonable(item) for key, item in value.items()}
    if isinstance(value, (list, tuple)):
        return [to_jsonable(item) for item in value]
    return value


def _fill_missing(target: dict[str, Any], source: dict[str, Any]) -> None:
    """Preserve keys present in ``source`` but absent from ``target``."""

    for key, value in source.items():
        if key not in target:
            target[key] = copy.deepcopy(value)
        elif isinstance(value, dict) and isinstance(target[key], dict):
            _fill_missing(target[key], value)


def _format_next_run(value: Any) -> str:
    if isinstance(value, datetime):
        return value.strftime("%Y-%m-%d %H:%M:%S")
    return str(value)


def _parse_priority(text: str) -> list[tuple[str, ...]]:
    """Parse ``SCHEDULER_PRIORITY`` into ordered match groups.

    Mirrors ``Filter.load``: whitespace removed, unicode look-alikes of ``>``
    and ``-`` normalised, groups split on ``>``; within a group a ``-``
    separated list means "these commands, in this order".
    """

    cleaned = re.sub(r"[ \t\r\n]", "", text)
    cleaned = cleaned.translate(_UNICODE_GT).translate(_UNICODE_DASH)
    groups: list[tuple[str, ...]] = []
    for raw in cleaned.split(">"):
        if not raw:
            continue
        tokens = tuple(token.lower() for token in raw.split("-") if token)
        if tokens:
            groups.append(tokens)
    return groups


def _apply_priority(items: list[Any], groups: list[tuple[str, ...]]) -> list[Any]:
    """Order ``items`` by the priority groups; unmatched items are dropped.

    ``items`` are ``Function``-like objects with ``command`` and ``next_run``.
    """

    out: list[Any] = []
    for tokens in groups:
        for token in tokens:
            for item in items:
                if str(item.command).lower() == token and item not in out:
                    out.append(item)
    return out


@dataclass
class _Function:
    enable: bool
    command: str
    next_run: Any

    def __eq__(self, other: object) -> bool:
        if not isinstance(other, _Function):
            return False
        return self.command == other.command and self.next_run == other.next_run


def _coerce_value(value: Any, valuetype: str | None) -> tuple[bool, Any, str | None]:
    """Strongly coerce ``value`` against ``valuetype``.

    Returns ``(ok, coerced, error)``.
    """

    if valuetype is None:
        return True, value, None
    if valuetype == "int":
        if isinstance(value, bool):
            return False, None, "expected an integer"
        if isinstance(value, int):
            return True, value, None
        if isinstance(value, float):
            if value.is_integer():
                return True, int(value), None
            return False, None, "expected an integer"
        if isinstance(value, str):
            text = value.strip()
            try:
                return True, int(text), None
            except ValueError:
                return False, None, "expected an integer"
        return False, None, "expected an integer"
    if valuetype == "float":
        if isinstance(value, bool):
            return False, None, "expected a number"
        if isinstance(value, (int, float)):
            return True, float(value), None
        if isinstance(value, str):
            try:
                return True, float(value.strip()), None
            except ValueError:
                return False, None, "expected a number"
        return False, None, "expected a number"
    if valuetype == "bool":
        if isinstance(value, bool):
            return True, value, None
        if isinstance(value, int) and value in (0, 1):
            return True, bool(value), None
        if isinstance(value, str):
            lowered = value.strip().lower()
            if lowered in ("true", "1", "yes", "on"):
                return True, True, None
            if lowered in ("false", "0", "no", "off"):
                return True, False, None
        return False, None, "expected a boolean"
    if valuetype == "str":
        if isinstance(value, str):
            return True, value, None
        if isinstance(value, (int, float)) and not isinstance(value, bool):
            return True, str(value), None
        return False, None, "expected a string"
    if valuetype == "list":
        if isinstance(value, list):
            return True, value, None
        if isinstance(value, str):
            return True, [value], None
        return False, None, "expected a list"
    if valuetype == "dict":
        if isinstance(value, dict):
            return True, value, None
        return False, None, "expected an object"
    return True, value, None


class ReadOnlyConfigObserver:
    """Pure-read view of a runtime projection directory."""

    def __init__(self, root: os.PathLike[str] | str):
        self.root = Path(root)
        self._schema_cache: dict[Path, tuple[tuple[int, int], Any]] = {}

    # ------------------------------------------------------------------
    # Instance discovery
    # ------------------------------------------------------------------

    def list_instances(self) -> list[InstanceRecord]:
        records: list[InstanceRecord] = []
        for name in list_instances(self.root):
            mod = instance_mod(self.root, name)
            path = config_file(self.root, name, mod)
            try:
                mtime = path.stat().st_mtime
                modified = datetime.fromtimestamp(mtime).strftime("%Y-%m-%d %H:%M:%S")
            except OSError:
                modified = ""
            records.append(InstanceRecord(name=name, mod=mod, modified=modified))
        return records

    def has_instance(self, name: str) -> bool:
        if not name or name == "template":
            return False
        if name not in list_instances(self.root):
            return False
        return config_file(self.root, name, instance_mod(self.root, name)).is_file()

    def instance_mod(self, name: str) -> str | None:
        return instance_mod(self.root, name)

    def config_path(self, name: str) -> Path:
        return instance_config_path(self.root, name)

    def require_instance(self, name: str) -> str | None:
        """Validate that ``name`` is a real instance; return its mod or None."""

        error = validate_instance_name(name)
        if error is not None:
            raise InstanceNotFound(f"Instance {name} not found")
        if not self.has_instance(name):
            raise InstanceNotFound(f"Instance {name} not found")
        return instance_mod(self.root, name)

    # ------------------------------------------------------------------
    # Schema loading (cached by mtime/size, returned as deep copies)
    # ------------------------------------------------------------------

    def _read_schema_json(self, path: Path | None, label: str, mod_name: str) -> Any:
        if path is None or not path.is_file():
            raise SchemaNotFound(f"Schema for mod {mod_name} not found")
        try:
            stat = path.stat()
            key = (stat.st_mtime_ns, stat.st_size)
        except OSError as exc:
            raise SchemaNotFound(f"Schema for mod {mod_name} not found") from exc
        cached = self._schema_cache.get(path)
        if cached is not None and cached[0] == key:
            return copy.deepcopy(cached[1])
        try:
            data = read_json_strict(path)
        except FileNotFoundError as exc:
            raise SchemaNotFound(f"Schema for mod {mod_name} not found") from exc
        except ValueError as exc:
            raise ConfigCorrupt(str(exc)) from exc
        if not isinstance(data, dict):
            raise ConfigCorrupt(f"{label} for mod {mod_name} is not a JSON object")
        self._schema_cache[path] = (key, data)
        return copy.deepcopy(data)

    def schema_args(self, mod_name: str = "alas") -> dict[str, Any]:
        if mod_name != "alas" and mod_name not in mod_dict():
            raise SchemaNotFound(f"Schema for mod {mod_name} not found")
        return self._read_schema_json(schema_args_file(self.root, mod_name), "args", mod_name)

    def schema_menu(self, mod_name: str = "alas") -> dict[str, Any]:
        if mod_name != "alas" and mod_name not in mod_dict():
            raise SchemaNotFound(f"Schema for mod {mod_name} not found")
        return self._read_schema_json(schema_menu_file(self.root, mod_name), "menu", mod_name)

    def schema(
        self, mod_name: str = "alas", *, server: str | None = None, instance: str | None = None
    ) -> dict[str, Any]:
        args = self.schema_args(mod_name)
        menu = self.schema_menu(mod_name)
        resolved = self.resolve_server(instance=instance, server=server)
        for _task, groups in args.items():
            if not isinstance(groups, dict):
                continue
            for _group_name, argv in groups.items():
                if not isinstance(argv, dict):
                    continue
                for _arg_name, arg_dict in argv.items():
                    if not isinstance(arg_dict, dict) or arg_dict.get("type") != "select":
                        continue
                    options = arg_dict.get("option", [])
                    server_options = arg_dict.get(f"option_{resolved}")
                    if isinstance(server_options, list) and server_options:
                        options = server_options
                    arg_dict["option"] = options
                    if len(options) == 1:
                        only = options[0]
                        if only in arg_dict.get("option_bold", []):
                            arg_dict["type"] = "state"
        return {
            "menu": menu,
            "args": args,
            "mod": mod_name,
            "server": resolved,
            "read_only": mod_name != "alas",
        }

    def resolve_server(self, *, instance: str | None = None, server: str | None = None) -> str:
        """Resolve the game server for schema options (audit M8)."""

        if server:
            return to_server(str(server).strip())
        if instance:
            mod = self.require_instance(instance)
            raw = self._read_raw(instance, mod)
            package = deep_get(raw, "Alas.Emulator.PackageName", "") or ""
            return to_server(str(package))
        return "cn"

    # ------------------------------------------------------------------
    # i18n
    # ------------------------------------------------------------------

    def i18n(self, lang: str) -> dict[str, Any]:
        if not _LANG_RE.fullmatch(lang or ""):
            raise LanguageNotFound(f"Language {lang} not found")
        path = i18n_file(self.root, lang)
        if path is None or not path.is_file():
            raise LanguageNotFound(f"Language {lang} not found")
        try:
            data = read_json_strict(path)
        except FileNotFoundError as exc:
            raise LanguageNotFound(f"Language {lang} not found") from exc
        except ValueError as exc:
            raise ConfigCorrupt(str(exc)) from exc
        if not isinstance(data, dict):
            raise ConfigCorrupt(f"i18n {lang} is not a JSON object")
        return data

    # ------------------------------------------------------------------
    # Config reading / merging
    # ------------------------------------------------------------------

    def _read_raw(self, name: str, mod: str | None) -> dict[str, Any]:
        path = config_file(self.root, name, mod) if name != "template" else template_file(self.root, mod)
        try:
            data = read_json_strict(path)
        except FileNotFoundError as exc:
            raise InstanceNotFound(f"Instance {name} not found") from exc
        except ValueError as exc:
            raise ConfigCorrupt(f"Config for instance {name} is corrupt: {exc}") from exc
        if not isinstance(data, dict):
            raise ConfigCorrupt(f"Config for instance {name} is not a JSON object")
        return data

    def _merged_config(self, args: dict[str, Any], old: dict[str, Any], *, is_template: bool = False) -> dict[str, Any]:
        """Merge schema defaults with ``old`` like ``ConfigUpdater.config_update``."""

        new: dict[str, Any] = {}
        for keys, data in deep_iter(args, depth=3):
            if not isinstance(data, dict) or "value" not in data or not keys:
                continue
            value = deep_get(old, keys=keys, default=data["value"])
            typ = data.get("type")
            display = data.get("display")
            if (
                is_template
                or value is None
                or value == ""
                or typ in ("lock", "state")
                or (display == "hide" and typ != "stored")
            ):
                value = data["value"]
            value = _parse_value(value, data)
            deep_set(new, keys, value)
        _fill_missing(new, old)
        return new

    def load_config(self, name: str) -> dict[str, Any]:
        """Return the effective config for ``name`` without touching disk.

        Plain instances get schema defaults merged in (like the payload's
        ``config_updater.read_file``); mod instances are returned raw (M9).
        """

        if name == "template":
            args = self.schema_args("alas")
            old = self._read_raw("template", None)
            return self._merged_config(args, old)
        mod = self.require_instance(name)
        raw = self._read_raw(name, mod)
        if mod is not None:
            return raw
        args = self.schema_args("alas")
        return self._merged_config(args, raw)

    # ------------------------------------------------------------------
    # Scheduler snapshot (read-only, audit H4)
    # ------------------------------------------------------------------

    def _priority_groups(self) -> list[tuple[str, ...]]:
        path = priority_source_file(self.root)
        try:
            source = path.read_text(encoding="utf-8")
        except OSError:
            return _parse_priority(SCHEDULER_PRIORITY_FALLBACK)
        match = _PRIORITY_BLOCK_RE.search(source)
        if match is None:
            return _parse_priority(SCHEDULER_PRIORITY_FALLBACK)
        groups = _parse_priority(match.group(1))
        return groups or _parse_priority(SCHEDULER_PRIORITY_FALLBACK)

    def scheduler_snapshot(self, name: str) -> dict[str, Any]:
        """Three-column ``{current, pending, waiting}`` schedule from disk.

        Mirrors ``AzurLaneConfig(name, read_only=True).load()`` followed by
        ``get_next_task()`` with the class-default ``is_hoarding_task=True``:
        no ``config_override()`` force-enable or NextRun clamping (H4).
        """

        mod = self.require_instance(name)
        raw = self._read_raw(name, mod)
        data = raw if mod is not None else self._merged_config(self.schema_args("alas"), raw)
        return self._compute_schedule(data)

    def _compute_schedule(self, data: dict[str, Any]) -> dict[str, Any]:
        pending: list[_Function] = []
        waiting: list[_Function] = []
        error: list[_Function] = []

        hoarding_minutes = 0
        try:
            hoarding_minutes = int(deep_get(data, "Alas.Optimization.TaskHoardingDuration", default=0) or 0)
        except (TypeError, ValueError):
            hoarding_minutes = 0
        now = datetime.now() - timedelta(minutes=max(hoarding_minutes, 0))

        for task in data.values():
            if not isinstance(task, dict):
                continue
            func = _Function(
                enable=bool(deep_get(task, "Scheduler.Enable", default=False)),
                command=str(deep_get(task, "Scheduler.Command", default="Unknown")),
                next_run=deep_get(task, "Scheduler.NextRun", default="2020-01-01 00:00:00"),
            )
            if not func.enable:
                continue
            if not isinstance(func.next_run, datetime):
                error.append(func)
            elif func.next_run < now:
                pending.append(func)
            else:
                waiting.append(func)

        groups = self._priority_groups()
        if pending:
            pending = _apply_priority(pending, groups)
        if waiting:
            waiting = _apply_priority(waiting, groups)
            waiting = sorted(waiting, key=lambda func: func.next_run)
        if error:
            pending = error + pending

        def dump(func: _Function) -> dict[str, str]:
            return {"command": func.command, "next_run": _format_next_run(func.next_run)}

        return {
            "current": None,
            "pending": [dump(func) for func in pending],
            "waiting": [dump(func) for func in waiting],
        }

    # ------------------------------------------------------------------
    # Export / import / create helpers
    # ------------------------------------------------------------------

    def export_config(self, name: str) -> dict[str, Any]:
        if name == "template":
            return to_jsonable(self.load_config("template"))
        mod = self.require_instance(name)
        raw = self._read_raw(name, mod)
        if mod is not None:
            return to_jsonable(raw)
        args = self.schema_args("alas")
        return to_jsonable(self._merged_config(args, raw))

    def raw_config(self, name: str) -> dict[str, Any]:
        mod = self.require_instance(name)
        return self._read_raw(name, mod)

    def build_new_instance_config(self, origin: str | None = None) -> dict[str, Any]:
        """Materialise a config for ``POST /instances``.

        ``origin`` may be ``None``/``"template"`` (schema default template) or
        an existing plain instance. The source machine's emulator serial is
        cleared (same as the payload's new/import behavior, audit M6).
        """

        origin_name = (origin or "template").strip() or "template"
        if origin_name == "template":
            base = self.load_config("template")
        else:
            if origin_name not in list_instances(self.root):
                raise InstanceNotFound(f"Origin instance {origin_name} not found")
            base = self.load_config(origin_name)
        deep_set(base, "Alas.Emulator.Serial", "")
        return to_jsonable(base)

    def prepare_import_config(self, config: dict[str, Any], *, keep_serial: bool = False) -> dict[str, Any]:
        """Sanitise an imported config payload (audit M6)."""

        if not isinstance(config, dict) or not config:
            raise ObserverError("Imported config must be a non-empty JSON object", 400)
        # Reject arbitrary weird top-level values; config files are objects of
        # objects (tasks -> groups -> args).
        for key, value in config.items():
            if not isinstance(key, str) or not key:
                raise ObserverError("Imported config has an invalid top-level key", 400)
            if not isinstance(value, dict):
                raise ObserverError(f"Imported config key {key!r} is not an object", 400)
        out = copy.deepcopy(config)
        if not keep_serial:
            deep_set(out, "Alas.Emulator.Serial", "")
        return to_jsonable(out)

    # ------------------------------------------------------------------
    # PATCH /config (audit M2)
    # ------------------------------------------------------------------

    def _infer_valuetype(self, leaf: dict[str, Any]) -> str | None:
        valuetype = leaf.get("valuetype")
        if isinstance(valuetype, str) and valuetype:
            return valuetype
        option = leaf.get("option")
        if isinstance(option, list) and option:
            if all(isinstance(item, bool) for item in option):
                return "bool"
            if all(isinstance(item, (int, float)) and not isinstance(item, bool) for item in option):
                return "float" if any(isinstance(item, float) for item in option) else "int"
        default = leaf.get("value")
        if isinstance(default, bool):
            return "bool"
        if isinstance(default, int):
            return "int"
        if isinstance(default, float):
            return "float"
        if isinstance(default, str):
            return "str"
        return None

    def apply_config_patch(self, name: str, modified: dict[str, Any]) -> dict[str, Any]:
        """Validate and persist a config patch; returns ``{valid, invalid, errors}``."""

        if name == "template":
            raise TemplateReadOnly("template is read-only")
        mod = self.require_instance(name)
        if mod is not None:
            raise ModReadOnly(f"Mod instance {name} is read-only")
        if not isinstance(modified, dict):
            raise ObserverError("value must be an object of path -> value pairs", 400)

        args = self.schema_args("alas")
        raw = self._read_raw(name, None)
        config = self._merged_config(args, raw)

        # Future NextRun cleanup, mirroring the payload: a NextRun more than
        # 31 days in the future is stale and reset to "" before applying.
        now = datetime.now()
        for path, value in list(deep_iter(config, depth=3)):
            if not path or not path[-1].endswith("un"):
                continue
            if isinstance(value, bool) or not isinstance(value, datetime):
                continue
            if (value - now).days >= 31:
                deep_set(config, path, "")

        valid: list[str] = []
        invalid: list[str] = []
        errors: dict[str, str] = {}

        for raw_key, raw_value in modified.items():
            key = str(raw_key)
            parts = split_keys(key)
            leaf = deep_get(args, key) if len(parts) == 3 else None
            if not isinstance(leaf, dict) or "value" not in leaf:
                invalid.append(key)
                errors[key] = "Unknown argument"
                continue
            if leaf.get("type") in ("lock", "state"):
                invalid.append(key)
                errors[key] = "Read-only argument"
                continue
            if leaf.get("display") == "hide" or parts[-1] == "Command":
                invalid.append(key)
                errors[key] = "Read-only argument"
                continue

            if raw_value is None or (isinstance(raw_value, str) and raw_value == ""):
                deep_set(config, key, leaf.get("value"))
                valid.append(key)
                continue

            valuetype = self._infer_valuetype(leaf)
            ok, coerced, error = _coerce_value(raw_value, valuetype)
            if not ok:
                invalid.append(key)
                errors[key] = error or "Invalid value"
                continue

            option = leaf.get("option")
            if isinstance(option, list) and option:
                # bool/int cross-check: True == 1 in Python, compare strictly.
                matched = any(
                    type(coerced) is type(item) and coerced == item
                    for item in option
                )
                if not matched and not (
                    isinstance(coerced, (int, float))
                    and not isinstance(coerced, bool)
                    and any(
                        isinstance(item, (int, float))
                        and not isinstance(item, bool)
                        and float(coerced) == float(item)
                        for item in option
                    )
                ):
                    invalid.append(key)
                    errors[key] = "Value not in allowed options"
                    continue

            validate = leaf.get("validate")
            if leaf.get("type") == "datetime" or validate == "datetime":
                text = str(coerced).replace("T", " ").strip()
                try:
                    parsed = datetime.strptime(text, "%Y-%m-%d %H:%M:%S")
                except ValueError:
                    invalid.append(key)
                    errors[key] = "Expected datetime 'YYYY-MM-DD HH:MM:SS'"
                    continue
                coerced = parsed.strftime("%Y-%m-%d %H:%M:%S")
            elif isinstance(validate, str) and validate:
                if not re.fullmatch(validate, str(coerced)):
                    invalid.append(key)
                    errors[key] = "Value does not match schema validation"
                    continue

            deep_set(config, key, coerced)
            valid.append(key)
            # save_callback: Emotion Value changes stamp the matching Record.
            if "Emotion" in key and "Value" in parts[-1]:
                record_parts = list(parts)
                record_parts[-1] = record_parts[-1].replace("Value", "Record")
                record_key = ".".join(record_parts)
                deep_set(config, record_key, datetime.now().strftime("%Y-%m-%d %H:%M:%S"))
                valid.append(record_key)

        if valid:
            target = config_file(self.root, name, None)
            atomic_write_json(target, to_jsonable(config))
        return {"valid": valid, "invalid": invalid, "errors": errors}
