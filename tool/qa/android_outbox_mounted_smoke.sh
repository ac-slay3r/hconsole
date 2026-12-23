#!/usr/bin/env bash
# Use as the --flutter adapter for hermes_compatibility_smoke.py --surface
# shared. It runs the disposable mounted fixture on an Android emulator.
set -euo pipefail
serial=${HCONSOLE_QA_ANDROID_SERIAL:?Set the disposable Android emulator serial}
[[ $serial == emulator-* ]]
[[ ${HCONSOLE_QA_SHARED_DASHBOARD:-0} == 1 ]]
port=${HCONSOLE_QA_DASHBOARD_PORT:?Missing fixture port}
password=${HCONSOLE_QA_DASHBOARD_PASSWORD:?Missing synthetic fixture password}
[[ $port =~ ^[0-9]+$ && $password =~ ^fixture-[0-9a-f]{64}$ ]]
export HOME=${HCONSOLE_QA_ANDROID_HOME:?Missing Android launcher home}
cli=$HOME/.local/bin/android-dev
adb=("$cli" adb -s "$serial")
[[ $("${adb[@]}" shell getprop sys.boot_completed) == 1 ]]
pkg=cool.n0thing.hcon.qa
activity=$pkg/com.hermesagent.hermes_android.MainActivity
"$cli" flutter build apk --debug --flavor qa --no-pub \
    --target tool/qa/transactional_outbox_android_probe.dart \
    --dart-define=HCONSOLE_OUTBOX_PROBE=wire \
    --dart-define=HCONSOLE_OUTBOX_PORT="$port" \
    --dart-define=HCONSOLE_OUTBOX_TEST_PASSWORD="$password"
"${adb[@]}" reverse "tcp:$port" "tcp:$port"
trap '"${adb[@]}" reverse --remove "tcp:$port" >/dev/null 2>&1 || true' EXIT
# The fixture can use a different debug key than another disposable QA lane.
# Only this explicit emulator serial and the QA application ID are touched.
if [[ -n $("${adb[@]}" shell pm path "$pkg") ]]; then
    "${adb[@]}" uninstall "$pkg"
fi
"${adb[@]}" install build/app/outputs/flutter-apk/app-qa-debug.apk

wait_for_marker() {
    local pid=$1 marker=$2 records
    for _ in {1..25}; do
        records=$("${adb[@]}" logcat -d --pid "$pid" -s flutter:I AndroidRuntime:E)
        if grep -qE 'OUTBOX_NATIVE_PROBE_FAILED|FATAL EXCEPTION' <<< "$records"; then
            printf '%s\n' "$records" >&2
            return 1
        fi
        if grep -F "$marker" <<< "$records"; then return 0; fi
        sleep 1
    done
    printf '%s\n' "$records" >&2
    return 1
}

"${adb[@]}" shell am start -W -n "$activity"
old=$("${adb[@]}" shell pidof "$pkg")
wait_for_marker "$old" OUTBOX_ANDROID_MOUNTED_WIRE_ACCEPTED_ACK_NOT_SAVED
"${adb[@]}" shell am force-stop "$pkg"
[[ -z $("${adb[@]}" shell pidof "$pkg" || true) ]]
"${adb[@]}" shell am start -W -n "$activity"
new=$("${adb[@]}" shell pidof "$pkg")
[[ -n $new && $old != "$new" ]]
printf 'Android process %s -> %s\n' "$old" "$new"
wait_for_marker "$new" OUTBOX_ANDROID_MOUNTED_CRASH_ORPHAN_WIRE_VERIFIED
