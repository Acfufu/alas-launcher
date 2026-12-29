#!/usr/bin/env bash
# migrate_from_legacy.sh — Phase 3 P3-1 data migration rehearsal.
#
# Copies user data out of the legacy /Applications/AzurLaneAutoScript.app into
# the native Alas data root, strictly READ-ONLY on every legacy source:
#   - config/*.json            -> <data-root>/config/
#   - bin/cnocr_models/**      -> <data-root>/models/
#   - alas-launcher/settings.json -> <data-root>/state/settings.json (key map)
#
# It never writes to the legacy bundle, never stops/starts any process, never
# installs /Applications/Alas.app and never deletes anything. Existing target
# files are kept unless --force is given. Safe to run repeatedly.
#
# Usage:
#   scripts/migrate_from_legacy.sh [--dry-run] [--force]
#                                  [--data-root DIR]
#                                  [--legacy-payload DIR]
#                                  [--legacy-settings FILE]
set -euo pipefail

usage() {
  cat >&2 <<'EOF'
usage: scripts/migrate_from_legacy.sh [--dry-run] [--force]
                                      [--data-root DIR]
                                      [--legacy-payload DIR]
                                      [--legacy-settings FILE]

  --dry-run              print planned actions, write nothing
  --force                overwrite existing target files
  --data-root DIR        target root (default: ~/Library/Application Support/Alas)
  --legacy-payload DIR   legacy AzurLaneAutoScript payload
                         (default: /Applications/AzurLaneAutoScript.app/Contents/AzurLaneAutoScript)
  --legacy-settings FILE legacy launcher settings.json
                         (default: ~/Library/Application Support/alas-launcher/settings.json)
EOF
}

die() {
  echo "ERROR: $*" >&2
  exit 1
}

DRY_RUN=0
FORCE=0
DATA_ROOT="${HOME}/Library/Application Support/Alas"
LEGACY_PAYLOAD="/Applications/AzurLaneAutoScript.app/Contents/AzurLaneAutoScript"
LEGACY_SETTINGS="${HOME}/Library/Application Support/alas-launcher/settings.json"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1 ;;
    --force) FORCE=1 ;;
    --data-root)
      [ "$#" -ge 2 ] || { usage; exit 2; }
      DATA_ROOT="$2"
      shift
      ;;
    --legacy-payload)
      [ "$#" -ge 2 ] || { usage; exit 2; }
      LEGACY_PAYLOAD="$2"
      shift
      ;;
    --legacy-settings)
      [ "$#" -ge 2 ] || { usage; exit 2; }
      LEGACY_SETTINGS="$2"
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "unknown option: $1" >&2
      usage
      exit 2
      ;;
  esac
  shift
done

command -v python3 >/dev/null 2>&1 || die "python3 is required"
command -v shasum >/dev/null 2>&1 || die "shasum is required"

LEGACY_CONFIG="$LEGACY_PAYLOAD/config"
LEGACY_MODELS="$LEGACY_PAYLOAD/bin/cnocr_models"

case "$DATA_ROOT" in
  /Applications/AzurLaneAutoScript.app|/Applications/AzurLaneAutoScript.app/*)
    die "refusing to use the legacy app bundle as --data-root: $DATA_ROOT"
    ;;
  */alas-launcher|*/alas-launcher/*)
    die "refusing to use the legacy launcher settings dir as --data-root: $DATA_ROOT"
    ;;
esac

[ -d "$LEGACY_CONFIG" ] || die "legacy config dir not found: $LEGACY_CONFIG"
[ -d "$LEGACY_MODELS" ] || die "legacy model dir not found: $LEGACY_MODELS"

copied=0
kept=0
replaced=0

reset_counts() {
  copied=0
  kept=0
  replaced=0
}

copy_file() {
  local src="$1" dst="$2"
  if [ -e "$dst" ]; then
    if [ "$FORCE" -ne 1 ]; then
      echo "  keep     ${dst#"$DATA_ROOT"/}"
      kept=$((kept + 1))
      return
    fi
    if cmp -s "$src" "$dst"; then
      echo "  same     ${dst#"$DATA_ROOT"/}"
      kept=$((kept + 1))
      return
    fi
    echo "  replace  ${dst#"$DATA_ROOT"/}"
    if [ "$DRY_RUN" -eq 0 ]; then
      mkdir -p "$(dirname "$dst")"
      cp -p "$src" "$dst.tmp.migrate"
      mv -f "$dst.tmp.migrate" "$dst"
    fi
    replaced=$((replaced + 1))
    return
  fi
  echo "  copy     ${dst#"$DATA_ROOT"/}"
  if [ "$DRY_RUN" -eq 0 ]; then
    mkdir -p "$(dirname "$dst")"
    cp -p "$src" "$dst.tmp.migrate"
    mv -f "$dst.tmp.migrate" "$dst"
  fi
  copied=$((copied + 1))
}

echo "[migrate] legacy payload: $LEGACY_PAYLOAD (read-only)"
echo "[migrate] target data root: $DATA_ROOT"
if [ "$DRY_RUN" -eq 1 ]; then
  echo "[migrate] mode: dry-run (no writes)"
fi

# ---------------------------------------------------------------------------
# 1. User instance configs: config/*.json -> <data-root>/config/
# ---------------------------------------------------------------------------
echo "[config] $LEGACY_CONFIG/*.json -> $DATA_ROOT/config/"
reset_counts
shopt -s nullglob
config_files=("$LEGACY_CONFIG"/*.json)
shopt -u nullglob
[ "${#config_files[@]}" -gt 0 ] || die "no *.json instance configs found in: $LEGACY_CONFIG"
for src in "${config_files[@]}"; do
  copy_file "$src" "$DATA_ROOT/config/$(basename "$src")"
done
echo "[config] copy=$copied kept=$kept replaced=$replaced"

# ---------------------------------------------------------------------------
# 2. OCR models: bin/cnocr_models/** -> <data-root>/models/
# ---------------------------------------------------------------------------
echo "[models] $LEGACY_MODELS -> $DATA_ROOT/models/"
reset_counts
model_count=0
while IFS= read -r src; do
  rel="${src#"$LEGACY_MODELS"/}"
  copy_file "$src" "$DATA_ROOT/models/$rel"
  model_count=$((model_count + 1))
done < <(find "$LEGACY_MODELS" -type f ! -name '.DS_Store' | LC_ALL=C sort)
[ "$model_count" -gt 0 ] || die "no model files found in: $LEGACY_MODELS"
echo "[models] files=$model_count copy=$copied kept=$kept replaced=$replaced"

# ---------------------------------------------------------------------------
# 3. Shell settings: legacy settings.json -> <data-root>/state/settings.json
# ---------------------------------------------------------------------------
map_settings() {
  python3 - "$1" <<'PY'
import json
import sys

legacy_path = sys.argv[1]
with open(legacy_path, "r", encoding="utf-8") as handle:
    legacy = json.load(handle)
if not isinstance(legacy, dict):
    legacy = {}


def bool_field(key, default):
    value = legacy.get(key, default)
    return value if isinstance(value, bool) else default


def int_field(key, default):
    value = legacy.get(key, default)
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return default
    value = int(value)
    return value if value >= 0 else default


def float_field(key, default):
    value = legacy.get(key, default)
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return default
    value = float(value)
    return value if value >= 0 else default


language = legacy.get("language")
if not isinstance(language, str) or not language:
    language = None

tier = legacy.get("emulator_control", "manual")
if tier not in ("readonly", "manual", "selfheal"):
    tier = "manual"

# destroy_webview_on_hide has no native counterpart (no WebView) and is dropped.
# launchAtLogin / ocrBackend / uvPath / port / autoUpdateUpstream / notifyOnepush
# have no legacy source and take native defaults.
mapped = {
    "language": language,
    "autoStartEngine": bool_field("auto_start_backend", True),
    "launchAtLogin": False,
    "ocrBackend": "cpu",
    "uvPath": None,
    "port": 22267,
    "autoUpdateUpstream": True,
    "closeToTray": bool_field("close_to_tray", True),
    "hideDockInBackground": bool_field("hide_dock_in_background", True),
    "emulatorControlTier": tier,
    "emulatorDefaultHeadless": bool_field("emulator_headless", False),
    "emulatorQuickSwitch": bool_field("emulator_quick_switch", False),
    "logRetentionDays": int_field("log_retention_days", 14),
    "logSizeLimitGB": float_field("log_size_limit_gb", 5.0),
    "notifyEnabled": bool_field("notify_enabled", True),
    "notifySchedulerDeath": bool_field("notify_scheduler_death", True),
    "notifyTaskComplete": bool_field("notify_task_complete", False),
    "notifyEmulatorEvents": bool_field("notify_emulator", True),
    "notifyOnepush": False,
}
print(json.dumps(mapped, ensure_ascii=False, indent=2))
PY
}

echo "[settings] $LEGACY_SETTINGS -> $DATA_ROOT/state/settings.json"
settings_dst="$DATA_ROOT/state/settings.json"
if [ ! -f "$LEGACY_SETTINGS" ]; then
  echo "  skip     legacy shell settings not found (native defaults will apply)"
else
  mapped_tmp="$(mktemp "${TMPDIR:-/tmp}/alas-settings-map.XXXXXX")"
  trap 'rm -f "$mapped_tmp"' EXIT
  if ! map_settings "$LEGACY_SETTINGS" >"$mapped_tmp"; then
    rm -f "$mapped_tmp"
    die "failed to parse legacy settings: $LEGACY_SETTINGS"
  fi
  if ! python3 -c 'import json, sys; json.load(open(sys.argv[1], encoding="utf-8"))' "$mapped_tmp"; then
    rm -f "$mapped_tmp"
    die "mapped settings JSON failed validation"
  fi
  if [ -e "$settings_dst" ] && [ "$FORCE" -ne 1 ]; then
    echo "  keep     state/settings.json (exists; use --force to overwrite)"
  elif [ "$DRY_RUN" -eq 1 ]; then
    echo "  map      state/settings.json"
    echo "  note     dropped legacy key: destroy_webview_on_hide (no WebView in native app)"
  else
    mkdir -p "$(dirname "$settings_dst")"
    cp "$mapped_tmp" "$settings_dst.tmp.migrate"
    mv -f "$settings_dst.tmp.migrate" "$settings_dst"
    echo "  map      state/settings.json"
    echo "  note     dropped legacy key: destroy_webview_on_hide (no WebView in native app)"
  fi
  rm -f "$mapped_tmp"
  trap - EXIT
fi

echo "migrate_from_legacy: OK"
if [ "$DRY_RUN" -eq 0 ]; then
  echo "  legacy sources untouched; no process was started or stopped."
  echo "  Next (manual, Phase 3): scripts/build_install_mac.sh --release,"
  echo "  then quit /Applications/AzurLaneAutoScript.app and launch /Applications/Alas.app."
fi
