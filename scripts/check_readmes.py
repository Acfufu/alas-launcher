#!/usr/bin/env python3
"""Docs gate for the bilingual READMEs.

Validates README.md and README_en.md:
  * every relative link and image target exists in the repository
  * every same-file anchor link matches a heading in that file
  * the two files have a heading-for-heading structure (same count & levels)
  * README_en.md contains no CJK text outside the language switcher

Usage: python3 scripts/check_readmes.py
"""
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
README_ZH = ROOT / "README.md"
README_EN = ROOT / "README_en.md"
FENCE_RE = re.compile(r"^\s*(```|~~~)")
HEADING_RE = re.compile(r"^(#{1,6})\s+(.*?)\s*$")
MD_LINK_RE = re.compile(r"\]\(([^)\s]+)(?:\s+\"[^\"]*\")?\)")
HTML_LINK_RE = re.compile(r"(?:src|href)=\"([^\"]+)\"")
CJK_RE = re.compile(r"[\u3040-\u30ff\u3400-\u4dbf\u4e00-\u9fff]")


def parse_heading_anchor(text):
    text = text.strip().lower()
    text = re.sub(r"[^\w\s-]", "", text)
    return text.replace(" ", "-")


def iter_lines(path):
    for lineno, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
        yield lineno, line


def collect_headings(path):
    headings = []
    in_fence = False
    for lineno, line in iter_lines(path):
        if FENCE_RE.match(line):
            in_fence = not in_fence
            continue
        if in_fence:
            continue
        match = HEADING_RE.match(line)
        if match:
            headings.append((lineno, len(match.group(1)), match.group(2)))
    return headings


def anchors_for(path):
    seen = {}
    anchors = set()
    for _, _, text in collect_headings(path):
        slug = parse_heading_anchor(text)
        count = seen.get(slug, 0)
        seen[slug] = count + 1
        anchors.add(slug if count == 0 else f"{slug}-{count}")
    return anchors


def links_in(path):
    in_fence = False
    for lineno, line in iter_lines(path):
        if FENCE_RE.match(line):
            in_fence = not in_fence
            continue
        if in_fence:
            continue
        for match in MD_LINK_RE.finditer(line):
            yield lineno, match.group(1)
        for match in HTML_LINK_RE.finditer(line):
            yield lineno, match.group(1)


def main():
    errors = []
    zh_headings = collect_headings(README_ZH)
    en_headings = collect_headings(README_EN)

    zh_levels = [level for _, level, _ in zh_headings]
    en_levels = [level for _, level, _ in en_headings]
    if zh_levels != en_levels:
        errors.append(
            f"heading structure mismatch: {README_ZH.name} has {zh_levels}, "
            f"{README_EN.name} has {en_levels}"
        )

    anchor_cache = {}

    def anchors_of(path):
        if path not in anchor_cache:
            anchor_cache[path] = anchors_for(path)
        return anchor_cache[path]

    for path in (README_ZH, README_EN):
        for lineno, target in links_in(path):
            if target.startswith(("http://", "https://", "mailto:")):
                continue
            where = f"{path.name}:{lineno}"
            if target.startswith("#"):
                if target[1:] not in anchors_of(path):
                    errors.append(f"{where}: broken anchor {target!r}")
                continue
            rel, _, fragment = target.partition("#")
            resolved = (path.parent / rel).resolve()
            try:
                resolved.relative_to(ROOT)
            except ValueError:
                errors.append(f"{where}: link escapes the repository: {target!r}")
                continue
            if not resolved.exists():
                errors.append(f"{where}: missing link target {target!r}")
                continue
            if fragment and resolved.suffix == ".md":
                if fragment not in anchors_of(resolved):
                    errors.append(f"{where}: broken anchor {target!r}")

    for lineno, line in iter_lines(README_EN):
        if "简体中文" in line:
            continue
        if CJK_RE.search(line):
            errors.append(f"{README_EN.name}:{lineno}: CJK text outside the language switcher: {line.strip()[:60]!r}")

    if errors:
        for err in errors:
            print(f"ERROR: {err}", file=sys.stderr)
        raise SystemExit(1)

    print(
        f"OK: {README_ZH.name} / {README_EN.name}: "
        f"{len(zh_headings)} aligned headings, links and anchors resolved"
    )


if __name__ == "__main__":
    main()
