# Release and distribution

hconsole has three Android flavors built from one reviewed source commit.
A flavor name is a security boundary, not a rename operation.

| Lane | Flavor | Accepted artifact | Visibility |
|---|---|---|---|
| Google Play | `play` | none | unavailable; hconsole does not distribute through Google Play |
| GitHub Releases / Obtainium | `full` | three signed split release APKs | public only in the approved publication |
| Emulator QA | `qa` | profile/debug APK | internal only; never public or release evidence |

The reviewed executable policy is `tool/release/release_contract.json`. The
source lock is `pubspec.lock` with SHA-256
`14328be1a42a6839e16931c8953acacdc2b063ce17672521f6687cc1e2644717`.
Changing a lock, signer, authorized source actor or inspection-tool digest
requires a normal source review; release scripts never rewrite those values.
The reviewed contract anchors the hconsole package and display name, public
signer, and public inspection-tool digests.

## Android permission contract

`full` connects directly to a configured Hermes Gateway and Dashboard. Managed
Termux is disabled: the build sets `HERMES_LOCAL_AGENT=false` and declares no
Termux run-command permission, battery-optimization exemption request, or
Termux/F-Droid/`market` package visibility. The public APK inspector enforces
these exclusions as well as the exact permissions and foreground-service types
in `tool/release/full_release_policy.json`. The PR quality workflow checks the
merged `fullDebug` manifest without building or signing a release.

To check the packaged manifest locally without production signing inputs:

```sh
flutter build apk --debug --flavor full \
  --dart-define=HERMES_FLAVOR=full --dart-define=HERMES_LOCAL_AGENT=false
apkanalyzer manifest print build/app/outputs/flutter-apk/app-full-debug.apk > full-debug-manifest.xml
python3 tool/release/check_full_android_manifest.py full-debug-manifest.xml
```

Use the Android SDK's `apkanalyzer` (from `cmdline-tools/<revision>/bin`) and save
the decoded XML outside the checkout if keeping it. This verifies the manifest
only; it is not a device smoke test or signed release evidence.

## Public-repository CI is verification-only

GitHub Actions artifacts are public-repository downloads for readers of this
repository. They must never carry a signed APK, AAB, keystore, mapping, private
comparison result, or pre-publication candidate. Cross-job artifact transfer is
therefore prohibited for release candidates.

`.github/workflows/build-apk.yml` is CI verification only. It checks the exact
tag/commit, authorized forge actor, lock, checked-in SBOMs, licenses, scanners,
analysis and tests. It has read-only repository permissions, receives no signing
secret, builds no signed candidate, creates no artifact attestation and invokes no
artifact upload/download action. Successful CI is not a build, staging,
publication result.

Sensitive building, comparison and staging stay on one owner-controlled machine
and an owner-controlled local/private filesystem. No helper in this repository
uploads or publishes anything. A separate publication operation is permitted
only after explicit owner approval for the exact channel and exact bytes.

## Reviewed source and first signer

The source identity gate requires GitHub verification and binds the forge
`authorLogin` to `ac-slay3r` and `committerLogin` to either `ac-slay3r` or
GitHub's `web-flow` merge committer. `web-flow` never authorizes a different
author. A valid signature from an unlisted actor is rejected. hconsole release
identities use only `hconsole-v*` tags, matching the version in `pubspec.yaml`.
Historical `daeroh-v*` and inherited upstream `v*` references are not hconsole
releases and are not renamed or repurposed.

`cool.n0thing.hcon`, displayed as `hconsole`, is an independent Android install;
it does not update or migrate `cool.n0thing.daeroh` or its app data. The legacy
Daeroh production/debug keys and rotation lineage do not authorize hconsole.
The owner must establish a fresh production key and independently confirm its
leaf certificate SHA-256 for source review. Until
`signerContinuity.direct-public.certificateSha256` is pinned in the reviewed
contract, the local build and final provenance gates fail closed. The command's
digest argument only confirms the reviewed value; it cannot supply trust.

## Private local double build

On GNU/Linux x86-64, export explicit SDK/JDK discovery before invoking the gate:

```bash
export ANDROID_HOME=/absolute/path/to/android-sdk
export ANDROID_SDK_ROOT="$ANDROID_HOME"
export JAVA_HOME=/absolute/path/to/jdk
export PATH=/absolute/path/to/flutter/bin:$PATH

bash tool/release/double_build.sh \
  direct-public /absolute/path/to/clean/source COMMIT \
  /absolute/private/key.properties \
  /absolute/private/direct-output \
  REVIEWED_HCONSOLE_CERT_SHA256 \
  /absolute/private/hconsole-release.p12 \
  /absolute/private/hconsole-release.password
```

The script signs each Gradle-produced split *before* it is copied to the
replica: it uses the `hconsole-release` alias, supplied keystore and password
file, with only v3 enabled and minimum SDK 29. No lineage file is accepted.
It verifies each final APK's certificate against the reviewed pin. Comparison,
manifest capture, source binding and the final checker consume those same bytes;
do not manually re-sign an output after this command. The script verifies
required commands, preserves Android/JDK discovery through its clean
environment, and gives each replica an isolated `HOME`, `PUB_CACHE` and
`GRADLE_USER_HOME`. It builds into a mode-0700 temporary sibling of the
requested output and atomically renames that sibling only after both builds and
the comparison pass. Before promotion, the same build step writes the canonical
`double-build-manifest.json`: exact source/input identities, build command,
expected signer input, resolved build-tool paths and pre-build hashes (required
unchanged after both replicas), both replicas' artifact names/sizes/hashes, and
the comparison-report hash. Public/Play binding helpers consume that manifest
and reject artifacts not recorded as replica A. The manifest and generated
source binding remain maintainer-only and are excluded from the public evidence
archive. Any failure removes the temporary stage and leaves no output directory
or signed residue.

This manifest is a deterministic local causal record from the orchestrated
build, not cryptographic provenance. A principal that can replace the build
script, tools, artifacts and manifest on the owner machine remains outside this
control; direct signed-APK measurement is the release evidence, with no third-party build record.

Dependency inputs are not all cryptographically pinned: the Gradle distribution
has no `distributionSha256Sum`, Gradle/Maven verification metadata and locks are
absent, and Android packages are not content-pinned as a complete dependency
set. Equal APK output is only an observed two-build byte identity, not a general reproducible-build claim.
The observed two-build comparison does not claim rebuildability by unrelated
builders. Google Play is unavailable for hconsole; no Play AAB is built, staged,
or published through this policy.

## SBOM and native-license evidence

`tool/sbom/packaged-license-catalog.json` is the reviewed path-to-component
catalog for packaged Flutter/native binaries. Entries are anchored by closed,
ABI-specific path patterns, SPDX expressions and repository evidence paths.
Unknown paths remain `NOASSERTION` and force `REVIEW_REQUIRED`; overlapping
catalog rules abort inventory generation. There is no blanket native-binary
allow or suppression. Standard `libapp.so`,
Flutter engine and reviewed sherpa/ONNX/whisper native paths can reach
`COMPLETE` through this explicit evidence.

The catalog and generator are part of the SBOM input fingerprint. All five
checked-in `sbom/*.json` outputs must be regenerated when either changes. CI
regenerates them and rejects any diff.

Evidence tar validation caps compressed size before opening, iterates at most
128 headers in streaming mode, and caps individual and total uncompressed
content before retaining allowed evidence bytes. Duplicate, linked, traversal,
extra and malformed members fail closed.

## Assemble public evidence: generate → assemble → validate

After the private double build, work outside the source tree. Keep inputs and
assembled output separate. Generate evidence for **each final signed split**;
never reuse a source-only SBOM or a different APK's inventory. For each APK,
run with the owner-local toolchain launcher:

```sh
# INPUT/artifacts/full/<APK basename without .apk> is OUT for this split.
SBOM_GIT_COMMIT=EXACT_RELEASE_COMMIT \
RELEASE_INPUT_FINGERPRINT=RECORDED_BUILD_INPUTS_SHA256 \
  python3 tool/sbom/generate.py --variant fullRelease \
  --artifact /absolute/private/public/APK.apk --output-dir OUT
# Run inspect_public_apk.py on that same APK with the reviewed expectations,
# signer/policy and pinned tools; write OUT/public-apk-facts.json.
```

Copy the double build's `rebuild-comparison.json` to `INPUT/rebuild-comparison.json`.
The exact input tree consists of that report and, for each of the three
`artifacts/full/app-<ABI>-full-release/` directories:
`fullRelease.cdx.json`, `fullRelease.artifact.json`,
`fullRelease.license-review.json`, `source-assets.json`, and
`public-apk-facts.json`. Do **not** put `SHA256SUMS`, logs, private build manifests,
source bindings or other files in INPUT. Missing or extra files, duplicate JSON keys,
invalid JSON, links and extra directories are rejected; a filesystem cannot
represent two regular files at the same relative path.

```sh
python3 tool/release/assemble_evidence_archive.py \
  --input-directory /absolute/private/INPUT \
  --output-directory /absolute/private/assembled
python3 tool/release/validate_evidence_archive.py \
  /absolute/private/assembled/hermes-console-release-evidence.tar.gz
```

The output directory must not already exist. The assembler preserves parsed JSON
values while encoding every member as UTF-8
`json.dumps(value, sort_keys=True, separators=(",", ":")) + "\n"`, writes the inner
`release-evidence/SHA256SUMS`, and packs sorted entries with zero uid/gid/mtime
and a fixed gzip header. Generator output and checked-in `sbom/*.json` remain
indented; **do not tar the raw generator output**. Assembly is not semantic
validation, license approval or provenance verification.

Copy only `hermes-console-release-evidence.tar.gz` to the private public-assets
candidate alongside the three final APKs. Regenerate the **outer** `SHA256SUMS`
over those four basenames, then run `validate_public_assets.sh` below (which
also runs the real provenance validator). Keep the assembled directory and
all logs outside the eventual five-file allowlist. Do not edit the archive or
re-sign APKs after assembly; any byte change requires fresh hashes and gates.

## Binary path scan exceptions

`validate_public_assets.sh` invokes `scan_binary_paths.py` over every decompressed
APK member. The original `/home/`, `/Users/` and Windows-user bans remain broad.
The inspector has no separate private-path scan; it is not substituted for this
all-member final-boundary check.

`tool/release/binary_path_exceptions.json` is the only exception policy. Unknown
fields, duplicate keys/records, malformed hashes, unsupported member paths and
unknown schemas fail closed, including on APKs with no path hits. Only the exact
three sherpa C-API members listed there were found to contain runner paths in
the blocked 0.1.18 split artifacts. Hashes pin **decompressed** bytes; matching
hashes allow only paths beginning `/home/runner/work/sherpa-onnx/`. A dependency
bump must undergo review and repinning, not a wildcard or automatic update.
Mismatches report the member and expected/observed hashes.

For the three exact `lib/<abi>/libapp.so` members, only one complete literal
`(?:/home/[A-Za-z0-9._-]+|/root|~)/\.hermes/cache/images/` is allowed. Its
`/home/` match must occur at that literal's exact byte offset. Additional paths,
near-misses and duplicate literals fail; Dart source is unchanged. Other members
cannot inherit either exception. Metadata path/IP scanning is unchanged.

Read-only standalone check (also used by the final shell gate):

```bash
python3 tool/release/scan_binary_paths.py /absolute/private/candidate.apk
```

## Eventual public allowlist

After all private gates and explicit owner publication approval, the final
public release may contain exactly these five basenames:

- `SHA256SUMS`
- `app-arm64-v8a-full-release.apk`
- `app-armeabi-v7a-full-release.apk`
- `app-x86_64-full-release.apk`
- `hermes-console-release-evidence.tar.gz`

No AAB, QA/debug/profile APK, mapping, log, keystore or diagnostic bundle is
allowed. `tool/release/validate_public_assets.sh` rejects missing files, extras,
links, directories, checksum drift, signer drift and stale evidence. For the final
gate it copies the allowlisted files into a private snapshot, runs every
cryptographic, structural and APK-evidence check against that one snapshot,
then revalidates and byte-compares the source directory before success. The
`--assets-only` mode checks the layout, hashes, and scans only; it never approves
an APK's signer, source identity, or provenance.

The final validator streams each APK's in-scope packaged files again using the
reviewed SBOM generator. It requires the complete set of member names, exact
uncompressed sizes and SHA-256 hashes, and matching catalog-derived metadata.
It rejects duplicate in-scope members, omissions, invented records and unresolved
catalog entries. This checks the generator's model and binary suffix scope, not
every APK member's license or the underlying legal conclusions.

The final validation command requires the release identity, a runtime manifest
for the reviewed public inspection toolchain, and the retained, owner-private
`double-build-manifest.json` for the selected build. Keep its original siblings
(`replica-a`, `replica-b` and `rebuild-comparison.json`) intact. The gate verifies
that output against the checkout and pinned signer, compares candidate APK sizes
and SHA-256 hashes with replica A, and compares the archived report with the
retained report digest. Policy, expectations, signer,
executable hashes, Android companion runtime trees and the JDK binary/library
trees are always loaded from the reviewed source. Inspection runs with the
anchored JDK selected through a scrubbed environment:

```bash
python3 tool/release/record_trusted_toolchain.py \
  --root /absolute/path/to/reviewed/android-sdk \
  --jdk-root /absolute/path/to/reviewed/jdk \
  --output /absolute/private/trusted-public-toolchain.json
bash tool/release/validate_public_assets.sh \
  /absolute/private/release-public \
  HCONSOLE_TAG_MATCHING_PUBSPEC EXACT_RELEASE_COMMIT \
  /absolute/private/trusted-public-toolchain.json \
  /absolute/private/double-build/double-build-manifest.json
```

There is no third-party build provenance record for owner-built artifacts. CI verifies source and policy only; it does not build, sign, receive, attest, or upload APKs. A reviewer without the private build can use `validate_public_apk_provenance.py` to reinspect downloaded APKs against the archive and reviewed source. That standalone check cannot verify the selected private build and is not the publication gate.

## Operator gate

1. Select one exact reviewed tag/commit and require a clean tree.
2. Pass verification-only CI and local security/policy tests.
3. Build twice in the intended local/private channel with the intended key.
4. Require package, version, ABI/flavor, signer, hash, source binding, SBOM and
   license review to pass; keep all candidate bytes private.
5. Install and smoke-test the exact selected channel artifact.
6. Obtain explicit owner approval for the exact channel and bytes.
7. Only in that approved publication operation, produce/verify provenance and
   publish the exact five-file direct allowlist. Google Play is unavailable;
   never substitute `full`, `play` or `qa` artifacts across lanes.

## Update page build configuration

Direct-distribution builds use the reviewed public update page by default.
`HCONSOLE_UPDATE_PAGE_URL` takes precedence over the legacy Flutter build
option `DAEROH_UPDATE_PAGE_URL`. Either override must be approved, valid,
and must not redirect users to another distribution channel.
