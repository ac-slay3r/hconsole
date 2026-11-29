#!/usr/bin/env bash

set -euo pipefail

readonly SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=common.sh
source "${SCRIPT_DIR}/common.sh"

usage() {
  printf '%s\n' \
    'Usage: launch_trace_opt_in.sh --receipt FILE [--serial SERIAL]' \
    '' \
    'Launches the stopped QA package with --ez trace-systrace true.' \
    'Writes the package/UID/PID receipt required by capture.sh.' \
    'Never force-stops or restarts the process or device.'
}

serial="${HERMES_QA_SERIAL:-$PERFETTO_DEFAULT_SERIAL}"
receipt=''
while (($# > 0)); do
  case "$1" in
    --receipt)
      (($# >= 2)) || perfetto_die 'missing value for --receipt'
      receipt="$2"
      shift 2
      ;;
    --serial)
      (($# >= 2)) || perfetto_die 'missing value for --serial'
      serial="$2"
      shift 2
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      perfetto_die "unknown argument: $1"
      ;;
  esac
done

perfetto_validate_serial "$serial"
[[ -n "$receipt" ]] || perfetto_die '--receipt is required'
[[ "$receipt" != *$'\n'* ]] || perfetto_die 'the receipt path contains a newline'
receipt_parent="$(dirname -- "$receipt")"
mkdir -p -- "$receipt_parent"
receipt_parent="$(cd -- "$receipt_parent" && pwd -P)"
receipt="${receipt_parent}/$(basename -- "$receipt")"
[[ ! -e "$receipt" ]] || perfetto_die "refusing to overwrite the receipt: ${receipt}"
adb_bin="$(perfetto_resolve_adb)"
readonly adb_bin

state="$($adb_bin -s "$serial" get-state 2>/dev/null || true)"
[[ "$state" == 'device' ]] ||
  perfetto_die "device ${serial} is unavailable"

package_path="$($adb_bin -s "$serial" shell pm path "$PERFETTO_PACKAGE" 2>/dev/null | tr -d '\r' || true)"
[[ "$package_path" == package:* ]] ||
  perfetto_die "required package ${PERFETTO_PACKAGE} is not installed"

launcher_component="$($adb_bin -s "$serial" shell cmd package \
  resolve-activity --brief --components \
  -a android.intent.action.MAIN \
  -c android.intent.category.LAUNCHER \
  "$PERFETTO_PACKAGE" 2>/dev/null | tr -d '\r' || true)"
[[ -n "$launcher_component" && "$launcher_component" != *$'\n'* ]] ||
  perfetto_die 'could not resolve exactly one launcher Activity'
launcher_package="${launcher_component%%/*}"
launcher_activity="${launcher_component#*/}"
[[ "$launcher_component" == */* &&
  "$launcher_package" == "$PERFETTO_PACKAGE" ]] ||
  perfetto_die \
    "the resolved Activity does not belong to ${PERFETTO_PACKAGE}: ${launcher_component}"
[[ -n "$launcher_activity" && "$launcher_activity" != */* &&
  "$launcher_activity" =~ ^[A-Za-z0-9_.\$]+$ ]] ||
  perfetto_die "invalid launcher Activity name: ${launcher_activity}"

process_ids="$($adb_bin -s "$serial" shell pidof "$PERFETTO_PACKAGE" 2>/dev/null | tr -d '\r' || true)"
if [[ -n "$process_ids" ]]; then
  perfetto_die \
    "${PERFETTO_PACKAGE} already has a running process (${process_ids}); it will not restart automatically. Stop it explicitly and rerun this command."
fi

$adb_bin -s "$serial" shell am start -W \
  -n "$launcher_component" \
  -a android.intent.action.MAIN \
  -c android.intent.category.LAUNCHER \
  --ez trace-systrace true

launched_pid="$($adb_bin -s "$serial" shell pidof "$PERFETTO_PACKAGE" 2>/dev/null | tr -d '\r' || true)"
[[ "$launched_pid" =~ ^[0-9]+$ ]] ||
  perfetto_die "could not resolve one PID after launch: ${launched_pid:-none}"
proc_stat="$($adb_bin -s "$serial" shell cat "/proc/${launched_pid}/stat" 2>/dev/null || true)"
proc_stat_fields="${proc_stat##*) }"
read -r -a proc_fields <<<"$proc_stat_fields"
proc_start_ticks="${proc_fields[19]:-}"
[[ "$proc_start_ticks" =~ ^[0-9]+$ ]] ||
  perfetto_die 'could not determine the launched process start time'
uid_output="$($adb_bin -s "$serial" shell cmd package list packages -U "$PERFETTO_PACKAGE" 2>/dev/null | tr -d '\r')"
[[ "$uid_output" =~ uid:([0-9]+) ]] || perfetto_die 'could not resolve the UID after launch'
launched_uid="${BASH_REMATCH[1]}"
fingerprint="$($adb_bin -s "$serial" shell getprop ro.build.fingerprint 2>/dev/null | tr -d '\r\n')"
[[ -n "$fingerprint" ]] || perfetto_die 'could not resolve the fingerprint'
printf '%s\n' \
  "package=${PERFETTO_PACKAGE}" \
  "launcher_component=${launcher_component}" \
  "serial=${serial}" \
  "device_fingerprint=${fingerprint}" \
  "uid=${launched_uid}" \
  "pid=${launched_pid}" \
  "proc_start_ticks=${proc_start_ticks}" \
  'trace_systrace=true' \
  "launched_utc=$(date -u +'%Y-%m-%dT%H:%M:%SZ')" >"$receipt"

printf '%s\n' \
  "Opt-in launch requested for ${PERFETTO_PACKAGE}." \
  "Required receipt created: ${receipt}" \
  'This does not prove that Hermes instrumentation points exist; use verify_trace.sh after capture.'
