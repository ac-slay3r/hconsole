#!/usr/bin/env bash
# Build twice from clean clones. Never publishes and never writes into the repo.
set -Eeuo pipefail

# Never inherit repository-selection variables from the caller. In particular,
# a shared GIT_INDEX_FILE would make clean-source checks inspect the wrong index.
unset GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES
unset GIT_DIR GIT_WORK_TREE

readonly LOCK_SHA256="14328be1a42a6839e16931c8953acacdc2b063ce17672521f6687cc1e2644717"
readonly SCRIPT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

fail() {
  printf 'ERROR: clean double-build gate failed.\n' >&2
  exit 1
}
trap fail ERR

[[ $# -eq 8 ]] || fail
readonly CHANNEL="$1"
readonly SOURCE_ROOT="$(readlink -e -- "$2")"
readonly COMMIT="$3"
readonly KEY_PROPERTIES="$(readlink -e -- "$4")"
readonly OUTPUT_ROOT="$(readlink -m -- "$5")"
readonly EXPECTED_CERT_SHA256="${6,,}"
readonly KEYSTORE="$(readlink -e -- "$7")"
readonly PASSWORD_FILE="$(readlink -e -- "$8")"

[[ "$CHANNEL" == direct-public ]] || fail
[[ "$COMMIT" =~ ^[0-9a-f]{40}([0-9a-f]{24})?$ ]] || fail
[[ "$EXPECTED_CERT_SHA256" =~ ^[0-9a-f]{64}$ ]] || fail
[[ -d "$SOURCE_ROOT" && ! -L "$SOURCE_ROOT" ]] || fail
[[ -f "$KEY_PROPERTIES" && ! -L "$KEY_PROPERTIES" ]] || fail
[[ -f "$KEYSTORE" && ! -L "$KEYSTORE" ]] || fail
[[ -f "$PASSWORD_FILE" && ! -L "$PASSWORD_FILE" ]] || fail
readonly POLICY="$SCRIPT_ROOT/tool/release/release_contract.json"
# The CLI digest is a confirmation, not an authority. No build tooling or
# output is started until trusted source policy contains a reviewed pin.
PINNED_CERT_SHA256="$(python3 -IB - "$POLICY" <<'PY'
import sys
from pathlib import Path

policy = Path(sys.argv[1])
sys.path.insert(0, str(policy.parent))
from inspect_public_apk import InspectionError, reviewed_contract

try:
    contract = reviewed_contract(policy)
    if contract["acceptedPredecessorCertificateSha256"] is not None:
        raise InspectionError("this build gate requires a first-signer release contract")
    print(contract["certificateSha256"])
except InspectionError as error:
    print(f"ERROR: {error or 'invalid reviewed release contract'}.", file=sys.stderr)
    raise SystemExit(1) from None
PY
)" || fail
readonly PINNED_CERT_SHA256
if [[ "$EXPECTED_CERT_SHA256" != "$PINNED_CERT_SHA256" ]]; then
  printf 'ERROR: supplied signer does not match the reviewed release contract.\n' >&2
  fail
fi
[[ -z "$(git -C "$SOURCE_ROOT" status --porcelain=v1 --untracked-files=all)" ]] || fail
[[ "$(git -C "$SOURCE_ROOT" rev-parse HEAD)" == "$COMMIT" ]] || fail
[[ ! -L "$SOURCE_ROOT/tool/release/release_contract.json" ]] || fail
cmp -s -- "$POLICY" "$SOURCE_ROOT/tool/release/release_contract.json" || fail
[[ "$OUTPUT_ROOT" != "$SOURCE_ROOT" && "$OUTPUT_ROOT" != "$SOURCE_ROOT"/* ]] || fail
[[ ! -e "$OUTPUT_ROOT" ]] || fail


for tool in flutter git python3 java sha256sum install mktemp mv; do
  command -v "$tool" >/dev/null
done
readonly CLEAN_ANDROID_HOME="${ANDROID_HOME-}"
readonly CLEAN_ANDROID_SDK_ROOT="${ANDROID_SDK_ROOT-}"
if [[ -n "${JAVA_HOME-}" ]]; then
  CLEAN_JAVA_HOME="$JAVA_HOME"
else
  CLEAN_JAVA_HOME="$(dirname -- "$(dirname -- "$(readlink -e -- "$(command -v java)")")")"
fi
readonly CLEAN_JAVA_HOME
readonly APKSIGNER="${DAEROH_APKSIGNER:-${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}/build-tools/36.0.0/apksigner}"
[[ -x "$APKSIGNER" && ! -L "$APKSIGNER" ]] || fail
[[ -n "$CLEAN_ANDROID_HOME" || -n "$CLEAN_ANDROID_SDK_ROOT" ]] || fail
[[ -n "$CLEAN_JAVA_HOME" ]] || fail
umask 077
readonly WORK="$(mktemp -d "${TMPDIR:-/tmp}/hermes-double-build.XXXXXX")"
readonly OUTPUT_PARENT="$(dirname -- "$OUTPUT_ROOT")"
mkdir -p -- "$OUTPUT_PARENT"
readonly STAGING_ROOT="$(mktemp -d "$OUTPUT_PARENT/.double-build.XXXXXX")"
cleanup() {
  rm -rf -- "$WORK"
  if [[ -e "$STAGING_ROOT" ]]; then
    rm -rf -- "$STAGING_ROOT"
  fi
}
trap cleanup EXIT
chmod 700 -- "$STAGING_ROOT"

build_replica() {
  local replica="$1"
  # Recreate every build-visible input at the same absolute path for each
  # sequential replica. Only the copied, signed outputs remain side by side.
  local clone="$WORK/source"
  local home="$WORK/home"
  local pub_cache="$WORK/pub-cache"
  local gradle_home="$WORK/gradle"
  local tmp="$WORK/tmp"
  local destination="$STAGING_ROOT/replica-$replica"
  rm -rf -- "$clone" "$home" "$pub_cache" "$gradle_home" "$tmp"
  mkdir -m 700 -- "$home" "$pub_cache" "$gradle_home" "$tmp" "$destination"
  # No reusable build processes may keep writing into the replica's isolated
  # directories after Flutter returns: the next replica deletes them.
  printf '%s\n' 'org.gradle.daemon=false' 'kotlin.compiler.execution.strategy=in-process' \
    > "$gradle_home/gradle.properties"
  git clone --no-local --no-hardlinks --recurse-submodules -- "$SOURCE_ROOT" "$clone" >/dev/null
  git -C "$clone" checkout --detach "$COMMIT" >/dev/null
  git -C "$clone" submodule update --init --recursive >/dev/null
  [[ -z "$(git -C "$clone" status --porcelain=v1 --untracked-files=all)" ]]
  printf '%s  %s\n' "$LOCK_SHA256" "$clone/pubspec.lock" | sha256sum --strict -c -
  install -m 600 -- "$KEY_PROPERTIES" "$clone/key.properties"
  local source_epoch
  source_epoch="$(git -C "$clone" show -s --format=%ct HEAD)"
  if [[ "$CHANNEL" == direct-public ]]; then
    (
      cd "$clone"
      env -i PATH="$PATH" HOME="$home" PUB_CACHE="$pub_cache" TMPDIR="$tmp" \
        GRADLE_USER_HOME="$gradle_home" SOURCE_DATE_EPOCH="$source_epoch" \
        ANDROID_HOME="$CLEAN_ANDROID_HOME" \
        ANDROID_SDK_ROOT="$CLEAN_ANDROID_SDK_ROOT" JAVA_HOME="$CLEAN_JAVA_HOME" \
        flutter pub get --enforce-lockfile
      env -i PATH="$PATH" HOME="$home" PUB_CACHE="$pub_cache" TMPDIR="$tmp" \
        GRADLE_USER_HOME="$gradle_home" SOURCE_DATE_EPOCH="$source_epoch" \
        ANDROID_HOME="$CLEAN_ANDROID_HOME" \
        ANDROID_SDK_ROOT="$CLEAN_ANDROID_SDK_ROOT" JAVA_HOME="$CLEAN_JAVA_HOME" \
        flutter build apk --release --flavor full --split-per-abi \
          --dart-define=HERMES_FLAVOR=full \
          --dart-define=HERMES_LOCAL_AGENT=false
    )
    # Gradle's configured signer produces the initial split APKs. Re-sign each
    # one before it leaves this replica so comparison, manifest capture and all
    # downstream consumers bind the final v3-only, standalone-signer bytes.
    local unsigned="$tmp/unsigned"
    mkdir -m 700 -- "$unsigned"
    local apk
    for apk in "$clone"/build/app/outputs/flutter-apk/*-full-release.apk; do
      [[ -f "$apk" && ! -L "$apk" ]] || fail
      local signed="$unsigned/$(basename -- "$apk")"
      "$APKSIGNER" sign --ks "$KEYSTORE" --ks-key-alias hconsole-release \
        --ks-pass "file:$PASSWORD_FILE" --min-sdk-version 29 \
        --v1-signing-enabled false --v2-signing-enabled false \
        --v3-signing-enabled true --v4-signing-enabled false --out "$signed" "$apk"
      "$APKSIGNER" verify --verbose --print-certs --min-sdk-version 29 "$signed" \
        | python3 -IB -c '
import sys
sys.path.insert(0, sys.argv[1])
from inspect_public_apk import InspectionError, V3_ONLY, signature_measurement
try:
    if signature_measurement(sys.stdin.read()) != (sys.argv[2], V3_ONLY):
        raise InspectionError
except InspectionError:
    raise SystemExit("ERROR: signed APK does not match the reviewed certificate and v3-only policy.")
' "$SCRIPT_ROOT/tool/release" "$PINNED_CERT_SHA256"
      install -m 600 -- "$signed" "$destination/"
    done
  fi
  rm -f -- "$clone/key.properties"
}

manifest_tools=()
manifest_tool_hashes=()
for tool in flutter git python3 java sha256sum install mktemp mv; do
  tool_path="$(command -v "$tool")"
  tool_resolved="$(readlink -e -- "$tool_path")"
  tool_digest="$(sha256sum -- "$tool_resolved")"
  tool_digest="${tool_digest%% *}"
  manifest_tools+=(--tool "$tool=$tool_resolved")
  manifest_tool_hashes+=(--expected-tool-sha "$tool=$tool_digest")
done

build_replica a
build_replica b

python3 "$SCRIPT_ROOT/tool/release/compare_rebuilds.py" \
  --channel direct-public \
  --first "$STAGING_ROOT/replica-a" \
  --second "$STAGING_ROOT/replica-b" \
  --output "$STAGING_ROOT/rebuild-comparison.json"
chmod 600 "$STAGING_ROOT/rebuild-comparison.json"
python3 "$SCRIPT_ROOT/tool/release/double_build_manifest.py" write \
  --root "$SOURCE_ROOT" \
  --channel "$CHANNEL" \
  --first "$STAGING_ROOT/replica-a" \
  --second "$STAGING_ROOT/replica-b" \
  --comparison "$STAGING_ROOT/rebuild-comparison.json" \
  --expected-signer-sha256 "$EXPECTED_CERT_SHA256" \
  --android-home "$CLEAN_ANDROID_HOME" \
  --android-sdk-root "$CLEAN_ANDROID_SDK_ROOT" \
  --java-home "$CLEAN_JAVA_HOME" \
  "${manifest_tools[@]}" \
  "${manifest_tool_hashes[@]}" \
  --output "$STAGING_ROOT/double-build-manifest.json"
chmod 600 "$STAGING_ROOT/double-build-manifest.json"
mv -- "$STAGING_ROOT" "$OUTPUT_ROOT"
trap - ERR
printf 'Clean double-build completed outside the repository; no publication performed.\n'
