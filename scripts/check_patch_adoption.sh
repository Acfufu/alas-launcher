#!/usr/bin/env bash
# check_patch_adoption.sh — reverse-check "hotfix-pending-upstream" patches
# against a PRISTINE upstream checkout to flag patches whose changes are
# already present upstream (DEP-3 "Applied-Upstream"). Advisory only: findings
# never fail the caller by themselves; a clean reverse check is strong
# evidence, but retiring a patch still needs manual verification and a
# manifest update.
#
# Usage:
#   scripts/check_patch_adoption.sh <pristine-upstream-checkout>
#
# Run BEFORE verify_patches.sh patches the checkout — an already-patched tree
# would report every patch ADOPTED trivially.
#
# Output, one line per pending-upstream patch:
#   ADOPTED\t<id>\t<file>   the patch's post-state is already present
#   PENDING\t<id>\t<file>   not (fully) present; may also mean context drift
# followed by a summary line. A markdown table is appended to
# $GITHUB_STEP_SUMMARY when that variable is set.
#
# The plain (non-3-way) reverse check is exact-match only: it never false-
# positives (clean reverse = post-state exists verbatim) but may miss an
# upstream merge that rewrote context around the same change (false negative,
# accepted).
#
# Environment:
#   ALAS_PYTHON  Python interpreter (or command with args); same resolution
#                order as verify_patches.sh.
#
# Exit codes: 0 = probe ran (findings are advisory); 1 = manifest/checkout
# error; 2 = usage.
set -euo pipefail

usage() {
  echo "usage: scripts/check_patch_adoption.sh <pristine-upstream-checkout>" >&2
}

die() {
  echo "ERROR: $*" >&2
  exit 1
}

if [ "$#" -ne 1 ]; then
  usage
  exit 2
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd -P)"
PATCH_DIR="$ROOT/patches"
MANIFEST="$PATCH_DIR/manifest.json"
TARGET="$1"

[ -f "$MANIFEST" ] || die "[manifest] not found: $MANIFEST"
[ -d "$TARGET" ] || die "[checkout] not a directory: $TARGET"
git -C "$TARGET" rev-parse --is-inside-work-tree >/dev/null 2>&1 \
  || die "[checkout] not a git work tree: $TARGET"
[ "$(git -C "$TARGET" rev-parse --show-toplevel)" = "$(cd "$TARGET" && pwd -P)" ] \
  || die "[checkout] pass a top-level checkout, not a subdirectory: $TARGET"
[ -f "$TARGET/alas.py" ] || die "[checkout] missing alas.py — is this an ALAS checkout? $TARGET"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/alas-adoption.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# --- resolve Python interpreter (same order as verify_patches.sh) ---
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

# --- list pending-upstream patches from the manifest ---
if ! "${PY_CMD[@]}" - "$MANIFEST" >"$WORK/pending.tsv" 2>"$WORK/pending.err" <<'PY'
import json
import sys

path = sys.argv[1]
try:
    with open(path, 'r', encoding='utf-8') as f:
        manifest = json.load(f)
except Exception as exc:  # noqa: BLE001
    print('cannot parse %s: %s' % (path, exc), file=sys.stderr)
    sys.exit(1)

patches = manifest.get('patches') or []
if not isinstance(patches, list) or not patches:
    print('manifest.json lists no patches', file=sys.stderr)
    sys.exit(1)

for entry in patches:
    if not isinstance(entry, dict):
        continue
    if entry.get('upstream_status') != 'hotfix-pending-upstream':
        continue
    patch_id = entry.get('id')
    patch_file = entry.get('file')
    if not patch_id or not patch_file:
        print('manifest entry missing id/file: %r' % (entry,), file=sys.stderr)
        sys.exit(1)
    print('%s\t%s' % (patch_id, patch_file))
PY
then
  sed 's/^/  /' "$WORK/pending.err" >&2 || true
  die "[manifest] could not list pending-upstream patches"
fi

total=0
adopted=0
summary_rows=""
while IFS=$'\t' read -r patch_id patch_file; do
  [ -n "$patch_id" ] || continue
  total=$((total + 1))
  patch_path="$PATCH_DIR/$patch_file"
  if [ ! -f "$patch_path" ]; then
    die "[manifest] patch file missing for id $patch_id: $patch_path"
  fi
  if git -C "$TARGET" apply --reverse --check --whitespace=nowarn "$patch_path" >"$WORK/probe-$patch_id.log" 2>&1; then
    printf 'ADOPTED\t%s\t%s\n' "$patch_id" "$patch_file"
    adopted=$((adopted + 1))
    summary_rows+="| \`$patch_id\` | \`$patch_file\` | already present |"$'\n'
  else
    printf 'PENDING\t%s\t%s\n' "$patch_id" "$patch_file"
    summary_rows+="| \`$patch_id\` | \`$patch_file\` | not present |"$'\n'
  fi
done < "$WORK/pending.tsv"

echo "[adoption] probed $total pending-upstream patch(es): $adopted already present in $(git -C "$TARGET" rev-parse --short HEAD), $((total - adopted)) not present"

if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  {
    echo "### Applied-Upstream probe (reverse \`git apply --check\`)"
    echo
    echo "Pristine upstream HEAD: \`$(git -C "$TARGET" rev-parse HEAD)\`"
    echo
    echo "| Patch | File | Result |"
    echo "| --- | --- | --- |"
    printf '%s' "$summary_rows"
    echo
    echo "ADOPTED = the patch's post-state is already in upstream master (retirement candidate — verify manually before removing from \`patches/\`)."
  } >> "$GITHUB_STEP_SUMMARY"
fi

exit 0
