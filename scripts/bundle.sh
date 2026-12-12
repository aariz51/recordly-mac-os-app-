#!/bin/bash
# Assemble Reclip.app from the SwiftPM build output and code-sign it.
# Usage: scripts/bundle.sh [debug|release]
set -euo pipefail

CONFIG="${1:-release}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/build/Reclip.app"
BIN_NAME="Reclip"

# SwiftPM takes an exclusive lock on the build directory, so a second build against the
# default `.build` blocks — silently, and for as long as the first one holds it. Set
# SCRATCH_PATH to build somewhere of your own when something else may be building.
SCRATCH_ARGS=()
[ -n "${SCRATCH_PATH:-}" ] && SCRATCH_ARGS=(--scratch-path "$SCRATCH_PATH")

echo "==> swift build ($CONFIG)"
cd "$ROOT"
swift build -c "$CONFIG" "${SCRATCH_ARGS[@]}"

BIN="$(swift build -c "$CONFIG" "${SCRATCH_ARGS[@]}" --show-bin-path)/$BIN_NAME"
[ -f "$BIN" ] || { echo "binary not found at $BIN"; exit 1; }

echo "==> assembling app bundle"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/$BIN_NAME"
cp "$ROOT/packaging/Info.plist" "$APP/Contents/Info.plist"
if [ -f "$ROOT/packaging/AppIcon.icns" ]; then
  cp "$ROOT/packaging/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
fi

# Localizations. `Localization.loadTable` reads `<code>.lproj/Localizable.strings` out of
# Bundle.main, so the .lproj directories have to land in Contents/Resources unflattened.
# Missing tables degrade to English rather than failing, so an empty Resources/ is not fatal
# — but it would silently ship an English-only build, hence the count.
if [ -d "$ROOT/Resources" ]; then
  LPROJ_COUNT=0
  for lproj in "$ROOT"/Resources/*.lproj; do
    [ -d "$lproj" ] || continue
    cp -R "$lproj" "$APP/Contents/Resources/"
    LPROJ_COUNT=$((LPROJ_COUNT + 1))
  done
  echo "==> bundled $LPROJ_COUNT localization(s)"
fi

# Sign: use Developer ID if requested via IDENTITY env, else ad-hoc for local testing.
IDENTITY="${IDENTITY:--}"
KEYCHAIN_ARGS=""
[ -n "${SIGN_KEYCHAIN:-}" ] && KEYCHAIN_ARGS="--keychain $SIGN_KEYCHAIN"

echo "==> codesign (identity: $IDENTITY)"
codesign --force --deep --options runtime \
  --entitlements "$ROOT/packaging/Reclip.entitlements" \
  --sign "$IDENTITY" $KEYCHAIN_ARGS "$APP"

echo "==> done: $APP"
codesign -dv "$APP" 2>&1 | grep -E "Identifier|Authority|flags" || true
