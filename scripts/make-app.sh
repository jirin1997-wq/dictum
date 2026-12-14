#!/bin/bash
# Builds Dictum and packs it into Dictum.app (ad-hoc signed).
# Output: build/Dictum.app. With --install, also copies it to ~/Applications, restarts it and
# runs scripts/verify-install.sh (self-test, signature, permissions).
set -euo pipefail

cd "$(dirname "$0")/.."
export DEVELOPER_DIR=/Library/Developer/CommandLineTools

# Release (-O) by default: a debug build runs the Swift parts of WhisperKit, FluidAudio and Dictum's own audio loops
# unoptimized, many times slower, and that showed as long high-CPU stretches after every meeting.
# DICTUM_BUILD_CONFIG=debug builds the quick unoptimized variant for development.
CONFIG="${DICTUM_BUILD_CONFIG:-release}"
swift build -c "$CONFIG"
BIN_DIR="$(swift build -c "$CONFIG" --show-bin-path)"

APP="build/Dictum.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

cp "$BIN_DIR/Dictum" "$APP/Contents/MacOS/Dictum"
# Record the real SDK version in the binary. clang reads no version from the "MacOSX27.0.sdk" folder name and
# writes the deployment target (14.0) as the SDK. macOS then runs Dictum in compatibility mode for apps built
# with SDK 14, and the menu bar crashed in the main-actor check (5 crash reports, 18.–23. 11. 2026).
SDK_VERSION="$(xcrun --show-sdk-version)"
vtool -set-build-version macos 14.0 "$SDK_VERSION" -replace -output "$APP/Contents/MacOS/Dictum" "$APP/Contents/MacOS/Dictum"
# vtool breaks the linker signature; arm64 runs only signed code (the icon render below runs the binary).
codesign --force --sign - "$APP/Contents/MacOS/Dictum"
# SwiftPM resources (bundled Figtree font) are looked up in Contents/Resources.
cp -R "$BIN_DIR/Dictum_Dictum.bundle" "$APP/Contents/Resources/"
cp Sources/Dictum/Info.plist "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :CFBundleExecutable string Dictum" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :CFBundlePackageType string APPL" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :LSMinimumSystemVersion string 14.0" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :CFBundleIconFile string AppIcon" "$APP/Contents/Info.plist"
# Feedback token (GitHub, Issues only, private dictum-feedback repo). It lives only in the login keychain, never in
# the repository; it goes into the built app before signing. Stored once with:
#   security add-generic-password -U -a dictum -s dictum-feedback-token -w
# Without it the app still works and keeps feedback in its outbox until a build that has the token.
FEEDBACK_TOKEN="$(security find-generic-password -a dictum -s dictum-feedback-token -w 2>/dev/null || true)"
if [[ -n "$FEEDBACK_TOKEN" ]]; then
    # rev ends its output with a newline; it must not become part of the token.
    HIDDEN_TOKEN="$(printf '%s' "$FEEDBACK_TOKEN" | rev | tr -d '\n' | base64)"
    /usr/libexec/PlistBuddy -c "Add :DictumFeedbackKey string $HIDDEN_TOKEN" "$APP/Contents/Info.plist"
    unset HIDDEN_TOKEN
    echo "Feedback token: included"
else
    echo "Feedback token: missing (feedback stays in the outbox)"
fi
unset FEEDBACK_TOKEN
# DICTUM_NO_SIGNIN=1 builds without the Supabase keys, so the sign-in gate stays off (AccountGate: no config).
# For local builds while the sign-in providers are still being set up; releases always keep the keys.
if [[ "${DICTUM_NO_SIGNIN:-}" == "1" ]]; then
    /usr/libexec/PlistBuddy -c "Delete :DictumSupabaseURL" "$APP/Contents/Info.plist" 2>/dev/null || true
    /usr/libexec/PlistBuddy -c "Delete :DictumSupabaseKey" "$APP/Contents/Info.plist" 2>/dev/null || true
    /usr/libexec/PlistBuddy -c "Delete :DictumGoogleClientID" "$APP/Contents/Info.plist" 2>/dev/null || true
    echo "Sign-in: off (DICTUM_NO_SIGNIN=1)"
fi

# App icon for Finder and Launchpad: render 1024 px PNG, then build AppIcon.icns.
ICON_PNG="build/icon-1024.png"
DICTUM_RENDER_ICON="$PWD/$ICON_PNG" "$APP/Contents/MacOS/Dictum"
ICONSET="build/AppIcon.iconset"
rm -rf "$ICONSET" && mkdir -p "$ICONSET"
for size in 16 32 128 256 512; do
    sips -z "$size" "$size" "$ICON_PNG" --out "$ICONSET/icon_${size}x${size}.png" > /dev/null
    sips -z "$((size * 2))" "$((size * 2))" "$ICON_PNG" --out "$ICONSET/icon_${size}x${size}@2x.png" > /dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

# Sign with the stable "Dictum Dev" certificate when it exists (scripts/make-cert.sh), so macOS
# keeps the granted permissions across rebuilds. Without it the build is ad-hoc signed and every
# rebuild counts as a new app.
IDENTITY="Dictum Dev"
if security find-identity -p codesigning | grep -q "\"$IDENTITY\""; then
    codesign --force --deep --sign "$IDENTITY" "$APP"
    echo "Signed with $IDENTITY"
else
    codesign --force --deep --sign - "$APP"
    echo "Signed ad-hoc (run scripts/make-cert.sh once for stable permissions)"
fi
echo "Built $APP"

if [[ "${1:-}" == "--install" ]]; then
    mkdir -p "$HOME/Applications"
    rm -rf "$HOME/Applications/Dictum.app"
    cp -R "$APP" "$HOME/Applications/"
    echo "Installed ~/Applications/Dictum.app"
    # Every install is verified: self-test, signature and live permissions. Restarts Dictum.
    ./scripts/verify-install.sh
fi
