#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PLUGIN_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
APP_DIR="$PLUGIN_ROOT/bin/AgySkydiveDaemon.app"
MACOS_DIR="$APP_DIR/Contents/MacOS"
BIN_PATH="$MACOS_DIR/skydive-daemon"

mkdir -p "$MACOS_DIR"

cat > "$APP_DIR/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleExecutable</key>
  <string>skydive-daemon</string>
  <key>CFBundleIdentifier</key>
  <string>com.antigravity.agy-skydive</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>Agy Skydive</string>
  <key>CFBundleDisplayName</key>
  <string>Agy Skydive</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>1.0.0</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>LSMinimumSystemVersion</key>
  <string>12.3</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSScreenCaptureUsageDescription</key>
  <string>Agy Skydive streams your screen locally to observe UI changes in real time with sub-50ms latency.</string>
  <key>NSMicrophoneUsageDescription</key>
  <string>Agy Skydive uses your microphone for local zero-API-key Chinese/English voice control.</string>
  <key>NSSpeechRecognitionUsageDescription</key>
  <string>Agy Skydive uses Apple on-device Speech Recognition for real-time voice captions and hands-free Antigravity desktop control.</string>
</dict>
</plist>
EOF

echo "[agy-skydive] Compiling native macOS Swift daemon..."
swiftc -O \
  "$SCRIPT_DIR/Sources/Protocol.swift" \
  "$SCRIPT_DIR/Sources/SafetyMonitor.swift" \
  "$SCRIPT_DIR/Sources/AccessibilityEngine.swift" \
  "$SCRIPT_DIR/Sources/FrameEngine.swift" \
  "$SCRIPT_DIR/Sources/OverlayHUD.swift" \
  "$SCRIPT_DIR/Sources/VoiceEngine.swift" \
  "$SCRIPT_DIR/Sources/ActionExecutor.swift" \
  "$SCRIPT_DIR/Sources/main.swift" \
  -framework AppKit \
  -framework ScreenCaptureKit \
  -framework ApplicationServices \
  -framework CoreGraphics \
  -framework CoreMedia \
  -framework CoreImage \
  -framework ImageIO \
  -framework UniformTypeIdentifiers \
  -framework Vision \
  -framework Speech \
  -framework AVFoundation \
  -o "$BIN_PATH"

chmod +x "$BIN_PATH"
ln -sf "AgySkydiveDaemon.app/Contents/MacOS/skydive-daemon" "$PLUGIN_ROOT/bin/skydive-daemon"

# Ad-hoc codesign so macOS TCC remembers Screen Recording & Accessibility grants reliably
codesign --force --deep --sign - "$APP_DIR" >/dev/null 2>&1 || true

echo "[agy-skydive] Built successfully: $APP_DIR"
