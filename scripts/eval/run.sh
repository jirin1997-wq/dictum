#!/bin/bash
# Accuracy check of Dictum's transcription and speaker labelling on recordings with known content.
# Speech comes from macOS text-to-speech, so nothing is played aloud and no microphone is used.
#
#   scripts/eval/run.sh            build fixtures if missing, run every scenario, print the scores
#
# Scenarios (see Sources/Dictum/Eval.swift):
#   mono    one Czech speaker, live pass and refine pass
#   talk    the user and a colleague on one microphone plus a remote English speaker, with a voice profile
#   phrases ten short dictations in Czech, English and German
# Numbers written as digits ("4 %" for "čtyři procenta") count as errors here, so 3 to 6 % is the floor.
set -euo pipefail
cd "$(dirname "$0")/../.."
ROOT="$PWD"
OUT="$ROOT/build/eval"
BIN="$ROOT/.build/release/Dictum"   # the configuration make-app.sh ships
PY=/Library/Developer/CommandLineTools/usr/bin/python3
mkdir -p "$OUT"

DEVELOPER_DIR=/Library/Developer/CommandLineTools swift build -c release 2>&1 | grep -E "error|Build complete" || true
if [ ! -f "$OUT/talk.wav" ]; then (cd "$OUT" && "$PY" "$ROOT/scripts/eval/make_fixtures.py"); fi
if [ ! -f "$OUT/panel.wav" ]; then (cd "$OUT" && "$PY" "$ROOT/scripts/eval/make_panel.py"); fi

run() { # fixture, mode, profile(optional)
    local out="$OUT/out_$1_$2${3:+_profile}.txt"
    if [ -n "${3:-}" ]; then
        DICTUM_EVAL_PROFILE="$OUT/profile.wav" DICTUM_EVAL="$OUT/$1.wav" DICTUM_EVAL_MODE="$2" perl -e 'alarm 600; exec @ARGV' "$BIN" > "$out" 2>/dev/null || true
    else
        DICTUM_EVAL="$OUT/$1.wav" DICTUM_EVAL_MODE="$2" perl -e 'alarm 600; exec @ARGV' "$BIN" > "$out" 2>/dev/null || true
    fi
    echo "== $1 / $2${3:+ / with voice profile}"
    "$PY" "$ROOT/scripts/eval/score.py" "$OUT/$1.json" "$out"
}

run mono live
run mono refine
run talk live profile
run talk refine profile
run phrases phrases
run panel live
