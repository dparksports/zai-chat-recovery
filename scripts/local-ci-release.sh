#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Local CI build, verification, and date-versioned release pipeline.
# Builds and self-tests:
#   1. Pure-Swift native macOS 26+ app  -> dist/ZaiChatRecovery-macos26-arm64.zip
#   2. Cross-platform .NET 10 apps      -> dist/ZaiChatRecovery-{mac-arm64,mac-x64,windows-x64}.zip
#                                          dist/ZaiChatRecovery-linux-x64.tar.gz
#   3. Python single-file CLI syntax & CLI parser check
#
# Usage:
#   ./scripts/local-ci-release.sh [vYYYY.MM.DD[.N]] [--publish] [--notes-file FILE]

set -euo pipefail

export PATH="$HOME/.dotnet:$HOME/.local/bin:/opt/homebrew/bin:$PATH"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$REPO_ROOT"

TAG=""
PUBLISH=0
NOTES_FILE=""

while [ $# -gt 0 ]; do
    case "$1" in
        --publish)
            PUBLISH=1
            shift
            ;;
        --notes-file)
            NOTES_FILE="${2:-}"
            shift 2
            ;;
        v20*|20*)
            TAG="$1"
            shift
            ;;
        *)
            echo "Unknown argument: $1" >&2
            exit 2
            ;;
    esac
done

compute_next_date_tag() {
    local base="v$(date +%Y.%m.%d)"
    if ! git rev-parse -q --verify "refs/tags/${base}" >/dev/null 2>&1; then
        echo "$base"
        return
    fi
    local n=1
    while git rev-parse -q --verify "refs/tags/${base}.${n}" >/dev/null 2>&1; do
        n=$((n + 1))
    done
    echo "${base}.${n}"
}

if [ -z "$TAG" ]; then
    TAG="$(compute_next_date_tag)"
fi
case "$TAG" in
    v*) ;;
    *) TAG="v${TAG}" ;;
esac
APP_VER="${TAG#v}"

echo "================================================================"
echo "Local CI Pipeline — Tag: ${TAG} (App Version: ${APP_VER})"
echo "================================================================"

STAGE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/zai-local-ci-${APP_VER}.XXXXXX")"
trap 'rm -rf "$STAGE_DIR"' EXIT

DIST_DIR="$REPO_ROOT/dist"
rm -rf "$DIST_DIR"
mkdir -p "$DIST_DIR"

echo "==> [1/4] Verifying Python CLI (recover_zai_chats.py)..."
python3 -m py_compile "$REPO_ROOT/recover_zai_chats.py"
python3 "$REPO_ROOT/recover_zai_chats.py" --help >/dev/null
echo "    Python CLI check: OK"

echo "==> [2/4] Building & self-testing pure-Swift macOS 26+ Vault..."
"$REPO_ROOT/macos-app/build-app.sh" "$APP_VER"
cp "$REPO_ROOT/macos-app/dist/ZaiChatRecovery-macos26-arm64.zip" "$DIST_DIR/"

bundle_dotnet_mac() {
    local rid="$1"
    local suffix="$2"
    local pub_dir="$STAGE_DIR/publish-${rid}"
    local app_dir="$STAGE_DIR/bundle-${rid}/ZaiChatRecovery.app"

    echo "==> [3/4] Publishing .NET 10 (${rid})..."
    dotnet publish "$REPO_ROOT/desktop-app" -c Release -r "$rid" --self-contained -p:Version="$APP_VER" -o "$pub_dir" >/dev/null

    if [ "$rid" = "osx-arm64" ] && [ "$(uname -m)" = "arm64" ]; then
        echo "    Running .NET desktop verification suites on Apple Silicon..."
        local code=0
        "$pub_dir/ZaiChatRecovery" --selftest || code=$?
        if [ "$code" -gt 2 ]; then
            echo "    .NET --selftest failed with exit $code" >&2
            exit 1
        fi
        "$pub_dir/ZaiChatRecovery" --save-selftest
        "$pub_dir/ZaiChatRecovery" --brief-selftest
        "$pub_dir/ZaiChatRecovery" --ui-smoke
    fi

    mkdir -p "$app_dir/Contents/MacOS" "$app_dir/Contents/Resources"
    cp -R "$pub_dir/." "$app_dir/Contents/MacOS/"
    cp "$REPO_ROOT/assets/app.icns" "$app_dir/Contents/Resources/AppIcon.icns"
    chmod +x "$app_dir/Contents/MacOS/ZaiChatRecovery"

    cat > "$app_dir/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key><string>ZaiChatRecovery</string>
  <key>CFBundleIdentifier</key><string>org.dpark.zai-chat-recovery</string>
  <key>CFBundleName</key><string>Z.ai Chat Recovery</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${APP_VER}</string>
  <key>CFBundleVersion</key><string>${APP_VER}</string>
  <key>LSMinimumSystemVersion</key><string>11.0</string>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST

    codesign --force --deep --sign - "$app_dir"
    codesign --verify --deep --strict "$app_dir"
    ditto -c -k --keepParent "$app_dir" "$DIST_DIR/ZaiChatRecovery-${suffix}.zip"
}

bundle_dotnet_mac "osx-arm64" "mac-arm64"
bundle_dotnet_mac "osx-x64" "mac-x64"

echo "==> [3/4] Publishing .NET 10 (win-x64)..."
WIN_PUB="$STAGE_DIR/publish-win-x64"
dotnet publish "$REPO_ROOT/desktop-app" -c Release -r win-x64 --self-contained -p:Version="$APP_VER" -o "$WIN_PUB" >/dev/null
(
    cd "$WIN_PUB"
    zip -qry "$DIST_DIR/ZaiChatRecovery-windows-x64.zip" .
)

echo "==> [3/4] Publishing .NET 10 (linux-x64)..."
LINUX_PUB="$STAGE_DIR/publish-linux-x64"
dotnet publish "$REPO_ROOT/desktop-app" -c Release -r linux-x64 --self-contained -p:Version="$APP_VER" -o "$LINUX_PUB" >/dev/null
cp "$REPO_ROOT/zai-chat-recovery.desktop" "$LINUX_PUB/" 2>/dev/null || true
cp "$REPO_ROOT/assets/app-icon-256.png" "$LINUX_PUB/ZaiChatRecovery.png" 2>/dev/null || true
tar czf "$DIST_DIR/ZaiChatRecovery-linux-x64.tar.gz" -C "$LINUX_PUB" .

echo "==> [4/4] Release artifacts & SHA-256 checksums (${TAG}):"
ls -lh "$DIST_DIR"
(
    cd "$DIST_DIR"
    shasum -a 256 *
)

if [ "$PUBLISH" -eq 1 ]; then
    echo "==> Publishing GitHub Release ${TAG}..."
    if gh release view "$TAG" >/dev/null 2>&1; then
        gh release upload "$TAG" "$DIST_DIR"/* --clobber
        if [ -n "$NOTES_FILE" ] && [ -f "$NOTES_FILE" ]; then
            gh release edit "$TAG" --title "$TAG" --notes-file "$NOTES_FILE"
        fi
    else
        if [ -n "$NOTES_FILE" ] && [ -f "$NOTES_FILE" ]; then
            gh release create "$TAG" "$DIST_DIR"/* --title "$TAG" --notes-file "$NOTES_FILE"
        else
            gh release create "$TAG" "$DIST_DIR"/* --title "$TAG" --generate-notes
        fi
    fi
    echo "==> Published GitHub Release:"
    gh release view "$TAG"
fi
