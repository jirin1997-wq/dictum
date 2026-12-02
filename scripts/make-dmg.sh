#!/bin/bash
# Builds Dictum.app (scripts/make-app.sh) and packs it into build/Dictum-<version>.dmg for sharing:
# the window shows Dictum.app next to an Applications link, so installing is one drag.
# The app is signed with the "Dictum Dev" certificate of this Mac. Every release must be signed with the
# same certificate, or the in-app update refuses it and macOS asks for the permissions again.
set -euo pipefail

cd "$(dirname "$0")/.."
scripts/make-app.sh

VERSION="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" Sources/Dictum/Info.plist)"
STAGE="build/dmg"
DMG="build/Dictum-$VERSION.dmg"
rm -rf "$STAGE" "$DMG"
mkdir -p "$STAGE"
ditto build/Dictum.app "$STAGE/Dictum.app"
ln -s /Applications "$STAGE/Applications"
cp docs/INSTALACE.txt "$STAGE/Jak nainstalovat.txt"
hdiutil create -volname "Dictum $VERSION" -srcfolder "$STAGE" -ov -format UDZO "$DMG" > /dev/null
rm -rf "$STAGE"
echo "Built $DMG ($(du -h "$DMG" | cut -f1))"
