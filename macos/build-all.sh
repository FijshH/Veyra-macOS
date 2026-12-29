#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_PKG="$ROOT_DIR/macos/VeyraMac"
DIST_DIR="$ROOT_DIR/dist"
APP_BUNDLE="$DIST_DIR/Veyra.app"
VEYRA_VERSION="${VEYRA_VERSION:-2.2.7}"
CODESIGN_IDENTITY="${CODESIGN_IDENTITY:--}"

echo "==> 0. Checking Xcode & Swift toolchain..."
DEV_DIR="$(xcode-select -p 2>/dev/null || true)"
if [[ "$DEV_DIR" != *".app/Contents/Developer"* ]]; then
  echo "ERROR: Full Xcode is required to compile SwiftUI macros (SwiftUIMacros.StateMacro)." >&2
  echo "       Currently selected: ${DEV_DIR:-none}" >&2
  echo "       Install Xcode from the App Store, then run:" >&2
  echo "         sudo xcode-select --switch /Applications/Xcode.app/Contents/Developer" >&2
  echo "         sudo xcodebuild -runFirstLaunch" >&2
  exit 1
fi
SWIFT_VER="$(swift --version 2>/dev/null | sed -nE 's/.*Swift version ([0-9]+\.[0-9]+).*/\1/p' | head -n1)"
if [ -n "$SWIFT_VER" ]; then
  SWIFT_MAJOR="${SWIFT_VER%%.*}"
  SWIFT_MINOR="${SWIFT_VER#*.}"
  if [ "$SWIFT_MAJOR" -lt 6 ] || { [ "$SWIFT_MAJOR" -eq 6 ] && [ "$SWIFT_MINOR" -lt 2 ]; }; then
    echo "ERROR: Swift 6.2 or later is required (found Swift $SWIFT_VER). Update Xcode and macOS." >&2
    exit 1
  fi
fi
echo "    Using Swift ${SWIFT_VER:-unknown} ($DEV_DIR)"

echo "==> 1. Running Swift unit & Metal GPU tests..."
(cd "$APP_PKG" && swift test)

echo "==> 2. Building VeyraMac (Release, arm64, macOS 27 SDK)..."
(cd "$APP_PKG" && swift build -c release --arch arm64)

BIN_PATH="$(cd "$APP_PKG" && swift build -c release --arch arm64 --show-bin-path)/VeyraMac"

echo "==> 3. Preparing Metal shaders..."
mkdir -p "$DIST_DIR/tmp_metal"
HAS_METALLIB=0
if xcrun -sdk macosx metal -O2 -std=metal3.2 \
  -c "$APP_PKG/Sources/VeyraMac/Shaders/VeyraShaders.metal" \
  -o "$DIST_DIR/tmp_metal/VeyraShaders.air" 2>/dev/null; then
  xcrun -sdk macosx metallib \
    "$DIST_DIR/tmp_metal/VeyraShaders.air" \
    -o "$DIST_DIR/tmp_metal/default.metallib"
  HAS_METALLIB=1
else
  echo "    (Offline MetalToolchain not installed; bundling VeyraShaders.metal for runtime Metal compilation)"
fi

echo "==> 4. Packaging $APP_BUNDLE ..."
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"
cp "$BIN_PATH" "$APP_BUNDLE/Contents/MacOS/VeyraMac"
if [ "$HAS_METALLIB" -eq 1 ]; then
  cp "$DIST_DIR/tmp_metal/default.metallib" "$APP_BUNDLE/Contents/Resources/default.metallib"
fi
cp "$APP_PKG/Sources/VeyraMac/Shaders/VeyraShaders.metal" "$APP_BUNDLE/Contents/Resources/VeyraShaders.metal"
SWIFT_BUNDLE="$(dirname "$BIN_PATH")/VeyraMac_VeyraMac.bundle"
if [ -d "$SWIFT_BUNDLE" ]; then
  cp -R "$SWIFT_BUNDLE" "$APP_BUNDLE/Contents/Resources/"
fi
rm -rf "$DIST_DIR/tmp_metal"

# Generate native macOS AppIcon.icns from Veyra's official icon with Apple HIG Dock inset
ICON_SRC="$ROOT_DIR/assets/veyra-app-icon.png"
if [ -f "$ICON_SRC" ]; then
  echo "    Generating AppIcon.icns from assets/veyra-app-icon.png..."
  ICONSET_DIR="$DIST_DIR/AppIcon.iconset"
  rm -rf "$ICONSET_DIR"
  mkdir -p "$ICONSET_DIR"
  if python3 -c "import PIL" 2>/dev/null; then
    python3 - "$ICON_SRC" "$ICONSET_DIR" << 'PY'
import sys, os
from PIL import Image

src_path, out_dir = sys.argv[1], sys.argv[2]
im = Image.open(src_path).convert("RGBA")

# Place squircle with standard macOS HIG ~9.5% margin on a 1024x1024 transparent canvas
canvas = Image.new("RGBA", (1024, 1024), (0, 0, 0, 0))
inner = 832
resized = im.resize((inner, inner), Image.Resampling.LANCZOS)
offset = (1024 - inner) // 2
canvas.paste(resized, (offset, offset), resized)

sizes = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024),
]
for name, px in sizes:
    canvas.resize((px, px), Image.Resampling.LANCZOS).save(os.path.join(out_dir, name))
PY
  else
    # Fallback using built-in macOS sips when Python Pillow is unavailable
    for spec in "icon_16x16.png:16" "icon_16x16@2x.png:32" "icon_32x32.png:32" "icon_32x32@2x.png:64" \
                "icon_128x128.png:128" "icon_128x128@2x.png:256" "icon_256x256.png:256" "icon_256x256@2x.png:512" \
                "icon_512x512.png:512" "icon_512x512@2x.png:1024"; do
      name="${spec%%:*}"; px="${spec##*:}"
      sips -z "$px" "$px" "$ICON_SRC" --out "$ICONSET_DIR/$name" >/dev/null
    done
  fi
  iconutil -c icns "$ICONSET_DIR" -o "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
  cp "$ICON_SRC" "$APP_BUNDLE/Contents/Resources/veyra-app-icon.png"
  rm -rf "$ICONSET_DIR"
fi

cat << EOF > "$APP_BUNDLE/Contents/Info.plist"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>en</string>
	<key>CFBundleDisplayName</key>
	<string>Veyra</string>
	<key>CFBundleExecutable</key>
	<string>VeyraMac</string>
	<key>CFBundleIconFile</key>
	<string>AppIcon</string>
	<key>CFBundleIdentifier</key>
	<string>io.github.fijshh.veyra-macos</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>Veyra</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>${VEYRA_VERSION}</string>
	<key>CFBundleVersion</key>
	<string>${VEYRA_VERSION}</string>
	<key>LSMinimumSystemVersion</key>
	<string>15.0</string>
	<key>NSHighResolutionCapable</key>
	<true/>
	<key>NSSupportsAutomaticGraphicsSwitching</key>
	<false/>
	<key>NSCameraUsageDescription</key>
	<string>Veyra captures real-time HDMI video from your USB capture card (e.g. UGREEN, Elgato, AVerMedia for Xbox / PS5 / Switch).</string>
	<key>NSMicrophoneUsageDescription</key>
	<string>Veyra monitors game audio from your USB capture card with low latency.</string>
</dict>
</plist>
EOF

if [ "$CODESIGN_IDENTITY" = "-" ]; then
  codesign --force --deep --sign - "$APP_BUNDLE"
else
  echo "    Signing with identity: $CODESIGN_IDENTITY"
  codesign --force --deep --options runtime --timestamp --sign "$CODESIGN_IDENTITY" "$APP_BUNDLE"
fi
echo "✅ Built native macOS app: $APP_BUNDLE (v${VEYRA_VERSION})"

if [ -d "/Applications/OBS.app" ]; then
  echo "==> 5. Building & installing OBS Studio 33.x macOS plugin..."
  bash "$ROOT_DIR/macos/obs-plugin/build-obs-plugin.sh"
fi
