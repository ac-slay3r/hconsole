# Upstream contract (Hermes Agent / Nous)

Hermes Console is a **client** for a self-hosted third-party agent, Hermes Agent
from Nous Research. Changes to its API, CLI, installer, or ports may require
changes in the app. This document maps those dependencies to the code that owns
them.

**Fail gracefully.** If an upstream capability is missing, show an honest
“unavailable” or “requires X” state instead of crashing. See
[Architecture](ARCHITECTURE.md) for the app’s design boundaries. Verify endpoint
changes against the upstream implementation; do not guess endpoint names.

---

## 1. Ports and endpoints (loopback / network)

| Component | Value | In code |
|---|---|---|
| Gateway (API server, Bearer) | `:8642` | `AgentRuntimeConsts.localGatewayPort`; `SavedConnection.baseUrl` |
| Dashboard / Admin (web API) | `:9119` | `AgentRuntimeConsts.localDashboardPort`; `dashboardUrl` |
| Mobile Bridge | `:9131` (derived from the host) | `BridgeManager.derivedBridgeUrl` |
| Installation progress (local) | `:8643` | `AgentRuntimeConsts.localInstallPort` |

If Hermes changes a default port, update the corresponding constant.

## 2. Dashboard API usage

`DashboardClient` / `ConnectionManager` read the session token from the HTML
(`window.__HERMES_SESSION_TOKEN__`) and send it in `X-Hermes-Session-Token`.
The app uses `/api/status`, `/api/profiles` (+`/{name}/soul`, POST/PATCH/
DELETE), `/api/skills`, `/api/model/info|options|set`, `/api/cron/jobs`,
`/api/logs`, `/api/config`, `/api/env`, and `/api/sessions`. Profile scoping uses
`?profile=`. For endpoint name or shape changes, search `connection_manager.dart`
for `apiGet/apiPost('...')`.

**The main model is not isolated by profile.** `POST /api/model/set?profile=X`
changes the model of the single running Gateway. The app asks for confirmation
in `profiles_screen` and `models_screen`. This behavior comes from Hermes.

## 3. Gateway API (Bearer = `API_SERVER_KEY`)

`/v1/runs` (+`/{id}`, `/{id}/approval`), `/v1/capabilities`, `/v1/skills`,
`/v1/toolsets`, and chat SSE. The Gateway does not list runs (405) or retain them
after completion (404 expired). `RunRegistry` keeps the local record.

## 4. Mobile Bridge (`bridge/hermes_bridge.py`)

Automatic provisioning uses `API_SERVER_KEY` (`POST /bridge/provision`). The
Bridge token persists across restarts. The Bridge manages skills, SOUL, memory,
and cron.

**Skill commands** must use the Hermes CLI, not `npx skills`. The latter can
report success without updating the Hermes skill store. Use:

- Install: `hermes skills install --yes <owner/repo>`
- Remove: `hermes skills uninstall <name>` (prompts `[y/N]`, with no `--yes`
  flag; pass `"y"` on stdin). Cancellation also returns `rc=0`, so check for
  `"Uninstalled"`. See `skills_install` and `skills_remove` in `hermes_bridge.py`.

Run the Dashboard as a **systemd service** (`hermes-dashboard.service`), not as a
manual process, or `hermes update` will stop it. The Gateway and Bridge already
run as services.

## 5. Local agent installer

| Component | Value | In code |
|---|---|---|
| Installer URL | `hermes-agent.nousresearch.com/install.sh` | `AgentRuntimeConsts.installerUrl` |
| Wrapper (serves logs on localhost) | — | `AgentRuntimeConsts.installWrapperCommand` |
| Stages (log parsing) | Keywords | `_stages` in `local_install_screen.dart` |

Completion does **not** depend on log parsing. The app detects it when the
agent responds on `localhost:8642` (`isAgentRunning`). If the installer changes
its output, the progress stages may become inaccurate, but completion detection
still works. To update the progress stages, change only `_stages`.

The preflight checks (`_init`) require a 64-bit ABI, about 3 GB of available space
(`deviceInfo().freeDiskBytes`, via native `StatFs` in `MainActivity.kt`), and
network access (`installerReachable()`). `_friendlyError` handles space, network,
libcrypto, and Rust errors.

## 5b. On-device neural voice (TTS, Hugging Face models)

Neural speech synthesis can run entirely on-device, without a cloud service
or key, using `sherpa_onnx` and a Piper/VITS model downloaded at runtime.

| Component | Value | In code |
|---|---|---|
| Voice catalog (Spanish) | id/url/dirName/onnxFile | `kNeuralVoices` in `tts_model_manager.dart` |
| Model source | sherpa-onnx `tts-models` release (.tar.bz2) | `_ttsRelease` |
| Synthesis engine | `OnDeviceNeuralTtsEngine` | `tts_engine.dart` |

Each voice is a single `.tar.bz2` archive with `<voz>.onnx`, `tokens.txt`, and
`espeak-ng-data/`. The app shows download progress, writes to disk, and extracts
the archive in an isolate (`_extractTarBz2`, bzip2+tar via `package:archive`). If
the selected voice is not installed, `VoiceService._buildOnnxEngine` falls back
to system speech (`DeviceTtsEngine`). To add a voice, add a `kNeuralVoices` entry
and verify that the release URL exists and that `dirName` and `onnxFile` match
the archive. The plugin supplies `libonnxruntime.so` and `libsherpa-onnx-*.so`,
which add about 30 MB per ABI. See [Release distribution](RELEASE_DISTRIBUTION.md)
for channel and artifact constraints.

## 6. Termux

`RUN_COMMAND` requires `allow-external-apps=true` in
`~/.termux/termux.properties`. Android sandboxing prevents the app from changing
this setting, so it guides the user once. Install `com.termux` from F-Droid
(`f-droid.org/packages/com.termux/`), not the obsolete Google Play build.

---

## What to change when Hermes changes

- Dashboard endpoint → `connection_manager.dart`.
- Bridge skill command → `bridge/hermes_bridge.py` (`_hermes()`).
- Installer URL → `AgentRuntimeConsts.installerUrl`.
- Installer progress text → `_stages` (does not block completion).
- Port → `AgentRuntimeConsts` / `BridgeManager`.
- Payload shape → the corresponding `*.fromJson` (parse defensively).
