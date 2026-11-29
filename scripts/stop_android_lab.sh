#!/usr/bin/env bash
# stop_android_lab.sh — shuts down scrcpy and the emulator.
# Try a graceful shutdown (adb emu kill), then SIGTERM, then SIGKILL.

set -uo pipefail

SERIAL="${1:-emulator-5554}"

echo "[lab] Shutting down the lab..."

# 1. Close scrcpy if it is running.
if pgrep -x scrcpy > /dev/null 2>&1; then
    echo "[lab] Closing scrcpy..."
    pkill -x scrcpy
    sleep 1
fi

# 2. Stop the emulator via adb if it is reachable.
if adb -s "$SERIAL" get-state 2>/dev/null | grep -q "device"; then
    echo "[lab] Stopping the emulator with adb emu kill..."
    adb -s "$SERIAL" emu kill 2>/dev/null || true
    sleep 3
fi

# 3. If the emulator is still running, send SIGTERM.
if pgrep -f "emulator.*pixel_hermes_api36" > /dev/null 2>&1; then
    echo "[lab] Emulator is still running; sending SIGTERM..."
    pkill -TERM -f "emulator.*pixel_hermes_api36" || true
    sleep 3
fi

# 4. If it still has not stopped, send SIGKILL.
if pgrep -f "emulator.*pixel_hermes_api36" > /dev/null 2>&1; then
    echo "[lab] Emulator did not respond; sending SIGKILL..."
    pkill -KILL -f "emulator.*pixel_hermes_api36" || true
    sleep 1
fi

# 5. Check for remaining processes.
LEFTOVER=""
pgrep -x scrcpy > /dev/null 2>&1 && LEFTOVER="$LEFTOVER scrcpy"
pgrep -f "emulator.*pixel_hermes_api36" > /dev/null 2>&1 && LEFTOVER="$LEFTOVER emulator"

if [ -n "$LEFTOVER" ]; then
    echo "[lab] WARNING: Processes still running:$LEFTOVER"
    echo "[lab] Run 'scripts/restart_android_lab.sh' if the lab stops responding."
    exit 1
fi

echo "[lab] Lab shut down cleanly."
