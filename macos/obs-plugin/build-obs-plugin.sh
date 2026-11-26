#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
PLUGIN_SRC="$ROOT_DIR/macos/obs-plugin"
OBS_APP="${OBS_APP:-/Applications/OBS.app}"
LIBOBS_FRAMEWORK="$OBS_APP/Contents/Frameworks/libobs.framework/Versions/A/libobs"
OBS_HEADERS="$PLUGIN_SRC/deps/obs-headers/libobs"
OUT_BUNDLE="$ROOT_DIR/dist/veyra-filter.plugin"
USER_OBS_PLUGINS="$HOME/Library/Application Support/obs-studio/plugins"

if [ ! -f "$LIBOBS_FRAMEWORK" ]; then
  echo "ERROR: OBS.app libobs not found at $LIBOBS_FRAMEWORK" >&2
  exit 1
fi

if [ ! -d "$OBS_HEADERS" ]; then
  echo "Fetching OBS Studio 33.0.3 libobs headers..."
  mkdir -p "$PLUGIN_SRC/deps"
  git clone --depth 1 --filter=blob:none --sparse --branch 33.0.3 \
    https://github.com/obsproject/obs-studio.git "$PLUGIN_SRC/deps/obs-headers"
  (cd "$PLUGIN_SRC/deps/obs-headers" && git sparse-checkout set libobs)
fi

SIMDE_INCLUDE=""
if [ -d "/opt/homebrew/include/simde" ]; then
  SIMDE_INCLUDE="/opt/homebrew/include"
else
  if [ ! -d "$PLUGIN_SRC/deps/simde/simde" ]; then
    echo "Fetching header-only SIMDe for arm64 libobs headers..."
    mkdir -p "$PLUGIN_SRC/deps"
    git clone --depth 1 --filter=blob:none --sparse \
      https://github.com/simd-everywhere/simde.git "$PLUGIN_SRC/deps/simde"
    (cd "$PLUGIN_SRC/deps/simde" && git sparse-checkout set simde)
  fi
  SIMDE_INCLUDE="$PLUGIN_SRC/deps/simde"
fi

echo "==> Running Veyra .cube parser regression suite (14 cases)..."
clang -std=c11 -O2 -Wall -Wextra \
  "$ROOT_DIR/tests/obs-filter/cube-tests.c" -lm -o /tmp/veyra_cube_tests
/tmp/veyra_cube_tests /tmp/veyra_test.cube
rm -f /tmp/veyra_cube_tests /tmp/veyra_test.cube

echo "==> Building veyra-filter.plugin (arm64, macOS 27 SDK, OBS 33.x ABI)..."
rm -rf "$OUT_BUNDLE"
mkdir -p "$OUT_BUNDLE/Contents/MacOS" "$OUT_BUNDLE/Contents/Resources/locale"

clang -std=c11 -O2 -Wall -Wextra -arch arm64 -mmacosx-version-min=15.0 \
  -bundle \
  -I"$PLUGIN_SRC" \
  -I"$OBS_HEADERS" \
  -I"$SIMDE_INCLUDE" \
  -I"$ROOT_DIR/linux/obs" \
  "$PLUGIN_SRC/veyra-filter.c" \
  "$LIBOBS_FRAMEWORK" \
  -Wl,-rpath,@executable_path/../Frameworks \
  -Wl,-rpath,/Applications/OBS.app/Contents/Frameworks \
  -lm \
  -o "$OUT_BUNDLE/Contents/MacOS/veyra-filter"

# Rewrite libobs install name to @rpath so OBS Studio loads it cleanly
install_name_tool -change \
  "$LIBOBS_FRAMEWORK" \
  "@rpath/libobs.framework/Versions/A/libobs" \
  "$OUT_BUNDLE/Contents/MacOS/veyra-filter" 2>/dev/null || true

cp "$PLUGIN_SRC/Info.plist" "$OUT_BUNDLE/Contents/Info.plist"
cp "$PLUGIN_SRC/veyra.effect" "$OUT_BUNDLE/Contents/Resources/veyra.effect"
cp "$PLUGIN_SRC/locale/en-US.ini" "$OUT_BUNDLE/Contents/Resources/locale/en-US.ini"

codesign --force --deep --sign - "$OUT_BUNDLE"

echo "==> Installing to $USER_OBS_PLUGINS/veyra-filter.plugin ..."
mkdir -p "$USER_OBS_PLUGINS"
rm -rf "$USER_OBS_PLUGINS/veyra-filter.plugin"
cp -R "$OUT_BUNDLE" "$USER_OBS_PLUGINS/veyra-filter.plugin"

echo "✅ Built and installed: $USER_OBS_PLUGINS/veyra-filter.plugin"
otool -L "$OUT_BUNDLE/Contents/MacOS/veyra-filter"
