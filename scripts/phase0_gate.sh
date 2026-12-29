#!/usr/bin/env bash
# phase0_gate.sh — Phase 0 live acceptance gate for the native macOS rewrite.
#
# Proves the Phase 0 gates that need a REAL patched upstream checkout, REAL
# ONNX OCR weights and a LIVE bridge process
# (docs/swift-native-implementation-plan.md §1.2 Phase 0,
#  docs/swift-native-architecture.md §2.2 / §4.3 / §5.2):
#
#   a. fresh clone of LmeSzinc/AzurLaneAutoScript@master (SHA recorded and
#      compared with /tmp/alas-p0-verify/UPSTREAM_SHA when present)
#   b. scripts/verify_patches.sh applies every patch with 0 conflicts and the
#      import smoke test passes on the patched tree
#   c. architecture §2.2 runtime projection + read-only ONNX models + a test
#      instance config copied from the legacy app
#   d. break checks: a corrupted patch context and a bare interpreter (missing
#      deps) must both fail verify_patches.sh loudly (non-zero, named cause)
#   e. live alas_bridge on 127.0.0.1:22367 (scratch port; never 22267)
#   f. HTTP / SSE / security contract checks
#   g. single OCR inference contract through the patched module.ocr.al_ocr
#      (CPU, 3 repetitions on a real game screenshot crop)
#   h. ANE (CoreML) backend on the same image: 3 repetitions + CPU parity
#   i. teardown: only our own bridge process group is stopped; 22367 free and
#      22267 still owned by the untouched legacy process (lsof before/after)
#
# Safety (hard constraints)
#   The user's live legacy ALAS is RUNNING:
#     /Applications/AzurLaneAutoScript.app, backend on 127.0.0.1:22267,
#     emulator online.
#   This script treats the legacy app as strictly READ-ONLY (it only reads the
#   ONNX model files, config/alas.json and the docs screenshots). It never
#   binds 22267, never starts an ALAS scheduler instance (only GET on the
#   read-only scheduler snapshot), and never kills a process it did not start.
#   All scratch files live under $GATE_DIR (default /tmp/alas-gate).
#
# Usage:
#   scripts/phase0_gate.sh
#
# Environment overrides:
#   GATE_DIR            scratch directory (default /tmp/alas-gate)
#   GATE_PORT           bridge scratch port (default 22367)
#   ALAS_PYTHON         interpreter (default <repo>/python-env/.venv/bin/python)
#   UPSTREAM_REPO_URL   upstream clone URL
#   UPSTREAM_REF        upstream branch (default master)
#   UPSTREAM_SHA_MARKER marker file (default /tmp/alas-p0-verify/UPSTREAM_SHA)
#   LEGACY_APP          legacy checkout root (read-only)
#
# Prints one PASS / FAIL line per check; exits non-zero when any check failed.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd -P)"

GATE_DIR="${GATE_DIR:-/tmp/alas-gate}"
PORT="${GATE_PORT:-22367}"
LEGACY_PORT=22267
UPSTREAM_REPO_URL="${UPSTREAM_REPO_URL:-https://github.com/LmeSzinc/AzurLaneAutoScript.git}"
UPSTREAM_REF="${UPSTREAM_REF:-master}"
UPSTREAM_SHA_MARKER="${UPSTREAM_SHA_MARKER:-/tmp/alas-p0-verify/UPSTREAM_SHA}"
LEGACY_APP="${LEGACY_APP:-/Applications/AzurLaneAutoScript.app/Contents/AzurLaneAutoScript}"
LEGACY_MODELS="$LEGACY_APP/bin/cnocr_models"
LEGACY_CONFIG="$LEGACY_APP/config/alas.json"
PY="${ALAS_PYTHON:-$ROOT/python-env/.venv/bin/python}"
BRIDGE_PKG_DIR="$ROOT/bridge"

LOG_DIR="$GATE_DIR/logs"
CHECKS_FILE="$LOG_DIR/checks.tsv"
CLONE_DIR="$GATE_DIR/clean-upstream"
BREAK_DIR="$GATE_DIR/break"
SB_ROOT="$GATE_DIR/root"
UPSTREAM_TREE="$SB_ROOT/upstream"
RUNTIME_DIR="$SB_ROOT/runtime"
MODELS_DIR="$SB_ROOT/models"
CONFIG_DIR="$SB_ROOT/config"
LOG_SANDBOX_DIR="$SB_ROOT/log"

# Real 1280x720 game screenshot (read-only) + crop of the "AZUR LANE" title
# line, which the upstream azur_lane OCR model (Impact font, 39-char charset)
# reads deterministically. Same image/crop/model is used for CPU (g) and ANE (h).
SAMPLE_IMG="$ROOT/docs/forensics-2026-12-11-hms-notice/coldstart-dnsblock-clean-login.png"
SAMPLE_CROP="60,96,170,118"
SAMPLE_EXPECTED="AZURLANE"
SAMPLE_MODEL="azur_lane"
# Second real screenshot crop: Chinese dialog button read by the general cnocr model.
SAMPLE_IMG_ZH="$ROOT/docs/forensics-2026-12-11-hms-notice/login-failed-7002.png"
SAMPLE_CROP_ZH="590,490,675,535"
SAMPLE_EXPECTED_ZH="确定"

REQUIRED_MODEL_FILES="azur_lane/azur_lane.onnx azur_lane/azur_lane_staticn_w640.onnx azur_lane/label_cn.txt azur_lane_jp/azur_lane_jp.onnx azur_lane_jp/label_cn.txt cnocr/cnocr.onnx cnocr/label_cn.txt jp/jp.onnx jp/label_cn.txt tw/tw.onnx tw/label_cn.txt"
EXPECTED_MODEL_DIRS="azur_lane azur_lane_jp cnocr jp tw"

PASS_N=0
FAIL_N=0
BRIDGE_PID=""
BRIDGE_STOPPED=0
FINALIZED=0
TOKEN=""
UPSTREAM_SHA=""
PATCHED_TREE_SHA=""
LEGACY_PID_BEFORE=""
LEGACY_CMD_BEFORE=""

# ---------------------------------------------------------------------------
# Scratch setup (only our own subdirectories are wiped)
# ---------------------------------------------------------------------------
mkdir -p "$GATE_DIR" || { echo "FAIL  scratch-dir — cannot create $GATE_DIR" >&2; exit 1; }
rm -rf "$CLONE_DIR" "$SB_ROOT" "$BREAK_DIR" "$LOG_DIR"
mkdir -p "$LOG_DIR" || { echo "FAIL  scratch-dir — cannot create $LOG_DIR" >&2; exit 1; }
: > "$CHECKS_FILE"

# ---------------------------------------------------------------------------
# Reporting helpers
# ---------------------------------------------------------------------------
section() { printf '\n=== %s ===\n' "$*"; }
info() { printf '[gate] %s\n' "$*"; }
note() { printf 'NOTE  %s\n' "$*"; }

pass() {
  local name="$1" evidence="${2:-}"
  local clean
  clean=$(printf '%s' "$evidence" | tr '\n\t' '  ')
  PASS_N=$((PASS_N + 1))
  printf 'PASS  %s%s\n' "$name" "${clean:+ — $clean}"
  printf 'PASS\t%s\t%s\n' "$name" "$clean" >> "$CHECKS_FILE"
}

fail() {
  local name="$1" evidence="${2:-}"
  local clean
  clean=$(printf '%s' "$evidence" | tr '\n\t' '  ')
  FAIL_N=$((FAIL_N + 1))
  printf 'FAIL  %s%s\n' "$name" "${clean:+ — $clean}"
  printf 'FAIL\t%s\t%s\n' "$name" "$clean" >> "$CHECKS_FILE"
}

lsof_listen() {
  if command -v lsof >/dev/null 2>&1; then
    lsof -nP -iTCP:"$1" -sTCP:LISTEN 2>/dev/null || true
  fi
}

port_pid() {
  if command -v lsof >/dev/null 2>&1; then
    lsof -nP -t -iTCP:"$1" -sTCP:LISTEN 2>/dev/null | head -1 || true
  fi
}

# ---------------------------------------------------------------------------
# Bridge lifecycle (only ever touches the process group we started)
# ---------------------------------------------------------------------------
stop_bridge() {
  if [ "$BRIDGE_STOPPED" = 1 ]; then return 0; fi
  BRIDGE_STOPPED=1
  [ -n "$BRIDGE_PID" ] || return 0

  local pgid i
  pgid=$(ps -o pgid= -p "$BRIDGE_PID" 2>/dev/null | tr -d ' \n')
  if [ -n "$pgid" ] && [ "$pgid" = "$BRIDGE_PID" ]; then
    # Our bridge was started with `set -m` so pid == pgid; signal the group only.
    kill -TERM -- "-$BRIDGE_PID" 2>/dev/null || true
  elif kill -0 "$BRIDGE_PID" 2>/dev/null; then
    kill -TERM "$BRIDGE_PID" 2>/dev/null || true
  fi
  for i in $(seq 1 50); do
    kill -0 "$BRIDGE_PID" 2>/dev/null || break
    sleep 0.1
  done
  if kill -0 "$BRIDGE_PID" 2>/dev/null; then
    pgid=$(ps -o pgid= -p "$BRIDGE_PID" 2>/dev/null | tr -d ' \n')
    if [ -n "$pgid" ] && [ "$pgid" = "$BRIDGE_PID" ]; then
      kill -KILL -- "-$BRIDGE_PID" 2>/dev/null || true
    else
      kill -KILL "$BRIDGE_PID" 2>/dev/null || true
    fi
    sleep 0.2
  fi
  wait "$BRIDGE_PID" 2>/dev/null || true
}

post_teardown_checks() {
  # (i) lsof of both ports AFTER teardown, appended to the same log as BEFORE.
  {
    echo "## after: $(date '+%Y-%m-%d %H:%M:%S')"
    echo "## port $LEGACY_PORT (legacy, must be untouched)"
    lsof_listen "$LEGACY_PORT"
    echo "## port $PORT (gate scratch, must be free)"
    lsof_listen "$PORT"
  } >> "$LOG_DIR/ports.log"

  # 1. our bridge process is gone
  if [ -n "$BRIDGE_PID" ]; then
    if kill -0 "$BRIDGE_PID" 2>/dev/null; then
      fail "teardown-bridge-stopped" "pid $BRIDGE_PID is still alive after teardown"
    else
      pass "teardown-bridge-stopped" "bridge pid/group $BRIDGE_PID exited (SIGTERM to its own process group only)"
    fi
  else
    pass "teardown-bridge-stopped" "bridge was never started; nothing to stop"
  fi

  # 2. scratch port free again
  local i
  for i in $(seq 1 30); do
    [ -z "$(port_pid "$PORT")" ] && break
    sleep 0.1
  done
  if [ -z "$(port_pid "$PORT")" ]; then
    pass "teardown-port-$PORT-free" "no listener on $PORT after teardown (lsof logged before/after in logs/ports.log)"
  else
    fail "teardown-port-$PORT-free" "listener still on $PORT: $(lsof_listen "$PORT" | tail -1)"
  fi

  # 3. legacy port untouched
  local legacy_after_pid legacy_after_cmd
  legacy_after_pid=$(port_pid "$LEGACY_PORT")
  legacy_after_cmd=""
  if [ -n "$legacy_after_pid" ]; then
    legacy_after_cmd=$(ps -o command= -p "$legacy_after_pid" 2>/dev/null | sed 's/^ *//')
  fi
  if [ -n "$LEGACY_PID_BEFORE" ]; then
    if [ "$legacy_after_pid" = "$LEGACY_PID_BEFORE" ] && [ "$legacy_after_cmd" = "$LEGACY_CMD_BEFORE" ]; then
      pass "teardown-legacy-$LEGACY_PORT-untouched" "listener pid $legacy_after_pid unchanged before/after (lsof before/after in logs/ports.log)"
    else
      fail "teardown-legacy-$LEGACY_PORT-untouched" "before pid='$LEGACY_PID_BEFORE' vs after pid='$legacy_after_pid' (gate never binds or signals $LEGACY_PORT)"
    fi
  else
    if [ -z "$legacy_after_pid" ]; then
      pass "teardown-legacy-$LEGACY_PORT-untouched" "legacy listener absent before and after; port $LEGACY_PORT stayed free"
    else
      pass "teardown-legacy-$LEGACY_PORT-untouched" "legacy listener absent before; now pid $legacy_after_pid (not started by gate)"
    fi
  fi
}

print_summary() {
  printf '\n=== SUMMARY ===\n'
  printf 'checks: %d passed, %d failed\n' "$PASS_N" "$FAIL_N"
  [ -n "$UPSTREAM_SHA" ] && printf 'upstream_sha: %s\n' "$UPSTREAM_SHA"
  [ -n "$PATCHED_TREE_SHA" ] && printf 'patched_tree_sha: %s\n' "$PATCHED_TREE_SHA"
  if [ -f "$LOG_DIR/models.summary" ]; then
    printf 'models: %s\n' "$(cat "$LOG_DIR/models.summary")"
  fi
  if [ -f "$LOG_DIR/bridge_state.agg" ]; then
    printf 'bridge_state_agg_sha256: %s (logs/bridge_state.sha256)\n' "$(cat "$LOG_DIR/bridge_state.agg")"
  fi
  printf 'logs: %s\n' "$LOG_DIR"
  if [ "$FAIL_N" -eq 0 ]; then
    printf 'PHASE0 GATE: PASS\n'
  else
    printf 'PHASE0 GATE: FAIL (%d check(s) failed)\n' "$FAIL_N"
  fi
}

finalize() {
  local code="${1:-0}"
  if [ "$FINALIZED" = 1 ]; then return 0; fi
  FINALIZED=1
  stop_bridge
  post_teardown_checks
  if [ "$FAIL_N" -gt 0 ]; then code=1; fi
  print_summary
  exit "$code"
}

fatal() {
  fail "$1" "${2:-}"
  finalize 1
}

trap 'stop_bridge' EXIT
trap 'printf "\n[gate] interrupted\n"; stop_bridge; exit 130' INT TERM

# ---------------------------------------------------------------------------
# HTTP helpers (always Bearer token, always 127.0.0.1:$PORT)
# ---------------------------------------------------------------------------
http_get() { # $1 path, $2 outfile -> prints HTTP status code
  local path="$1" out="$2" code
  code=$(curl -sS -m 20 -o "$out" -w '%{http_code}' \
    -H "Authorization: Bearer $TOKEN" \
    "http://127.0.0.1:$PORT$path" 2>"$out.curlerr") || true
  [ -n "$code" ] || code="000"
  printf '%s' "$code"
}

compute_patched_tree_sha() {
  local tree="$1" idx="$LOG_DIR/patched.index" sha=""
  rm -f "$idx"
  if GIT_INDEX_FILE="$idx" git -C "$tree" add -A >/dev/null 2>&1; then
    sha=$(GIT_INDEX_FILE="$idx" git -C "$tree" write-tree 2>/dev/null || true)
  fi
  rm -f "$idx"
  printf '%s' "$sha"
}

# Run the patched OCR contract in a subprocess:
#   cwd = runtime projection, ALAS_OCR_MODEL_DIR = sandbox models,
#   ALAS_OCR_BACKEND = cpu|ane, patched module.ocr.al_ocr via PYTHONPATH.
# Prints a single "GATE_OCR_JSON:{...}" line on stdout (upstream import prints
# a banner before it, so the marker line is extracted separately).
run_ocr_python() { # $1 backend, $2 model, $3 image, $4 crop, $5 out_stdout
  local backend="$1" model="$2" image="$3" crop="$4" out="$5"
  (
    cd "$RUNTIME_DIR" || exit 97
    ALAS_OCR_MODEL_DIR="$MODELS_DIR" \
    ALAS_OCR_BACKEND="$backend" \
    PYTHONPATH="$RUNTIME_DIR" \
    PYTHONDONTWRITEBYTECODE=1 \
    "$PY" - "$RUNTIME_DIR" "$image" "$crop" "$model" <<'PYEOF'
import json
import os
import sys
import time

runtime, image_path, crop_spec, model = sys.argv[1:5]
sys.path.insert(0, runtime)
os.chdir(runtime)

import cv2  # noqa: E402
from module.ocr.al_ocr import AlOcr  # noqa: E402

MODEL_ARGS = {
    # (model_epoch, root) exactly as upstream module/ocr/models.py instantiates them
    "azur_lane": (15, "./bin/cnocr_models/azur_lane"),
    "cnocr": (39, "./bin/cnocr_models/cnocr"),
}
epoch, root = MODEL_ARGS.get(model, MODEL_ARGS["azur_lane"])

image = cv2.imread(image_path, cv2.IMREAD_COLOR)
if image is None:
    print("GATE_OCR_ERROR: cannot read image %s" % image_path)
    sys.exit(2)
x1, y1, x2, y2 = [int(part) for part in crop_spec.split(",")]
crop = image[y1:y2, x1:x2]
if crop.size == 0:
    print("GATE_OCR_ERROR: empty crop %s in %s" % (crop_spec, image_path))
    sys.exit(2)

t_ctor = time.perf_counter()
ocr = AlOcr(model_name="densenet-lite-gru", model_epoch=epoch, root=root, name=model)
ctor_secs = time.perf_counter() - t_ctor

reps = []
for i in range(3):
    t0 = time.perf_counter()
    out = ocr.ocr_for_single_line(crop)
    secs = time.perf_counter() - t0
    reps.append({"rep": i + 1, "text": "".join(out), "secs": round(secs, 4)})

payload = {
    "model": model,
    "backend": os.environ.get("ALAS_OCR_BACKEND", ""),
    "image": image_path,
    "crop": crop_spec,
    "crop_shape": list(crop.shape),
    "ctor_secs": round(ctor_secs, 4),
    "providers": list(ocr._session.get_providers()),
    "static_width": ocr._static_width,
    "reps": reps,
    "cwd_after_import": os.getcwd(),
}
print("GATE_OCR_JSON:" + json.dumps(payload, ensure_ascii=False))
PYEOF
  ) > "$out" 2> "$out.stderr"
}

# ===========================================================================
# 0. Prerequisites + port baseline
# ===========================================================================
section "0. prerequisites and port baseline"
missing_tools=""
for tool in git curl jq lsof shasum ps od stat; do
  command -v "$tool" >/dev/null 2>&1 || missing_tools="$missing_tools $tool"
done
if [ -z "$missing_tools" ]; then
  pass "prereqs-tools" "git/curl/jq/lsof/shasum/ps/od/stat present"
else
  fail "prereqs-tools" "missing commands:$missing_tools"
fi

if [ -x "$PY" ]; then
  py_ver=$("$PY" -c 'import sys; print("%d.%d.%d" % sys.version_info[:3])' 2>/dev/null || true)
  if [ -n "$py_ver" ]; then
    pass "prereqs-python" "$PY (Python $py_ver)"
  else
    fail "prereqs-python" "cannot execute $PY"
  fi
else
  fail "prereqs-python" "not executable: $PY (create python-env/.venv or set ALAS_PYTHON)"
fi

if [ -d "$BRIDGE_PKG_DIR/alas_bridge" ]; then
  pass "prereqs-bridge" "bridge package present: $BRIDGE_PKG_DIR/alas_bridge"
else
  fail "prereqs-bridge" "missing bridge package: $BRIDGE_PKG_DIR/alas_bridge"
fi
if [ -d "$LEGACY_MODELS" ]; then
  pass "prereqs-legacy-models" "read-only source present: $LEGACY_MODELS"
else
  fail "prereqs-legacy-models" "missing legacy OCR model dir: $LEGACY_MODELS"
fi
if [ -f "$LEGACY_CONFIG" ]; then
  pass "prereqs-legacy-config" "read-only source present: $LEGACY_CONFIG"
else
  fail "prereqs-legacy-config" "missing legacy config: $LEGACY_CONFIG"
fi

# lsof BEFORE (logged to logs/ports.log, appended with after in teardown)
{
  echo "# gate run: $(date '+%Y-%m-%d %H:%M:%S') gate_dir=$GATE_DIR port=$PORT legacy_port=$LEGACY_PORT"
  echo "## before: $(date '+%Y-%m-%d %H:%M:%S')"
  echo "## port $LEGACY_PORT (legacy, read-only, must stay untouched)"
  lsof_listen "$LEGACY_PORT"
  echo "## port $PORT (gate scratch, must be free)"
  lsof_listen "$PORT"
} > "$LOG_DIR/ports.log"

LEGACY_PID_BEFORE=$(port_pid "$LEGACY_PORT")
if [ -n "$LEGACY_PID_BEFORE" ]; then
  LEGACY_CMD_BEFORE=$(ps -o command= -p "$LEGACY_PID_BEFORE" 2>/dev/null | sed 's/^ *//')
  pass "legacy-$LEGACY_PORT-baseline" "listener pid $LEGACY_PID_BEFORE before gate: ${LEGACY_CMD_BEFORE:0:90}"
else
  note "legacy listener on $LEGACY_PORT absent before gate (will only check it stays absent/unchanged)"
fi

if [ -z "$(port_pid "$PORT")" ]; then
  pass "port-$PORT-free-before" "no listener on $PORT before start"
else
  fatal "port-$PORT-free-before" "port $PORT is already in use by pid $(port_pid "$PORT"); refusing to touch it"
fi

# ===========================================================================
# a. Fresh upstream clone
# ===========================================================================
section "a. fresh upstream clone ($UPSTREAM_REPO_URL @ $UPSTREAM_REF)"
clone_ok=0
for attempt in 1 2 3; do
  rm -rf "$CLONE_DIR"
  if git clone --quiet --depth 1 --branch "$UPSTREAM_REF" "$UPSTREAM_REPO_URL" "$CLONE_DIR" \
      >"$LOG_DIR/clone.log" 2>&1; then
    clone_ok=1
    break
  fi
  info "clone attempt $attempt failed (transient TLS/network?); retrying (see logs/clone.log)"
  sleep 2
done
if [ "$clone_ok" != 1 ]; then
  fatal "upstream-clone" "git clone $UPSTREAM_REPO_URL @ $UPSTREAM_REF failed after 3 attempts"
fi

UPSTREAM_SHA=$(git -C "$CLONE_DIR" rev-parse HEAD 2>/dev/null || true)
clone_branch=$(git -C "$CLONE_DIR" symbolic-ref --quiet --short HEAD 2>/dev/null || true)
if [ -z "$UPSTREAM_SHA" ] || [ "$clone_branch" != "$UPSTREAM_REF" ]; then
  fatal "upstream-clone" "invalid clone: sha='$UPSTREAM_SHA' branch='$clone_branch' (expected $UPSTREAM_REF)"
fi
printf '%s\n' "$UPSTREAM_SHA" > "$LOG_DIR/upstream_sha.txt"
pass "upstream-clone" "$UPSTREAM_REF @ $UPSTREAM_SHA (depth 1) -> $CLONE_DIR"

if [ -f "$UPSTREAM_SHA_MARKER" ]; then
  marker_sha=$(tr -d ' \n\r' < "$UPSTREAM_SHA_MARKER")
  if [ "$marker_sha" = "$UPSTREAM_SHA" ]; then
    pass "upstream-sha-marker" "cloned SHA matches $UPSTREAM_SHA_MARKER ($marker_sha)"
  else
    fail "upstream-sha-marker" "cloned $UPSTREAM_SHA != marker $marker_sha ($UPSTREAM_SHA_MARKER)"
  fi
else
  pass "upstream-sha-marker" "marker $UPSTREAM_SHA_MARKER not present; comparison skipped"
fi

# Pristine copy kept for the break checks (before patching).
mkdir -p "$BREAK_DIR"
if cp -cR "$CLONE_DIR" "$BREAK_DIR/clean-base" 2>/dev/null || cp -R "$CLONE_DIR" "$BREAK_DIR/clean-base"; then
  pass "break-clean-base" "pristine copy saved for break checks"
else
  fail "break-clean-base" "could not copy clean clone to $BREAK_DIR/clean-base"
fi

# ===========================================================================
# b. verify_patches.sh on the clean clone (0 conflicts + import smoke)
# ===========================================================================
section "b. scripts/verify_patches.sh on the clean clone"
ALAS_PYTHON="$PY" bash "$ROOT/scripts/verify_patches.sh" "$CLONE_DIR" \
  > "$LOG_DIR/verify_patches.log" 2>&1
vp_rc=$?
if [ "$vp_rc" -eq 0 ] \
   && grep -q '^verify_patches: OK' "$LOG_DIR/verify_patches.log" \
   && grep -q 'applied cleanly' "$LOG_DIR/verify_patches.log" \
   && grep -q '\[import\] import smoke OK: alas module.config.config module.ocr.al_ocr module.device.device module.handler.login module.island.order' "$LOG_DIR/verify_patches.log"; then
  vp_counts=$(grep -E '^  (patches applied|overlay assets copied|python files compiled):' "$LOG_DIR/verify_patches.log" \
    | sed 's/^  //' | tr '\n' ';' | sed 's/;$//')
  pass "verify-patches" "exit 0; 0 conflicts; import smoke OK; $vp_counts"
else
  fail "verify-patches" "exit $vp_rc (see logs/verify_patches.log)"
  tail -n 12 "$LOG_DIR/verify_patches.log" | sed 's/^/    /'
  finalize 1
fi

# ===========================================================================
# c. Sandbox runtime projection (§2.2) + read-only models + test config
# ===========================================================================
section "c. sandbox runtime projection (architecture §2.2)"
mkdir -p "$CONFIG_DIR" "$LOG_SANDBOX_DIR" "$MODELS_DIR" "$SB_ROOT/state" "$RUNTIME_DIR"
if mv "$CLONE_DIR" "$UPSTREAM_TREE"; then
  info "patched tree moved: clean-upstream -> root/upstream"
else
  fatal "runtime-projection" "cannot move patched clone into root/upstream"
fi

PATCHED_TREE_SHA=$(compute_patched_tree_sha "$UPSTREAM_TREE")
if [ -n "$PATCHED_TREE_SHA" ]; then
  printf '%s\n' "$PATCHED_TREE_SHA" > "$LOG_DIR/patched_tree_sha.txt"
  pass "patched-tree-sha" "$PATCHED_TREE_SHA (git write-tree of patched worktree via temp index)"
else
  fail "patched-tree-sha" "could not compute patched tree sha"
fi

# runtime/ = CWD with symlinks: config -> ../config, log -> ../log, every other
# upstream top-level entry -> ../upstream/<entry> (essentials: alas.py, module,
# assets, campaign, bin, submodule).
entries=$(git -C "$UPSTREAM_TREE" ls-tree --name-only HEAD 2>/dev/null || true)
if [ -z "$entries" ]; then
  fatal "runtime-projection" "cannot list upstream top-level tree"
fi
link_count=0
while IFS= read -r entry; do
  [ -n "$entry" ] || continue
  case "$entry" in
    .git|config|log) continue ;;
  esac
  ln -sfn "../upstream/$entry" "$RUNTIME_DIR/$entry"
  link_count=$((link_count + 1))
done <<EOF
$entries
EOF
ln -sfn ../config "$RUNTIME_DIR/config"
ln -sfn ../log "$RUNTIME_DIR/log"

missing_links=""
for req in alas.py module assets campaign bin submodule; do
  [ -e "$RUNTIME_DIR/$req" ] || missing_links="$missing_links $req"
done
if [ -z "$missing_links" ] \
   && [ "$(readlink "$RUNTIME_DIR/config")" = "../config" ] \
   && [ "$(readlink "$RUNTIME_DIR/log")" = "../log" ] \
   && [ "$(readlink "$RUNTIME_DIR/module")" = "../upstream/module" ]; then
  pass "runtime-projection" "$link_count upstream entries symlinked + config->../config log->../log; CWD=$RUNTIME_DIR"
else
  fail "runtime-projection" "missing:${missing_links:- none}; config=$(readlink "$RUNTIME_DIR/config" 2>/dev/null) log=$(readlink "$RUNTIME_DIR/log" 2>/dev/null) module=$(readlink "$RUNTIME_DIR/module" 2>/dev/null)"
fi

if ( cd "$RUNTIME_DIR" && PYTHONPATH="$RUNTIME_DIR" PYTHONDONTWRITEBYTECODE=1 \
       "$PY" -c 'import alas, module.ocr.al_ocr' ) > "$LOG_DIR/runtime_import.log" 2>&1; then
  pass "runtime-import-smoke" "import alas, module.ocr.al_ocr OK from CWD=runtime (PYTHONPATH=runtime)"
else
  fail "runtime-import-smoke" "import failed from projection: $(tail -1 "$LOG_DIR/runtime_import.log" 2>/dev/null)"
fi

# NOTE (documented gap, not gated): upstream module/logger.py:165 runs
# os.chdir(os.path.join(os.path.dirname(__file__), '../')). With the §2.2
# directory symlink runtime/module -> ../upstream/module the kernel resolves
# that chdir to the physical upstream/ root, so any process that imports
# module.logger outside alas_bridge.runner (which restores the CWD) sees
# ./log, ./config relative to upstream/. Recorded here for the report.
proj_cwd=$(cd "$RUNTIME_DIR" && PYTHONPATH="$RUNTIME_DIR" PYTHONDONTWRITEBYTECODE=1 \
  "$PY" -c 'import os, module.logger; print(os.getcwd())' 2>/dev/null | tail -1)
proj_expected=$(cd "$RUNTIME_DIR" && pwd -P)
{
  echo "runtime_dir=$proj_expected"
  echo "cwd_after_import_module_logger=$proj_cwd"
  echo "upstream_log_dir_present=$([ -d "$UPSTREAM_TREE/log" ] && echo yes || echo no)"
  echo "runtime_log_entries=$(ls -A "$LOG_SANDBOX_DIR" | wc -l | tr -d ' ')"
} > "$LOG_DIR/projection_cwd.log"
if [ "$proj_cwd" = "$proj_expected" ]; then
  note "runtime projection: CWD stays in runtime after 'import module.logger'"
else
  note "runtime projection: after 'import module.logger' os.getcwd()=$proj_cwd (expected $proj_expected); module/logger.py:165 chdir escapes through runtime/module symlink (see logs/projection_cwd.log; bridge runner.py:272-285 restores CWD for engine children)"
fi

# Copy ONNX models read-only from the legacy app (never write to legacy).
if cp -R "$LEGACY_MODELS/." "$MODELS_DIR/" > "$LOG_DIR/models_copy.log" 2>&1; then
  find "$MODELS_DIR" -type f -exec chmod a-w {} + 2>/dev/null || true
else
  fatal "models-present" "copy from legacy models failed (see logs/models_copy.log)"
fi

missing_models=""
for rel in $REQUIRED_MODEL_FILES; do
  [ -s "$MODELS_DIR/$rel" ] || missing_models="$missing_models $rel"
done
missing_dirs=""
for d in $EXPECTED_MODEL_DIRS; do
  [ -d "$MODELS_DIR/$d" ] || missing_dirs="$missing_dirs $d"
done
model_files=$(find "$MODELS_DIR" -type f | wc -l | tr -d ' ')
total_bytes=$(find "$MODELS_DIR" -type f -exec stat -f '%z' {} + 2>/dev/null | awk '{s+=$1} END {print s+0}')
total_mib=$(awk -v b="$total_bytes" 'BEGIN {printf "%.2f", b/1048576}')
(
  cd "$MODELS_DIR" || exit 1
  find . -type f | LC_ALL=C sort | sed 's#^\./##' | while IFS= read -r rel; do
    printf '%s  %s\n' "$(shasum -a 256 "$rel" | awk '{print $1}')" "$rel"
  done
) > "$LOG_DIR/models.sha256"
sha_lines=$(wc -l < "$LOG_DIR/models.sha256" | tr -d ' ')
printf 'files=%s total_bytes=%s total_MiB=%s (dirs: %s)\n' \
  "$model_files" "$total_bytes" "$total_mib" "$EXPECTED_MODEL_DIRS" > "$LOG_DIR/models.summary"

if [ -z "$missing_models" ] && [ -z "$missing_dirs" ]; then
  pass "models-present" "5 model dirs + azur_lane_staticn_w640.onnx + label_cn.txt; $model_files files copied read-only (chmod a-w)"
else
  fail "models-present" "missing dirs:${missing_dirs:- none}; missing files:${missing_models:- none}"
fi
if [ "$total_bytes" -ge 60000000 ] && [ "$total_bytes" -le 80000000 ]; then
  pass "models-size" "$total_bytes bytes ($total_mib MiB, expected ~64 MiB)"
else
  fail "models-size" "$total_bytes bytes ($total_mib MiB) outside ~64 MiB expectation"
fi
if [ "$model_files" -gt 0 ] && [ "$sha_lines" -eq "$model_files" ]; then
  pass "models-sha256" "recorded $sha_lines sha256 lines in logs/models.sha256 (agg: $(shasum -a 256 "$LOG_DIR/models.sha256" | awk '{print $1}'))"
else
  fail "models-sha256" "recorded $sha_lines sha256 lines for $model_files files"
fi

# Test instance config copied from the legacy app (read-only source).
if cp "$LEGACY_CONFIG" "$CONFIG_DIR/alas.json" 2> "$LOG_DIR/config_copy.log" \
   && jq -e 'type=="object" and length>0' "$CONFIG_DIR/alas.json" >/dev/null 2>&1; then
  sandbox_cfg_sha=$(shasum -a 256 "$CONFIG_DIR/alas.json" | awk '{print $1}')
  legacy_cfg_sha=$(shasum -a 256 "$LEGACY_CONFIG" | awk '{print $1}')
  if [ "$sandbox_cfg_sha" = "$legacy_cfg_sha" ]; then
    pass "config-copied" "config/alas.json copied (read-only source) sha256=$sandbox_cfg_sha bytes=$(stat -f '%z' "$CONFIG_DIR/alas.json")"
  else
    fail "config-copied" "sandbox sha $sandbox_cfg_sha != legacy sha $legacy_cfg_sha"
  fi
else
  fail "config-copied" "cannot copy/validate legacy alas.json (see logs/config_copy.log)"
fi

# ===========================================================================
# d. Break checks (in /tmp copies; both must fail loudly)
# ===========================================================================
section "d. break checks"
if [ -d "$BREAK_DIR/clean-base" ]; then
  cp -cR "$BREAK_DIR/clean-base" "$BREAK_DIR/corrupt-target" 2>/dev/null \
    || cp -R "$BREAK_DIR/clean-base" "$BREAK_DIR/corrupt-target"
  cp -cR "$BREAK_DIR/clean-base" "$BREAK_DIR/dep-target" 2>/dev/null \
    || cp -R "$BREAK_DIR/clean-base" "$BREAK_DIR/dep-target"
  mkdir -p "$BREAK_DIR/corrupt-root/patches" "$BREAK_DIR/corrupt-root/scripts"
  cp -R "$ROOT/patches/." "$BREAK_DIR/corrupt-root/patches/"
  cp "$ROOT/scripts/verify_patches.sh" "$BREAK_DIR/corrupt-root/scripts/verify_patches.sh"

  # (i) corrupt a hunk context line in a COPY of patches/manifest.json's patches.
  corrupted_patch=$("$PY" - "$BREAK_DIR/corrupt-root/patches" "$ROOT/patches/manifest.json" <<'PYEOF'
import json
import sys
from pathlib import Path

patches_dir = Path(sys.argv[1])
manifest = json.loads(Path(sys.argv[2]).read_text(encoding="utf-8"))
files = [p["file"] for p in manifest.get("patches", [])]
# Prefer any patch after the first so the break proves per-patch reporting.
ordered = files[1:] + files[:1]
corrupted = ""
for name in ordered:
    path = patches_dir / name
    if not path.is_file():
        continue
    lines = path.read_text(encoding="utf-8").splitlines(keepends=True)
    in_hunk = False
    for idx, line in enumerate(lines):
        if line.startswith("@@"):
            in_hunk = True
            continue
        if in_hunk and line.startswith(" ") and len(line.strip()) >= 8:
            lines[idx] = " CORRUPTED_CONTEXT_" + line[1:]
            path.write_text("".join(lines), encoding="utf-8")
            corrupted = name
            break
    if corrupted:
        break
print(corrupted)
PYEOF
)
  if [ -z "$corrupted_patch" ]; then
    fail "break-corrupt-patch" "could not find a patch context line to corrupt"
  else
    (
      cd "$BREAK_DIR/corrupt-root" || exit 97
      ALAS_PYTHON="$PY" bash scripts/verify_patches.sh "$BREAK_DIR/corrupt-target"
    ) > "$LOG_DIR/break_corrupt.log" 2>&1
    brc=$?
    if [ "$brc" -ne 0 ] && grep -q "patch '$corrupted_patch'" "$LOG_DIR/break_corrupt.log"; then
      named=$(grep -m1 "ERROR \[apply\] patch '$corrupted_patch'" "$LOG_DIR/break_corrupt.log")
      pass "break-corrupt-patch" "exit=$brc; named failing patch: $named"
    else
      fail "break-corrupt-patch" "exit=$brc (expected non-zero); failing patch '$corrupted_patch' named=$(grep -c "patch '$corrupted_patch'" "$LOG_DIR/break_corrupt.log" || true)"
    fi
  fi

  # (ii) missing dependency: bare interpreter with no site-packages deps.
  BARE_VENV="$BREAK_DIR/bare-venv"
  if "$PY" -m venv --without-pip "$BARE_VENV" > "$LOG_DIR/break_bare_venv.log" 2>&1; then
    ALAS_PYTHON="$BARE_VENV/bin/python" bash "$ROOT/scripts/verify_patches.sh" \
      "$BREAK_DIR/dep-target" > "$LOG_DIR/break_dep.log" 2>&1
    drc=$?
    if [ "$drc" -ne 0 ] && grep -qE 'ModuleNotFoundError|ImportError|ERROR \[import\]' "$LOG_DIR/break_dep.log"; then
      dep_line=$(grep -m1 -E 'ModuleNotFoundError|ImportError' "$LOG_DIR/break_dep.log" | sed 's/^ *//')
      [ -n "$dep_line" ] || dep_line=$(grep -m1 'ERROR \[import\]' "$LOG_DIR/break_dep.log" | sed 's/^ *//')
      pass "break-missing-deps" "exit=$drc; $dep_line (bare venv: $BARE_VENV)"
    else
      fail "break-missing-deps" "exit=$drc (expected non-zero); see logs/break_dep.log"
    fi
  else
    fail "break-missing-deps" "cannot create bare venv (see logs/break_bare_venv.log)"
  fi
else
  fail "break-clean-base" "pristine clean copy missing; break checks skipped"
fi
# Free scratch disk used by the throwaway break-check trees (logs kept).
rm -rf "$BREAK_DIR/corrupt-target" "$BREAK_DIR/dep-target" "$BREAK_DIR/corrupt-root" \
       "$BREAK_DIR/clean-base" "$BREAK_DIR/bare-venv"

# ===========================================================================
# e. Start the live bridge in the background
# ===========================================================================
section "e. live bridge (CWD=runtime, 127.0.0.1:$PORT)"
[ -z "$(port_pid "$PORT")" ] || fatal "bridge-port" "port $PORT unexpectedly busy before start"

TOKEN=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')
if [ -z "$TOKEN" ]; then
  fatal "bridge-token" "failed to generate random hex token"
fi
printf '%s' "$TOKEN" > "$GATE_DIR/bridge.token"
chmod 600 "$GATE_DIR/bridge.token" 2>/dev/null || true

# Record the exact bridge package state under test (sha256 + mtimes).
{
  find "$BRIDGE_PKG_DIR/alas_bridge" -type f ! -path '*/__pycache__/*' | LC_ALL=C sort | while IFS= read -r f; do
    printf '%s  %s\n' "$(shasum -a 256 "$f" | awk '{print $1}')" "${f#$ROOT/}"
  done
} > "$LOG_DIR/bridge_state.sha256"
{
  find "$BRIDGE_PKG_DIR/alas_bridge" -type f ! -path '*/__pycache__/*' | LC_ALL=C sort | while IFS= read -r f; do
    printf '%s  %s\n' "$(stat -f '%Sm' -t '%Y-%m-%dT%H:%M:%S' "$f")" "${f#$ROOT/}"
  done
} > "$LOG_DIR/bridge_state.mtime"
state_files=$(wc -l < "$LOG_DIR/bridge_state.sha256" | tr -d ' ')
shasum -a 256 "$LOG_DIR/bridge_state.sha256" | awk '{print $1}' > "$LOG_DIR/bridge_state.agg"
note "bridge state under test: $state_files files under bridge/alas_bridge; aggregate sha256=$(cat "$LOG_DIR/bridge_state.agg"); full list logs/bridge_state.sha256 + bridge_state.mtime"
if [ "$state_files" -gt 0 ]; then
  pass "bridge-state-recorded" "$state_files files; aggregate sha256 $(cat "$LOG_DIR/bridge_state.agg")"
else
  fail "bridge-state-recorded" "no bridge source files found under $BRIDGE_PKG_DIR/alas_bridge"
fi

BRIDGE_LOG="$LOG_DIR/bridge.log"
# `set -m` gives the background job its own process group (pgid == pid) so the
# teardown can signal exactly our bridge and nothing else.
set -m
(
  cd "$RUNTIME_DIR" || exit 97
  exec env \
    ALAS_BRIDGE_TOKEN="$TOKEN" \
    ALAS_BRIDGE_PORT="$PORT" \
    ALAS_BRIDGE_HOST=127.0.0.1 \
    ALAS_OCR_BACKEND=cpu \
    ALAS_OCR_MODEL_DIR="$MODELS_DIR" \
    ALAS_UPSTREAM_SHA="$UPSTREAM_SHA" \
    ALAS_BRIDGE_HEARTBEAT_SECONDS=1 \
    PYTHONPATH="$RUNTIME_DIR:$BRIDGE_PKG_DIR" \
    PYTHONDONTWRITEBYTECODE=1 \
    "$PY" -m alas_bridge
) >"$BRIDGE_LOG" 2>&1 &
BRIDGE_PID=$!
set +m

ready_ok=0
deadline=$(( $(date +%s) + 30 ))
while [ "$(date +%s)" -lt "$deadline" ]; do
  kill -0 "$BRIDGE_PID" 2>/dev/null || break
  code=$(curl -s -o /dev/null -w '%{http_code}' -m 2 \
    -H "Authorization: Bearer $TOKEN" \
    "http://127.0.0.1:$PORT/api/v1/health" 2>/dev/null) || true
  if [ "$code" = "200" ]; then
    ready_ok=1
    break
  fi
  sleep 0.25
done
if [ "$ready_ok" = 1 ]; then
  pass "bridge-start" "pid $BRIDGE_PID ready on 127.0.0.1:$PORT; server log logs/bridge.log; SSE heartbeat 1s"
else
  alive=no
  kill -0 "$BRIDGE_PID" 2>/dev/null && alive=yes
  fail "bridge-start" "not ready within 30s (pid $BRIDGE_PID alive=$alive): $(tail -1 "$BRIDGE_LOG" 2>/dev/null)"
  tail -n 8 "$BRIDGE_LOG" 2>/dev/null | sed 's/^/    /'
  finalize 1
fi

# ===========================================================================
# f. Bridge HTTP / SSE / security contract
# ===========================================================================
section "f. bridge HTTP / SSE / security contract"
HEALTH_JSON="$GATE_DIR/health.json"
code=$(http_get "/api/v1/health" "$HEALTH_JSON")
if [ "$code" = "200" ] && jq -e 'type=="object"' "$HEALTH_JSON" >/dev/null 2>&1; then
  pass "health-200" "GET /api/v1/health -> HTTP 200 (valid JSON, $(stat -f '%z' "$HEALTH_JSON") bytes)"
else
  fail "health-200" "GET /api/v1/health -> HTTP ${code:-000}; body=$(head -c 160 "$HEALTH_JSON" 2>/dev/null)"
fi

health_pid=$(jq -r '.bridge_pid // empty' "$HEALTH_JSON" 2>/dev/null || true)
if [ -n "$health_pid" ] && kill -0 "$health_pid" 2>/dev/null && [ "$health_pid" = "$BRIDGE_PID" ]; then
  pass "health-bridge-pid-alive" "bridge_pid=$health_pid alive (kill -0 ok) == started pid $BRIDGE_PID"
else
  fail "health-bridge-pid-alive" "bridge_pid='${health_pid:-}' started=$BRIDGE_PID alive=$( [ -n "$health_pid" ] && kill -0 "$health_pid" 2>/dev/null && echo yes || echo no)"
fi

health_sha=$(jq -r '.upstream_sha // empty' "$HEALTH_JSON" 2>/dev/null || true)
if [ "$health_sha" = "$UPSTREAM_SHA" ]; then
  pass "health-upstream-sha" "upstream_sha=$health_sha == cloned SHA"
else
  fail "health-upstream-sha" "upstream_sha='${health_sha:-}' != cloned '$UPSTREAM_SHA'"
fi

health_ocr=$(jq -r '.ocr_backend // empty' "$HEALTH_JSON" 2>/dev/null || true)
if [ "$health_ocr" = "cpu" ]; then
  pass "health-ocr-backend" "ocr_backend=cpu; ocr_model_dir=$(jq -r '.ocr_model_dir // empty' "$HEALTH_JSON")"
else
  fail "health-ocr-backend" "ocr_backend='${health_ocr:-}' (expected cpu)"
fi

if jq -e '(.instances_summary|type=="object")
  and (.instances_summary.total|type=="number")
  and (.instances_summary.running|type=="number")
  and (.instances_summary.instances|type=="array")
  and (.instances_summary.total == (.instances_summary.instances|length))
  and (.instances_summary.running == ([.instances_summary.instances[]|select(.alive==true)]|length))
  and ((.instances_summary.instances|map(.name))|index("alas") != null)' "$HEALTH_JSON" >/dev/null 2>&1; then
  summary_ev=$(jq -c '.instances_summary' "$HEALTH_JSON")
  pass "health-instances-summary" "$summary_ev"
else
  fail "health-instances-summary" "insane or missing: $(jq -c '.instances_summary // null' "$HEALTH_JSON" 2>/dev/null)"
fi

INST_JSON="$GATE_DIR/instances.json"
code=$(http_get "/api/v1/instances" "$INST_JSON")
if [ "$code" = "200" ] && jq -e '.instances | map(.name) | index("alas") != null' "$INST_JSON" >/dev/null 2>&1; then
  pass "instances-list" "GET /api/v1/instances -> HTTP 200; names=$(jq -c '[.instances[].name]' "$INST_JSON")"
else
  fail "instances-list" "GET /api/v1/instances -> HTTP ${code:-000}; body=$(head -c 160 "$INST_JSON" 2>/dev/null)"
fi

SCHEMA_JSON="$GATE_DIR/schema_alas.json"
code=$(http_get "/api/v1/schema/alas" "$SCHEMA_JSON")
if [ "$code" = "200" ] \
   && jq -e 'type=="object" and (.args|type=="object") and ((.args|length)>0) and (.menu|type=="object") and ((.menu|length)>0)' "$SCHEMA_JSON" >/dev/null 2>&1; then
  pass "schema-alas" "GET /api/v1/schema/alas -> HTTP 200; bytes=$(stat -f '%z' "$SCHEMA_JSON"); args_keys=$(jq '.args|length' "$SCHEMA_JSON") menu_keys=$(jq '.menu|length' "$SCHEMA_JSON")"
else
  fail "schema-alas" "GET /api/v1/schema/alas -> HTTP ${code:-000}; body=$(head -c 160 "$SCHEMA_JSON" 2>/dev/null)"
fi

I18N_JSON="$GATE_DIR/i18n_en-US.json"
code=$(http_get "/api/v1/i18n/en-US" "$I18N_JSON")
if [ "$code" = "200" ] && jq -e 'type=="object" and length>0' "$I18N_JSON" >/dev/null 2>&1; then
  pass "i18n-bonus" "GET /api/v1/i18n/en-US -> HTTP 200; $(jq 'length' "$I18N_JSON") keys, $(stat -f '%z' "$I18N_JSON") bytes"
else
  fail "i18n-bonus" "GET /api/v1/i18n/en-US -> HTTP ${code:-000}"
fi

SCHED_JSON="$GATE_DIR/scheduler_alas.json"
code=$(http_get "/api/v1/instances/alas/scheduler" "$SCHED_JSON")
if [ "$code" = "200" ] \
   && jq -e '.name=="alas" and (.pending|type=="array") and (.waiting|type=="array")' "$SCHED_JSON" >/dev/null 2>&1; then
  pass "scheduler-readonly-bonus" "GET /api/v1/instances/alas/scheduler -> HTTP 200 (read-only snapshot, engine NOT started); alive=$(jq -r '.alive // false' "$SCHED_JSON") state=$(jq -r '.state // "?"' "$SCHED_JSON") pending=$(jq '.pending|length' "$SCHED_JSON") waiting=$(jq '.waiting|length' "$SCHED_JSON")"
else
  fail "scheduler-readonly-bonus" "GET /api/v1/instances/alas/scheduler -> HTTP ${code:-000}; body=$(head -c 160 "$SCHED_JSON" 2>/dev/null)"
fi

# SSE: capture >= 5s (6s window, heartbeat every 1s), parse event names + JSON.
SSE_FILE="$GATE_DIR/sse.txt"
sse_rc=0
curl -sN -m 6 -H "Authorization: Bearer $TOKEN" \
  "http://127.0.0.1:$PORT/api/v1/events" > "$SSE_FILE" 2> "$SSE_FILE.err" || sse_rc=$?
sse_event_count=$(grep -c '^event:' "$SSE_FILE" 2>/dev/null || true)
sse_event_count=${sse_event_count:-0}
event_names=$(grep '^event:' "$SSE_FILE" 2>/dev/null | awk '{print $2}' | LC_ALL=C sort | uniq -c | awk '{printf "%s x%s, ", $2, $1}' | sed 's/, $//')
grep '^data:' "$SSE_FILE" 2>/dev/null | sed 's/^data: //' > "$GATE_DIR/sse_data.jsonl"
sse_data_total=$(wc -l < "$GATE_DIR/sse_data.jsonl" | tr -d ' ')
sse_data_valid=0
while IFS= read -r line; do
  [ -n "$line" ] || continue
  if printf '%s' "$line" | jq -e . >/dev/null 2>&1; then
    sse_data_valid=$((sse_data_valid + 1))
  fi
done < "$GATE_DIR/sse_data.jsonl"
if { [ "$sse_rc" -eq 0 ] || [ "$sse_rc" -eq 28 ]; } \
   && [ "$sse_event_count" -ge 1 ] && [ "$sse_data_valid" -ge 1 ]; then
  pass "sse-events" "captured 6s (curl rc=$sse_rc); events=$sse_event_count [$event_names]; valid JSON data=$sse_data_valid/$sse_data_total"
else
  fail "sse-events" "captured 6s (curl rc=$sse_rc); events=$sse_event_count names=[$event_names]; valid JSON data=$sse_data_valid/$sse_data_total"
fi

code=$(curl -s -o "$GATE_DIR/security_notoken.json" -w '%{http_code}' -m 10 \
  "http://127.0.0.1:$PORT/api/v1/health" 2>/dev/null) || true
if [ "$code" = "401" ]; then
  pass "security-no-token-401" "GET /api/v1/health without Authorization -> HTTP 401"
else
  fail "security-no-token-401" "GET /api/v1/health without Authorization -> HTTP ${code:-000} (expected 401)"
fi

code=$(curl -s -o "$GATE_DIR/security_forgedhost.json" -w '%{http_code}' -m 10 \
  -H "Authorization: Bearer $TOKEN" -H "Host: evil.example" \
  "http://127.0.0.1:$PORT/api/v1/health" 2>/dev/null) || true
if [ "$code" = "403" ]; then
  pass "security-forged-host-403" "Host: evil.example with valid token -> HTTP 403 rejected"
else
  fail "security-forged-host-403" "Host: evil.example with valid token -> HTTP ${code:-000} (expected 403 rejection)"
fi

# ===========================================================================
# g. Single OCR inference contract (patched module.ocr.al_ocr, CPU, 3 reps)
# ===========================================================================
section "g. OCR inference contract (patched module.ocr.al_ocr, ALAS_OCR_BACKEND=cpu)"
if [ ! -f "$SAMPLE_IMG" ]; then
  fatal "ocr-sample-image" "missing sample screenshot: $SAMPLE_IMG"
fi
SAMPLE_SHA=$(shasum -a 256 "$SAMPLE_IMG" | awk '{print $1}')
note "OCR sample image: $SAMPLE_IMG (sha256=$SAMPLE_SHA) crop=$SAMPLE_CROP model=$SAMPLE_MODEL expected='$SAMPLE_EXPECTED'"

OCR_CPU_OUT="$GATE_DIR/ocr_cpu_azur_lane.out"
OCR_CPU_JSON="$GATE_DIR/ocr_cpu_azur_lane.json"
run_ocr_python cpu "$SAMPLE_MODEL" "$SAMPLE_IMG" "$SAMPLE_CROP" "$OCR_CPU_OUT"
ocr_rc=$?
grep '^GATE_OCR_JSON:' "$OCR_CPU_OUT" 2>/dev/null | tail -1 | sed 's/^GATE_OCR_JSON://' > "$OCR_CPU_JSON"
if [ "$ocr_rc" -eq 0 ] && jq -e . "$OCR_CPU_JSON" >/dev/null 2>&1; then
  cpu_texts=$(jq -c '[.reps[].text]' "$OCR_CPU_JSON")
  cpu_provider=$(jq -r '.providers[0] // empty' "$OCR_CPU_JSON")
  cpu_static=$(jq -r '.static_width' "$OCR_CPU_JSON")
  cpu_lat=$(jq -r '[.reps[].secs|tostring]|join(",")' "$OCR_CPU_JSON")
  if jq -e --arg expected "$SAMPLE_EXPECTED" \
       '(.reps|length == 3) and ([.reps[].text] | all(. == $expected))' \
       "$OCR_CPU_JSON" >/dev/null 2>&1 \
     && [ "$cpu_provider" = "CPUExecutionProvider" ]; then
    pass "ocr-cpu-contract" "3/3 reps == '$SAMPLE_EXPECTED' (texts=$cpu_texts); latencies=${cpu_lat}s (cold,warm,warm); provider=$cpu_provider static_width=$cpu_static; image sha256=$SAMPLE_SHA crop=$SAMPLE_CROP"
  else
    fail "ocr-cpu-contract" "unexpected output: texts=$cpu_texts (expected '$SAMPLE_EXPECTED'); providers=$(jq -c '.providers' "$OCR_CPU_JSON") static_width=$cpu_static; latencies=${cpu_lat}s"
  fi
else
  fail "ocr-cpu-contract" "OCR run failed (exit=$ocr_rc): $(tail -2 "$OCR_CPU_OUT.stderr" 2>/dev/null | tr '\n' ' ')"
fi

if [ -f "$SAMPLE_IMG_ZH" ]; then
  OCR_CPU_ZH_OUT="$GATE_DIR/ocr_cpu_cnocr.out"
  OCR_CPU_ZH_JSON="$GATE_DIR/ocr_cpu_cnocr.json"
  run_ocr_python cpu cnocr "$SAMPLE_IMG_ZH" "$SAMPLE_CROP_ZH" "$OCR_CPU_ZH_OUT"
  zh_rc=$?
  grep '^GATE_OCR_JSON:' "$OCR_CPU_ZH_OUT" 2>/dev/null | tail -1 | sed 's/^GATE_OCR_JSON://' > "$OCR_CPU_ZH_JSON"
  if [ "$zh_rc" -eq 0 ] && jq -e . "$OCR_CPU_ZH_JSON" >/dev/null 2>&1; then
    zh_texts=$(jq -c '[.reps[].text]' "$OCR_CPU_ZH_JSON")
    zh_lat=$(jq -r '[.reps[].secs|tostring]|join(",")' "$OCR_CPU_ZH_JSON")
    if jq -e --arg expected "$SAMPLE_EXPECTED_ZH" \
         '(.reps|length == 3) and ([.reps[].text] | all(. == $expected))' \
         "$OCR_CPU_ZH_JSON" >/dev/null 2>&1; then
      pass "ocr-cpu-contract-zh" "3/3 reps == '$SAMPLE_EXPECTED_ZH' (texts=$zh_texts) with cnocr model; latencies=${zh_lat}s; image $(basename "$SAMPLE_IMG_ZH") crop=$SAMPLE_CROP_ZH"
    else
      fail "ocr-cpu-contract-zh" "unexpected output: texts=$zh_texts (expected '$SAMPLE_EXPECTED_ZH')"
    fi
  else
    fail "ocr-cpu-contract-zh" "OCR run failed (exit=$zh_rc): $(tail -2 "$OCR_CPU_ZH_OUT.stderr" 2>/dev/null | tr '\n' ' ')"
  fi
else
  note "Chinese sample screenshot missing ($SAMPLE_IMG_ZH); ocr-cpu-contract-zh skipped"
fi

# ===========================================================================
# h. ANE (CoreML) backend on the same image + parity
# ===========================================================================
section "h. ANE (CoreML) backend parity (ALAS_OCR_BACKEND=ane)"
OCR_ANE_OUT="$GATE_DIR/ocr_ane_azur_lane.out"
OCR_ANE_JSON="$GATE_DIR/ocr_ane_azur_lane.json"
run_ocr_python ane "$SAMPLE_MODEL" "$SAMPLE_IMG" "$SAMPLE_CROP" "$OCR_ANE_OUT"
ane_rc=$?
grep '^GATE_OCR_JSON:' "$OCR_ANE_OUT" 2>/dev/null | tail -1 | sed 's/^GATE_OCR_JSON://' > "$OCR_ANE_JSON"
if [ "$ane_rc" -eq 0 ] && jq -e . "$OCR_ANE_JSON" >/dev/null 2>&1; then
  ane_provider=$(jq -r '.providers[0] // empty' "$OCR_ANE_JSON")
  ane_static=$(jq -r '.static_width // empty' "$OCR_ANE_JSON")
  ane_texts=$(jq -c '[.reps[].text]' "$OCR_ANE_JSON")
  ane_lat=$(jq -r '[.reps[].secs|tostring]|join(",")' "$OCR_ANE_JSON")
  if [ "$ane_provider" = "CoreMLExecutionProvider" ] && [ "$ane_static" = "640" ]; then
    pass "ocr-ane-runs" "providers=$(jq -c '.providers' "$OCR_ANE_JSON") static_width=640; texts=$ane_texts; latencies=${ane_lat}s (cold,warm,warm)"
  else
    fail "ocr-ane-runs" "ANE session not active: providers=$(jq -c '.providers' "$OCR_ANE_JSON") static_width=${ane_static:-null}; texts=$ane_texts (no fake pass)"
  fi

  if [ -s "$OCR_CPU_JSON" ] && jq -e . "$OCR_CPU_JSON" >/dev/null 2>&1; then
    "$PY" - "$OCR_CPU_JSON" "$OCR_ANE_JSON" <<'PYEOF' > "$GATE_DIR/ocr_parity.out" 2>&1
import difflib
import json
import sys

cpu = json.load(open(sys.argv[1], encoding="utf-8"))
ane = json.load(open(sys.argv[2], encoding="utf-8"))
cpu_texts = [r["text"] for r in cpu["reps"]]
ane_texts = [r["text"] for r in ane["reps"]]
exact = cpu_texts == ane_texts
ratios = []
for a, b in zip(cpu_texts, ane_texts):
    if not a and not b:
        ratios.append(1.0)
    else:
        ratios.append(round(difflib.SequenceMatcher(a=a, b=b).ratio(), 4))
print("GATE_PARITY_JSON:" + json.dumps({
    "exact": exact,
    "min_similarity": min(ratios) if ratios else 0.0,
    "ratios": ratios,
    "cpu": cpu_texts,
    "ane": ane_texts,
}, ensure_ascii=False))
PYEOF
    grep '^GATE_PARITY_JSON:' "$GATE_DIR/ocr_parity.out" | tail -1 | sed 's/^GATE_PARITY_JSON://' > "$GATE_DIR/ocr_parity.json"
    if [ -s "$GATE_DIR/ocr_parity.json" ] && jq -e . "$GATE_DIR/ocr_parity.json" >/dev/null 2>&1; then
      parity_exact=$(jq -r '.exact' "$GATE_DIR/ocr_parity.json")
      parity_ratio=$(jq -r '.min_similarity' "$GATE_DIR/ocr_parity.json")
      if [ "$parity_exact" = "true" ] || awk -v r="$parity_ratio" 'BEGIN { exit !(r >= 0.99) }'; then
        pass "ocr-ane-parity" "cpu=$cpu_texts vs ane=$ane_texts; exact_equality=$parity_exact; min_similarity=$parity_ratio"
      else
        fail "ocr-ane-parity" "cpu=$cpu_texts vs ane=$ane_texts; exact_equality=$parity_exact; min_similarity=$parity_ratio"
      fi
    else
      fail "ocr-ane-parity" "could not compute parity: $(tail -1 "$GATE_DIR/ocr_parity.out" 2>/dev/null)"
    fi
  else
    fail "ocr-ane-parity" "no valid CPU baseline JSON at $OCR_CPU_JSON"
  fi
else
  ane_err=$(tail -3 "$OCR_ANE_OUT.stderr" 2>/dev/null | tr '\n' ' ')
  fail "ocr-ane-runs" "ANE backend failed (exit=$ane_rc): ${ane_err:-no stderr}"
  fail "ocr-ane-parity" "ANE did not run; parity NOT claimed (honest FAIL, see logs/ocr_ane_azur_lane.out.stderr)"
fi

# ===========================================================================
# i. Teardown + summary (finalize performs stop_bridge + lsof after checks)
# ===========================================================================
section "i. teardown and summary"
finalize 0
