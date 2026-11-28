# hconsole downstream charter

hconsole is an Android downstream of [Hermes Console](https://github.com/xP3ta/hermes-console), previously released as Daeroh. It is not a GitHub-linked fork. Original commit history, release tags, licenses, attribution, and upstream documentation remain intact.

## Product direction

Provide a secure, user-controlled mobile cockpit for an existing Hermes Agent and, when explicitly enabled, a local on-phone Hermes runtime. Keep server/admin credentials isolated from local-device capabilities. Prefer small, independently verifiable changes to cosmetic parity work.

## Boundaries

- App-lock gates all entry points, including Android pairing links.
- HTTP/WS to DNS names requires trusted TLS; cleartext is limited to literal private addresses, and redirects cannot evade that policy.
- No automatic upstream merges, app permissions, credential sharing, telemetry, or distribution changes.
- Do not reuse XPeta Lab's Android package identity, release signing certificate, publishing channel, or product branding for hconsole artifacts.
- Inherited source names and historic documentation remain during bootstrap; do not mass-rename protocols, Kotlin namespaces, or test identifiers just for appearance.

## Repository and releases

- `main` is the stable downstream branch; feature work uses `feat/` or `fix/` branches and review before merging.
- `origin` is the public `ac-slay3r/Daeroh` repository; `upstream` is `xP3ta/hermes-console`, with its push URL disabled.
- Preserve original upstream `v*` and historical `daeroh-v*` tags. New hconsole source tags use `hconsole-v*`.
- Public-repository workflows are verification-only: they receive no signing keys and never sign, upload, or retain a release candidate. A `full` APK may enter the public GitHub Releases channel only after explicit owner approval for its exact `hconsole-v*` source tag and bytes; keys, password files, diagnostics, and non-public artifacts never enter that channel.

## Upstream sync

Review upstream changes on a `sync/upstream-*` branch, inspect the imported range, merge with an explicit boundary commit only when appropriate, and rerun affected tests. Cherry-pick isolated fixes if a wholesale merge would import unrelated risk. Never push to upstream.

## Verification

A source-level test pass is not an APK build, device test, or release verification. A public `full` APK requires package ID `cool.n0thing.hcon`, the reviewed hconsole signer used only on the owner machine, complete artifact inspection, an install test, `SHA256SUMS`, a verified `hconsole-v*` source tag, and GPL-3.0 source correspondence. The first hconsole release has no legacy signing lineage. CI verifies only; it does not sign or publish. Preserve the upstream license and attribution in all forms.
