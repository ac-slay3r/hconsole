# Perfetto voice harness (qaProfile)

This harness captures performance for `cool.n0thing.hcon.qa` without
installing an APK, rebooting the Pixel, force-stopping the app, or changing
system-wide baselines. It does not run `batterystats reset`, `gfxinfo reset`, or
`battery unplug`, and does not collect logcat. The trace contains scheduling
events, frames, resource counters, and opaque `hermes.voice.*` instrumentation
names and arguments. It does not request transcripts, text, PCM audio, session
or model information, URLs, tokens, or cookies.

Treat the trace as **local, confidential evidence**, not anonymized or suitable
for publication. `process_stats`, `sched`, Binder, and system-wide power or
wakelock sources may contain names, PIDs, and threads from Hermes, Android, or
other apps active during capture. Do not attach `trace.pftrace`, metadata, or CSV
files outside QA without a separate privacy review.

The physical device serial is not tracked in Git. Pass it with `--serial` or
`HERMES_QA_SERIAL`. The package is fixed so the harness cannot measure another app.

## Data source allowlist

The doctor discovers actual data sources only with:

```bash
adb -s "$HERMES_QA_SERIAL" shell perfetto --query --long
```

It does not use `--query-raw`, whose protobuf output would need decoding.

Required for capture:

- `linux.ftrace`
- `linux.process_stats`
- `android.surfaceflinger.frametimeline`
- `android.cpu_per_uid`
- `track_event`

Supplementary sources are marked available or PENDING depending on the Pixel and kernel:

- `android.surfaceflinger.frame`
- `android.app_wakelocks`
- `android.kernel_wakelocks`
- `android.power`
- `linux.sysfs_power`

The template requests exactly these ten sources. It does not request standalone
`android.ui.jank`; `android.surfaceflinger.frametimeline` is the canonical frame
and jank source.

## Pinned official trace processor

`trace_processor.lock` pins Google's official Perfetto `v57.2` Linux x86_64
prebuilt by tag and commit, exact LUCI path, file size, and SHA-256. The
`tools/trace_processor` bootstrap at that tag is recorded for provenance only:
it still declares `v56.1` and is not authoritative for the `v57.2` binary. The
installer downloads the pinned LUCI artifact, checks its size, hash, version,
and commit, and writes only inside `tool/qa/perfetto/.tools`. It does not use the
shared Perfetto cache in `~/.local` or modify `PATH`.

```bash
./tool/qa/perfetto/install_trace_processor.sh
./tool/qa/perfetto/install_trace_processor.sh --verify-only
```

`--verify-only` does not use the network, create `.tools`, or change permissions.
It requires an existing executable that matches the lock. Git ignores the binary
but tracks the lock and installer. The pinned path on this host is:

```text
tool/qa/perfetto/.tools/trace_processor_shell-v57.2-linux-amd64
```

## Capture and analysis workflow

Run the commands from the repository root.

1. Check the device, package, allowlist, and data sources without changing the Pixel:

```bash
./tool/qa/perfetto/doctor.sh --serial "$HERMES_QA_SERIAL"
```

2. With the app fully stopped, request an opt-in launch of the `qaProfile`
   candidate with the Dart/systrace bridge. The script fails if it finds a
   running process and never kills or restarts it. The launch receipt identifies
   the PID and is required for capture:

```bash
./tool/qa/perfetto/launch_trace_opt_in.sh \
  --serial "$HERMES_QA_SERIAL" \
  --receipt "$PWD/build/qa/perfetto/voice-server-normal/launch_receipt.txt"
```

The Activity command includes the literal `--ez trace-systrace true`. The
launcher resolves the actual MAIN/LAUNCHER component using Package Manager,
requires it to belong to the QA package, and uses `am start -n`. It does not use
the implicit `am start -p` selector, which is incompatible with Android 17.
A successful launch is not proof of instrumentation; verify the resulting trace.

3. Start a bounded capture in a directory you choose. During the 90-second
   capture, perform the identified physical-device scenario (Phone or Server
   route; normal turn, barge-in, Stop, or Exit):

```bash
./tool/qa/perfetto/capture.sh \
  --serial "$HERMES_QA_SERIAL" \
  --apk "$PWD/build/app/outputs/flutter-apk/app-qa-profile.apk" \
  --launch-receipt "$PWD/build/qa/perfetto/voice-server-normal/launch_receipt.txt" \
  --route server \
  --scenario normal \
  --duration-seconds 90 \
  --output-dir "$PWD/build/qa/perfetto/voice-server-normal"
```

The harness streams Perfetto directly to `trace.pftrace` and does not create or
delete a remote file. The output directory holds the rendered configuration,
doctor report, stderr, SHA-256 metadata, and verification results. Capture
refuses to overwrite these files.

Transport uses `adb shell -T` with closed stdin and binary stdout. It avoids
`adb exec-out` because on adb 37/Android 17 that variant can fail to deliver the
configuration, leaving Perfetto blocked in `n_tty_read`. If the remote trace
does not close, a host watchdog stops transport after the requested duration
plus 30 seconds. `metadata.txt` records the exact timeout.

4. If `trace_processor_shell` was unavailable, capture exits with status 2 and
   PENDING diagnostics but preserves the trace. Install or verify the pinned
   prebuilt, then run:

```bash
./tool/qa/perfetto/verify_trace.sh \
  --trace "$PWD/build/qa/perfetto/voice-server-normal/trace.pftrace" \
  --metadata "$PWD/build/qa/perfetto/voice-server-normal/metadata.txt" \
  --trace-processor \
    "$PWD/tool/qa/perfetto/.tools/trace_processor_shell-v57.2-linux-amd64"
```

Verification requires at least one `hermes.voice.turn` slice, its
`hermes.voice.turn_started` event, and at least two distinct `hermes.voice.*`
points. OK confirms that instrumentation is present. It does not establish a
PASS for latency, temperature, battery, audio, barge-in, or physical-device QA.

5. Generate reproducible CSVs for package/UID/PID identity, voice p50/p95/p99,
   FrameTimeline/jank, CPU scheduling and UID time, RSS/PSS/swap, power, and wakelocks:

```bash
./tool/qa/perfetto/analyze_trace.sh \
  --capture-dir "$PWD/build/qa/perfetto/voice-server-normal" \
  --output-dir "$PWD/build/qa/perfetto/voice-server-normal/metrics" \
  --trace-processor \
    "$PWD/tool/qa/perfetto/.tools/trace_processor_shell-v57.2-linux-amd64"
```

Each metric includes `sample_count` and `available`. Values remain `NULL` when
there is no evidence; missing measurements do not count as zero. Power and
kernel wakelocks provide system context within the voice window and cannot be
attributed to Hermes from this trace alone.

Both the analyzer and verifier reject an executable from an argument,
environment variable, or local path unless its size, SHA-256, version, and
commit match the lock exactly. The `trace.pftrace` SHA-256 must also match
`metadata.txt`; a substituted trace cannot pass.

The voice CSV separates three kinds of evidence:

- Offline percentiles for each `hermes.voice.*` point.
- Causal intervals, calculated only when both endpoints are present in the same
  `run_id`/turn and appear in monotonic order.
- Bounded per-turn `suffix_append_latency` and `pcm_accept_latency` summaries
  with the `count`, `dropped`, and `p50/p95/p99/max` emitted by instrumentation.

It also retains `stt_topology` and `last_above` with availability columns. A
missing topology, interval endpoint, or summary remains PENDING. Per-turn
summary percentiles are not combined because the original samples are needed
for an exact result.

6. Run the ten-minute post-Exit observation in a second terminal. It does not
   extend or block Perfetto capture, which is still capped at 300 seconds:

```bash
./tool/qa/perfetto/post_exit_observe.sh \
  --serial "$HERMES_QA_SERIAL" \
  --capture-metadata "$PWD/build/qa/perfetto/voice-server-exit/metadata.txt" \
  --output-dir "$PWD/build/qa/perfetto/voice-server-exit/post-exit"
```

Start it when you press Exit. It takes 11 read-only samples from 0 to 600
seconds. RSS/swap, PSS from `dumpsys meminfo`, and CPU from `/proc/PID/stat` are
bound to the capture PID and start time. CPU uses the Pixel's `CLK_TCK` and the
actual interval between samples. The script also records microphone AppOps,
FGS, battery and charge counter, USB, thermal status, and peak skin and CPU/SoC
temperatures, with availability fields. It does not use logcat, reset counters,
or launch, stop, or restart the app.

`post_exit_summary.txt` contains weighted mean CPU, PSS/RSS/swap, and a summary
of the last six samples (five intervals, about five minutes), including the PSS
slope and temperature delta. CPU, PSS, and power-consumption gates stay
`PENDING`: the script neither accepts nor invents a pre-voice idle baseline
at the same cadence or an equivalent unplugged window. Running it does not close T061.

## Deliberate limits

- `capture.sh` never launches the app. Keeping opt-in launch separate prevents
  unnoticed restarts during measurement.
- Capture refuses to run when required sources are missing. Unavailable
  supplementary power sources remain PENDING in the report.
- The configuration expects a `qaProfile` build with
  `HERMES_VOICE_PERF_TRACE=true`. The verifier detects a build or launch with
  no events, but cannot correct it.
- Without a sampled trace and a compatible `trace_processor_shell`, T042C stays
  PENDING even if the scripts and SQL pass static checks.
- The lock targets `linux-amd64`. Add and review a separate official entry for
  another host; do not reuse this binary.
- Traces and CSVs stay local and confidential because they include system
  process and thread context even without conversation content.
- Perfetto alone cannot establish the cause of thermal changes. Record
  temperature, USB charging, ambient conditions, and post-Exit observations separately.
- Some Android builds may not expose PSS, skin or CPU/SoC sensors, or the charge
  counter. Keep `available=0`/`NA`; do not substitute RSS, battery temperature, or zero.
- Capture records the local APK's name, size, and SHA-256, plus the device
  fingerprint, installed version, UID, and PID. This does not establish that the
  installed and local APK are byte-identical; verify that at a separate install
  or release gate.
