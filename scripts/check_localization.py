#!/usr/bin/env python3
"""Localization gate for the native macOS shell.

Validates Sources/AlasApp/Localizable.xcstrings and checks that the keys the
Swift compiler extracted into .stringsdata match the catalog exactly.

Usage: python3 scripts/check_localization.py <derived-data-dir>
"""
import json
import pathlib
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
CATALOG = ROOT / "Sources" / "AlasApp" / "Localizable.xcstrings"
LOCALIZED_LANGS = ("zh-Hans", "zh-Hant", "ja")
ALLOWED_STATES = {"translated", "needs_review"}
# Strings compiled only under -D ALAS_DEV (Developer menu in AlasApp.swift).
# CI builds the Alas target, so the compiler does not extract them there.
DEV_ONLY_KEYS = {
    "Developer",
    "Inject 5,000 Stress Log Lines",
}


def main():
    if len(sys.argv) != 2:
        raise SystemExit("usage: check_localization.py <derived-data-dir>")
    derived = pathlib.Path(sys.argv[1])
    errors = []

    doc = json.loads(CATALOG.read_text(encoding="utf-8"))
    if doc.get("sourceLanguage") != "en":
        errors.append(f"sourceLanguage must be 'en', got {doc.get('sourceLanguage')!r}")
    strings = doc.get("strings", {})
    if not isinstance(strings, dict) or not strings:
        errors.append("catalog has no strings")

    needs_review_counts = {lang: 0 for lang in LOCALIZED_LANGS}
    missing_counts = {lang: 0 for lang in LOCALIZED_LANGS}
    for key, entry in strings.items():
        locs = entry.get("localizations", {})
        for lang in LOCALIZED_LANGS:
            loc = locs.get(lang, {}).get("stringUnit")
            if not loc or not loc.get("value"):
                missing_counts[lang] += 1
                errors.append(f"[{lang}] missing translation for key {key!r}")
                continue
            state = loc.get("state")
            if lang == "zh-Hans":
                if state != "translated":
                    errors.append(f"[{lang}] key {key!r} must be state 'translated', got {state!r}")
            elif state not in ALLOWED_STATES:
                errors.append(f"[{lang}] key {key!r} has state {state!r}")
            if state == "needs_review":
                needs_review_counts[lang] += 1

    emitted = {}
    if not derived.is_dir():
        raise SystemExit(f"derived data dir not found: {derived}")
    for f in sorted(derived.rglob("*.stringsdata")):
        try:
            data = json.loads(f.read_text(encoding="utf-8"))
        except (UnicodeDecodeError, json.JSONDecodeError) as exc:
            errors.append(f"cannot parse {f}: {exc}")
            continue
        for entries in data.get("tables", {}).get("Localizable", []):
            key = entries.get("key")
            if key is None or key == "":
                continue
            loc = entries.get("location", {})
            emitted.setdefault(key, f"{f.name}:{loc.get('startingLine', '?')}")

    catalog_keys = set(strings)
    emitted_keys = set(emitted)
    for key in sorted(emitted_keys - catalog_keys):
        errors.append(f"extracted key missing from catalog: {key!r} ({emitted[key]})")
    for key in sorted(catalog_keys - emitted_keys - DEV_ONLY_KEYS):
        errors.append(f"catalog key not extracted from source (stale): {key!r}")

    print(
        f"catalog keys: {len(catalog_keys)}; extracted keys: {len(emitted_keys)}; "
        f"needs_review: " + ", ".join(f"{lang}={needs_review_counts[lang]}" for lang in LOCALIZED_LANGS)
        + "; "
        + ", ".join(f"{lang} missing={missing_counts[lang]}" for lang in LOCALIZED_LANGS)
    )
    if errors:
        print(f"FAILED with {len(errors)} problem(s):", file=sys.stderr)
        for e in errors[:80]:
            print(f"  - {e}", file=sys.stderr)
        if len(errors) > 80:
            print(f"  … and {len(errors) - 80} more", file=sys.stderr)
        raise SystemExit(1)
    print("OK")


if __name__ == "__main__":
    main()
