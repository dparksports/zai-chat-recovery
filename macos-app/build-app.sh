#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Builds the zero-dependency pure-Swift macOS 26+ app, bundles ZaiChatRecovery.app,
# applies an ad-hoc code signature (no paid Apple Developer certificate required),
# and verifies the bundle with `--selftest`.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
APP_VERSION="${1:-2026.12.25.3}"

cd "$SCRIPT_DIR"

echo "==> Compiling pure-Swift ZaiChatRecoveryMac (Release)..."
swift build -c release

BIN_PATH="$(swift build -c release --show-bin-path)/ZaiChatRecoveryMac"
APP_BUNDLE="$SCRIPT_DIR/dist/ZaiChatRecovery.app"

rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"

cp "$BIN_PATH" "$APP_BUNDLE/Contents/MacOS/ZaiChatRecovery"
chmod +x "$APP_BUNDLE/Contents/MacOS/ZaiChatRecovery"

if [ -f "$REPO_ROOT/assets/app.icns" ]; then
    cp "$REPO_ROOT/assets/app.icns" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
fi

cat > "$APP_BUNDLE/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key><string>ZaiChatRecovery</string>
  <key>CFBundleIdentifier</key><string>org.dpark.zai-chat-recovery</string>
  <key>CFBundleName</key><string>Z.ai Chat Vault</string>
  <key>CFBundleDisplayName</key><string>Z.ai Chat Vault</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${APP_VERSION}</string>
  <key>CFBundleVersion</key><string>${APP_VERSION}</string>
  <key>LSMinimumSystemVersion</key><string>26.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSCameraUsageDescription</key><string>Used only when you take a photo with your Mac, USB, or iPhone Continuity Camera to include in a question.</string>
  <key>NSMicrophoneUsageDescription</key><string>Used only when you start a voice conversation with one of your saved chats.</string>
  <key>NSSpeechRecognitionUsageDescription</key><string>Transcribes your spoken follow-up questions on this Mac.</string>
</dict>
</plist>
PLIST

echo "==> Ad-hoc signing ZaiChatRecovery.app..."
codesign --force --deep --sign - "$APP_BUNDLE"

echo "==> Running built-in verification suite (--selftest)..."
"$APP_BUNDLE/Contents/MacOS/ZaiChatRecovery" --selftest

ZIP_OUT="$SCRIPT_DIR/dist/ZaiChatRecovery-macos26-arm64.zip"
rm -f "$ZIP_OUT"
ditto -c -k --keepParent "$APP_BUNDLE" "$ZIP_OUT"

VERIFY_DIR="$(mktemp -d "${TMPDIR:-/tmp}/zai-app-verify.XXXXXX")"
trap 'rm -rf "$VERIFY_DIR"' EXIT
ditto -x -k "$ZIP_OUT" "$VERIFY_DIR"
codesign --verify --deep --strict "$VERIFY_DIR/ZaiChatRecovery.app"

echo "==> Done: $APP_BUNDLE ($ZIP_OUT)"
