#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DIST_DIR="$ROOT_DIR/dist"
VEYRA_VERSION="${VEYRA_VERSION:-2.2.8}"
APP_BUNDLE="$DIST_DIR/Veyra.app"
DMG_NAME="Veyra-${VEYRA_VERSION}-macOS-arm64.dmg"
DMG_PATH="$DIST_DIR/$DMG_NAME"
STAGING_DIR="$DIST_DIR/dmg-staging"
CHECKSUMS="$DIST_DIR/SHA256SUMS.txt"
CODESIGN_IDENTITY="${CODESIGN_IDENTITY:-}"

if [ ! -d "$APP_BUNDLE" ]; then
  echo "ERROR: $APP_BUNDLE not found. Run ./macos/build-all.sh first." >&2
  exit 1
fi

echo "==> Packaging $DMG_PATH ..."
rm -rf "$STAGING_DIR" "$DMG_PATH"
mkdir -p "$STAGING_DIR"
cp -R "$APP_BUNDLE" "$STAGING_DIR/Veyra.app"
ln -s /Applications "$STAGING_DIR/Applications"

hdiutil create \
  -volname "Veyra ${VEYRA_VERSION}" \
  -srcfolder "$STAGING_DIR" \
  -ov \
  -format UDZO \
  "$DMG_PATH"

rm -rf "$STAGING_DIR"

if [ -n "$CODESIGN_IDENTITY" ] && [ "$CODESIGN_IDENTITY" != "-" ]; then
  echo "    Signing DMG with identity: $CODESIGN_IDENTITY"
  codesign --force --timestamp --sign "$CODESIGN_IDENTITY" "$DMG_PATH"
fi

# Generate SHA-256 checksums for release verification (matching upstream Likely7/Veyra-NRVideo)
(
  cd "$DIST_DIR"
  rm -f "$CHECKSUMS"
  shasum -a 256 "$DMG_NAME" > SHA256SUMS.txt
)

echo "✅ Created DMG: $DMG_PATH"
cat "$CHECKSUMS"
