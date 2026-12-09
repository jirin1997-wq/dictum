#!/bin/bash
# Checks the installed Dictum.app after every build:
#   1. built-in self-test of the logic,
#   2. code signature (stable certificate, not ad-hoc),
#   3. permissions as the running app really sees them (flags and live probes),
#   4. the permission entries macOS stores for Dictum, compared with this build's signature.
# Restarts Dictum. Exit status 0 = everything passed.
set -uo pipefail
cd "$(dirname "$0")/.."

APP="$HOME/Applications/Dictum.app"
BIN="$APP/Contents/MacOS/Dictum"
STATUS="$HOME/Library/Application Support/Dictum/status.json"
BUNDLE_ID="com.jirinovak.dictum"
TCC_DB="/Library/Application Support/com.apple.TCC/TCC.db"

failures=0
pass() { echo "PASS  $1"; }
fail() { echo "FAIL  $1"; failures=$((failures + 1)); }
info() { echo "INFO  $1"; }

echo "== 1. Self-test"
summary="$(DICTUM_SELFTEST=1 perl -e 'alarm 90; exec @ARGV' "$BIN" 2>/dev/null | tail -1)"
case "$summary" in
    *", 0 failed") pass "self-test: $summary" ;;
    *) fail "self-test: ${summary:-no result}" ;;
esac

echo "== 2. Signature"
if codesign --verify --deep --strict "$APP" 2>/dev/null; then pass "signature is valid"; else fail "signature is not valid"; fi
requirement="$(codesign -d -r- "$APP" 2>&1 | sed -n 's/^designated => //p')"
case "$requirement" in
    *"certificate leaf"*) pass "stable signature: $requirement" ;;
    *) fail "ad-hoc signature, permissions reset on every build (run scripts/make-cert.sh)" ;;
esac

echo "== 3. Permissions seen by the running app"
rm -f "$STATUS"
pkill -f "$BIN" 2>/dev/null
sleep 1
open "$APP"
value() { plutil -extract "$1" raw -o - "$STATUS" 2>/dev/null; }
# Wait for the status file of the new process, including the screen capture probe.
for _ in $(seq 1 120); do
    [ -f "$STATUS" ] && [ -n "$(value screenCaptureProbe)" ] && break
    sleep 0.5
done
if [ ! -f "$STATUS" ]; then
    fail "the app wrote no status file (did it start?)"
else
    check() { # key, label, hint
        case "$(value "$1")" in
            true) pass "$2" ;;
            false) fail "$2 — $3" ;;
            *) fail "$2 — no result from the app" ;;
        esac
    }
    check microphone "microphone allowed" "allow it in System Settings → Privacy & Security → Microphone"
    check accessibility "Accessibility allowed (flag)" "switch Dictum on in Privacy & Security → Accessibility"
    check accessibilityProbe "Accessibility works (live probe)" "the entry is stale: tccutil reset Accessibility $BUNDLE_ID, then allow again"
    check screenCapture "Screen & System Audio Recording allowed (flag)" "switch Dictum on in Privacy & Security → Screen & System Audio Recording"
    check screenCaptureProbe "Screen & System Audio Recording works (live probe)" "the entry is stale: tccutil reset ScreenCapture $BUNDLE_ID, then allow again"
fi

echo "== 4. Permission entries stored by macOS"
if ! sqlite3 "$TCC_DB" "select 1" >/dev/null 2>&1; then
    info "the system permission database is not readable from this shell, skipped"
else
    for service in Accessibility ScreenCapture; do
        row="$(sqlite3 "$TCC_DB" "select auth_value || '|' || hex(csreq) from access where client='$BUNDLE_ID' and service='kTCCService$service'")"
        if [ -z "$row" ]; then
            fail "$service: no entry for Dictum (not requested yet)"
            continue
        fi
        auth="${row%%|*}"
        stored="$(echo "${row#*|}" | xxd -r -p | csreq -r - -t 2>/dev/null)"
        if [ "$auth" != "2" ]; then
            fail "$service: entry exists but is switched off"
        elif [ "$stored" != "$requirement" ]; then
            fail "$service: entry belongs to another build ($stored); run: tccutil reset $service $BUNDLE_ID"
        else
            pass "$service: entry is on and matches this build's signature"
        fi
    done
    stale="$(sqlite3 "$TCC_DB" "select count(*) from access where client like '%/.build/%Dictum'")"
    [ "$stale" != "0" ] && info "$stale old entry for the raw binary from .build/ (terminal icon); safe to remove in System Settings"
fi

echo
if [ "$failures" -eq 0 ]; then
    echo "All checks passed."
else
    echo "$failures check(s) failed."
fi
exit "$failures"
