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

echo "Built native app bundle: $APP_BUNDLE"
