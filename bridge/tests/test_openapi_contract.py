"""Pinned OpenAPI snapshot for the bridge HTTP API.

The Swift ``BridgeClient`` is hand-written against these routes, so any
intentional change to paths, parameters, request bodies, or response schemas
must update the snapshot; the diff then shows up in review.

Regenerate after intentional API changes:

    UPDATE_OPENAPI=1 uv run --project python-env --frozen pytest \
        bridge/tests/test_openapi_contract.py
"""

from __future__ import annotations

import copy
import difflib
import json
import os
from pathlib import Path
from typing import Any

SNAPSHOT = Path(__file__).with_name("openapi_snapshot.json")


def _contract_document(schema: dict[str, Any]) -> dict[str, Any]:
    document = copy.deepcopy(schema)
    # info.version follows __version__, which bumps every release and is
    # already pinned by scripts/check_release_version.py; keeping it here
    # would churn the snapshot on version-only bumps.
    info = document.get("info")
    if isinstance(info, dict):
        info.pop("version", None)
    return document


def _render(schema: dict[str, Any]) -> str:
    return json.dumps(schema, indent=2, sort_keys=True, ensure_ascii=False) + "\n"


def test_openapi_matches_pinned_snapshot(make_bridge: Any) -> None:
    harness = make_bridge()
    rendered = _render(_contract_document(harness.app.openapi()))
    if os.environ.get("UPDATE_OPENAPI") == "1":
        SNAPSHOT.write_text(rendered, encoding="utf-8")
    assert SNAPSHOT.is_file(), f"missing snapshot {SNAPSHOT}; rerun with UPDATE_OPENAPI=1"
    expected = SNAPSHOT.read_text(encoding="utf-8")
    if rendered != expected:
        diff = "".join(
            difflib.unified_diff(
                expected.splitlines(keepends=True),
                rendered.splitlines(keepends=True),
                fromfile="openapi_snapshot.json (pinned)",
                tofile="app.openapi() (current)",
                n=2,
            )
        )
        raise AssertionError(
            "bridge OpenAPI schema drifted from the pinned snapshot.\n"
            "If the contract change is intentional, update the snapshot in the "
            "same change (rerun with UPDATE_OPENAPI=1) and verify the Swift "
            "BridgeClient callers.\n\n" + diff[:8000]
        )
