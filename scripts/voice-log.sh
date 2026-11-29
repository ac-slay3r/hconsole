#!/usr/bin/env bash
# Capture a filtered voice-mode log from the phone for debugging.
#
# Usage:
#   scripts/voice-log.sh            # prints live output
#   scripts/voice-log.sh -f         # also saves to voice-<date>.log
#
# Keeps only relevant entries:
#   [VOICE]       — voice lifecycle events (ENTER/EXIT, route, acknowledgment,
#                   full-duplex: STT ready/echo/barge-in/WS disconnected).
#   [VOICE-PERF]  — per-turn latency (endpointing, first token, TTS).
#   FATAL/crash   — fatal errors.
#
# Start this script, enter voice mode in the app, and speak. When finished,
# press Ctrl-C and share the .log or terminal output.
set -euo pipefail

DEVICE="${HERMES_DEVICE:-}"
PKG="${HERMES_PACKAGE:-cool.n0thing.hcon.qa}"
FILTER='\[VOICE|\[VOICE-PERF|FATAL EXCEPTION|AndroidRuntime'

ADB=(adb)
device_label="the default ADB device"
if [[ -n "$DEVICE" ]]; then
  ADB+=( -s "$DEVICE" )
  device_label="$DEVICE"
fi

save=""
[[ "${1:-}" == "-f" ]] && save="voice-$(date +%Y%m%d-%H%M%S).log"

echo "» Clearing the buffer and capturing from $device_label ($PKG)…"
echo "» Enter voice mode and speak. Press Ctrl-C when finished."
[[ -n "$save" ]] && echo "» Saving to: $save"
echo "────────────────────────────────────────────────────────"

"${ADB[@]}" logcat -c || true
if [[ -n "$save" ]]; then
  "${ADB[@]}" logcat -s flutter:* AndroidRuntime:E \
    | grep --line-buffered -E "$FILTER" | tee "$save"
else
  "${ADB[@]}" logcat -s flutter:* AndroidRuntime:E \
    | grep --line-buffered -E "$FILTER"
fi
