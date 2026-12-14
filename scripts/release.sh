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

[[ -z "$(git status --porcelain)" ]] || { echo "Commit your changes first (git status is not clean)."; exit 1; }
[[ -z "${DICTUM_NO_SIGNIN:-}" ]] || { echo "Unset DICTUM_NO_SIGNIN: releases always carry the sign-in keys."; exit 1; }
[[ -z "${DICTUM_BUILD_CONFIG:-}" || "$DICTUM_BUILD_CONFIG" == release ]] || {
    echo "Unset DICTUM_BUILD_CONFIG: releases ship the optimized release build."; exit 1; }
# A release without the feedback token would leave colleagues' feedback stuck in their outbox.
security find-generic-password -a dictum -s dictum-feedback-token >/dev/null 2>&1 || {
    echo "Feedback token missing: security add-generic-password -U -a dictum -s dictum-feedback-token -w"; exit 1; }

/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$PLIST"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $VERSION" "$PLIST"
scripts/make-dmg.sh
# The release tag points at the commit that holds this version number.
git add "$PLIST"
git commit -q -m "Release $VERSION"
git push -q origin HEAD
gh release create "v$VERSION" "build/Dictum-$VERSION.dmg" --repo "$REPO" --target "$(git rev-parse HEAD)" \
    --title "Dictum $VERSION" --notes "$NOTES"
echo "Released v$VERSION to $REPO"
