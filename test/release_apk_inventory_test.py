"""Disposable APK inventory tests; no production signing inputs."""
import hashlib
import json
import shutil
import subprocess
import tempfile
import unittest
import warnings
import zipfile
from pathlib import Path

import release_safety_gate_test as fixture_tools
from tool.release import validate_public_apk_provenance as provenance, verify_license_reviews as license_review


class ReleaseApkInventoryTest(unittest.TestCase):
    def test_final_shell_rejects_missing_private_manifest(self):
        command = fixture_tools.ROOT / "tool/release/validate_public_assets.sh"
        result = subprocess.run(["bash", str(command), "unused", "unused", "unused", "unused"],
                                capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("PRIVATE_DOUBLE_BUILD_MANIFEST", result.stderr)

    def test_consistent_fabricated_member_fails_at_provenance_boundary(self):
        helper = fixture_tools.Slice4ArtifactReinspectionTest()
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            source, public, evidence, _, expected, toolchain = helper.fixture(root)
            directory = evidence / "artifacts/full/app-arm64-v8a-full-release"
            for leaf in ("fullRelease.artifact.json", "fullRelease.license-review.json"):
                path = directory / leaf
                document = json.loads(path.read_bytes())
                rows = document.get("packagedFiles", document.get("packagedEntries"))
                rows[0]["path"] = "lib/arm64-v8a/libfabricated.so"
                path.write_bytes(fixture_tools.canonical(document))
            archive = helper.refresh_archive(evidence, public)
            with self.assertRaisesRegex(provenance.ProvenanceError, "packaged APK member set mismatch"):
                self.validate(helper, source, public, archive, expected, toolchain)

    @staticmethod
    def validate(helper, source, public, archive, expected, toolchain, **kwargs):
        provenance.validate_provenance(archive, public, expected, helper.signer,
                                       toolchain, source, expected.with_name("release-contract.json"),
                                       **kwargs)

    def test_valid_public_evidence_cannot_use_unrelated_private_build(self):
        helper = fixture_tools.Slice4ArtifactReinspectionTest()
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            source, public, _, archive, expected, toolchain = helper.fixture(root)
            selected = root / "direct-public-double-output"
            retained = selected.rename(root / "retained") / "double-build-manifest.json"
            alternate = root / "alternate-candidates"
            alternate.mkdir()
            paths = []
            for index, name in enumerate(fixture_tools.APKS):
                path = alternate / name
                if index == 0:
                    helper.write_apk(path, "different build bytes")
                else:
                    shutil.copy2(public / name, path)
                paths.append(path)
            _, unrelated = fixture_tools.Slice3BuildBindingTest().double_output(
                source, paths, "direct-public", signer=helper.signer)
            self.validate(helper, source, public, archive, expected, toolchain,
                          double_build_manifest_path=retained)
            with self.assertRaisesRegex(provenance.ProvenanceError, "selected private build"):
                self.validate(helper, source, public, archive, expected, toolchain,
                              double_build_manifest_path=unrelated)
            # Keep the authentic archived report, but swap just the candidate.
            first = next(iter(fixture_tools.APKS))
            shutil.copy2(alternate / first, public / first)
            with self.assertRaisesRegex(provenance.ProvenanceError, "APK differs from replica A"):
                self.validate(helper, source, public, archive, expected, toolchain,
                              double_build_manifest_path=retained)

    def test_measured_inventory_rejects_missing_extra_or_tampered_rows(self):
        with tempfile.TemporaryDirectory() as temporary:
            apk = Path(temporary) / "disposable.apk"
            paths = ["lib/arm64-v8a/libapp.so", "lib/arm64-v8a/libflutter.so"]
            payload = b"disposable fixture bytes"
            with zipfile.ZipFile(apk, "w", compression=zipfile.ZIP_DEFLATED) as archive:
                for path in paths:
                    archive.writestr(path, payload)
                archive.writestr("classes.dex", b"out of inventory scope")
            artifact_id = {"name": apk.name, "size": apk.stat().st_size,
                           "sha256": hashlib.sha256(apk.read_bytes()).hexdigest()}
            common = {"size": len(payload), "sha256": hashlib.sha256(payload).hexdigest(),
                      "kind": "native-binary"}
            first = common | {"path": paths[0], "license": "GPL-3.0-only", "licenseEvidence": "LICENSE",
                              "reviewedComponent": "hermes-console application native snapshot"}
            second = common | {"path": paths[1], "license": "BSD-3-Clause", "licenseEvidence": "THIRD_PARTY_NOTICES.md",
                               "reviewedComponent": "Flutter engine"}
            license_review.validate_apk_inventory(apk, artifact_id, [second, first], artifact_id["sha256"])
            for rows, message in (
                ([first], "member set mismatch"),
                ([first, second, second | {"path": "ghost.jar"}], "member set mismatch"),
                ([first, second | {"size": len(payload) + 1}], "size or SHA-256 mismatch"),
                ([first, second | {"sha256": "0" * 64}], "size or SHA-256 mismatch"),
                ([first, second | {"license": "MIT"}], "metadata differs from reviewed catalog"),
            ):
                with self.subTest(rows=rows), self.assertRaisesRegex(license_review.LicenseError, message):
                    license_review.validate_apk_inventory(apk, artifact_id, rows, artifact_id["sha256"])
            with self.assertRaisesRegex(license_review.LicenseError, "artifact name/hash/size mismatch"):
                license_review.validate_apk_inventory(apk, artifact_id | {"size": 1}, [first, second], artifact_id["sha256"])
            with warnings.catch_warnings(), zipfile.ZipFile(apk, "a") as archive:
                warnings.simplefilter("ignore", UserWarning)
                archive.writestr(paths[0], payload)
            duplicate_id = artifact_id | {"size": apk.stat().st_size, "sha256": hashlib.sha256(apk.read_bytes()).hexdigest()}
            with self.assertRaisesRegex(license_review.LicenseError, "duplicate inventory path"):
                license_review.validate_apk_inventory(apk, duplicate_id, [first, second], duplicate_id["sha256"])
