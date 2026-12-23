# Open-source release checklist

This is the future hconsole direct-distribution gate. Completing or reading these
steps does **not** authorize a build, signing operation, tag, GitHub Release, or
upload. Each such action needs separate owner approval for the exact source,
artifact, and public channel.

## 1. Pin the public source

- [ ] Start from one reviewed, clean commit on `main`; retain GPL-3.0 source
  correspondence for that exact commit.
- [ ] Assign an `hconsole-vX.Y.Z` tag matching `pubspec.yaml`. Do not treat
  historical `daeroh-v*` or upstream `v*` tags as hconsole releases.
- [ ] Record the tag, commit SHA, version name, and Android versionCode in the
  release notes and artifact evidence. Later hconsole updates must increase
  versionCode for this package.
- [ ] Use a neutral build location: source checkout, `HOME`, `PUB_CACHE`, and
  Gradle home must be outside user-home paths. Reject a candidate if a shipped
  binary contains `/home/`.

## 2. Verify before owner-local signing

- [ ] Run the reviewed, verification-only CI and local policy checks. CI checks
  source and policy only; it does not build, sign, receive, upload, retain, or
  attest release artifacts. Owner-built APKs have no third-party build record.
- [ ] Build only the `full` flavor in the approved owner-local environment. Do
  not substitute `qa`, debug, profile, or Play artifacts for public delivery.
- [ ] Inspect the candidate APK(s) for package identity, versionCode, ABI/flavor,
  signer, hashes, source binding, SBOM, license notices, and the neutral-path
  requirement. A hash sidecar does not replace signer inspection.
- [ ] Validate a fresh `cool.n0thing.hcon` install on a physical device,
  including alongside an existing `cool.n0thing.daeroh` install. Do not expect
  an in-place update or app-data migration. An emulator is not device acceptance.

## 3. Sign on the owner machine only

- [ ] The fresh hconsole release key and password stay only on the
  owner-controlled machine and private filesystem. They never enter Git,
  GitHub Actions, CI logs, tickets, release assets, or another machine.
- [ ] Independently confirm the public leaf certificate SHA-256 and pin it in
  `tool/release/release_contract.json` through source review. A CLI-supplied
  fingerprint cannot authorize a key. Do not reuse another app’s key, a debug
  key, or a QA key.
- [ ] Use the owner-local [double-build procedure](RELEASING.md) with the
  `hconsole-release` alias, APK Signature Scheme v3 only, minimum SDK 29, and no
  rotation lineage. Compare the final signed bytes and do not re-sign them.

## 4. Publish only after exact approval

- [ ] Obtain explicit owner approval for the exact tag, APK bytes, checksums,
  source commit, and GitHub Releases channel.
- [ ] Create the approved `hconsole-v*` source tag and attach the three inspected
  `full` APKs, `SHA256SUMS` and the public evidence archive. The notes must
  identify the exact source tag and commit for corresponding GPL-3.0 source.
- [ ] Publish only public, non-secret release material. Never attach keystores,
  password files, lineage files, mappings, diagnostics, test logs, private
  endpoints, QA/debug/profile artifacts, or Play artifacts.
- [ ] Preserve the GPL-3.0 license, required upstream attribution, source
  notices, and the source correspondence for every distributed APK.

## Recovery warning

**Loss of the hconsole release keystore or its password prevents signing an
in-place update with this key.** Keep offline backups under AC's control and
retain the password in AC's password vault; do not distribute either.
