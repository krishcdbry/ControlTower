#!/bin/bash
set -euo pipefail

# Control Tower - build a release that installs cleanly on any Mac:
# Developer ID signed, notarized by Apple, stapled, as a DMG and a ZIP.
#
# One-time setup, done by you (it stores an app-specific password from
# appleid.apple.com in your keychain under the profile name):
#   xcrun notarytool store-credentials ct-notary --apple-id <your Apple ID> --team-id <your team ID>
#
# Usage: ./Scripts/release.sh            (profile "ct-notary")
#        CT_NOTARY_PROFILE=other ./Scripts/release.sh

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
cd "$PROJECT_DIR"

PROFILE="${CT_NOTARY_PROFILE:-ct-notary}"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' Sources/ControlTower/Plist/Info.plist)"
DIST="$PROJECT_DIR/dist"
APP="$DIST/ControlTower.app"
ZIP="$DIST/ControlTower-$VERSION.zip"
DMG="$DIST/ControlTower-$VERSION.dmg"

./Scripts/compile_and_run.sh release --build-only

IDENTITY="$(codesign -dv --verbose=2 ControlTower.app 2>&1 | sed -n 's/^Authority=\(Developer ID Application:.*\)$/\1/p' | head -1)"
if [ -z "$IDENTITY" ]; then
    echo "✗ The app is not signed with a Developer ID Application certificate; Apple will not notarize it." >&2
    exit 1
fi

rm -rf "$DIST" && mkdir -p "$DIST"
ditto ControlTower.app "$APP"

# The Homebrew cask expects ControlTower.app and the ct CLI at the top of the zip.
package_zip() {
    local stage
    stage="$(mktemp -d)"
    ditto "$APP" "$stage/ControlTower.app"
    ditto "$APP/Contents/Helpers/ct" "$stage/ct"
    rm -f "$ZIP"
    # No extended attributes: signatures live inside the files, and Homebrew
    # would otherwise unpack ._ metadata files next to the app.
    ditto -c -k --norsrc --noextattr "$stage" "$ZIP"
    rm -rf "$stage"
}

echo "→ Notarizing the app (this takes a few minutes)..."
package_zip
xcrun notarytool submit "$ZIP" --keychain-profile "$PROFILE" --wait
xcrun stapler staple "$APP"
# Re-zip so the download carries the stapled ticket (works offline).
package_zip

echo "→ Building the disk image..."
STAGING="$(mktemp -d)"
ditto "$APP" "$STAGING/ControlTower.app"
ln -s /Applications "$STAGING/Applications"
hdiutil create -volname "Control Tower" -srcfolder "$STAGING" -ov -format UDZO "$DMG" >/dev/null
rm -rf "$STAGING"
codesign --sign "$IDENTITY" --timestamp "$DMG"
xcrun notarytool submit "$DMG" --keychain-profile "$PROFILE" --wait
xcrun stapler staple "$DMG"

echo "→ Checking with Gatekeeper..."
spctl -a -vv "$APP"
spctl -a -vv -t open --context context:primary-signature "$DMG"

echo ""
echo "✓ Release $VERSION is ready in $DIST"
shasum -a 256 "$ZIP" "$DMG"
