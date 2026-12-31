#!/usr/bin/env bash
# Build, sign and (optionally) install Alas / AlasDev on macOS.
#
# Usage: scripts/build_install_mac.sh [--dev|--release] [--no-install] [--identity <name>] [--adhoc]
#
#   --dev            Build the AlasDev scheme (Debug, moe.taiho.alas.dev) [default]
#   --release        Build the Alas scheme (Release, moe.taiho.alas)
#   --no-install     Stop after signing and verification (do not copy to /Applications)
#   --identity NAME  Codesigning identity (default: auto-detect local
#                    "Apple Development" identity via security find-identity;
#                    the SIGN_IDENTITY environment variable is also honored)
#   --adhoc          Ad-hoc sign (identity "-") without a keychain certificate;
#                    used by the tag-driven release workflow on CI runners
#
# Safety: never touches /Applications/AzurLaneAutoScript.app (the live legacy
# app) and refuses to overwrite an installed bundle with a different bundle ID.
set -euo pipefail

export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

MODE="dev"
INSTALL=1
IDENTITY="${SIGN_IDENTITY:-}"
ADHOC=0

usage() {
  cat <<'EOF'
Usage: scripts/build_install_mac.sh [--dev|--release] [--no-install] [--identity <name>] [--adhoc]

  --dev            Build AlasDev (Debug, moe.taiho.alas.dev) [default]
  --release        Build Alas (Release, moe.taiho.alas)
  --no-install     Sign and verify only; do not install into /Applications
  --identity NAME  Signing identity (or set SIGN_IDENTITY). Default: auto-detected
                   local "Apple Development" identity.
  --adhoc          Ad-hoc sign (identity "-") with no keychain certificate;
                   for CI release builds
  -h, --help       Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dev)
      MODE="dev"
      shift
      ;;
    --release)
      MODE="release"
      shift
      ;;
    --no-install)
      INSTALL=0
      shift
      ;;
    --identity)
      if [[ $# -lt 2 ]]; then
        echo "error: --identity requires a value" >&2
        exit 2
      fi
      IDENTITY="$2"
      shift 2
      ;;
    --identity=*)
      IDENTITY="${1#*=}"
      shift
      ;;
    --adhoc)
      ADHOC=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "error: unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if [[ "$ADHOC" -eq 1 && -n "$IDENTITY" ]]; then
  echo "error: --adhoc cannot be combined with --identity / SIGN_IDENTITY" >&2
  exit 2
fi

if [[ "$MODE" == "dev" ]]; then
  SCHEME="AlasDev"
  CONFIGURATION="Debug"
  APP_NAME="AlasDev.app"
  EXPECTED_BUNDLE_ID="moe.taiho.alas.dev"
else
  SCHEME="Alas"
  CONFIGURATION="Release"
  APP_NAME="Alas.app"
  EXPECTED_BUNDLE_ID="moe.taiho.alas"
fi
TARGET="/Applications/$APP_NAME"

if [[ "$TARGET" == *"AzurLaneAutoScript.app"* ]]; then
  echo "error: refusing to touch $TARGET" >&2
  exit 1
fi

# Keep build products inside the repo (gitignored build/).
DERIVED_DATA="$REPO_ROOT/build/xcode-derived"

if ! command -v xcodegen >/dev/null 2>&1; then
  echo "error: xcodegen not found in PATH (brew install xcodegen)" >&2
  exit 1
fi
if ! command -v xcodebuild >/dev/null 2>&1; then
  echo "error: xcodebuild not found; install Xcode and select it with xcode-select" >&2
  exit 1
fi

echo "==> [1/5] Generating project (xcodegen)"
(cd "$REPO_ROOT" && xcodegen generate)

echo "==> [2/5] Building $SCHEME ($CONFIGURATION), unsigned"
xcodebuild \
  -project "$REPO_ROOT/Alas.xcodeproj" \
  -scheme "$SCHEME" \
  -configuration "$CONFIGURATION" \
  -destination "platform=macOS" \
  -derivedDataPath "$DERIVED_DATA" \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  build

APP="$DERIVED_DATA/Build/Products/$CONFIGURATION/$APP_NAME"
if [[ ! -d "$APP" ]]; then
  echo "error: built app not found at $APP" >&2
  exit 1
fi
for required in \
  "Contents/Resources/alas_bridge/__main__.py" \
  "Contents/Resources/patches/manifest.json" \
  "Contents/Resources/python-env/pyproject.toml" \
  "Contents/Resources/python-env/uv.lock" \
  "Contents/Resources/mcp/mcp_server.py"; do
  if [[ ! -f "$APP/$required" ]]; then
    echo "error: built bundle is missing $required" >&2
    exit 1
  fi
done

DSYM_SRC="$DERIVED_DATA/Build/Products/$CONFIGURATION/$APP_NAME.dSYM"
VERSION="$(plutil -extract CFBundleShortVersionString raw "$APP/Contents/Info.plist" 2>/dev/null || echo unknown)"
DSYM_DIR="$REPO_ROOT/build/dSYM/${APP_NAME%.app}-$VERSION"
if [[ -d "$DSYM_SRC" ]]; then
  mkdir -p "$DSYM_DIR"
  rm -rf "$DSYM_DIR/$APP_NAME.dSYM"
  cp -R "$DSYM_SRC" "$DSYM_DIR/"
  echo "    dSYM: $DSYM_DIR/$APP_NAME.dSYM"
elif [[ "$CONFIGURATION" == "Release" ]]; then
  echo "error: Release build did not produce $DSYM_SRC" >&2
  exit 1
fi

echo "==> [3/5] Signing"
if [[ "$ADHOC" -eq 1 ]]; then
  IDENTITY="-"
else
  if [[ -z "$IDENTITY" ]]; then
    IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null \
      | sed -n 's/^[[:space:]]*[0-9][0-9]*) [0-9A-Fa-f]\{40\} "\(Apple Development:.*\)"$/\1/p' \
      | head -n 1 || true)"
  fi
  if [[ -z "$IDENTITY" ]]; then
    echo "error: no Apple Development codesigning identity found." >&2
    echo "       Install a development certificate in the login keychain, or pass --identity <name> / SIGN_IDENTITY." >&2
    echo "       For a certificate-free ad-hoc build pass --adhoc." >&2
    exit 1
  fi
fi
echo "    identity: $IDENTITY"

ENTITLEMENTS="$REPO_ROOT/Support/Alas.entitlements"
if [[ ! -f "$ENTITLEMENTS" ]]; then
  echo "error: entitlements file missing at $ENTITLEMENTS" >&2
  exit 1
fi

codesign --force --deep --sign "$IDENTITY" --entitlements "$ENTITLEMENTS" --timestamp=none "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"

echo "==> [4/5] codesign summary"
codesign -dv --verbose=2 "$APP" 2>&1 | sed -n '1,24p'
codesign -d --entitlements :- "$APP" 2>/dev/null | sed -n '1,40p' || true

if [[ "$INSTALL" -eq 0 ]]; then
  echo "==> [5/5] Skipping install (--no-install)"
  echo "Built and signed: $APP"
  exit 0
fi

echo "==> [5/5] Installing to $TARGET"
if [[ ! -w "/Applications" ]]; then
  echo "error: /Applications is not writable by $(whoami)" >&2
  exit 1
fi
if [[ -e "$TARGET" ]]; then
  EXISTING_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$TARGET/Contents/Info.plist" 2>/dev/null || true)"
  if [[ -n "$EXISTING_ID" && "$EXISTING_ID" != "$EXPECTED_BUNDLE_ID" ]]; then
    echo "error: refusing to overwrite $TARGET (existing bundle id '$EXISTING_ID' != '$EXPECTED_BUNDLE_ID')" >&2
    exit 1
  fi
  if [[ -n "$EXISTING_ID" ]]; then
    echo "    replacing existing $TARGET (bundle id $EXISTING_ID)"
    rm -rf "$TARGET"
  fi
fi

ditto "$APP" "$TARGET"
codesign --verify --deep --strict --verbose=2 "$TARGET"

echo "==> Done"
echo "    app:        $APP"
echo "    installed:  $TARGET"
echo "    bundle id:  $EXPECTED_BUNDLE_ID"
echo "    identity:   $IDENTITY"
