"""Pydantic v2 request models for the bridge API.

All request bodies reject unknown fields (``extra="forbid"``) so typos fail
loudly with HTTP 400 instead of being silently ignored.
"""

from __future__ import annotations

from typing import Any

from pydantic import BaseModel, ConfigDict, Field


class ApiRequest(BaseModel):
    model_config = ConfigDict(extra="forbid")


class NewInstanceRequest(ApiRequest):
    name: str
    origin: str | None = None


class RenameInstanceRequest(ApiRequest):
    new_name: str


class ImportConfigRequest(ApiRequest):
    config: dict[str, Any]
    overwrite: bool = False
    #: Clear the exporting machine's emulator serial (default, audit M6).
    clear_serial: bool = True


class StartRequest(ApiRequest):
    #: Optional; when present it must equal the path instance name.
    instance: str | None = None
    #: None / "scheduler" = main scheduler loop; otherwise a whitelisted tool
    #: or mod function (audit H1).
    func: str | None = None


class StopRequest(ApiRequest):
    #: Optional; when present it must equal the path instance name.
    instance: str | None = None
    #: None = stop whatever runs; otherwise must match the running func so a
    #: tool-page Stop cannot kill the main loop by accident (audit H2).
    func: str | None = None


class ConfigPatchRequest(BaseModel):
    """PATCH body: canonical ``{"value": {path: value}}``.

    For convenience a flat ``{path: value}`` map is also accepted (paths
    contain dots, e.g. ``{"Daily.Scheduler.Enable": true}``). Mixing
    ``value`` with other top-level keys is rejected by the router.
    """

    model_config = ConfigDict(extra="allow")

    value: dict[str, Any] | None = None

    def extract_modified(self) -> dict[str, Any]:
        data = self.model_dump()
        if "value" in data and data["value"] is not None:
            extra = {k: v for k, v in data.items() if k != "value"}
            if extra:
                raise ValueError("Body must be either {'value': {...}} or a flat path map, not both")
            if not isinstance(data["value"], dict):
                raise ValueError("value must be an object")
            return data["value"]
        data.pop("value", None)
        if not isinstance(data, dict):
            raise ValueError("Body must be an object of path -> value pairs")
        return data


class NotifyRequest(ApiRequest):
    title: str = Field(default="")
    content: str
    #: Optional instance whose ``Error.OnePushConfig`` is used; defaults to
    #: the main plain instance (``alas`` if present, else the first one).
    instance: str | None = None
