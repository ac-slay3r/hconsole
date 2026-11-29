# Releasing hconsole

This document describes a future owner-approved procedure. It is not
permission to build, sign, tag, publish, upload, or distribute anything now.

## Public release channel

hconsole direct releases use reviewed `hconsole-vX.Y.Z` source tags matching
the `pubspec.yaml` version. A GitHub Release identifies its exact tag and commit,
attaches the inspected `full` splits, `SHA256SUMS`, and the public evidence
archive, and keeps corresponding GPL-3.0 source available from that tag.
Historical `daeroh-v*` and upstream `v*` refs are not hconsole release tags.

Only public, non-secret artifacts belong in the release channel. Never publish
keys, password files, lineage files, mappings, diagnostics, private endpoints,
or QA/debug/profile/Play artifacts.

## Owner-only signing

The first hconsole release uses a fresh owner-controlled production key and
no rotation lineage. `cool.n0thing.hcon` is a separate install, not an in-place
update of `cool.n0thing.daeroh`; existing app data is not migrated. Keep the key
and password on the owner-controlled machine and private filesystem. CI verifies
source and policy only: it never receives a key, signs an APK, or uploads a
candidate. The build and final provenance gates remain blocked until source
review pins the independently confirmed public leaf certificate SHA-256 in
`tool/release/release_contract.json` (`signerContinuity.direct-public.certificateSha256`).

## Source identity

The final local gate queries GitHub for the exact tagged commit and requires a
valid GitHub verification, an authorized author (`ac-slay3r`), and an authorized
committer. `web-flow` is listed as an accepted committer because GitHub records
it as the committer when the authorized author merges a pull request. It is
accepted only together with GitHub verification and an authorized author; it
does not authorize another author's commit.

Before this owner-only operation, obtain the owner-local local-toolchain
launcher; it is deliberately not tracked in this repository. The approved path
is `double_build.sh`: it invokes the launcher-provided Flutter tooling, then
signs each split with the supplied key and password before comparison and
manifest capture. Do not sign after the double build: that changes bytes the
manifest and final gate deliberately bind. Use private placeholders, never
literal passwords, secrets, or real private paths:

```sh
<owner-local-toolchain-launcher> bash tool/release/double_build.sh \
  direct-public /neutral/clean/source COMMIT \
  /owner-private/key.properties /owner-private/direct-output \
  REVIEWED_HCONSOLE_CERT_SHA256 \
  /owner-private/hconsole-release.p12 \
  /owner-private/hconsole-release.password
```

Set `keyAlias=hconsole-release` in the private `key.properties`. Inspect package
identity and display name, signer, absence of rotation lineage, v3-only
signatures, versionCode, ABI/flavor, source binding, and checksums. Use
`full` only; `qa` is emulator-only and never a delivery artifact. Build from a
neutral path outside user homes and reject any shipped binary containing
`/home/`.

## Pinned inspection toolchain

The public verifier has been exercised with a side-by-side, archive-provenanced
inspection toolchain. Obtain it in a new private directory rather than reusing a
host SDK: download Android command-line tools 12.0 from
`https://dl.google.com/android/repository/commandlinetools-linux-11076708_latest.zip`
(SHA-256 `2d2d50857e4eb553af5a6dc3ad507a17adf43d115264b1afc116f95c92e5e258`),
Android build-tools 36.0.0 from
`https://dl.google.com/android/repository/build-tools_r36_linux.zip`
(SHA-256 `5d9ac77fb6ff43d9da518a337b4fcf8f9097113df531d99ccefe80ef7ce8250b`),
and Eclipse Temurin 17.0.21+9 from
`https://github.com/adoptium/temurin17-binaries/releases/download/jdk-17.0.21%2B9/OpenJDK17U-jdk_x64_linux_hotspot_17.0.21_9.tar.gz`
(SHA-256 `8b9b611d917e3dfd8419d3566b5949226f69b052fed7e109c1368add1dfe8711`,
matching the vendor-published checksum). The non-private example layout below
uses one absolute root, `/opt/daeroh-verifier-toolchain`; choose another empty
absolute directory if needed, but replace that root consistently in every
command. Lay out the Android downloads as
`/opt/daeroh-verifier-toolchain/android-sdk/build-tools/36.0.0` and
`/opt/daeroh-verifier-toolchain/android-sdk/cmdline-tools/latest`, and the JDK
as `/opt/daeroh-verifier-toolchain/jdk17`. Select the freshly unpacked JDK
through both `JAVA_HOME` and `PATH` **before** generating deterministic SDK
metadata that is not present in the build-tools archive (this lists installed
metadata only; it neither accepts licenses nor installs packages):

```sh
export JAVA_HOME=/opt/daeroh-verifier-toolchain/jdk17
export PATH="$JAVA_HOME/bin:$PATH"
/opt/daeroh-verifier-toolchain/android-sdk/cmdline-tools/latest/bin/sdkmanager \
  --sdk_root=/opt/daeroh-verifier-toolchain/android-sdk --list_installed
```

Then record the manifest with the same layout:

```sh
python3 tool/release/record_trusted_toolchain.py \
  --root /opt/daeroh-verifier-toolchain/android-sdk \
  --jdk-root /opt/daeroh-verifier-toolchain/jdk17 \
  --output /opt/daeroh-verifier-toolchain/trusted-public-toolchain.json
```

The recorded command-line-tools tree is
`06973c0511cb548d5904221c176b490b0c213a17062524e12c7e2460af9ed7ad` and the
pinned `apkanalyzer` starts `c3277b8f17d26159`. The reproducibly provisioned
build-tools, JDK `bin`, JDK `lib`, and JDK `conf` trees are pinned in
`release_contract.json`; `conf`, including `conf/security/java.security`, is
part of the authenticated runtime.

## Evidence packaging before final validation

Use the [generate → assemble → validate procedure](RELEASE_DISTRIBUTION.md#assemble-public-evidence-generate--assemble--validate).
Generate per-APK SBOM/license inventories with `tool/sbom/generate.py` and
fresh signed-APK facts with `tool/release/inspect_public_apk.py`, then collect
only the specified JSON files and the two-build comparison in a private input
tree. The generator's indented encoding is intentionally unchanged.

```sh
python3 tool/release/assemble_evidence_archive.py \
  --input-directory /absolute/private/evidence-input \
  --output-directory /absolute/private/assembled
python3 tool/release/validate_evidence_archive.py \
  /absolute/private/assembled/hermes-console-release-evidence.tar.gz
```

This creates canonical JSON members, inner checksums and a deterministic tar;
manual tar assembly of raw generator output fails provenance validation. Put
only the tar beside the three final signed `full` APKs, regenerate the outer
`SHA256SUMS`, then run `validate_public_assets.sh` with the reviewed source
identity, trusted toolchain manifest and selected private `double-build-manifest.json`.
Keep the latter with its original replica directories and comparison report,
outside the public assets. Assembly does not replace the final provenance/license
checks or authorize publication.

## Required real-entrypoint regression gate

Before a release, set `DAEROH_VERIFIER_TOOLCHAIN` to the reviewed pinned
inspection SDK/JDK cache root, `DAEROH_ANDROID_JAR` to the compile-only API 36
`android.jar`, and `DAEROH_LOCAL_TOOLCHAIN_LAUNCHER` to the executable
owner-local toolchain launcher. The launcher is deliberately untracked and must
have its normal full SDK/Flutter environment available. Use generic local paths;
never commit private paths or signing material. From the exact reviewed checkout:

```sh
export DAEROH_VERIFIER_TOOLCHAIN=/absolute/path/to/reviewed-verifier-cache
export DAEROH_ANDROID_JAR=/absolute/path/to/android-36/android.jar
export DAEROH_LOCAL_TOOLCHAIN_LAUNCHER=/absolute/path/to/owner-local-launcher
export DAEROH_RELEASE_GATE=1
"$DAEROH_LOCAL_TOOLCHAIN_LAUNCHER" python3 -m unittest discover -s test -p 'release_real_entrypoints_test.py'
```

A release must not proceed if any test in this module skips or fails. The
always-on explicit-release-gate prerequisite test fails rather than silently
skipping when the real-APK prerequisites are absent. Plain discovery without
these variables skips the real-APK cases; it is not this release gate. These
throwaway-signed host fixtures and recorded GitHub transport test the checker,
not production signing, an app build, or emulator/device acceptance.

## Verified checker scope

A historical throwaway Daeroh `full` split set built with
`HERMES_LOCAL_AGENT=true`, signed v3-only with a throwaway lineage, passed direct
inspector reinspection with the pinned tools. The pinned analyzer output fixture
covers its implied capped `READ_EXTERNAL_STORAGE` compatibility record and its
`maxSdkVersion` suffixes; normalization accepts only that exact implication and
still requires manifest and policy equality. Wrong package, label, signature
scheme, lineage, predecessor, ABI version code, permissions, native private
path, tag namespace, and JDK configuration drift are rejection controls. hconsole
uses a separate first-signer policy: it rejects v1/v2 material and any v3
proof-of-rotation, even when the signer itself is correct.

Final public-asset validation has no third-party build attestation. CI verifies
source and policy only; the APKs are built and signed on the owner-controlled
machine and have no CI-built-artifact or third-party build record. The final
gate validates the same five-file snapshot against the reviewed source tag and
commit, signer continuity, measured APK facts and packaged license inventory,
checksums, evidence archive, and the retained selected build records and APKs.
This proves the correspondence with a local two-build result, not independent
reproducibility or approval of publication.

## Recovery

If the hconsole release keystore or password is lost, a fresh key alone cannot
update existing hconsole installs in place. Keep offline backups of the
keystore and password under AC's control and keep the password in AC's
password vault. Do not distribute these private materials. Recovery of older
Daeroh installs is a separate historical signing concern.

For the complete approval and evidence sequence, see
[OPEN_SOURCE_RELEASE_CHECKLIST.md](OPEN_SOURCE_RELEASE_CHECKLIST.md).
