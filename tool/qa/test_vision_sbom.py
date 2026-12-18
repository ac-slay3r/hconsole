"""Keep the Vision model and native dependencies in release license inventories."""
import importlib.util
from pathlib import Path
import tempfile
import unittest
import zipfile


ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location('hconsole_sbom', ROOT / 'tool/sbom/generate.py')
assert SPEC and SPEC.loader
sbom = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(sbom)
MODEL = 'assets/vision/efficientdet_lite0_detection.tflite'
EMBEDDER = 'assets/vision/object_embedder.tflite'


class VisionSbomTest(unittest.TestCase):
    def test_model_and_runtime_have_exact_license_evidence(self):
        for model in (MODEL, EMBEDDER):
            source_path = ROOT / 'android/app/src/main' / model
            self.assertEqual(sbom.asset_licence(source_path), ('Apache-2.0', 'ASSET_PROVENANCE.md'))
        for artifact in ('litert', 'litert-api'):
            self.assertEqual(sbom.curated_maven_licence('com.google.ai.edge.litert', artifact)[0], 'Apache-2.0')

    def test_packaged_vision_binaries_are_covered_but_near_matches_are_not(self):
        expected = {
            MODEL,
            EMBEDDER,
            'lib/arm64-v8a/libtensorflowlite_jni.so',
            'lib/arm64-v8a/libimage_processing_util_jni.so',
            'lib/arm64-v8a/libsurface_util_jni.so',
        }
        unexpected = {'assets/vision/other.tflite', 'lib/arm64-v8a/libtensorflowlite_jni_unknown.so'}
        with tempfile.TemporaryDirectory() as tmp:
            candidate = Path(tmp) / 'fixture.apk'
            with zipfile.ZipFile(candidate, 'w') as archive:
                for item in expected | unexpected:
                    archive.writestr(item, 'synthetic inventory fixture')
            results = {entry['path']: entry['license'] for entry in sbom.artifact_entries(candidate)}
        self.assertEqual(results, {**dict.fromkeys(expected, 'Apache-2.0'), **dict.fromkeys(unexpected, 'NOASSERTION')})


if __name__ == '__main__':
    unittest.main()
