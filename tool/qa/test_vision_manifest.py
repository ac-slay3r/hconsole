"""Check the local vision entry cannot be started by an external Android intent."""
from pathlib import Path
import unittest
import xml.etree.ElementTree as ET


ROOT = Path(__file__).resolve().parents[2]
ANDROID = "{http://schemas.android.com/apk/res/android}"
MANIFEST = ROOT / "android/app/src/main/AndroidManifest.xml"


class VisionManifestTest(unittest.TestCase):
    def test_vision_is_an_internal_explicit_activity(self):
        manifest = ET.parse(MANIFEST).getroot()
        matches = [
            activity for activity in manifest.findall("application/activity")
            if activity.attrib[ANDROID + "name"] == ".vision.VisionActivity"
        ]
        self.assertEqual(len(matches), 1)
        self.assertEqual(matches[0].attrib[ANDROID + "exported"], "false")
        self.assertEqual(matches[0].findall("intent-filter"), [])


if __name__ == "__main__":
    unittest.main()
