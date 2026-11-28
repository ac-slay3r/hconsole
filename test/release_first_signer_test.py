"""First hconsole signer policy; no release credentials are used."""
from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

from tool.release import inspect_public_apk as inspector

ROOT = Path(__file__).resolve().parents[1]
POLICY = ROOT / "tool/release/release_contract.json"
WRONG_CERT = "ab" * 32


class FirstSignerPolicyTest(unittest.TestCase):
    def unpinned_tools(self, directory):
        tools = directory / "tool/release"
        shutil.copytree(POLICY.parent, tools, ignore=shutil.ignore_patterns("__pycache__"))
        contract = tools / POLICY.name
        policy = json.loads(contract.read_text())
        policy["signerContinuity"]["direct-public"]["certificateSha256"] = None
        contract.write_text(json.dumps(policy))
        return tools

    def test_production_policy_uses_a_standalone_hconsole_identity(self):
        policy = json.loads(POLICY.read_text())
        self.assertEqual(policy["android"]["packageId"], "cool.n0thing.hcon")
        self.assertEqual(policy["android"]["displayName"], "hconsole")
        direct = policy["signerContinuity"]["direct-public"]
        self.assertIsNone(direct["acceptedPredecessorCertificateSha256"])
        self.assertIsNone(direct["predecessorCapabilities"])
        if direct["certificateSha256"] is not None:
            self.assertEqual(inspector.reviewed_contract(POLICY)["certificateSha256"], direct["certificateSha256"])

    def test_public_inspector_cannot_get_signer_from_argument(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            tools = self.unpinned_tools(root)
            output = root / "facts.json"
            result = subprocess.run([
                sys.executable, str(tools / "inspect_public_apk.py"),
                "--artifact", "unused", "--expected", "unused", "--expected-artifact-name", "unused",
                "--expected-abi", "arm64-v8a", "--expected-signer-sha256", WRONG_CERT,
                "--policy", str(tools / POLICY.name), "--aapt", "unused", "--apkanalyzer", "unused",
                "--apksigner", "unused", "--output", str(output),
            ], capture_output=True, text=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("not pinned", result.stderr)
            self.assertFalse(output.exists())

    def test_final_provenance_reports_unpinned_policy_without_traceback(self):
        with tempfile.TemporaryDirectory() as directory:
            tools = self.unpinned_tools(Path(directory))
            result = subprocess.run([
                sys.executable, str(tools / "validate_public_apk_provenance.py"),
                "--archive", "unused", "--asset-directory", "unused", "--trusted-toolchain", "unused",
            ], capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("not pinned", result.stderr)
        self.assertNotIn("Traceback", result.stderr)

    def test_reviewed_pin_enables_policy_but_not_a_rotation(self):
        with tempfile.TemporaryDirectory() as directory:
            policy = json.loads(POLICY.read_text())
            direct = policy["signerContinuity"]["direct-public"]
            direct["certificateSha256"] = WRONG_CERT
            path = Path(directory) / "release_contract.json"
            path.write_text(json.dumps(policy))
            contract = inspector.reviewed_contract(path)
            self.assertEqual(contract["certificateSha256"], WRONG_CERT)
            self.assertIsNone(contract["acceptedPredecessorCertificateSha256"])
            direct["predecessorCapabilities"] = {"installedData": True}
            path.write_text(json.dumps(policy))
            with self.assertRaises(inspector.InspectionError):
                inspector.reviewed_contract(path)


class FirstSignerApkTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        sdk = Path(os.environ.get("ANDROID_HOME", "/nonexistent"))
        tools = sdk / "build-tools/36.0.0"
        cls.apksigner = tools / "apksigner"
        aapt, android_jar = tools / "aapt", sdk / "platforms/android-36/android.jar"
        if not all(path.is_file() for path in (cls.apksigner, aapt, android_jar)) or not shutil.which("keytool"):
            raise unittest.SkipTest("requires Android SDK 36 and keytool; run under the Android toolchain launcher")
        root = Path(cls.enterClassContext(tempfile.TemporaryDirectory()))
        for alias in ("fixture-old", "fixture-new"):
            cls.run_tool("keytool", "-genkeypair", "-keyalg", "RSA", "-keysize", "2048", "-validity", "1",
                         "-dname", f"CN={alias}", "-storetype", "PKCS12", "-keystore", root / f"{alias}.p12",
                         "-alias", alias, "-storepass", "fixture-only")
        manifest = root / "AndroidManifest.xml"
        manifest.write_text('<manifest xmlns:android="http://schemas.android.com/apk/res/android" '
                            'package="cool.n0thing.hcon"><uses-sdk android:minSdkVersion="29"/>'
                            '<application android:label="hconsole"/></manifest>')
        unsigned, lineage = root / "unsigned.apk", root / "lineage"
        cls.run_tool(aapt, "package", "-f", "-M", manifest, "-I", android_jar, "-F", unsigned)

        def signer(alias):
            return ["--ks", root / f"{alias}.p12", "--ks-key-alias", alias, "--ks-pass", "pass:fixture-only"]

        current = signer("fixture-new")
        cls.run_tool(cls.apksigner, "rotate", "--out", lineage, "--old-signer", *signer("fixture-old"),
                     "--new-signer", *current)
        cls.variants = {}
        for name, v1, v2, extra in (
            ("first", "false", "false", ()),
            ("v1", "true", "false", ()),
            ("v2", "false", "true", ()),
            ("rotated", "false", "false", ("--lineage", lineage, "--rotation-min-sdk-version", "29")),
        ):
            apk = root / f"{name}.apk"
            cls.run_tool(cls.apksigner, "sign", *current, "--min-sdk-version", "29",
                         "--v1-signing-enabled", v1, "--v2-signing-enabled", v2, "--v3-signing-enabled", "true",
                         *extra, "--out", apk, unsigned)
            cls.variants[name] = apk

    @staticmethod
    def run_tool(*command):
        result = subprocess.run(command, capture_output=True, text=True, timeout=30)
        if result.returncode:
            raise RuntimeError(result.stderr)
        return result.stdout

    def test_real_standalone_v3_signer_is_accepted(self):
        apk = self.variants["first"]
        measurement = inspector.first_signer_measurement(apk, self.apksigner, 29)
        verified = self.run_tool(self.apksigner, "verify", "--verbose", "--print-certs", apk)
        self.assertEqual(measurement, inspector.signature_measurement(verified))

    def test_real_v1_or_v2_material_is_rejected_even_when_v3_verifies(self):
        for variant in ("v1", "v2"):
            with self.subTest(variant=variant):
                apk = self.variants[variant]
                self.run_tool(self.apksigner, "verify", "--min-sdk-version", "29", apk)
                with self.assertRaisesRegex(inspector.InspectionError, "v3-only"):
                    inspector.first_signer_measurement(apk, self.apksigner, 29)

    def test_real_v3_proof_of_rotation_is_rejected_for_first_signer(self):
        apk = self.variants["rotated"]
        self.run_tool(self.apksigner, "verify", "--min-sdk-version", "29", apk)
        with self.assertRaisesRegex(inspector.InspectionError, "lineage"):
            inspector.first_signer_measurement(apk, self.apksigner, 29)
