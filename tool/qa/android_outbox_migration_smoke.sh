#!/usr/bin/env bash
# Run only on a disposable emulator, with the migration-crash QA APK built.
set -euo pipefail
serial=${1:?Specify a disposable emulator serial}
[[ $serial =~ ^emulator-[0-9]+$ ]]
cli=$HOME/.local/bin/android-dev
adb=("$cli" adb -s "$serial")
[[ $("${adb[@]}" shell getprop sys.boot_completed) == 1 ]]
pkg=cool.n0thing.hcon.qa
activity=$pkg/com.hermesagent.hermes_android.MainActivity
apk=${2:-build/app/outputs/flutter-apk/app-qa-debug.apk}
if [[ -n $("${adb[@]}" shell pm path "$pkg") ]]; then
    "${adb[@]}" uninstall "$pkg"
fi
"${adb[@]}" install "$apk"

wait_for_marker() {
    local pid=$1 marker=$2 logs
    for _ in {1..30}; do
        logs=$("${adb[@]}" logcat -d --pid "$pid" -s OutboxQa:I flutter:I AndroidRuntime:E)
        if grep -qE 'OUTBOX_NATIVE_PROBE_FAILED|FATAL EXCEPTION' <<< "$logs"; then
            printf '%s\n' "$logs" >&2
            return 1
        fi
        if grep -F "$marker" <<< "$logs"; then return 0; fi
        sleep 1
    done
    printf '%s\n' "$logs" >&2
    return 1
}

start() { "${adb[@]}" shell am start -W -n "$activity" >&2; "${adb[@]}" shell pidof "$pkg"; }
stop() { "${adb[@]}" shell am force-stop "$pkg"; [[ -z $("${adb[@]}" shell pidof "$pkg" || true) ]]; }

pid_before=$(start)
wait_for_marker "$pid_before" OUTBOX_QA_KEY_CREATED_BEFORE_SQLITE_COMMIT
stop
pid_retry=$(start)
[[ $pid_before != "$pid_retry" ]]
wait_for_marker "$pid_retry" OUTBOX_QA_RESTARTED_INITIAL_MIGRATION
stop
# Deliberately simulate database loss while keeping the independent seal and
# the stale encrypted legacy outbox. Only the disposable QA app is affected.
"${adb[@]}" shell run-as "$pkg" test -f no_backup/turn-outbox-v1.sqlite
"${adb[@]}" shell run-as "$pkg" rm -f no_backup/turn-outbox-v1.sqlite no_backup/turn-outbox-v1.sqlite-journal no_backup/turn-outbox-v1.sqlite-wal no_backup/turn-outbox-v1.sqlite-shm
"${adb[@]}" shell run-as "$pkg" test ! -f no_backup/turn-outbox-v1.sqlite
pid_loss=$(start)
[[ $pid_retry != "$pid_loss" ]]
wait_for_marker "$pid_loss" OUTBOX_QA_COMMITTED_DATABASE_LOSS_REFUSED
printf 'Android process IDs: %s -> %s -> %s\n' "$pid_before" "$pid_retry" "$pid_loss"
