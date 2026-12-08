#!/bin/bash
set -euo pipefail

# Control Tower - build the app bundle, sign it, and (optionally) launch it.
#
# Usage: ./Scripts/compile_and_run.sh [debug|release] [--build-only]
#
#   debug|release   build configuration (default: debug)
#   --build-only    build and sign, but do not stop or launch the running app
#
# Signing: set CT_SIGN_IDENTITY to a codesigning identity, or the script picks
# the first "Developer ID Application" (else "Apple Development") identity in
# your keychain. A stable identity matters: macOS ties a keychain "Always Allow"
# to the app's signature, and an ad-hoc signature changes on every build, so
# ad-hoc builds ask for the keychain password again after each rebuild.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
cd "$PROJECT_DIR"

BUILD_CONFIG="debug"
BUILD_ONLY=0
for arg in "$@"; do
    case "$arg" in
        debug|release) BUILD_CONFIG="$arg" ;;
        --build-only) BUILD_ONLY=1 ;;
        -h|--help) sed -n '4,15p' "$0"; exit 0 ;;
        *) echo "Unknown argument: $arg" >&2; exit 2 ;;
    esac
done

APP_NAME="ControlTower"
APP_BUNDLE="$PROJECT_DIR/$APP_NAME.app"
ENTITLEMENTS="$PROJECT_DIR/ControlTower.entitlements"

# SwiftUI's macros (@State, #Preview) ship with Xcode, not the Command Line
# Tools; with the CLT selected the build fails on recent SDKs.
if [ -z "${DEVELOPER_DIR:-}" ] && [[ "$(xcode-select -p 2>/dev/null)" == *CommandLineTools* ]]; then
    if [ -d /Applications/Xcode.app/Contents/Developer ]; then
        export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
        echo "→ Using Xcode toolchain ($DEVELOPER_DIR)"
    else
        echo "⚠ Only the Command Line Tools are selected; install Xcode if the build fails on SwiftUI macros." >&2
    fi
fi

if [ "$BUILD_ONLY" -eq 0 ]; then
    echo "→ Stopping existing instances..."
    pkill -x "$APP_NAME" 2>/dev/null || true
    sleep 0.5
fi

echo "→ Building ($BUILD_CONFIG)..."
SWIFT_FLAGS=(-c "$BUILD_CONFIG")
# Homebrew builds inside its own sandbox, where SwiftPM's sandbox cannot nest.
if [ -n "${HOMEBREW_PREFIX:-}" ]; then
    SWIFT_FLAGS+=(--disable-sandbox)
fi
swift build "${SWIFT_FLAGS[@]}"
BUILD_PATH="$(swift build "${SWIFT_FLAGS[@]}" --show-bin-path)"

echo "→ Creating app bundle..."
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources" "$APP_BUNDLE/Contents/Frameworks"

cp "$BUILD_PATH/$APP_NAME" "$APP_BUNDLE/Contents/MacOS/"
# The `ct` CLI ships inside the app so one notarized download carries both.
if [ -f "$BUILD_PATH/ct" ]; then
    mkdir -p "$APP_BUNDLE/Contents/Helpers"
    cp "$BUILD_PATH/ct" "$APP_BUNDLE/Contents/Helpers/ct"
fi

# Sparkle.framework (ditto keeps its symlinks)
if [ -d "$BUILD_PATH/Sparkle.framework" ]; then
    ditto "$BUILD_PATH/Sparkle.framework" "$APP_BUNDLE/Contents/Frameworks/Sparkle.framework"
fi

# SwiftPM resource bundles
for bundle in "$BUILD_PATH"/*.bundle; do
    [ -d "$bundle" ] && cp -R "$bundle" "$APP_BUNDLE/Contents/Resources/"
done

cp "$PROJECT_DIR/Sources/ControlTower/Plist/Info.plist" "$APP_BUNDLE/Contents/"
[ -f "$PROJECT_DIR/AppIcon.icns" ] && cp "$PROJECT_DIR/AppIcon.icns" "$APP_BUNDLE/Contents/Resources/"
echo -n "APPL????" > "$APP_BUNDLE/Contents/PkgInfo"

install_name_tool -add_rpath "@executable_path/../Frameworks" "$APP_BUNDLE/Contents/MacOS/$APP_NAME" 2>/dev/null || true

# Pick a signing identity.
IDENTITY="${CT_SIGN_IDENTITY:-}"
if [ -z "$IDENTITY" ]; then
    IDENTITIES="$(security find-identity -v -p codesigning 2>/dev/null || true)"
    IDENTITY="$(echo "$IDENTITIES" | sed -n 's/.*"\(Developer ID Application:[^"]*\)".*/\1/p' | head -1)"
    [ -z "$IDENTITY" ] && IDENTITY="$(echo "$IDENTITIES" | sed -n 's/.*"\(Apple Development:[^"]*\)".*/\1/p' | head -1)"
fi

if [ -n "$IDENTITY" ] && [ "$IDENTITY" != "-" ]; then
    echo "→ Signing with: $IDENTITY"
    TIMESTAMP=(--timestamp=none)
    [[ "$IDENTITY" == Developer\ ID* ]] && [ "$BUILD_CONFIG" = "release" ] && TIMESTAMP=(--timestamp)
    # Inside out: the framework's helpers, then the framework, then the app.
    if [ -d "$APP_BUNDLE/Contents/Frameworks/Sparkle.framework" ]; then
        find "$APP_BUNDLE/Contents/Frameworks/Sparkle.framework" \( -name "*.xpc" -o -name "*.app" \) -prune -print0 |
            while IFS= read -r -d '' nested; do
                codesign --force --options runtime "${TIMESTAMP[@]}" --sign "$IDENTITY" "$nested"
            done
        [ -f "$APP_BUNDLE/Contents/Frameworks/Sparkle.framework/Versions/B/Autoupdate" ] &&
            codesign --force --options runtime "${TIMESTAMP[@]}" --sign "$IDENTITY" \
                "$APP_BUNDLE/Contents/Frameworks/Sparkle.framework/Versions/B/Autoupdate"
        codesign --force --options runtime "${TIMESTAMP[@]}" --sign "$IDENTITY" \
            "$APP_BUNDLE/Contents/Frameworks/Sparkle.framework"
    fi
    [ -f "$APP_BUNDLE/Contents/Helpers/ct" ] &&
        codesign --force --options runtime "${TIMESTAMP[@]}" --sign "$IDENTITY" "$APP_BUNDLE/Contents/Helpers/ct"
    codesign --force --options runtime "${TIMESTAMP[@]}" --entitlements "$ENTITLEMENTS" \
        --sign "$IDENTITY" "$APP_BUNDLE"
    codesign --verify --strict --deep "$APP_BUNDLE"
else
    echo "⚠ No signing identity found: signing ad-hoc."
    echo "  macOS will ask for the keychain password again after every rebuild."
    codesign --force --deep --sign - "$APP_BUNDLE"
fi

if [ "$BUILD_ONLY" -eq 1 ]; then
    echo "✓ Built $APP_BUNDLE"
    exit 0
fi

echo "→ Launching..."
open -n "$APP_BUNDLE"
sleep 1
if pgrep -x "$APP_NAME" > /dev/null; then
    echo ""
    echo "✓ Control Tower is running. Look for the icon in your menu bar."
else
    echo ""
    echo "✗ Failed to launch Control Tower. Check Console.app for errors."
    exit 1
fi
