#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Local CI build, verification, and date-versioned release pipeline.
# Builds and self-tests:
#   1. Pure-Swift native macOS 26+ app  -> dist/ZaiChatRecovery-macos26-arm64.zip
#   2. Cross-platform .NET 10 apps      -> dist/ZaiChatRecovery-windows-x64.zip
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

verify_dotnet_engine_locally() {
    local pub_dir="$STAGE_DIR/dotnet-test-host"
    echo "==> [3/4] Running .NET 10 engine & UI smoke tests on host..."
    dotnet publish "$REPO_ROOT/desktop-app" -c Release --self-contained -p:Version="$APP_VER" -o "$pub_dir" >/dev/null
    local code=0
    "$pub_dir/ZaiChatRecovery" --selftest || code=$?
    if [ "$code" -gt 2 ]; then
        echo "    .NET --selftest failed with exit $code" >&2
        exit 1
    fi
    "$pub_dir/ZaiChatRecovery" --save-selftest
    "$pub_dir/ZaiChatRecovery" --brief-selftest
    "$pub_dir/ZaiChatRecovery" --ui-smoke
}

verify_dotnet_engine_locally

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
