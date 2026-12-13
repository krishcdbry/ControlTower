#!/bin/bash
set -euo pipefail

# Control Tower - build a release that installs cleanly on any Mac:
# Developer ID signed, notarized by Apple, stapled, as a DMG and a ZIP.
#
# One-time setup, done by you (it stores an app-specific password from
# appleid.apple.com in your keychain under the profile name):
#   xcrun notarytool store-credentials ct-notary --apple-id <your Apple ID> --team-id <your team ID>
#
# In-app updates (Sparkle) also need the EdDSA private key in your login
# keychain, the one whose public half is SUPublicEDKey in Info.plist. Back it
# up once: .build/artifacts/sparkle/Sparkle/bin/generate_keys -x <file>
#
# Usage: ./Scripts/release.sh            (profile "ct-notary")
#        CT_NOTARY_PROFILE=other ./Scripts/release.sh

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
cd "$PROJECT_DIR"

PROFILE="${CT_NOTARY_PROFILE:-ct-notary}"
PLIST="Sources/ControlTower/Plist/Info.plist"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$PLIST")"
DIST="$PROJECT_DIR/dist"
APP="$DIST/ControlTower.app"
ZIP="$DIST/ControlTower-$VERSION.zip"
DMG="$DIST/ControlTower-$VERSION.dmg"

# Without both keys the app never starts Sparkle, so it would ship unable to update.
FEED_URL="$(/usr/libexec/PlistBuddy -c 'Print SUFeedURL' "$PLIST" 2>/dev/null || true)"
PUBLIC_KEY="$(/usr/libexec/PlistBuddy -c 'Print SUPublicEDKey' "$PLIST" 2>/dev/null || true)"
if [ -z "$FEED_URL" ] || [ -z "$PUBLIC_KEY" ]; then
    echo "✗ $PLIST needs SUFeedURL and SUPublicEDKey; without them the app cannot update itself." >&2
    exit 1
fi

./Scripts/compile_and_run.sh release --build-only

# Check before notarizing that the keychain holds the key the app trusts;
# updates signed with any other key are rejected by every installed copy.
KEYCHAIN_KEY="$(.build/artifacts/sparkle/Sparkle/bin/generate_keys -p 2>/dev/null || true)"
if [ "$KEYCHAIN_KEY" != "$PUBLIC_KEY" ]; then
    echo "✗ The Sparkle signing key in your keychain does not match SUPublicEDKey in $PLIST." >&2
    echo "  Import the private key with: .build/artifacts/sparkle/Sparkle/bin/generate_keys -f <file>" >&2
    exit 1
fi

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

echo "→ Adding $VERSION to the appcast..."
./Scripts/update_appcast.sh "$ZIP"

echo ""
echo "✓ Release $VERSION is ready in $DIST"
shasum -a 256 "$ZIP" "$DMG"
echo ""
echo "Attach the zip, the DMG and dist/appcast.xml to the v$VERSION release, and"
echo "commit appcast.xml. Installed copies check $FEED_URL"
