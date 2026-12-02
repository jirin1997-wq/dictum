#!/bin/bash
# Publishes a new version: scripts/release.sh 0.2 "What changed"
# Sets the version in Info.plist, builds build/Dictum-<version>.dmg and creates the GitHub release v<version>
# with the DMG attached. Installed copies find it with their daily check (Settings → General → Updates).
# Needs `gh auth login` once, and the repository in Info.plist (DictumUpdateRepo, "owner/name").
set -euo pipefail

cd "$(dirname "$0")/.."
VERSION="${1:?usage: scripts/release.sh <version> \"notes\"}"
NOTES="${2:-}"
PLIST=Sources/Dictum/Info.plist
REPO="$(/usr/libexec/PlistBuddy -c "Print :DictumUpdateRepo" "$PLIST")"
[[ "$REPO" == */* ]] || { echo "Set DictumUpdateRepo in $PLIST first (owner/name)."; exit 1; }

/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$PLIST"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $VERSION" "$PLIST"
scripts/make-dmg.sh
gh release create "v$VERSION" "build/Dictum-$VERSION.dmg" --repo "$REPO" --title "Dictum $VERSION" --notes "$NOTES"
echo "Released v$VERSION to $REPO"
