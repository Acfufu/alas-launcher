#!/usr/bin/env bash
# verify_patches.sh — prove that patches/manifest.json applies cleanly on top of
# upstream AzurLaneAutoScript and that the patched runtime imports.
#
# Usage:
#   scripts/verify_patches.sh [target-dir]
#
#   target-dir  optional path to a CLEAN checkout of upstream master. When
#               omitted, a fresh temp clone is made from $UPSTREAM_REPO_URL
#               (default https://github.com/LmeSzinc/AzurLaneAutoScript.git)
#               at $UPSTREAM_REF (default master).
#
# Environment:
#   ALAS_PYTHON        Python interpreter (or command with args) to use.
#   UPSTREAM_REPO_URL  Override upstream clone URL for the no-arg mode.
#   UPSTREAM_REF       Override upstream ref for the no-arg mode.
#
# Interpreter resolution order:
#   $ALAS_PYTHON -> python-env/.venv/bin/python
#                -> uv run --project python-env --frozen python (if uv.lock)
#                -> fail
#
# Exits non-zero on the first failing step and names the step/patch/asset.
set -euo pipefail

usage() {
  echo "usage: scripts/verify_patches.sh [target-dir]" >&2
}

die() {
  echo "ERROR: $*" >&2
  exit 1
}

if [ "$#" -gt 1 ]; then
  usage
  exit 2
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd -P)"
PATCH_DIR="$ROOT/patches"
MANIFEST="$PATCH_DIR/manifest.json"
OVERLAY="$PATCH_DIR/assets_overlay"

[ -f "$MANIFEST" ] || die "[manifest] not found: $MANIFEST"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/alas-verify-work.XXXXXX")"
CLONE_TMP=""
cleanup() {
  rm -rf "$WORK"
  if [ -n "${CLONE_TMP:-}" ]; then
    rm -rf "$CLONE_TMP"
  fi
}
trap cleanup EXIT

# ---------------------------------------------------------------------------
# 1. Resolve Python interpreter
# ---------------------------------------------------------------------------
if [ -n "${ALAS_PYTHON:-}" ]; then
  if [ -x "$ALAS_PYTHON" ] && [ ! -d "$ALAS_PYTHON" ]; then
    PY_CMD=("$ALAS_PYTHON")
  else
    # Allow a command with arguments, e.g. "uv run --project python-env python".
    read -r -a PY_CMD <<< "$ALAS_PYTHON" || true
    [ "${#PY_CMD[@]}" -gt 0 ] || die "[interpreter] ALAS_PYTHON is empty or invalid: ${ALAS_PYTHON}"
    if ! command -v "${PY_CMD[0]}" >/dev/null 2>&1 && [ ! -x "${PY_CMD[0]}" ]; then
      die "[interpreter] ALAS_PYTHON is not executable: $ALAS_PYTHON"
    fi
  fi
elif [ -x "$ROOT/python-env/.venv/bin/python" ]; then
  PY_CMD=("$ROOT/python-env/.venv/bin/python")
elif [ -f "$ROOT/python-env/uv.lock" ]; then
  if ! command -v uv >/dev/null 2>&1; then
    die "[interpreter] python-env/.venv/bin/python missing and 'uv' not found in PATH; install uv, create python-env/.venv, or set ALAS_PYTHON"
  fi
  PY_CMD=(uv run --project "$ROOT/python-env" --frozen python)
else
  die "[interpreter] no Python interpreter available: set ALAS_PYTHON, create python-env/.venv, or add python-env/uv.lock (with uv installed)"
fi

if ! "${PY_CMD[@]}" -c 'import sys; sys.exit(0 if sys.version_info[0] >= 3 else 1)' >"$WORK/pycheck.log" 2>&1; then
  echo "ERROR [interpreter] failed to run: ${PY_CMD[*]}" >&2
  sed 's/^/  /' "$WORK/pycheck.log" >&2 || true
  exit 1
fi

# ---------------------------------------------------------------------------
# 2. Parse and validate patches/manifest.json
# ---------------------------------------------------------------------------
if ! "${PY_CMD[@]}" - "$MANIFEST" >"$WORK/manifest.tsv" 2>"$WORK/manifest.err" <<'PY'
import json
import sys

path = sys.argv[1]
try:
    with open(path, 'r', encoding='utf-8') as f:
        m = json.load(f)
except Exception as exc:  # noqa: BLE001
    print('cannot parse %s: %s' % (path, exc), file=sys.stderr)
    sys.exit(1)


def die(msg):
    print('invalid manifest: %s' % msg, file=sys.stderr)
    sys.exit(1)


if not isinstance(m, dict):
    die('top level must be a JSON object')
if m.get('format_version') != 1:
    die('format_version must be 1 (got %r)' % (m.get('format_version'),))
base = m.get('upstream_base')
if not isinstance(base, str) or len(base) != 40 or any(c not in '0123456789abcdefABCDEF' for c in base):
    die('upstream_base must be a 40-character hex commit SHA')
patches = m.get('patches')
if not isinstance(patches, list) or not patches:
    die('patches must be a non-empty array')

allowed_status = ('permanent-runtime', 'hotfix-pending-upstream')
seen_ids = set()
seen_files = set()
lines = ['META\tupstream_base\t%s' % base.lower()]
for i, p in enumerate(patches):
    if not isinstance(p, dict):
        die('patches[%d] must be an object' % i)
    for key in ('id', 'file', 'summary', 'source_commit', 'upstream_status', 'assets_overlay'):
        if key not in p:
            die('patches[%d] missing required field %r' % (i, key))
    pid = p['id']
    pfile = p['file']
    if not isinstance(pid, str) or not pid:
        die('patches[%d].id must be a non-empty string' % i)
    if not isinstance(pfile, str) or not pfile or not pfile.endswith('.patch') or '/' in pfile or pfile.startswith('.'):
        die('patches[%d].file must be a bare *.patch filename (got %r)' % (i, pfile))
    if pid in seen_ids:
        die('duplicate patch id %r' % pid)
    if pfile in seen_files:
        die('duplicate patch file %r' % pfile)
    seen_ids.add(pid)
    seen_files.add(pfile)
    if not isinstance(p['summary'], str) or not p['summary'].strip():
        die('patches[%d].summary must be a non-empty string' % i)
    sc = p['source_commit']
    if isinstance(sc, str):
        sc = [sc]
    if not isinstance(sc, list) or not sc or not all(isinstance(x, str) and x for x in sc):
        die('patches[%d].source_commit must be a non-empty string or list of strings' % i)
    if p['upstream_status'] not in allowed_status:
        die('patches[%d].upstream_status must be one of %s (got %r)' % (i, ', '.join(allowed_status), p['upstream_status']))
    assets = p['assets_overlay']
    if not isinstance(assets, list) or not all(isinstance(a, str) and a for a in assets):
        die('patches[%d].assets_overlay must be an array of strings' % i)
    lines.append('PATCH\t%s\t%s' % (pid, pfile))
    for a in assets:
        if a.startswith('/') or '..' in a.split('/') or a.startswith('./'):
            die('patches[%d].assets_overlay entry must be upstream-relative (got %r)' % (i, a))
        lines.append('ASSET\t%s\t%s' % (pid, a))
sys.stdout.write('\n'.join(lines) + '\n')
PY
then
  echo "ERROR [manifest] failed to read/validate $MANIFEST" >&2
  sed 's/^/  /' "$WORK/manifest.err" >&2 || true
  exit 1
fi

PATCH_IDS=()
PATCH_FILES=()
ASSET_IDS=()
ASSET_PATHS=()
UPSTREAM_BASE=""
while IFS=$'\t' read -r kind a b; do
  case "$kind" in
    META)
      if [ "$a" = "upstream_base" ]; then UPSTREAM_BASE="$b"; fi
      ;;
    PATCH)
      PATCH_IDS+=("$a")
      PATCH_FILES+=("$b")
      ;;
    ASSET)
      ASSET_IDS+=("$a")
      ASSET_PATHS+=("$b")
      ;;
    '')
      ;;
    *)
      die "[manifest] unexpected record type: $kind"
      ;;
  esac
done < "$WORK/manifest.tsv"

[ "${#PATCH_FILES[@]}" -gt 0 ] || die "[manifest] no patches listed"

# ---------------------------------------------------------------------------
# 3. Prepare target: validated checkout or fresh temp clone
# ---------------------------------------------------------------------------
if [ "$#" -eq 1 ]; then
  [ -d "$1" ] || die "[target] not a directory: $1"
  TARGET="$(cd "$1" && pwd -P)"
  inside="$(git -C "$TARGET" rev-parse --is-inside-work-tree 2>/dev/null || true)"
  [ "$inside" = "true" ] || die "[target] not a git checkout: $TARGET"
  top="$(git -C "$TARGET" rev-parse --show-toplevel 2>/dev/null || true)"
  [ -n "$top" ] || die "[target] cannot resolve git top-level of $TARGET"
  top="$(cd "$top" && pwd -P)"
  [ "$top" = "$TARGET" ] || die "[target] must be the repository root (git top-level is $top)"

  if [ ! -f "$TARGET/alas.py" ] || [ ! -f "$TARGET/module/ocr/al_ocr.py" ]; then
    die "[target] does not look like an AzurLaneAutoScript checkout: $TARGET"
  fi

  branch="$(git -C "$TARGET" symbolic-ref --quiet --short HEAD 2>/dev/null || true)"
  if [ "$branch" != "master" ]; then
    die "[target] not an upstream master checkout (branch: ${branch:-detached HEAD}; expected master): $TARGET"
  fi

  origin_url="$(git -C "$TARGET" remote get-url origin 2>/dev/null || true)"
  if [ -z "$origin_url" ]; then
    die "[target] has no 'origin' remote; cannot verify it is an upstream checkout: $TARGET"
  fi
  case "$origin_url" in
    *AzurLaneAutoScript*) ;;
    *) die "[target] origin remote is not an AzurLaneAutoScript upstream checkout ($origin_url): $TARGET" ;;
  esac

  dirty="$(git -C "$TARGET" status --porcelain 2>&1 || true)"
  if [ -n "$dirty" ]; then
    echo "ERROR [target] checkout is dirty; clean it first: $TARGET" >&2
    printf '%s\n' "$dirty" | head -n 8 | sed 's/^/  /' >&2 || true
    exit 1
  fi

  target_head="$(git -C "$TARGET" rev-parse HEAD 2>/dev/null || echo unknown)"
  echo "[target] existing clean checkout: $TARGET @ $target_head (branch master)"
  if [ "$target_head" != "$UPSTREAM_BASE" ]; then
    echo "[target] note: HEAD differs from manifest upstream_base $UPSTREAM_BASE; applying with 3-way merge"
  fi
else
  UPSTREAM_REPO_URL="${UPSTREAM_REPO_URL:-https://github.com/LmeSzinc/AzurLaneAutoScript.git}"
  UPSTREAM_REF="${UPSTREAM_REF:-master}"
  CLONE_TMP="$(mktemp -d "${TMPDIR:-/tmp}/alas-verify-clone.XXXXXX")"
  TARGET="$CLONE_TMP/upstream"
  echo "[clone] fresh clone $UPSTREAM_REPO_URL @ $UPSTREAM_REF"
  CLONE_OK=0
  CLONE_ATTEMPT=1
  while [ "$CLONE_ATTEMPT" -le 3 ]; do
    rm -rf "$TARGET"
    if git clone --quiet --single-branch --branch "$UPSTREAM_REF" "$UPSTREAM_REPO_URL" "$TARGET" >"$WORK/clone.log" 2>&1; then
      CLONE_OK=1
      break
    fi
    if [ "$CLONE_ATTEMPT" -lt 3 ]; then
      echo "[clone] attempt $CLONE_ATTEMPT failed (transient TLS/network?); retrying" >&2
      sleep 2
    fi
    CLONE_ATTEMPT=$((CLONE_ATTEMPT + 1))
  done
  if [ "$CLONE_OK" -ne 1 ]; then
    echo "ERROR [clone] failed to clone $UPSTREAM_REPO_URL @ $UPSTREAM_REF after 3 attempts" >&2
    sed 's/^/  /' "$WORK/clone.log" >&2 || true
    exit 1
  fi
  clone_head="$(git -C "$TARGET" rev-parse HEAD 2>/dev/null || echo unknown)"
  echo "[clone] upstream HEAD: $clone_head (manifest upstream_base: $UPSTREAM_BASE)"
fi

# ---------------------------------------------------------------------------
# 4. Apply patches in manifest order with 3-way merge
# ---------------------------------------------------------------------------
: > "$WORK/pyfiles.raw"
n_patches="${#PATCH_FILES[@]}"
i=0
while [ "$i" -lt "$n_patches" ]; do
  pid="${PATCH_IDS[$i]}"
  pfile="${PATCH_FILES[$i]}"
  ppath="$PATCH_DIR/$pfile"
  if [ ! -f "$ppath" ]; then
    die "[apply] patch file for id $pid not found: $ppath"
  fi
  echo "[apply] $pfile (id $pid)"
  if ! git -C "$TARGET" apply --3way --whitespace=nowarn "$ppath" >"$WORK/apply.log" 2>&1; then
    echo "ERROR [apply] patch '$pfile' (id $pid) failed to apply" >&2
    sed 's/^/  /' "$WORK/apply.log" >&2 || true
    exit 1
  fi
  sed -n 's#^diff --git a/\([^ ]*\) b/.*#\1#p' "$ppath" > "$WORK/patch.files"
  while IFS= read -r touched; do
    case "$touched" in
      *.py) printf '%s\n' "$touched" >> "$WORK/pyfiles.raw" ;;
    esac
  done < "$WORK/patch.files"
  i=$((i + 1))
done
echo "[apply] all $n_patches patch(es) applied cleanly"

# ---------------------------------------------------------------------------
# 5. Copy overlay assets (PNG/templates not carried in patch text)
# ---------------------------------------------------------------------------
n_assets="${#ASSET_PATHS[@]}"
: > "$WORK/registered_assets.txt"
if [ -d "$OVERLAY" ]; then
  (cd "$OVERLAY" && find . -type f | sed 's#^\./##' | LC_ALL=C sort) > "$WORK/overlay_files.txt"
else
  : > "$WORK/overlay_files.txt"
fi
if [ "$n_assets" -gt 0 ]; then
  i=0
  while [ "$i" -lt "$n_assets" ]; do
    aid="${ASSET_IDS[$i]}"
    rel="${ASSET_PATHS[$i]}"
    src="$OVERLAY/$rel"
    if [ ! -f "$src" ]; then
      echo "ERROR [overlay] patch id $aid references missing overlay asset: $rel (expected at $src)" >&2
      exit 1
    fi
    mkdir -p "$(dirname "$TARGET/$rel")"
    cp "$src" "$TARGET/$rel"
    printf '%s\n' "$rel" >> "$WORK/registered_assets.txt"
    i=$((i + 1))
  done
fi
while IFS= read -r ofile; do
  [ -n "$ofile" ] || continue
  if ! grep -Fxq "$ofile" "$WORK/registered_assets.txt"; then
    echo "ERROR [overlay] overlay asset is not registered in patches/manifest.json: $ofile" >&2
    exit 1
  fi
done < "$WORK/overlay_files.txt"
echo "[overlay] copied $n_assets asset(s) from patches/assets_overlay"

# ---------------------------------------------------------------------------
# 6. Syntax-check patched Python files
# ---------------------------------------------------------------------------
LC_ALL=C sort -u "$WORK/pyfiles.raw" > "$WORK/pyfiles.txt"
n_py=0
while IFS= read -r pyfile; do
  [ -n "$pyfile" ] || continue
  if [ ! -f "$TARGET/$pyfile" ]; then
    echo "ERROR [syntax] patched Python file is missing after apply: $pyfile" >&2
    exit 1
  fi
  if ! PYTHONPYCACHEPREFIX="$WORK/pycache" \
      "${PY_CMD[@]}" -m py_compile "$TARGET/$pyfile" >"$WORK/compile.log" 2>&1; then
    echo "ERROR [syntax] py_compile failed for patched file: $pyfile" >&2
    sed 's/^/  /' "$WORK/compile.log" >&2 || true
    exit 1
  fi
  n_py=$((n_py + 1))
done < "$WORK/pyfiles.txt"
echo "[syntax] compiled $n_py patched Python file(s)"

# ---------------------------------------------------------------------------
# 7. Import smoke test (key entry modules, architecture §7.1)
# ---------------------------------------------------------------------------
SMOKE_MODULES=(alas module.config.config module.ocr.al_ocr module.device.device module.handler.login module.island.order)
if ! (cd "$TARGET" && PYTHONDONTWRITEBYTECODE=1 "${PY_CMD[@]}" -c '
import importlib, sys
for name in sys.argv[1:]:
    importlib.import_module(name)
' "${SMOKE_MODULES[@]}") >"$WORK/import.log" 2>&1; then
  echo "ERROR [import] import smoke failed: ${SMOKE_MODULES[*]}" >&2
  tail -n 40 "$WORK/import.log" | sed 's/^/  /' >&2 || true
  exit 1
fi
echo "[import] import smoke OK: ${SMOKE_MODULES[*]}"

echo "verify_patches: OK"
echo "  upstream_base: $UPSTREAM_BASE"
echo "  patches applied: $n_patches"
echo "  overlay assets copied: $n_assets"
echo "  python files compiled: $n_py"
exit 0
