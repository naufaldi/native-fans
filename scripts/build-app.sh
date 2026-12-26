#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

CONFIG="${1:-release}"
APP_DIR="$ROOT/build/NativeFans.app"
CONTENTS="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS/MacOS"
HELPERS_DIR="$CONTENTS/Library/LaunchServices"
RES_DIR="$CONTENTS/Resources"

echo "==> Building NativeFans ($CONFIG)..."
swift build -c "$CONFIG" --product NativeFans
swift build -c "$CONFIG" --product NativeFansHelper
swift build -c "$CONFIG" --product nativefans-probe

BIN_DIR="$(swift build -c "$CONFIG" --show-bin-path)"

echo "==> Assembling $APP_DIR..."
rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR" "$HELPERS_DIR" "$RES_DIR"

cp "$BIN_DIR/NativeFans" "$MACOS_DIR/NativeFans"
cp "$BIN_DIR/nativefans-probe" "$MACOS_DIR/nativefans-probe"
cp "$BIN_DIR/NativeFansHelper" "$HELPERS_DIR/NativeFansHelper"
cp "$ROOT/Resources/Info.plist" "$CONTENTS/Info.plist"
cp "$ROOT/LICENSE" "$RES_DIR/LICENSE.txt"

chmod 755 "$MACOS_DIR/NativeFans" "$MACOS_DIR/nativefans-probe" "$HELPERS_DIR/NativeFansHelper"

# SwiftPM embeds local build paths in its debug symbols. Strip the bundle
# copies before signing or computing the helper digest. Keep .build for lldb.
if [ "$CONFIG" = "release" ]; then
    echo "==> Removing local build paths from release executables..."
    for binary in "$MACOS_DIR/NativeFans" "$MACOS_DIR/nativefans-probe" "$HELPERS_DIR/NativeFansHelper"; do
        xcrun strip -S -x "$binary"
    done
fi

# Generate AppIcon.icns from Resources/AppIcon.png (do not modify source PNG)
if [ -f "$ROOT/Resources/AppIcon.png" ]; then
    echo "==> Generating AppIcon.icns from Resources/AppIcon.png..."
    ICONSET_TMP="$(mktemp -d)/AppIcon.iconset"
    mkdir -p "$ICONSET_TMP"
    for sz in 16 32 128 256 512; do
        sips -z "$sz" "$sz" "$ROOT/Resources/AppIcon.png" --out "$ICONSET_TMP/icon_${sz}x${sz}.png" >/dev/null
        sz2=$((sz * 2))
        sips -z "$sz2" "$sz2" "$ROOT/Resources/AppIcon.png" --out "$ICONSET_TMP/icon_${sz}x${sz}@2x.png" >/dev/null
    done
    iconutil -c icns "$ICONSET_TMP" -o "$RES_DIR/AppIcon.icns"
    rm -rf "$(dirname "$ICONSET_TMP")"
fi

# Ad-hoc sign nested executables first so the pinned helper SHA-256 matches the final signed binary
echo "==> Ad-hoc signing helper and probe..."
codesign --force --options runtime --identifier "local.nativefans.helper" --sign - "$HELPERS_DIR/NativeFansHelper"
codesign --force --options runtime --identifier "local.nativefans.probe" --sign - "$MACOS_DIR/nativefans-probe"

# Pin exact SHA-256 of the signed helper into Info.plist before signing the app bundle
HELPER_SHA256="$(shasum -a 256 "$HELPERS_DIR/NativeFansHelper" | awk '{print $1}')"
echo "==> Pinning helper SHA-256: $HELPER_SHA256"
/usr/libexec/PlistBuddy -c "Set :NativeFansHelperSHA256 $HELPER_SHA256" "$CONTENTS/Info.plist"

echo "==> Ad-hoc signing NativeFans.app..."
codesign --force --options runtime --identifier "local.nativefans.app" --sign - "$APP_DIR"

echo "==> Verifying signature..."
codesign --verify --deep --strict --verbose=2 "$APP_DIR"
echo "==> Built $APP_DIR"
