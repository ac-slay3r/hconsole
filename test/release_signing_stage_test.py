"""Integration control for owner-local final signing in the double-build path."""
from __future__ import annotations

import json
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


class DoubleBuildSigningStageTest(unittest.TestCase):
    def test_unpinned_production_gate_rejects_caller_certificate(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            tools = root / "tool/release"
            shutil.copytree(ROOT / "tool/release", tools, ignore=shutil.ignore_patterns("__pycache__"))
            contract = tools / "release_contract.json"
            policy = json.loads(contract.read_text())
            policy["signerContinuity"]["direct-public"]["certificateSha256"] = None
            contract.write_text(json.dumps(policy))
            dummy = root / "not-a-credential"
            dummy.touch()
            output = root / "output"
            result = subprocess.run(
                ["bash", str(tools / "double_build.sh"), "direct-public", str(root), "cd" * 20,
                 str(dummy), str(output), "ab" * 32, str(dummy), str(dummy)], capture_output=True, text=True,
            )
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("not pinned", result.stderr)
            self.assertFalse(output.exists())

    def test_signs_each_split_before_manifest_and_comparison(self) -> None:
        with tempfile.TemporaryDirectory(prefix="daeroh-signing-stage-") as temporary:
            root = Path(temporary)
            source = root / "source"
            source.mkdir()
            subprocess.run(["git", "init", "-q", str(source)], check=True)
            subprocess.run(["git", "-C", str(source), "config", "user.name", "Fixture"], check=True)
            subprocess.run(["git", "-C", str(source), "config", "user.email", "fixture@example.invalid"], check=True)
            shutil.copy2(ROOT / "pubspec.lock", source / "pubspec.lock")
            shutil.copy2(ROOT / ".gitignore", source / ".gitignore")
            (source / "pubspec.yaml").write_text("name: fixture\nversion: 1.2.3+4\n")
            (source / "android").mkdir()
            (source / "android/build.gradle").write_text("// fixture\n")
            shutil.copytree(ROOT / "tool/release", source / "tool/release", ignore=shutil.ignore_patterns("__pycache__"))
            contract = source / "tool/release/release_contract.json"
            policy = json.loads(contract.read_text())
            policy["signerContinuity"]["direct-public"]["certificateSha256"] = "ab" * 32
            contract.write_text(json.dumps(policy))
            subprocess.run(["git", "-C", str(source), "add", "."], check=True)
            subprocess.run(["git", "-C", str(source), "commit", "-qm", "fixture"], check=True)
            commit = subprocess.check_output(["git", "-C", str(source), "rev-parse", "HEAD"], text=True).strip()

            tools = root / "tools"
            tools.mkdir()
            flutter = tools / "flutter"
            flutter.write_text(
                "#!/usr/bin/env bash\nset -Eeuo pipefail\n"
                "if [[ $1 == pub ]]; then exit 0; fi\n"
                "grep -Fxq 'org.gradle.daemon=false' \"$GRADLE_USER_HOME/gradle.properties\"\n"
                "grep -Fxq 'kotlin.compiler.execution.strategy=in-process' \"$GRADLE_USER_HOME/gradle.properties\"\n"
                "mkdir -p build/app/outputs/flutter-apk\n"
                "for n in app-arm64-v8a-full-release.apk app-armeabi-v7a-full-release.apk app-x86_64-full-release.apk; do printf 'gradle:%s\\n' \"$n\" > build/app/outputs/flutter-apk/$n; done\n"
            )
            flutter.chmod(0o700)
            java = tools / "java"
            java.write_text("#!/bin/sh\nexit 0\n")
            java.chmod(0o700)
            android_home = root / "android-sdk"
            apksigner = android_home / "build-tools/36.0.0/apksigner"
            apksigner.parent.mkdir(parents=True)
            apksigner.write_text(
                "#!/usr/bin/env bash\nset -Eeuo pipefail\n"
                "if [[ $1 == verify ]]; then\n"
                "  printf 'Verifies\\nVerified using v1 scheme (JAR): false\\nVerified using v2 scheme (APK): false\\nVerified using v3 scheme (APK): true\\nSigner #1 certificate SHA-256 digest: %s\\n' '" + "ab" * 32 + "'\n"
                "  exit 0\nfi\n"
                "[[ $1 == sign ]]\n[[ $* != *'--lineage'* ]]\n[[ $* != *'--rotation-min-sdk-version'* ]]\n[[ $* == *'--ks-key-alias hconsole-release'* ]]\n[[ $* == *'--v1-signing-enabled false'* ]]\n[[ $* == *'--v2-signing-enabled false'* ]]\n[[ $* == *'--v3-signing-enabled true'* ]]\n"
                "out=''; last=''\nfor a in \"$@\"; do [[ $last == --out ]] && out=$a; last=$a; done\n"
                "input=${!#}; cat \"$input\" > \"$out\"; printf 'v3-final\\n' >> \"$out\"\n"
            )
            apksigner.chmod(0o700)
            key_properties = root / "key.properties"
            key_properties.write_text("storeFile=unused\n")
            keystore = root / "throwaway.p12"
            password = root / "throwaway.password"
            keystore.write_bytes(b"throwaway")
            password.write_text("throwaway\n")
            output = root / "output"
            result = subprocess.run(
                ["bash", str(source / "tool/release/double_build.sh"), "direct-public", str(source), commit,
                 str(key_properties), str(output), "ab" * 32, str(keystore), str(password)],
                text=True, capture_output=True,
                env={**os.environ, "PATH": f"{tools}:{os.environ['PATH']}", "ANDROID_HOME": str(android_home),
                     "ANDROID_SDK_ROOT": str(android_home), "JAVA_HOME": str(root / "jdk")},
            )
            artifacts = list((output / "replica-a").glob("*.apk"))
            signed_final = all(path.read_bytes().endswith(b"v3-final\n") for path in artifacts)
            manifest = (output / "double-build-manifest.json").read_text() if (output / "double-build-manifest.json").exists() else ""
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(artifacts), 3)
        self.assertTrue(signed_final)
        self.assertIn('"replicas"', manifest)
        self.assertIn('"a"', manifest)


if __name__ == "__main__":
    unittest.main()
