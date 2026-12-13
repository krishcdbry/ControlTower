#!/bin/bash
set -euo pipefail

# Control Tower - add a release to the Sparkle appcast.
#
# Usage: ./Scripts/update_appcast.sh dist/ControlTower-<version>.zip
#
# Signs the zip with the Sparkle EdDSA key in your keychain, then puts an item
# for it at the top of appcast.xml (the history, kept in git) and copies the
# result next to the zip for upload. Version, build number and minimum macOS
# are read from the app inside the zip, and the release notes from that
# version's CHANGELOG.md section. Running it again for the same build replaces
# that build's item. release.sh runs this after notarizing.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"

ZIP="${1:?usage: $0 path/to/ControlTower-<version>.zip}"
[ -f "$ZIP" ] || { echo "✗ No such file: $ZIP" >&2; exit 1; }
ZIP="$(cd "$(dirname "$ZIP")" && pwd)/$(basename "$ZIP")"

SPARKLE_BIN="${SPARKLE_BIN:-$PROJECT_DIR/.build/artifacts/sparkle/Sparkle/bin}"
APPCAST="$PROJECT_DIR/appcast.xml"
CHANGELOG="$PROJECT_DIR/CHANGELOG.md"
REPO_URL="https://github.com/krishcdbry/ControlTower"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

unzip -p "$ZIP" ControlTower.app/Contents/Info.plist > "$WORK/Info.plist"
plist() { /usr/libexec/PlistBuddy -c "Print $1" "$WORK/Info.plist"; }
VERSION="$(plist CFBundleShortVersionString)"
BUILD="$(plist CFBundleVersion)"
MIN_OS="$(plist LSMinimumSystemVersion)"

# The download is the zip attached to the GitHub release (the cask uses it too).
DOWNLOAD_URL="$REPO_URL/releases/download/v$VERSION/$(basename "$ZIP")"

# sparkle:edSignature="..." length="..."
SIGNATURE="$("$SPARKLE_BIN/sign_update" "$ZIP")"
case "$SIGNATURE" in
    *sparkle:edSignature=*length=*) ;;
    *) echo "✗ sign_update did not sign $ZIP: $SIGNATURE" >&2; exit 1 ;;
esac

# This version's CHANGELOG section as simple HTML for Sparkle's update window.
NOTES="$(awk -v version="$VERSION" '
    function esc(s) { gsub(/&/, "\\&amp;", s); gsub(/</, "\\&lt;", s); gsub(/>/, "\\&gt;", s); return s }
    function code(s,   n, i, parts, out) {
        n = split(s, parts, "`"); out = parts[1]
        for (i = 2; i <= n; i++) out = out ((i % 2 == 0) ? "<code>" : "</code>") parts[i]
        return out
    }
    function flush() { if (li != "") { print "<li>" code(esc(li)) "</li>"; li = "" } }
    function close_list() { flush(); if (in_list) { print "</ul>"; in_list = 0 } }
    index($0, "## [" version "]") == 1 { on = 1; next }
    !on { next }
    /^## / { exit }
    /^### / { close_list(); print "<h3>" esc(substr($0, 5)) "</h3>"; next }
    /^- / { flush(); if (!in_list) { print "<ul>"; in_list = 1 }; li = substr($0, 3); next }
    /^[[:space:]]*$/ { close_list(); next }
    { sub(/^[[:space:]]+/, ""); if (li != "") li = li " " $0; else print "<p>" code(esc($0)) "</p>" }
    END { close_list() }
' "$CHANGELOG")"
if [ -z "$NOTES" ]; then
    echo "⚠ CHANGELOG.md has no section for $VERSION: the update shows a link to the release page instead."
    NOTES="<p><a href=\"$REPO_URL/releases/tag/v$VERSION\">What's new in $VERSION</a></p>"
fi

cat > "$WORK/item.xml" <<EOF
        <item>
            <title>Version $VERSION</title>
            <pubDate>$(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S +0000')</pubDate>
            <sparkle:version>$BUILD</sparkle:version>
            <sparkle:shortVersionString>$VERSION</sparkle:shortVersionString>
            <sparkle:minimumSystemVersion>$MIN_OS</sparkle:minimumSystemVersion>
            <description><![CDATA[
$NOTES
            ]]></description>
            <enclosure url="$DOWNLOAD_URL" $SIGNATURE type="application/octet-stream"/>
        </item>
EOF

if [ ! -f "$APPCAST" ]; then
    cat > "$APPCAST" <<EOF
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
    <channel>
        <title>Control Tower</title>
        <link>$REPO_URL</link>
        <description>Updates for Control Tower</description>
        <language>en</language>
    </channel>
</rss>
EOF
fi

# Drop any earlier item for this build, then put the new one first.
awk -v build="$BUILD" -v item_file="$WORK/item.xml" '
    /^[[:space:]]*<item>[[:space:]]*$/ { item = $0 "\n"; in_item = 1; next }
    in_item {
        item = item $0 "\n"
        if ($0 ~ /^[[:space:]]*<\/item>[[:space:]]*$/) {
            in_item = 0
            if (index(item, "<sparkle:version>" build "</sparkle:version>") == 0) printf "%s", item
        }
        next
    }
    { print }
    /<language>/ && !added { while ((getline line < item_file) > 0) print line; added = 1 }
' "$APPCAST" > "$WORK/appcast.xml"

xmllint --noout "$WORK/appcast.xml"
grep -q "<sparkle:version>$BUILD</sparkle:version>" "$WORK/appcast.xml" ||
    { echo "✗ Could not add the item to $APPCAST" >&2; exit 1; }

cp "$WORK/appcast.xml" "$APPCAST"
cp "$APPCAST" "$(dirname "$ZIP")/appcast.xml"
echo "✓ appcast.xml lists $VERSION (build $BUILD)"
