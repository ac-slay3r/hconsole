# Security policy — Hermes Mobile Client

## Principles

1. **Privacy by default**: no XPeta Lab backend, tracking, or analytics.
   Self-hosted reliability diagnostics require a build-time DSN, explicit
   consent, and disclosure in the privacy policy and Data Safety declaration.
2. **Secure by default**: HTTPS and Tailscale; never public HTTP.
3. **Least privilege**: request only the Android permissions the app needs.
4. **No secrets in code**: never put API keys, tokens, or passwords in the repo.

---

## Network and connectivity

### Connection rules

- **Tailscale preferred**: use a private Tailscale network when possible.
- **Direct LAN**: acceptable on a trusted local network.
- **HTTPS with a custom certificate**: acceptable with a trust anchor configured in the app.
- **HTTP over the public internet**: prohibited. Cleartext is for private connections only.

### usesCleartextTraffic

The main manifest keeps `usesCleartextTraffic="false"`. Android does not allow
CIDR exceptions in `network_security_config`, so the release enables cleartext
at the platform level for arbitrary LAN and Tailscale IPs. All app network
clients first enforce `TransportPrivacy.requireAllowed`:

- HTTPS/WSS: allowed.
- HTTP/WS: allowed only for loopback, RFC1918, Tailscale/CGNAT, MagicDNS, and
  local names.
- Public HTTP/WS: blocked at runtime. Accepting a warning does not override it.

This boundary also covers auxiliary paths: Gateway/Dashboard/Bridge diagnostics,
cron history, status panel and manager, static Bridge provisioning, background
watch and approvals, and configurable STT/TTS/OlliteRT/OpenAI-compatible
providers. Stale or corrupt persisted entries are discarded before reading
credentials. LAN, Tailscale, loopback, and HTTPS/WSS remain supported.

Custom REST TTS applies the same boundary to its full URL: HTTPS on the public
internet, or HTTP only over LAN, Tailscale, or loopback. The authentication header
is created in memory and never included in errors.

These layers support private self-hosting without allowing public cleartext
connections to carry keys, prompts, or files.

### Do not expose the Gateway publicly

- Never expose the Hermes Gateway on a public internet port without authentication.
- On a VPS, put Hermes behind a reverse proxy with TLS and authentication.
- The app does not facilitate or guide public exposure.

---

## Secret storage

### API key

**Current implementation**: stored with `flutter_secure_storage` and Android
Keystore. The in-memory cache is not persisted.

**Permanent requirements**:
- Keep the API key out of logs, crash reports, and backups.
- Do not set `android:allowBackup="true"`; keep it `false`.

### Storage by data type

| Data | Storage | Reason |
|---|---|---|
| API key | flutter_secure_storage | Secret; Keystore |
| Mobile Bridge token | flutter_secure_storage | Per-instance secret; Keystore |
| Remote STT/TTS keys or token | flutter_secure_storage | Secret; Keystore |
| Gateway URL | SharedPreferences | Not secret |
| REST TTS URL/template | SharedPreferences | Non-secret configuration |
| Connection label | SharedPreferences | Not secret |
| Chat history | Local SQLite | Stays on the device |
| Theme preferences | SharedPreferences | Not secret |

### MCP, OAuth, and webhooks managed from Android

- Environment values and Bearer tokens entered when adding an MCP server live
  only in the form controllers and in the body of a single `POST /api/mcp/servers`.
  The app does not save them in preferences, the local database, or logs;
  Hermes persists them on the server through its official contract.
- Android does not edit MCP via `PUT /api/mcp/servers`. That endpoint replaces
  the entire map, and reads redact secrets, so it could erase credentials the
  phone does not know.
- The OAuth flow ID stays on the visible screen only. A user action opens the
  browser. Polling uses bounded backoff, pauses in the background, and stops
  when the screen closes.
- A webhook HMAC secret appears only in the creation receipt. The user can
  explicitly copy it to the clipboard, but the app does not retain it after
  closing the receipt or restore it from `GET /api/webhooks`.
- All MCP/webhook changes respect read-only mode and pass through App Lock before
  reaching the Dashboard. Errors use local categories without printing remote
  details, payloads, OAuth URLs, or secrets.
- A2A is only an indicator read from `/api/messaging/platforms`. The app does not
  implement A2A transport, list peers, or store its configuration.

### Automatic component updates

- Hermes and Mobile Bridge share a single opt-in. Migration preserves a prior
  opt-in but never enables updates for users who opted into neither component.
- Automatic Bridge maintenance requires an existing, responsive Bridge with a
  version below the bundled version and a writable connection. It never installs
  an absent Bridge, never downgrades, and deduplicates concurrent checks.
- App Lock or read-only mode prevents automatic changes. Manual updates still
  require the connection and credentials already authorized by the user.
- The remote Bridge channel uses HTTPS manifest and payload URLs built into the
  app. The manifest cannot redirect to another origin. Before accepting code,
  the app validates the closed schema, build compatibility, semantic version,
  streaming bounds, size, SHA-256, UTF-8, and `VERSION`.
- Automatic maintenance never launches or auto-approves agent tools. It uses only
  `POST /bridge/self-update`, authenticated with scope `config`. The Bridge
  repeats validation, compiles, replaces the code atomically, and keeps a
  watchdog-backed rollback. Legacy versions require manual bootstrap.
- The app tries the saved per-instance Bridge token first. If the token is
  missing or rejected, it uses the trusted Gateway API key to reprovision it
  and replaces the secret in Keystore. Installations that disable
  `/bridge/provision` after setup can still update using a manually entered
  token or one received via QR.
- The legacy installer does not send the API key to the model. It reads
  `API_SERVER_KEY` on the server and fails closed if it is missing. The owner
  can still run the public setup command in their terminal.
- SHA-256 verifies consistency between manifest and payload. It is not an
  independent signature and does not protect against compromise of the GitHub
  account or repository.

---

## Android permissions

### Allowed and justified

| Permission | Justification |
|---|---|
| INTERNET | Required to connect to the Gateway |
| ACCESS_NETWORK_STATE | Retry as soon as connectivity returns |
| POST_NOTIFICATIONS | Only for local notifications |
| RECORD_AUDIO | User-initiated dictation and conversation |
| CAMERA | User-initiated QR scanning, chat photo capture, or foreground Live Vision. Vision does not record video or upload camera data. Explicitly saved My Objects views keep the chosen crop, visual reference, label and notes. The separate Saved captures gallery keeps only explicitly selected crops and labels. Crops of detected people and object crops overlapping a detected person start unselected. Overlapping object crops require individual selection, and no face template or identity is stored. Both stores are private and excluded from backup. Full frames and unsaved crops are not retained. |
| FOREGROUND_SERVICE_MICROPHONE | Opt-in voice continuity with a notification |
| FOREGROUND_SERVICE_MEDIA_PLAYBACK | Requested TTS and voice replies |
| FOREGROUND_SERVICE_DATA_SYNC | SSH/SFTP and fallback opt-in listening on API ≤34 |
| FOREGROUND_SERVICE_REMOTE_MESSAGING | Opt-in persistent listening on API ≥35 |
| RECEIVE_BOOT_COMPLETED | Restore only listening if still active; never audio or SSH/SFTP |

### Do not add without explicit review

- `READ_EXTERNAL_STORAGE` is neither declared nor used for attachments. SAF and
  Photo Picker grant access as needed. Remove it if a legacy dependency tries
  to declare it. On Android <=9 the platform implicitly grants it alongside
  `WRITE_EXTERNAL_STORAGE maxSdkVersion=28`, which is used only to export an
  image. `apkanalyzer` shows that effective compatibility permission; it is
  absent on Android 10 and later.
- `READ_PHONE_STATE` is unused and explicitly removed if a legacy dependency
  attempts to imply it.
- `WRITE_EXTERNAL_STORAGE` is limited to `maxSdkVersion=28` and used only when a
  user explicitly saves an image on Android 9 or earlier, never for attachments.
- `ACCESS_FINE_LOCATION` is not needed.
- Do not request access to contacts, SMS, or sensor data.

### Voice conversation and background operation

- Manual and automatic read-aloud acquire `mediaPlayback` in the shared Flutter
  service before the first audio. The notification says only “Reading reply” or
  “Reading paused”; it never includes the conversation, URL, tool, error, or
  synthesized text.
- Pausing, resuming, or ending ReadAloud does not call STT or open the microphone.
  Voice conversation takes priority and has separate controls. When idle, the
  service falls back to the network type still in use (`remoteMessaging` for
  opt-in listening on API ≥35; `dataSync` for opt-in listening on API ≤34 or for
  SSH/SFTP). Audio resume is not guaranteed after process death.
- Conversation mode is optional and independent of chat STT/TTS.
- The phone/server selection is saved per Dashboard identity and applied when
  the user manually starts Voice. Internal QA reuses the selected route without
  expanding consent. The entry point does not change engines. Local settings
  stay on the device; Hermes Agent remains authoritative for server voice
  settings. The route and consent use separate versioned keys. Consent saved by
  an earlier version does not select the server. Without an explicit new choice,
  voice runs on the phone.
- Server voice uses one authenticated Dashboard client for STT, TTS, and stream
  tickets. Cookies stay in memory and rotate with official responses. The
  client closes when the session ends, is replaced, or is closed. This avoids
  signing in for every utterance without storing or logging credentials or cookies.
- A prominent notice appears before first use. Cancel, Back, and dismissal do
  not save consent or activate the microphone.
- By default, a manually initiated conversation pauses its microphone and TTS
  in the background. Continuity uses the shared Flutter service with
  `microphone|mediaPlayback`, started from a visible Activity after
  `RECORD_AUDIO` is granted. It shows a persistent notification with controls to
  pause, continue, open, or end. It never starts from boot or a receiver and
  does not resume after process death.
- Without continuity opt-in, full-duplex capture for a manual conversation stops
  when the app leaves the foreground. With lock-screen continuity and spoken
  interruptions enabled, the same foreground service can accept a turn or an
  exact command such as «cállate». App Lock, pause/end, and an unsafe audio route
  impose hard stops. Late events cannot reopen the recorder after those boundaries.
- With local voice and Sherpa STT, barge-in sends the captured WAV to the same
  local worker. It does not open a second recorder, persist PCM, or call
  `/api/audio/transcribe`. With server voice, the WAV leaves the phone only when
  the route was explicitly selected and consent was granted.
- During TTS, barge-in stays enabled only if `routedDevice` on the `AudioTrack`
  playing that PCM confirms private output (earpiece, wired headphones,
  Bluetooth, or hearing aid). A connected device is not enough. An unknown route,
  speaker, or switch to non-private output fails closed before the first write
  or during playback. Capture stays active during response generation, when
  there is no TTS echo. This check does not enumerate Bluetooth or add permissions.
- The recorder requests `AcousticEchoCanceler` on a best-effort basis. However,
  `hasControl && enabled` reports only control status. Android does not expose
  attenuation or confirm that the HAL uses the Hermes `AudioTrack` as a far-end
  reference. AEC is diagnostic and never authorizes speaker barge-in by itself.
- The recorder also requests `NoiseSuppressor` on the same session, matching
  `noiseSuppression:true` in Hermes Desktop. Noise suppression does not prove
  echo cancellation. If unavailable or its control is lost, capture can
  continue during generation, but playback still requires confirmed private output.
- The route guarantee applies only to PCM `AudioTrack` playback controlled by
  the app. The `audioplayers`/`flutter_tts` fallback cannot prove the route the
  same way, so it disables barge-in during playback.
- Disabling conversation mode ends an active voice session without changing
  composer dictation, manual bubble reading, or automatic reading.

### Android share sheet

- The Activity accepts only `ACTION_SEND` for text/images and
  `ACTION_SEND_MULTIPLE` for images. It does not add storage permissions.
- The app copies `content://` items into its private cache while the provider's
  temporary grant holds. It sanitizes names and limits input to 65,536 characters,
  10 URIs, 8 MB per file, and 24 MB per batch.
- The pending queue is encrypted with `flutter_secure_storage`. Logs do not
  contain text, names, or paths.
- Receipt never sends content to the agent. The app first saves a reviewable
  local draft, then acknowledges the share inbox entry.
- The app discards revoked, empty, and oversized URIs. It reports the rejection
  without retaining external content.


---

## Tokens and authentication

### Token transmission

**Known risk**: The WebSocket URL can carry a query parameter `?token=...`.
Proxies, firewalls, and debugging tools may log it.

**Requirement** (PR 2):
- Move the token to the `Authorization: Bearer ***` header where the protocol permits.
- If Flutter WebSocket cannot use custom headers, document the risk and require TLS.

### Logs

- Never log the full API key.
- If debugging needs a key identifier, redact it: `API key: ***...${key.substring(key.length - 4)}`.
- Remove sensitive `print()` and `debugPrint()` calls before release.

### Chat JSON-RPC and steering

- Remote chat prefers `/api/ws`, the same JSON-RPC WebSocket as Hermes Desktop.
  It does not install or patch code on the instance.
- Dashboards with login issue an authenticated, single-use WebSocket ticket with
  a 30-second TTL. Older installations use the existing Dashboard session token.
- Never log tickets, tokens, full URLs, or text, or persist them outside existing
  Keystore and in-memory storage.
- Automatic repair of an older pairing requires an existing trusted API key and
  a Mobile Bridge that can exchange it for a configuration-scoped token. The app
  generates a new Dashboard password with a CSPRNG, never logs or displays it,
  and stores it in Keystore.
- `session.redirect` and `session.steer` remain Gateway client primitives for
  compatibility and explicitly authorized surfaces with exclusive session
  ownership. Ordinary Chat and Voice in `1.2.10` do not call them. Text received
  during an active turn goes into the queue for the next turn in FIFO order.
- Attachments also remain local until the next normal turn.
- If the Dashboard does not expose `/api/ws`, the `/v1/runs` fallback does not
  attempt steering through an added endpoint or silently interrupt the run.
- Bot Chat does not offer write/redirect/steer in `1.2.10` (issue #11).

### Deleting scheduled jobs

- Report-initiated deletion uses `DELETE /bridge/cron/jobs/{id}` with a Bearer
  token and scope `cron`. The Bridge rejects read-only mode and IDs outside a
  strict allowlist, runs `hermes cron remove` without a shell, and then confirms
  that the job is gone from `cron/jobs.json`. It does not modify that file.
- An expired Bridge token is renewed only if the connection already has a
  trusted Gateway API key. The Dashboard password is not changed or exposed.
  Older servers retain the authenticated Dashboard API as a fallback.
- Delete the cron conversation only after confirming that its schedule stopped.
  Delete compacted continuations from leaf to root so children cannot reappear
  as the main conversation.

## Third parties and dependencies

### Android package visibility

- The app does not request `QUERY_ALL_PACKAGES`.
- The manifest limits voice visibility to services declaring the standard
  `android.speech.RecognitionService` (STT) and
  `android.intent.action.TTS_SERVICE` (speech synthesis) actions. This allows
  local engines such as Graphene Speech Services without enumerating unrelated
  installed apps or adding permissions.

### Dependencies with privacy implications

| Package | Implication | Action |
|---|---|---|
| qr_code_scanner_plus / ZXing | QR scanning runs on-device; no Google services or telemetry | BSD-2-Clause and Apache-2.0 verified |
| sherpa_onnx / whisper_ggml_plus | Local STT/TTS with downloadable models; no conversation transfer | Verify model sources and hashes |
| flutter_foreground_task | Local Android notification for remote messaging, voice, reading, and API ≤34 dataSync fallback | Historically declared all four FGS types in Play; SSH/SFTP on API ≥35 uses a separate native service |
| package_info_plus | Reads package metadata such as version; no network | OK |

### Do not add without a prior audit

- No analytics SDKs (Firebase Analytics, Mixpanel, and similar).
- No crash-reporting SDKs that send to third parties (Crashlytics, Sentry cloud).
  The current exception is `sentry` reporting to self-hosted GlitchTip. It only
  allows `flutter`/`platform` events and a stack hash. It excludes exception
  text, breadcrumbs, personal data, attachments, request data, and device
  context. The DSN set by `--dart-define` accepts only a public key and project
  ID, not a secret key. The client enforces `TransportPrivacy`, connects
  directly without proxies or redirects, and closes connections on opt-out.
- No advertising SDKs.

---

## Code and repository

- Keep API keys, tokens, keystores, and passwords out of the repository.
- `.gitignore` must include `key.properties`, `*.jks`, `*.keystore`, `.env`, and `google-services.json`.
- Keep release keystores outside the repository.
- Do not add configuration files with hardcoded production endpoints.

## On-screen privacy

- The user can enable `FLAG_SECURE` to block screenshots, screen recording, and
  Android Recents thumbnails. The preference applies on subsequent launches.
- The user can hide sensitive notification content. This replaces title and body
  with generic text and removes quick approval actions. Opening the app still
  navigates to the correct destination.
- These preferences are not secrets and use SharedPreferences.

---

## Release and distribution

- Google Play is unavailable for Daeroh. References to the XPeta Lab upload key
  and Play App Signing are historical. Keep keystores, credentials, and backups
  outside the repository.
- The direct-download `full` variant uses release signing. Never distribute
  debug APKs or the `qa` variant.
- `tool/release/release_contract.json` separates channels. The `playRelease` AAB
  and all its evidence are **Play-private**. GitHub/Obtainium accepts only the
  three signed `fullRelease` APKs and metadata on the closed public allowlist.
  Logs, fixtures, screenshots, mappings, credentials, keystores, and internal
  diagnostics are excluded from both publishable sets.
- Measure the package ID, version, SHA-256, and signing certificate directly
  from each artifact. Sidecars are not authoritative, and a hash does not replace
  signing identity.
- Two clean clones with separate caches and the authoritative `pubspec.lock`
  pinned by SHA-256 provide independent build observations. Before promotion,
  the build emits a canonical manifest binding source, inputs, command, pre-build
  toolchain paths and hashes (which must remain unchanged across both rebuilds),
  and artifact names, sizes, and hashes. Binding and staging reject other bytes.
  This is a local causal link, not cryptographic provenance against coordinated
  replacement of the builder, tooling, artifacts, and manifest. Byte-for-byte
  comparison between the two direct APK builds does not establish general
  reproducibility while Gradle, Maven, and Android SDK are not fully pinned by content.
- Owner-built APKs have no external attestation or third-party build record. CI
  verifies source and policy only. The owner builds and signs artifacts locally.
- The repository is public, so GitHub Actions artifacts are not private. CI does
  not build, receive, or upload signed APKs or AABs. Builds, comparisons, and
  staging stay together on owner-controlled local/private storage.
- Previous Play preparation (privacy policy, Data Safety, AI/voice destinations,
  and foreground services) is historical and does not authorize distribution
  through an unavailable channel.
- Building or distributing an AAB or APK, pushing, or creating an external
  attestation requires explicit owner authorization. Local helpers do not create
  GitHub Releases or upload to Play Console.

See [Release and distribution](RELEASE_DISTRIBUTION.md) for the operational
contract and exact public allowlist.

---

## Incident response

If a secret leaks into the repository:

1. Rotate it immediately (generate a new API key in Hermes).
2. Remove it from Git history (`git filter-branch` or BFG).
3. Document what happened and how it was fixed in a private incident record.
