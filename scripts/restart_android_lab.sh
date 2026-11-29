#!/usr/bin/env bash
# restart_android_lab.sh — force-stops and restarts the lab.
# Use when the emulator or adb stops responding.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

echo "[lab] Restarting the entire lab..."

# Force-stop the lab processes.
# Match the AVD name to avoid killing emulators for other projects.
pkill -KILL -x scrcpy 2>/dev/null || true
pkill -KILL -f "emulator.*pixel_hermes_api36" 2>/dev/null || true
pkill -KILL -f "qemu-system.*pixel_hermes_api36" 2>/dev/null || true
sleep 2

# Restart the adb server to recover from most inconsistent states.
echo "[lab] Restarting the adb server..."
adb kill-server 2>/dev/null || true
sleep 1
adb start-server
sleep 2

echo "[lab] Lab processes stopped. Starting the emulator..."
"$SCRIPT_DIR/start_android_lab.sh"
