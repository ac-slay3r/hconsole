# hconsole systemic operability audit

This audit examines the current Gateway-direct working tree. The earlier `OPERABILITY_AUDIT.md` lists individual defects; this report groups them by the invariants they break and orders the work. No production changes or live exercises were performed. The proposed order is for engineering work; public distribution has independent stop-ship conditions.

## Priority 0: Bind credentials and asynchronous work to the backend that owns them

**Start here.** A persisted run watch retains the old Gateway base URL, while the background poller retrieves the current bearer credential using only the saved connection ID (`active_chat_service.dart:27448`, `notifications/background_listener.dart:1895–1917`). A fixture confirmed the watch remains attached to the old origin after an endpoint/key edit under the same ID. The code then combines those two values; the fixture did not transmit a credential, and there is no evidence that one was disclosed. Transport URL validation is not a check that the credential belongs to that backend.

This is a broader identity problem. Fixtures also show that diagnostics and runtime resolve Dashboard paths differently, the Dashboard WebSocket pool can reuse a client after an endpoint/auth change, capability evidence can survive token rotation and conflate case-sensitive paths, and foreground notification suppression conflates equal session IDs from different owners. The shared pool has 13 acquisition sites and Dashboard factories are referenced in 30 Dart files; those counts show reach, not observed failures at every caller.

**First patch:** Reject or retire a background watch if it cannot be bound to the current backend before loading or sending a credential. Test endpoint replacement, deletion, same-backend rotation, and an edit interleaved with a poll; require zero outbound requests on a mismatch. An atomic snapshot or revision check must cover the gap between identity validation and credential loading. Do not invalidate legitimate same-backend rotation by treating every key change as a different server.

**Then extend the boundary:** Resolve canonical Gateway/Dashboard URLs, including case-sensitive base paths, and connection/auth revision in one place. Separate backend identity, credential revision, profile, and durable session identity. Use the appropriate combination for leases, capability evidence, and action/notification targeting. A pooled client must not outlive the revision that authorized it. Audio callbacks should also be fenced by the playback or microphone lease generation.

## Priority 1: Give one per-turn state machine authority over delivery and recovery

The app currently uses shared chat state and boolean submission results to decide outcomes that require different evidence: whether the server accepted the prompt, whether execution finished, and whether its output is visible in the transcript.

Deterministic fixture evidence:

- REST sent one delta and closed without a terminal event. The app marked the turn done, retired the outbox record, and admitted another POST, while the fixture still reported the first run as running. The app never checked that run before completing it (`active_chat_service.dart:20639–20671,22377–22382,23659–23699`).
- A malformed HTTP 202 acknowledgement triggered two run-creation requests. In a separate queue fixture, ambiguous acceptance caused the same queued prompt to be submitted twice. This proves repeated requests, not duplicate execution on a real server (`connection_manager.dart:1944–1975`; `active_chat_service.dart:22131–22170`).
- At the Dashboard event-consumer seam, a late success for turn A with a contiguous session sequence completed turn B and displayed A's text. This proves the client behavior for that ordering, not that a deployed server emits it (`tui_gateway_client.dart:1852–1875`; `active_chat_service.dart:19085–19250`).

**Contain first:** Only a typed, proven rejection can authorize an automatic retry, unless a negotiated same-key deduplication contract applies. On early EOF or silence, reconcile a known REST run by receipt within a deadline. If inconclusive, retain its outbox entry and show an unresolved state; do not silently advance the queue. Reject uncorrelated terminal success where a successor may be active. Add explicit tests for process death after acceptance, missing receipts, and late terminals from earlier turns.

**Then consolidate:** Persist attempt scope, transport, client ID, and server receipt when available. Separate acceptance, execution, and transcript visibility in one per-turn reducer; status and events need correlated authority, and passive transcript reload must not cancel execution recovery. Use explicit, idempotent transitions for queue advancement, notification, and outbox retirement. REST receipt lookup/idempotency and Dashboard turn-correlated events may require upstream negotiation. In their absence, unknown must remain unknown. Avoid a broad chat rewrite before these cases are protected.

## Priority 2: Make installation and pairing recoverable on both sides

The server writes Gateway settings, credentials, and enablement separately without a shared lock or durable operation record. Dashboard compensates for caught exceptions but can be left partially installed by process death; strict ownership checks then refuse to reconcile the partial state. The phone also writes the connection, credentials, capabilities, and active selection separately, and may allocate a different draft ID on retry. These transaction findings are source-derived, not a reproduced phone storage fault. The earlier disposable setup tests did reproduce partial host writes and lost QR/link output.

Use a host lock and distinguish unchanged, committed, recoverable partial, and foreign state. Restore only writes still owned by the interrupted operation. On the phone, use a stable draft ID and a complete revision or explicit pending recovery record. Do not silently equate manual save with successful verification. Fault-inject each write and test a restart, a retry, and late Tailscale readiness. Each result must be the old revision, the new revision, or an explicit resumable state. Keep verified Gateway-only pairing as a distinct degraded result.

## Parallel stop-ship gates

- The production signer pin is unset. Keep public release closed. The full flavor still asks for Termux permissions and a Termux build flag although the candidate disables managed Termux. Decide what the product actually ships and inspect the built full artifact for matching permissions and reachable functionality.
- Bind approval to the exact reviewed commit and signed APKs. A component fixture accepted a self-consistent but fabricated license member record; it did not bypass the full release gate. Remeasure member names, sizes, and digests from the real signed APKs, bind them to approved artifacts, and independently verify the published tag and downloaded digests. Two builds on one host establish repeatability there, not independent reproducibility.
- Add an installed-APK smoke against exact oldest-supported and blessed server revisions, in disposable environments: Gateway-only and authenticated Dashboard, protected response shapes, a turn and reconnect, upgrade and re-pair without rotation, and process-death recovery. The isolated setup suite stubs Hermes and systemd, and package fixtures do not prove usability on a phone.

## Do after correctness: lifecycle and performance

The source has 25 lifecycle callbacks across 24 files; a background poll can spend up to 240 seconds on 20 serial run reads at 12 seconds each before discovery work. These are source bounds, not device measurements. Add a redacted resume/poll generation and measure per-surface request count, completion latency, and stale work discarded. Coalesce identical reads, prioritize visible work, bound each poll lane, and require a fresh foreground lease before suppressing background work. Reduce duplicate CI/build steps only after the actual APK and fault matrix are covered. The code inventory also found 85 direct imports of `connection_manager.dart` and 39 imports of `main.dart`; extract small ownership boundaries before attempting much larger file splits.

## Verification

The parent ran 50 focused direct-Gateway, diagnostics, and WebSocket checks. Independent audit lanes ran five turn characterization probes plus 85 existing tests, 359 lifecycle tests including four characterization cases, and 20 isolated setup tests plus embedded payload verification. Counts may overlap and should not be added. Scratch probes characterized current behavior; they do not verify fixes. No physical-device, live host, or production publishing test was performed.
