#!/usr/bin/env bash
# Launch AlasDev against the repository working tree (bridge dev loop).
#
# Builds a resources directory whose children are symlinks into this
# repository (alas_bridge/, patches/, python-env/, mcp/mcp_server.py) and
# launches AlasDev with ALAS_RESOURCES_DIR pointing at it. Editing
# bridge/alas_bridge and pressing "Restart Engine" in the app loads the new
# code without rebuilding or re-signing the app bundle.
#
# The same directory is the default for Settings -> MCP & Diagnostics ->
# Developer -> "Use development resources directory"
# (~/Library/Application Support/Alas-Dev/dev_resources).
#
# Usage: scripts/dev_run.sh [--prepare-only]
#   --prepare-only  only (re)build the resources directory, then exit
# Env: ALAS_DEV_RESOURCES_DIR  override the resources directory
#      ALAS_DEV_APP            override the AlasDev bundle (default
#                              /Applications/AlasDev.app)
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP="${ALAS_DEV_APP:-/Applications/AlasDev.app}"
RES_ROOT="${ALAS_DEV_RESOURCES_DIR:-$HOME/Library/Application Support/Alas-Dev/dev_resources}"
PREPARE_ONLY=0

usage() {
  sed -n '2,19p' "$0" | sed 's/^# \{0,1\}//'
}

for arg in "$@"; do
  case "$arg" in
    --prepare-only) PREPARE_ONLY=1 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "error: unknown argument: $arg" >&2; usage >&2; exit 2 ;;
  esac
done

link_into() {
  local target=$1 link=$2
  if [[ -e "$link" && ! -L "$link" ]]; then
    echo "error: $link exists and is not a symlink; move it away first" >&2
    exit 1
  fi
  ln -sfn "$target" "$link"
}

mkdir -p "$RES_ROOT/mcp"
link_into "$ROOT/bridge/alas_bridge" "$RES_ROOT/alas_bridge"
link_into "$ROOT/patches" "$RES_ROOT/patches"
link_into "$ROOT/python-env" "$RES_ROOT/python-env"
link_into "$ROOT/bridge/alas_bridge/mcp_server.py" "$RES_ROOT/mcp/mcp_server.py"

if [[ ! -f "$RES_ROOT/alas_bridge/__main__.py" ]]; then
  echo "error: $RES_ROOT/alas_bridge/__main__.py missing after linking" >&2
  exit 1
fi

echo "dev resources: $RES_ROOT -> $ROOT"
if [[ "$PREPARE_ONLY" == "1" ]]; then
  exit 0
fi

BIN="$APP/Contents/MacOS/AlasDev"
if [[ ! -x "$BIN" ]]; then
  echo "error: $BIN not found. Build the dev app first:" >&2
  echo "  scripts/build_install_mac.sh --dev" >&2
  exit 1
fi

if pgrep -f "$BIN" >/dev/null 2>&1; then
  echo "error: AlasDev is already running; quit it before starting the dev loop." >&2
  exit 1
fi

echo "launching AlasDev (profile=dev, port=22367). Edit bridge/alas_bridge, then press Restart Engine in the app."
export ALAS_PROFILE=dev
export ALAS_RESOURCES_DIR="$RES_ROOT"
exec "$BIN"
