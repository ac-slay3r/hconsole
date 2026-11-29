#!/usr/bin/env bash
# install_debug_apk.sh — optionally builds and installs the debug APK on the emulator.
# Usage:
#   scripts/install_debug_apk.sh           → installs the existing APK only
#   scripts/install_debug_apk.sh --build   → builds, then installs

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(dirname "$SCRIPT_DIR")"
APK="$REPO_DIR/build/app/outputs/flutter-apk/app-debug.apk"
SERIAL="${SERIAL:-emulator-5554}"
ANDROID_HOME="${ANDROID_HOME:-$HOME/.local/share/android-sdk}"
ANDROID_SDK_ROOT="$ANDROID_HOME"
FLUTTER="${FLUTTER:-$HOME/.local/share/flutter-sdk/flutter/bin/flutter}"

export ANDROID_HOME ANDROID_SDK_ROOT

BUILD=false
for arg in "$@"; do
    [ "$arg" = "--build" ] && BUILD=true
done

# Check that the emulator is ready
if ! adb -s "$SERIAL" get-state 2>/dev/null | grep -q "device"; then
    echo "[install] ERROR: $SERIAL is unavailable. Run start_android_lab.sh first."
    exit 1
fi

if $BUILD; then
    echo "[install] Building the debug APK..."
    cd "$REPO_DIR"
    "$FLUTTER" build apk --debug
fi

if [ ! -f "$APK" ]; then
    echo "[install] ERROR: APK not found at $APK"
    echo "[install] Run with --build or build the APK first with: flutter build apk --debug"
    exit 1
fi

APK_SIZE=$(du -sh "$APK" | cut -f1)
echo "[install] Installing $APK ($APK_SIZE) on $SERIAL..."

adb -s "$SERIAL" install -r "$APK"

echo "[install] Installed. To launch the app:"
echo "[install]   argent run launch-app --udid $SERIAL --bundleId com.hermesagent.hermes_android"
