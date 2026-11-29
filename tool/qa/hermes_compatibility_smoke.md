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

The launcher prints the resolved commit and runs from a fresh `git archive`, excluding local Hermes patches. It uses a disposable HOME, HERMES_HOME, and XDG directories, no inherited credentials or proxy settings, and only binds ephemeral loopback ports. Hermes Python sockets may connect only to the deterministic local OpenAI-compatible inference fixture; this guard is not an OS sandbox. The app uses its real Dart HTTP/SSE/WebSocket clients. The servers are the real aiohttp Gateway API Server adapter (standalone, without the full Gateway runner) and the real Dashboard REST/WebSocket backend (headless, no SPA). No production service, authentication provider, model API, or Mobile Bridge is used. Processes and disposable state/logs are removed on exit; raw server logs are not printed.

## Verified against Hermes `v0.23.5`

Exact source: `a428f5344f777ccafe389c79d5b09384abef1437`, Python 3.14.9, Flutter 3.47.7. Four compatibility cases passed:

| Case | Evidence |
| --- | --- |
| Gateway only | No Dashboard process. Health and protected session roster succeed with the fixture bearer; anonymous model read returns 401. The client gets upstream model metadata, not its local fallback, and the capability response advertises bearer auth and run submission. |
| Gateway turn | `/v1/runs` returns a receipt; SSE produces one `run.completed` with matching run ID and fixture text; a fresh client reads the same completed receipt and output. |
| Dashboard REST | Anonymous profile and Kanban reads return 401; wrong password returns 401; native password-cookie login reads a nonempty profile roster and a structured Kanban board. |
| Dashboard WebSocket | An anonymous handshake is rejected. An authenticated client creates a session, submits a compatibility turn, receives `message.complete` with the fixture text, reconnects on a fresh socket, and resumes the stored transcript with the user and assistant messages. |

**Known protocol gap:** Rerun with `--require-dashboard-idempotency` to require hconsole's `client_turn_id` acknowledgement instead of the compatibility turn. Against the exact revision above this exits nonzero: upstream rejects `prompt.submit` with RPC code `4000`, `client_turn_id: Extra inputs are not permitted`. The compatibility turn is not evidence of idempotent submission or turn-ID recovery. The strict mode never retries that prompt on a different path.

This is not an installed-APK result. Device pairing/re-pair, upgrade without key rotation, Android process death/Keystore recovery, TLS or reverse proxy behavior, full Gateway-runner-owned session behavior, and the oldest-supported server boundary are not covered. No device was attached during verification.
