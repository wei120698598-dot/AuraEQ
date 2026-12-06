#!/bin/zsh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_NAME="AuraEQ"
BUILD_DIR="$ROOT_DIR/.build/release"
APP_BUNDLE="$ROOT_DIR/dist/${APP_NAME}.app"

cd "$ROOT_DIR"
swift build -c release

rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"

cp "$BUILD_DIR/$APP_NAME" "$APP_BUNDLE/Contents/MacOS/$APP_NAME"
chmod +x "$APP_BUNDLE/Contents/MacOS/$APP_NAME"

# Copy SwiftPM resource bundle if generated
if [ -d "$BUILD_DIR/AuraEQ_AuraEQ.bundle" ]; then
  cp -R "$BUILD_DIR/AuraEQ_AuraEQ.bundle" "$APP_BUNDLE/Contents/Resources/"
fi

# Copy app icon if present
if [ -f "$ROOT_DIR/../src-tauri/icons/icon.png" ]; then
  cp "$ROOT_DIR/../src-tauri/icons/icon.png" "$APP_BUNDLE/Contents/Resources/icon.png"
fi

# Copy bundled open-source calligraphy font if present
if [ -f "$ROOT_DIR/Resources/MaShanZheng-Regular.ttf" ]; then
  cp "$ROOT_DIR/Resources/MaShanZheng-Regular.ttf" "$APP_BUNDLE/Contents/Resources/MaShanZheng-Regular.ttf"
fi

cat > "$APP_BUNDLE/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleExecutable</key>
    <string>AuraEQ</string>
    <key>CFBundleIdentifier</key>
    <string>com.auraeq.desktop</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>AuraEQ</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>2.0.0</string>
    <key>CFBundleVersion</key>
    <string>200</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.2</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSAudioCaptureUsageDescription</key>
    <string>AuraEQ 需要监听系统音频输出，用于在桌面壁纸上实时驱动均衡器可视化效果。</string>
</dict>
</plist>
PLIST

# Code-sign the app bundle with a stable identity (SHA-1 hash avoids UTF-8 CN issues)
# so macOS TCC remembers System Audio Capture permission across launches and rebuilds.
SIGN_IDENTITY="${CODESIGN_IDENTITY:-}"
if [ -z "$SIGN_IDENTITY" ]; then
  SIGN_IDENTITY=$(security find-identity -v -p codesigning 2>/dev/null \
    | awk '/Developer ID Application|Apple Development/ {print $2; exit}')
fi
if [ -n "$SIGN_IDENTITY" ]; then
  echo "Signing app bundle with identity: $SIGN_IDENTITY"
  codesign --force --deep --sign "$SIGN_IDENTITY" --identifier "com.auraeq.desktop" "$APP_BUNDLE"
else
  echo "No Apple Development certificate found; falling back to ad-hoc signing."
  codesign --force --deep --sign - --identifier "com.auraeq.desktop" "$APP_BUNDLE"
fi

echo "Built native app bundle: $APP_BUNDLE"
