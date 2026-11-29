#!/usr/bin/env bash
# start_android_lab.sh — starts the emulator and waits until it is ready.
# Does not open scrcpy (use open_scrcpy.sh for that).
# Does not change global configuration. Environment changes are local to the script.

set -euo pipefail

ANDROID_HOME="${ANDROID_HOME:-$HOME/.local/share/android-sdk}"
ANDROID_AVD_HOME="${ANDROID_AVD_HOME:-$HOME/.config/.android/avd}"
EMULATOR_BIN="$ANDROID_HOME/emulator/emulator"
AVD_NAME="${1:-pixel_hermes_api36}"
SERIAL="emulator-5554"
TIMEOUT=120  # maximum boot wait in seconds

export ANDROID_HOME ANDROID_AVD_HOME

echo "[lab] Starting emulator: $AVD_NAME"

# Check whether the emulator is already running.
if adb -s "$SERIAL" get-state 2>/dev/null | grep -q "device"; then
    echo "[lab] Emulator $SERIAL is already running."
    exit 0
fi

# Start the emulator headless with SwiftShader (safe on NVIDIA/Wayland).
# Do not use -wipe-data: it would delete the Keystore and the API keys from PR 2.
# For a one-time clean reset: avdmanager delete avd -n pixel_hermes_api36
"$EMULATOR_BIN" \
    -avd "$AVD_NAME" \
    -no-window \
    -no-audio \
    -no-boot-anim \
    -gpu swiftshader_indirect \
    &> /tmp/hermes-emulator.log &

EMULATOR_PID=$!
echo "[lab] Emulator PID: $EMULATOR_PID (log: /tmp/hermes-emulator.log)"

# Wait for adb to detect the device.
echo -n "[lab] Waiting for adb connection"
ELAPSED=0
while ! adb -s "$SERIAL" get-state 2>/dev/null | grep -q "device"; do
    sleep 2; ELAPSED=$((ELAPSED + 2))
    echo -n "."
    if [ "$ELAPSED" -ge "$TIMEOUT" ]; then
        echo ""
        echo "[lab] ERROR: Timed out waiting for $SERIAL after ${TIMEOUT}s"
        echo "[lab] Check /tmp/hermes-emulator.log"
        exit 1
    fi
done
echo ""

# Wait for Android to finish booting.
echo -n "[lab] Waiting for boot to complete"
ELAPSED=0
while [ "$(adb -s "$SERIAL" shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" != "1" ]; do
    sleep 2; ELAPSED=$((ELAPSED + 2))
    echo -n "."
    if [ "$ELAPSED" -ge "$TIMEOUT" ]; then
        echo ""
        echo "[lab] ERROR: Timed out waiting for boot_completed"
        exit 1
    fi
done
echo ""

echo "[lab] Emulator ready: $SERIAL ($(adb -s "$SERIAL" shell getprop ro.product.model 2>/dev/null | tr -d '\r'))"
echo "[lab] You can now run: scripts/open_scrcpy.sh"
