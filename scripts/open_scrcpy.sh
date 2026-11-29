#!/usr/bin/env bash
# open_scrcpy.sh — opens an interactive emulator window.
# Requires a running emulator (run start_android_lab.sh first).
#
# Usage:
#   scripts/open_scrcpy.sh              → interactive (click or swipe in the window)
#   scripts/open_scrcpy.sh --view-only  → view only (no touch input)
#
# Interactive controls:
#   Left click = tap | Drag = swipe | Scroll = scroll
#   Ctrl+H = Home | Ctrl+Z = Back | Ctrl+A = Recents

set -euo pipefail

# Let scrcpy open a window even when the terminal does not inherit the graphical environment.
if [ -z "${DISPLAY:-}" ] && [ -z "${WAYLAND_DISPLAY:-}" ]; then
    # Try to detect the active user's graphical session.
    _USER="${USER:-$(id -un)}"
    _DBUS=$(grep -z DBUS_SESSION_BUS_ADDRESS /proc/$(pgrep -u "$_USER" -n)/environ 2>/dev/null | tr -d '\0' | cut -d= -f2-) || true
    [ -n "$_DBUS" ] && export DBUS_SESSION_BUS_ADDRESS="$_DBUS"
    # Fall back to known Wayland/X11 values.
    export WAYLAND_DISPLAY="${WAYLAND_DISPLAY:-wayland-1}"
    export DISPLAY="${DISPLAY:-:0}"
fi

SERIAL="emulator-5554"
WIDTH="390"
HEIGHT="844"
VIEW_ONLY=false

for arg in "$@"; do
    case "$arg" in
        --view-only) VIEW_ONLY=true ;;
        emulator-*) SERIAL="$arg" ;;
        [0-9]*x[0-9]*) WIDTH="${arg%x*}"; HEIGHT="${arg#*x}" ;;
    esac
done

# Check that the emulator is available.
if ! adb -s "$SERIAL" get-state 2>/dev/null | grep -q "device"; then
    echo "[scrcpy] ERROR: $SERIAL is unavailable. Run start_android_lab.sh first."
    exit 1
fi

# Close the previous instance if it exists.
if pgrep -x scrcpy > /dev/null 2>&1; then
    echo "[scrcpy] Closing the previous scrcpy instance..."
    pkill -x scrcpy
    sleep 1
fi

if $VIEW_ONLY; then
    TITLE="Hermes Android · Lab (view only)"
    EXTRA_FLAGS="--no-control"
    echo "[scrcpy] View-only mode: the window does not send touch input."
else
    TITLE="Hermes Android · Lab"
    EXTRA_FLAGS=""
    echo "[scrcpy] Interactive mode: click or swipe in the window to control the emulator."
fi

echo "[scrcpy] Opening a ${WIDTH}x${HEIGHT} window for $SERIAL..."

# shellcheck disable=SC2086
scrcpy \
    -s "$SERIAL" \
    --window-title "$TITLE" \
    --window-width "$WIDTH" \
    --window-height "$HEIGHT" \
    --always-on-top \
    --no-audio \
    --video-codec=h264 \
    $EXTRA_FLAGS \
    &

SCRCPY_PID=$!
disown "$SCRCPY_PID"   # detach from the shell so the window survives terminal closure

echo "[scrcpy] PID: $SCRCPY_PID — window open."
echo "[scrcpy] To close: pkill scrcpy   (or run stop_android_lab.sh)"
