import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from xml.etree import ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tool/release"))
import inspect_public_apk as inspector  # type: ignore[import-not-found]
import double_build_manifest  # type: ignore[import-not-found]
import public_build_binding  # type: ignore[import-not-found]

POLICY = ROOT / "tool/release/full_release_policy.json"

RETIRED_PERMISSIONS = {
    "com.termux.permission.RUN_COMMAND",
    "android.permission.REQUEST_IGNORE_BATTERY_OPTIMIZATIONS",
}


class FullAndroidManifestTest(unittest.TestCase):
    def test_full_source_and_permission_policy_remove_the_termux_surface(self):
        overlay = ROOT / "android/app/src/full/AndroidManifest.xml"
        if overlay.exists():
            xml = ET.parse(overlay).getroot()
            self.assertFalse(xml.findall("./uses-permission"))
            self.assertFalse(xml.findall("./queries"))
        policy = json.loads(POLICY.read_text())
        self.assertFalse(RETIRED_PERMISSIONS & {p["name"] for p in policy["permissions"]})
        self.assertLessEqual(RETIRED_PERMISSIONS, set(policy["forbiddenPermissions"]))
        self.assertEqual(policy["requiredPackageQueries"], [])

    def test_effective_hconsole_manifest_rejects_retired_visibility(self):
        template = '''<manifest xmlns:android="http://schemas.android.com/apk/res/android"
            package="cool.n0thing.hcon" android:versionCode="1" android:versionName="1.0.0">
          <uses-sdk android:minSdkVersion="29" android:targetSdkVersion="36"/>
          <queries><intent><data android:scheme="http"/></intent></queries>
          {}
          <application android:label="hconsole">
            <service android:name="com.example.Sync" android:foregroundServiceType="dataSync"/>
          </application>
        </manifest>'''
        self.assertEqual(inspector.parse_manifest(template.format(""))["packageQueries"], [])
        policy = json.loads(POLICY.read_text())
        for query in (
            '<package android:name="com.termux"/>',
            '<package android:name="org.fdroid.fdroid"/>',
            '<intent><action android:name="android.intent.action.VIEW"/>'
            '<data android:scheme="market"/></intent>',
        ):
            with self.subTest(query=query), self.assertRaisesRegex(inspector.InspectionError, "Termux"):
                manifest = inspector.parse_manifest(template.format(f"<queries>{query}</queries>"))
                inspector.validate_manifest_policy(manifest, policy)

    def test_release_build_and_evidence_disable_managed_termux(self):
        command = double_build_manifest.BUILD_COMMANDS["direct-public"]
        self.assertEqual(command, public_build_binding.BUILD_COMMAND)
        self.assertIn("--dart-define=HERMES_LOCAL_AGENT=false", command.split())
        script = (ROOT / "tool/release/double_build.sh").read_text().replace("\\\n", "")
        self.assertEqual(
            [("flutter build apk" + line.split("flutter build apk", 1)[1]).split()
             for line in script.splitlines() if "flutter build apk" in line],
            [command.split()],
        )

    def test_manifest_gate_accepts_current_policy_and_rejects_permission_drift(self):
        policy = json.loads(POLICY.read_text())
        attr = inspector.ANDROID
        root = ET.Element("manifest", {"package": "cool.n0thing.hcon",
                                       attr + "versionCode": "1", attr + "versionName": "1.0.0"})
        ET.SubElement(root, "uses-sdk", {attr + "minSdkVersion": "29", attr + "targetSdkVersion": "36"})
        for permission in policy["permissions"]:
            ET.SubElement(root, "uses-permission", {attr + key: str(value) for key, value in permission.items()})
        app = ET.SubElement(root, "application", {attr + "label": "hconsole", attr + "debuggable": "true"})
        for service in policy["foregroundServices"]:
            ET.SubElement(app, "service", {attr + "name": service["name"],
                                          attr + "foregroundServiceType": "|".join(service["types"])})
        with tempfile.TemporaryDirectory() as directory:
            manifest = Path(directory) / "AndroidManifest.xml"

            def run_gate():
                ET.ElementTree(root).write(manifest, encoding="utf-8")
                return subprocess.run(
                    [sys.executable, str(ROOT / "tool/release/check_full_android_manifest.py"), str(manifest)],
                    capture_output=True, text=True, check=False,
                )

            result = run_gate()
            self.assertEqual(result.returncode, 0, result.stderr)
            for permission in sorted(RETIRED_PERMISSIONS):
                with self.subTest(permission=permission):
                    added = ET.SubElement(root, "uses-permission", {attr + "name": permission})
                    result = run_gate()
                    self.assertEqual(result.returncode, 1, result.stderr)
                    self.assertIn(permission, result.stderr)
                    root.remove(added)
            storage = next(p for p in root.findall("uses-permission") if attr + "maxSdkVersion" in p.attrib)
            storage.attrib.pop(attr + "maxSdkVersion")
            result = run_gate()
            self.assertEqual(result.returncode, 1, result.stderr)
            self.assertIn("permission declarations", result.stderr)
