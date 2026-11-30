# Real Hermes compatibility smoke (host Dart)

From the hconsole root, with the Flutter SDK pinned by CI, local Flutter dependencies already resolved, and a Python environment containing the chosen Hermes revision's Gateway and Dashboard dependencies:

```sh
python3 tool/qa/hermes_compatibility_smoke.py \
  --source "$HOME/.hermes/hermes-agent" \
  --revision a428f5344f777ccafe389c79d5b09384abef1437 \
  --python /path/to/hermes-dependency-venv/bin/python \
  --flutter "$HOME/.local/share/android-dev/flutter/3.47.7/bin/flutter"
```

Use the dependency interpreter, **not** the Hermes launcher. For a PM-managed source install, the installation's `~/.hermes/installs/<install-id>/facts.json` records the environment under `packages.venv.environment`; use its `bin/python`. `--pub-cache` can point at a nondefault existing Flutter package cache. The harness does not install dependencies. It is intended for Linux with Python 3.12 or newer for the launcher; the server Python must match the Hermes dependency environment. Use trusted Git revisions only.

The launcher prints the resolved commit and runs from a fresh `git archive`, excluding local Hermes patches. It uses a disposable HOME, HERMES_HOME, lock directory and XDG directories, with no inherited credentials or proxy settings. It binds only ephemeral loopback ports (plus the shared Gateway's private control socket inside the fixture home). The Python socket guard permits only the loopback inference fixture, the disposable control socket, and the native probe's discovered fixture port; this is not an OS sandbox. No production service, authentication provider, model API, or Mobile Bridge is used. Processes and disposable state/logs are removed on exit; raw server logs are not printed. To isolate a surface, pass `--surface gateway`, `--surface dashboard` (standalone), or `--surface shared` (full runner).

## Verified revisions

Exact source: `a428f5344f777ccafe389c79d5b09384abef1437` (`v0.23.5`) and upstream `main` at `0e389af6fa8095b2da4e2e948271154f8eced678`, checked November 29, 2026. Python 3.14.9 and Flutter 3.47.7:

| Case | Evidence |
| --- | --- |
| Gateway only | No Dashboard process. Health and protected session roster succeed with the fixture bearer; anonymous model read returns 401. The client gets upstream model metadata, not its local fallback, and the capability response advertises bearer auth and run submission. |
| Gateway turn | `/v1/runs` returns a receipt; SSE produces one `run.completed` with matching run ID and fixture text; a fresh client reads the same completed receipt and output. |
| Dashboard REST | Anonymous profile and Kanban reads return 401; wrong password returns 401; native password-cookie login reads a nonempty profile roster and a structured Kanban board. |
| Dashboard WebSocket | An anonymous handshake is rejected. An authenticated client creates a session, submits a compatibility turn, receives `message.complete` with the fixture text, reconnects on a fresh socket, and resumes the stored transcript with the user and assistant messages. |
| Shared Gateway native WebSocket | The real runner mints a single-use local attach ticket and negotiates `hermes-gateway-v1`. `runtime.describe` advertises `durable-admission-v1`; `prompt.submit` with `submission_id` returns a queued admission. A new native socket reads that exact receipt as terminal. A deliberate duplicate of the already-confirmed input via `input_id` returns the same terminal admission. |
| Dashboard on the shared Gateway | The Dart password/ticket client negotiates the shared authority, creates with `source: gui`, and submits with `submission_id`. The terminal matches the admission, and after reconnect the client reads its terminal `prompt.receipt` with the fixture output and resumes the transcript. |

## Guarantees and remaining gap

`--surface dashboard --require-dashboard-idempotency` is a negative gate on stock `v0.23.5`: the standalone socket rejects `client_turn_id` with RPC code `4000` (`Extra inputs are not permitted`). It remains on its compatibility mode normally. The shared owner's queued ACK and `prompt.receipt` are a different contract from hconsole's strict `client_turn_id`/`turn.status` protocol. The app only looks up a known shared admission in-process; it does not resend an ambiguous submission, treat transcript absence as non-admission, or interpret a session-level event as settling the local send. It never calls `prompt.resolve_unknown`: that is a queue-control mutation for explicitly acknowledging a lost execution generation, not a status read or retry.

**Proposed upstream follow-up (not submitted):** Add a separately advertised, read-only receipt lookup keyed by `(authenticated submitter, profile, session, submission_id)`, with a stable typed result for found, pending/indeterminate, or definitively not admitted. A point-in-time miss cannot mean “safe to resend” if the original write can still commit. Specify scope, retention, payload conflicts, and restart/owner fencing. Test lost-ACK and owner-crash interleavings, including a queued admission with no transcript row and a started admission returning `unknown`. If standalone Dashboard should offer strict delivery too, either route its chat to that owner or implement and advertise the equivalent durable contract there.

This is not an installed-APK result. Android process death/Keystore recovery, owner restart, account/profile changes, TLS/reverse proxy behavior, and the oldest-supported server boundary are not covered by this real smoke. No device was attached.

### Shared Gateway screenshots

Pass `--surface shared --require-shared-image-admission`. Repeat with
`--with-legacy-image-cache` to exercise an upgraded profile. The app uses the
mounted Dashboard's authenticated `POST /api/chat/image-upload`, the same
staging route used by the upstream app, then admits the ordered references on
the shared socket as explicit `prompt.submit.attachments`. The fixture checks
the copied byte digests in the disposable owner's admission ledger, a terminal
for that admission, and that staging never becomes a text-only fallback.

For both cache layouts, a loopback WebSocket relay withholds the exact successful
`prompt.submit` response and disconnects the app. The app must keep the image
turn unconfirmed and a text-only follower in the local outbox after reconnect,
including when asked to send the follower now. The fixture distinguishes the
initial empty capability probes from the one byte-bearing POST, and requires no
new image endpoint POSTs or `prompt.submit` messages after the cut. It changes
the local file after acceptance, then counts every owner ledger row for the
session and checks that the sole terminal admission matches the withheld ACK
and retains the original PNG digest. The stock owner cannot resolve a lost ACK
without an admission ID available to the app.

The stock `v0.23.5` WebSocket `image.attach_bytes` handler is staging-only,
but hardcodes `cache/images` even when admission resolves a populated legacy
`image_cache`. The fixture reproduces its `invalid_params` refusal and uses the
existing HTTP uploader to cover both layouts without a server change. The
mounted Dashboard authenticates its operator before upload; staging storage
is profile-wide, not a per-session ACL. The app uses only exact paths returned
for its own batch in the attached profile's cache and never supplies a local
or arbitrary server path. No new feature flag is required.
