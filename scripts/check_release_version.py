#!/usr/bin/env python3
"""Verify a release tag matches every in-repo version source.

Checks the tag (vX.Y.Z) against:
  * project.yml CFBundleShortVersionString and MARKETING_VERSION
  * bridge/alas_bridge/__init__.py __version__
  * bridge/alas_bridge/mcp_server.py SERVER_INFO version

Usage: python3 scripts/check_release_version.py vX.Y.Z
"""
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent

SOURCES = [
    ("project.yml CFBundleShortVersionString", "project.yml",
     r'^\s*CFBundleShortVersionString:\s*"([^"]+)"'),
    ("project.yml MARKETING_VERSION", "project.yml",
     r'^\s*MARKETING_VERSION:\s*"([^"]+)"'),
    ("bridge/alas_bridge/__init__.py __version__", "bridge/alas_bridge/__init__.py",
     r'^__version__\s*=\s*"([^"]+)"'),
    ("bridge/alas_bridge/mcp_server.py SERVER_INFO version", "bridge/alas_bridge/mcp_server.py",
     r'SERVER_INFO\s*=\s*\{[^}]*"version":\s*"([^"]+)"'),
]


def extract(label, rel_path, pattern):
    path = ROOT / rel_path
    match = re.search(pattern, path.read_text(encoding="utf-8"), re.M)
    if not match:
        sys.exit(f"error: cannot find {label} in {rel_path}")
    return match.group(1)


def main():
    if len(sys.argv) != 2:
        sys.exit("usage: check_release_version.py vX.Y.Z")
    tag = sys.argv[1]
    match = re.fullmatch(r"v(\d+\.\d+\.\d+)", tag)
    if not match:
        sys.exit(f"error: tag {tag!r} does not match vX.Y.Z")
    version = match.group(1)

    mismatched = []
    for label, rel_path, pattern in SOURCES:
        value = extract(label, rel_path, pattern)
        if value != version:
            mismatched.append(f"{label}={value}")
    if mismatched:
        sys.exit(f"error: tag {tag} version mismatch: " + ", ".join(mismatched))
    print(f"version OK: {tag} matches {len(SOURCES)} sources")


if __name__ == "__main__":
    main()
