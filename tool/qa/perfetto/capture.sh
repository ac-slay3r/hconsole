#!/usr/bin/env bash

set -euo pipefail

readonly SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=common.sh
source "${SCRIPT_DIR}/common.sh"

usage() {
  printf '%s\n' \
    'Usage: capture.sh --output-dir DIR --apk APK --launch-receipt FILE' \
    '                  --route phone|server' \
    '                  --scenario normal|barge-in|stop|exit' \
    '                  [--serial SERIAL] [--duration-seconds N]' \
    '' \
    'DIR is required. N must be between 10 and 300; default: 90.' \
    'Does not install, launch, stop, or restart the app or device.'
}

serial="${HERMES_QA_SERIAL:-$PERFETTO_DEFAULT_SERIAL}"
output_dir=''
apk=''
launch_receipt=''
route=''
scenario=''
duration_seconds=90
while (($# > 0)); do
  case "$1" in
    --output-dir)
      (($# >= 2)) || perfetto_die 'missing value for --output-dir'
      output_dir="$2"
      shift 2
      ;;
    --apk)
      (($# >= 2)) || perfetto_die 'missing value for --apk'
      apk="$2"
      shift 2
      ;;
    --launch-receipt)
      (($# >= 2)) || perfetto_die 'missing value for --launch-receipt'
      launch_receipt="$2"
      shift 2
      ;;
    --route)
      (($# >= 2)) || perfetto_die 'missing value for --route'
      route="$2"
      shift 2
      ;;
    --scenario)
      (($# >= 2)) || perfetto_die 'missing value for --scenario'
      scenario="$2"
      shift 2
      ;;
    --serial)
      (($# >= 2)) || perfetto_die 'missing value for --serial'
      serial="$2"
      shift 2
      ;;
    --duration-seconds)
      (($# >= 2)) || perfetto_die 'missing value for --duration-seconds'
      duration_seconds="$2"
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

[[ -n "$output_dir" ]] || perfetto_die '--output-dir is required'
[[ -n "$apk" ]] || perfetto_die '--apk is required'
[[ -f "$apk" ]] || perfetto_die "local APK does not exist: ${apk}"
[[ "$apk" != *$'\n'* ]] || perfetto_die 'the APK path contains a newline'
[[ -n "$launch_receipt" ]] || perfetto_die '--launch-receipt is required'
[[ -r "$launch_receipt" ]] ||
  perfetto_die "cannot read the launch receipt: ${launch_receipt}"
case "$route" in
  phone | server) ;;
  *) perfetto_die '--route must be phone or server' ;;
esac
case "$scenario" in
  normal | barge-in | stop | exit) ;;
  *) perfetto_die '--scenario must be normal, barge-in, stop, or exit' ;;
esac
[[ "$duration_seconds" =~ ^[0-9]+$ ]] ||
  perfetto_die '--duration-seconds must be an integer'
((duration_seconds >= 10 && duration_seconds <= 300)) ||
  perfetto_die '--duration-seconds must be between 10 and 300'
perfetto_validate_serial "$serial"
adb_bin="$(perfetto_resolve_adb)"
readonly adb_bin
timeout_bin="$(command -v timeout || true)"
[[ -n "$timeout_bin" && -x "$timeout_bin" ]] ||
  perfetto_die 'timeout(1) was not found; it is required to bound host capture'
readonly timeout_bin

mkdir -p -- "$output_dir"
output_dir="$(cd -- "$output_dir" && pwd -P)"
[[ "$output_dir" != '/' ]] || perfetto_die 'the output directory cannot be /'

readonly rendered_config="${output_dir}/config.textproto"
readonly trace_file="${output_dir}/trace.pftrace"
readonly capture_stderr="${output_dir}/capture.stderr"
readonly doctor_report="${output_dir}/doctor.txt"
readonly verification_report="${output_dir}/verification.txt"
readonly metadata_file="${output_dir}/metadata.txt"

for reserved in \
  "$rendered_config" \
  "$trace_file" \
  "$capture_stderr" \
  "$doctor_report" \
  "$verification_report" \
  "$metadata_file"; do
  [[ ! -e "$reserved" ]] ||
    perfetto_die "refusing to overwrite existing output: ${reserved}"
done

"${SCRIPT_DIR}/doctor.sh" --serial "$serial" | tee "$doctor_report"

apk_dir="$(cd -- "$(dirname -- "$apk")" && pwd -P)"
apk_path="${apk_dir}/$(basename -- "$apk")"
apk_sha256="$(sha256sum "$apk_path" | awk '{print $1}')"
apk_size_bytes="$(stat -c '%s' -- "$apk_path")"

device_fingerprint="$($adb_bin -s "$serial" shell getprop ro.build.fingerprint 2>/dev/null | tr -d '\r\n')"
[[ -n "$device_fingerprint" ]] || perfetto_die 'could not read ro.build.fingerprint'

package_uid_output="$($adb_bin -s "$serial" shell cmd package list packages -U "$PERFETTO_PACKAGE" 2>/dev/null | tr -d '\r')"
if [[ "$package_uid_output" =~ uid:([0-9]+) ]]; then
  target_uid="${BASH_REMATCH[1]}"
else
  perfetto_die "could not resolve UID for ${PERFETTO_PACKAGE}"
fi
target_app_id=$((target_uid % 100000))

pid_output="$($adb_bin -s "$serial" shell pidof "$PERFETTO_PACKAGE" 2>/dev/null | tr -d '\r' || true)"
read -r -a target_pids <<<"$pid_output"
if ((${#target_pids[@]} != 1)) || [[ ! "${target_pids[0]:-}" =~ ^[0-9]+$ ]]; then
  perfetto_die \
    "expected one active PID for ${PERFETTO_PACKAGE}; got: ${pid_output:-none}"
fi
target_pid="${target_pids[0]}"

receipt_package="$(perfetto_metadata_value "$launch_receipt" package || true)"
receipt_serial="$(perfetto_metadata_value "$launch_receipt" serial || true)"
receipt_fingerprint="$(perfetto_metadata_value "$launch_receipt" device_fingerprint || true)"
receipt_uid="$(perfetto_metadata_value "$launch_receipt" uid || true)"
receipt_pid="$(perfetto_metadata_value "$launch_receipt" pid || true)"
receipt_proc_start_ticks="$(perfetto_metadata_value "$launch_receipt" proc_start_ticks || true)"
receipt_opt_in="$(perfetto_metadata_value "$launch_receipt" trace_systrace || true)"
[[ "$receipt_package" == "$PERFETTO_PACKAGE" ]] || perfetto_die 'launch receipt: package does not match'
[[ "$receipt_serial" == "$serial" ]] || perfetto_die 'launch receipt: serial does not match'
[[ "$receipt_fingerprint" == "$device_fingerprint" ]] ||
  perfetto_die 'launch receipt: fingerprint does not match'
[[ "$receipt_uid" == "$target_uid" ]] || perfetto_die 'launch receipt: UID does not match'
[[ "$receipt_pid" == "$target_pid" ]] || perfetto_die 'launch receipt: PID does not match'
current_proc_stat="$($adb_bin -s "$serial" shell cat "/proc/${target_pid}/stat" 2>/dev/null || true)"
current_proc_fields="${current_proc_stat##*) }"
read -r -a current_fields <<<"$current_proc_fields"
current_proc_start_ticks="${current_fields[19]:-}"
[[ "$receipt_proc_start_ticks" =~ ^[0-9]+$ ]] ||
  perfetto_die 'launch receipt: invalid proc_start_ticks'
[[ "$receipt_proc_start_ticks" == "$current_proc_start_ticks" ]] ||
  perfetto_die 'launch receipt: the PID was reused or the process restarted'
[[ "$receipt_opt_in" == 'true' ]] || perfetto_die 'launch receipt: missing trace_systrace=true'
launch_receipt_sha256="$(sha256sum "$launch_receipt" | awk '{print $1}')"

process_status="$($adb_bin -s "$serial" shell cat "/proc/${target_pid}/status" 2>/dev/null || true)"
process_uid="$(awk '$1 == "Uid:" { print $2; exit }' <<<"$process_status")"
[[ "$process_uid" == "$target_uid" ]] ||
  perfetto_die "package UID (${target_uid}) and process UID (${process_uid:-missing}) do not match"

installed_apk_output="$($adb_bin -s "$serial" shell pm path "$PERFETTO_PACKAGE" 2>/dev/null | tr -d '\r')"
installed_apk_path="${installed_apk_output#package:}"
[[ -n "$installed_apk_path" && "$installed_apk_path" != "$installed_apk_output" ]] ||
  perfetto_die 'could not resolve the installed APK'

package_dump="$($adb_bin -s "$serial" shell dumpsys package "$PERFETTO_PACKAGE" 2>/dev/null)"
installed_version_name="$(awk -F= '/versionName=/ { print $2; exit }' <<<"$package_dump")"
version_code_line="$(awk '/versionCode=/ { print; exit }' <<<"$package_dump")"
if [[ "$version_code_line" =~ versionCode=([0-9]+) ]]; then
  installed_version_code="${BASH_REMATCH[1]}"
else
  perfetto_die 'could not resolve versionCode for the installed package'
fi

duration_ms=$((duration_seconds * 1000))
capture_watchdog_seconds=$((duration_seconds + 30))
sed \
  -e "s/@DURATION_MS@/${duration_ms}/g" \
  -e "s/@PACKAGE@/${PERFETTO_PACKAGE}/g" \
  "${SCRIPT_DIR}/qa_profile.textproto.in" >"$rendered_config"
if grep -Eq '@[A-Z0-9_]+@' "$rendered_config"; then
  perfetto_die 'config.textproto contains unresolved placeholders'
fi

started_utc="$(date -u +'%Y-%m-%dT%H:%M:%SZ')"
config_sha256="$(sha256sum "$rendered_config" | awk '{print $1}')"
capture_id="$(
  printf '%s\0' \
    "$PERFETTO_PACKAGE" "$serial" "$started_utc" "$config_sha256" \
    "$apk_sha256" "$target_uid" "$target_pid" "$route" "$scenario" |
    sha256sum | awk '{print substr($1, 1, 16)}'
)"
printf '%s\n' \
  "capture_id=${capture_id}" \
  "package=${PERFETTO_PACKAGE}" \
  "serial=${serial}" \
  "device_fingerprint=${device_fingerprint}" \
  "route=${route}" \
  "scenario=${scenario}" \
  "target_uid=${target_uid}" \
  "target_app_id=${target_app_id}" \
  "target_pid=${target_pid}" \
  "proc_start_ticks=${current_proc_start_ticks}" \
  "launch_receipt_sha256=${launch_receipt_sha256}" \
  "apk_file=$(basename -- "$apk_path")" \
  "apk_size_bytes=${apk_size_bytes}" \
  "apk_sha256=${apk_sha256}" \
  "installed_apk_path=${installed_apk_path}" \
  "installed_version_name=${installed_version_name}" \
  "installed_version_code=${installed_version_code}" \
  "duration_seconds=${duration_seconds}" \
  "host_watchdog_seconds=${capture_watchdog_seconds}" \
  "started_utc=${started_utc}" \
  "config_sha256=${config_sha256}" >"$metadata_file"

printf 'Capturing %d seconds to %s...\n' "$duration_seconds" "$trace_file"
# `adb exec-out` does not reliably carry stdin on adb 37/Android 17 and
# can leave Perfetto blocked in n_tty_read before it reads the config. A shell
# without a PTY preserves stdin, binary stdout, and the remote exit status.
# `exec` ties Perfetto to the connection so stopping adb leaves no parent shell.
set +e
"$timeout_bin" --verbose --signal=TERM --kill-after=10s \
  "${capture_watchdog_seconds}s" \
  "$adb_bin" -s "$serial" shell -T \
  exec perfetto --txt -c - -o - \
  <"$rendered_config" >"$trace_file" 2>"$capture_stderr"
capture_status=$?
set -e
case "$capture_status" in
  0) ;;
  124 | 137)
    perfetto_die \
      "capture exceeded the ${capture_watchdog_seconds}s host timeout; inspect ${capture_stderr}"
    ;;
  *)
    perfetto_die \
      "Perfetto capture failed (exit ${capture_status}); inspect ${capture_stderr}"
    ;;
esac
[[ -s "$trace_file" ]] || perfetto_die 'Perfetto produced an empty trace'

trace_sha256="$(sha256sum "$trace_file" | awk '{print $1}')"
ended_utc="$(date -u +'%Y-%m-%dT%H:%M:%SZ')"
pid_at_end="$($adb_bin -s "$serial" shell pidof "$PERFETTO_PACKAGE" 2>/dev/null | tr -d '\r' || true)"
printf '%s\n' \
  "ended_utc=${ended_utc}" \
  "pid_at_end=${pid_at_end:-none}" \
  "trace_sha256=${trace_sha256}" >>"$metadata_file"
printf 'Trace captured: %s\n' "$trace_file"

set +e
"${SCRIPT_DIR}/verify_trace.sh" \
  --trace "$trace_file" \
  --metadata "$metadata_file" 2>&1 |
  tee "$verification_report"
verify_status=${PIPESTATUS[0]}
set -e

case "$verify_status" in
  0)
    printf 'Verified capture and instrumentation. Performance QA is separate.\n'
    ;;
  2)
    printf 'Capture complete; verification is PENDING because trace_processor_shell is unavailable.\n' >&2
    exit 2
    ;;
  *)
    perfetto_die "the trace failed the Hermes instrumentation check; inspect ${verification_report}"
    ;;
esac
