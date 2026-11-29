#!/usr/bin/env bash

set -Eeuo pipefail

readonly ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
readonly ANDROID_DIR="$ROOT/android"
readonly KEY_PROPERTIES="$ROOT/key.properties"
readonly EXPECTED_PACKAGE="cool.n0thing.daeroh"
readonly AAB_REL="build/app/outputs/bundle/playRelease/app-play-release.aab"

usage() {
  cat <<'USAGE'
Usage: tool/qa/release_rehearsal.sh <action>

Actions:
  doctor       Checks tools and signing configuration without printing values.
  signing      Validates signing and verifies that a missing upload key fails safely.
  manifest     Merges and inspects the Play manifest without packaging an AAB.
  preflight    Runs doctor + signing + manifest without generating an AAB.
  build        Runs preflight and builds the Play AAB locally.

This lab has no publishing, upload, or Play Console commands.
It reads local configuration and writes artifacts only inside build/.
USAGE
}

fail() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

require_command() {
  command -v "$1" >/dev/null 2>&1 || fail "missing required tool: $1"
}

assert_project() {
  [[ -f "$ROOT/pubspec.yaml" ]] || fail "the script is not inside the Flutter project"
  [[ -f "$ANDROID_DIR/app/build.gradle.kts" ]] || fail "build.gradle.kts is missing"
}

key_has_value() {
  local key="$1"
  awk -F= -v wanted="$key" '
    $1 == wanted {
      sub(/^[^=]*=/, "")
      if (length($0) > 0) found = 1
    }
    END { exit(found ? 0 : 1) }
  ' "$KEY_PROPERTIES"
}

doctor() {
  assert_project
  require_command git
  require_command flutter
  require_command java
  require_command stat
  require_command unshare
  require_command mount

  [[ -f "$KEY_PROPERTIES" ]] || fail "key.properties is missing; keep it out of Git"
  git -C "$ROOT" check-ignore -q key.properties ||
    fail "Git does not ignore key.properties"
  if git -C "$ROOT" ls-files --error-unmatch key.properties >/dev/null 2>&1; then
    fail "Git tracks key.properties"
  fi

  local mode permissions key
  mode="$(stat -c '%a' "$KEY_PROPERTIES")"
  permissions=$((8#$mode))
  (( (permissions & 0077) == 0 )) ||
    fail "key.properties grants permissions to group or others"
  for key in storeFile storePassword keyAlias keyPassword; do
    key_has_value "$key" || fail "a required signing field is missing"
  done

  printf 'Doctor OK: signing configuration is present, private, ignored by Git, and untracked (mode %s).\n' "$mode"
  printf 'No values, keystore paths, or fingerprints were printed.\n'
}

validate_signing_present() {
  "$ANDROID_DIR/gradlew" -p "$ANDROID_DIR" :app:validateReleaseSigning \
    --console=plain >/dev/null
  printf 'Signing configured: Gradle validation passed.\n'
}

validate_signing_absent() {
  local log status
  log="$(mktemp "${TMPDIR:-/tmp}/hermes-release-signing.XXXXXX")"
  chmod 600 "$log"
  trap 'rm -f "$log"' RETURN

  set +e
  unshare -Urm --map-root-user sh -c '
    mount --bind /dev/null "$1" &&
    cd "$2" &&
    HOME="$3" GRADLE_USER_HOME="$3/.gradle" \
      ./gradlew :app:validateReleaseSigning --console=plain --no-daemon
  ' sh "$KEY_PROPERTIES" "$ANDROID_DIR" "$HOME" >"$log" 2>&1
  status=$?
  set -e

  (( status != 0 )) || fail "release signing accepted a configuration without an upload key"
  grep -q 'Release signing is not configured' "$log" ||
    fail "the missing-upload-key failure did not match the expected error"
  rm -f "$log"
  trap - RETURN
  printf 'Missing upload key: confirmed explicit, safe failure in an isolated namespace.\n'
}

signing() {
  doctor
  validate_signing_present
  validate_signing_absent
}

manifest() {
  assert_project
  "$ANDROID_DIR/gradlew" -p "$ANDROID_DIR" :app:processPlayReleaseManifest \
    --console=plain >/dev/null

  local merged forbidden_permission
  merged="$ROOT/build/app/intermediates/merged_manifests/playRelease/processPlayReleaseManifest/AndroidManifest.xml"
  [[ -f "$merged" ]] || fail "the merged Play manifest was not generated"
  grep -q "package=\"$EXPECTED_PACKAGE\"" "$merged" ||
    fail "unexpected Play applicationId"
  grep -q 'android:minSdkVersion="29"' "$merged" || fail "unexpected minSdk"
  grep -q 'android:targetSdkVersion="36"' "$merged" || fail "unexpected targetSdk"
  grep -q 'android:allowBackup="false"' "$merged" || fail "backups are not disabled"
  grep -q 'android:usesCleartextTraffic="false"' "$merged" ||
    fail "the main manifest allows cleartext globally"
  grep -q 'android:networkSecurityConfig="@xml/network_security_config"' "$merged" ||
    fail "the release network policy is missing"
  grep -q '<uses-permission android:name="android.permission.FOREGROUND_SERVICE_MICROPHONE"' "$merged" ||
    fail "the microphone FGS permission declared in Play is missing"
  grep -q '<uses-permission android:name="android.permission.FOREGROUND_SERVICE_MEDIA_PLAYBACK"' "$merged" ||
    fail "the media playback FGS permission declared in Play is missing"
  grep -q '<uses-permission android:name="android.permission.FOREGROUND_SERVICE_REMOTE_MESSAGING"' "$merged" ||
    fail "the remote messaging FGS permission declared in Play is missing"
  grep -q 'android:foregroundServiceType="dataSync|remoteMessaging|microphone|mediaPlayback"' "$merged" ||
    fail "the Play service does not declare exactly dataSync|remoteMessaging|microphone|mediaPlayback"
  for forbidden_permission in \
    android.permission.READ_PHONE_STATE \
    android.permission.READ_EXTERNAL_STORAGE; do
    if grep -q "<uses-permission android:name=\"$forbidden_permission\"" "$merged"; then
      fail "the Play flavor contains an unused implicit permission: $forbidden_permission"
    fi
  done
  if grep -q '<uses-permission android:name="com.termux.permission.RUN_COMMAND"' "$merged" ||
     grep -q '<uses-permission android:name="android.permission.REQUEST_IGNORE_BATTERY_OPTIMIZATIONS"' "$merged" ||
     grep -q '<package android:name="com.termux"' "$merged"; then
    fail "the Play flavor contains Termux-only permissions or queries"
  fi
  grep -Rqs 'TransportPrivacy.requireAllowed' "$ROOT/lib/core" ||
    fail "the runtime transport policy guard was not found"

  printf 'Play manifest OK: checked identity, SDK, backups, network policy, voice FGS, and Termux separation.\n'
}

preflight() {
  signing
  manifest
  printf 'Release preflight OK; no AAB has been generated.\n'
}

build_aab() {
  preflight
  (
    cd "$ROOT"
    flutter build appbundle --release --flavor play \
      --dart-define=HERMES_FLAVOR=play
  )
  [[ -f "$ROOT/$AAB_REL" ]] || fail "Flutter did not produce the expected AAB"
  printf 'Local AAB built: %s\n' "$AAB_REL"
  printf 'Nothing was published or uploaded.\n'
}

main() {
  case "${1:-}" in
    doctor) doctor ;;
    signing) signing ;;
    manifest) manifest ;;
    preflight) preflight ;;
    build) build_aab ;;
    -h|--help|help|'') usage ;;
    *) usage; fail "unknown action: $1" ;;
  esac
}

main "$@"
