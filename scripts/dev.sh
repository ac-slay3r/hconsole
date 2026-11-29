#!/usr/bin/env bash
# dev.sh — full development workflow: build (optional) → install → launch → interactive scrcpy
#
# Usage:
#   scripts/dev.sh              → installs the existing APK, launches the app, and opens scrcpy
#   scripts/dev.sh --build      → builds first, then installs, launches, and opens scrcpy
#   scripts/dev.sh --build --no-scrcpy  → builds, installs, and launches without opening a window
#
# Equivalent to running these steps in order:
#   scripts/install_debug_apk.sh [--build]
#   argent run launch-app ...
#   scripts/open_scrcpy.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(dirname "$SCRIPT_DIR")"
APK="$REPO_DIR/build/app/outputs/flutter-apk/app-debug.apk"
SERIAL="${SERIAL:-emulator-5554}"
BUNDLE_ID="com.hermesagent.hermes_android"
ANDROID_HOME="${ANDROID_HOME:-$HOME/.local/share/android-sdk}"
ANDROID_SDK_ROOT="$ANDROID_HOME"
FLUTTER="${FLUTTER:-$HOME/.local/share/flutter-sdk/flutter/bin/flutter}"

export ANDROID_HOME ANDROID_SDK_ROOT

BUILD=false
OPEN_SCRCPY=true

for arg in "$@"; do
    case "$arg" in
        --build)      BUILD=true ;;
        --no-scrcpy)  OPEN_SCRCPY=false ;;
    esac
done

# ── 0. Check emulator ────────────────────────────────────────────────────
if ! adb -s "$SERIAL" get-state 2>/dev/null | grep -q "device"; then
    echo "[dev] Emulator $SERIAL not detected; starting the lab..."
    "$SCRIPT_DIR/start_android_lab.sh"
fi

# ── 1. Build (optional) ──────────────────────────────────────────────────────
if $BUILD; then
    echo "[dev] Building the debug APK..."
    cd "$REPO_DIR"
    "$FLUTTER" build apk --debug
fi

if [ ! -f "$APK" ]; then
    echo "[dev] ERROR: APK not found at $APK"
    echo "[dev] Run with --build to build the APK first."
    exit 1
fi

# ── 2. Install ───────────────────────────────────────────────────────────────
APK_SIZE=$(du -sh "$APK" | cut -f1)
echo "[dev] Installing $APK ($APK_SIZE) on $SERIAL..."
adb -s "$SERIAL" install -r "$APK"
echo "[dev] Installed."

# ── 3. Launch the app ─────────────────────────────────────────────────────────────
echo "[dev] Launching $BUNDLE_ID on $SERIAL..."
adb -s "$SERIAL" shell monkey -p "$BUNDLE_ID" -c android.intent.category.LAUNCHER 1 \
    > /dev/null 2>&1 \
    || adb -s "$SERIAL" shell am start \
        -n "${BUNDLE_ID}/${BUNDLE_ID}.MainActivity" \
        > /dev/null 2>&1 \
    || true

sleep 1
echo "[dev] App launched."

# ── 4. Open interactive scrcpy ───────────────────────────────────────────────
if $OPEN_SCRCPY; then
    echo "[dev] Opening interactive scrcpy..."
    "$SCRIPT_DIR/open_scrcpy.sh"
    echo "[dev] Use the scrcpy window to interact with the app."
    echo "[dev] Controls: click=tap · drag=swipe · Ctrl+H=Home · Ctrl+Z=Back"
else
    echo "[dev] Skipping scrcpy (--no-scrcpy)."
    echo "[dev] To open it later: scripts/open_scrcpy.sh"
fi
