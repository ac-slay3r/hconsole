"""Host-side Vision camera contract checks; no Gradle or Android device required."""
from pathlib import Path
import os
import re
import shutil
import subprocess
import tempfile
import unittest
import xml.etree.ElementTree as ET

from test_app_lock_commit import CACHE, artifact

ROOT = Path(__file__).resolve().parents[2]
VISION = ROOT / 'android/app/src/main/kotlin/com/hermesagent/hermes_android/vision'


class VisionCameraContract(unittest.TestCase):
    def source(self, name):
        path = VISION / name
        self.assertTrue(path.is_file(), f'{name} must implement the native camera contract')
        return path.read_text(encoding='utf-8')

    def test_detect_only_fields_in_the_shared_preview_crop(self):
        activity = self.source('VisionActivity.kt')
        for fragment in ('setViewPort(viewPort)', 'addUseCase(preview)', 'addUseCase(analysis)',
                         'isUsingCropRect = true', 'isUsingRotationDegrees = true',
                         'CoordinateTransform(frame.source, target)', 'previewView.outputTransform',
                         'box.left * frame.width', 'box.top * frame.height', 'transform.mapRect(rect)'):
            self.assertIn(fragment, activity)
        self.assertIn('PreviewView.ImplementationMode.COMPATIBLE', activity)
        self.assertIn('CameraSelector.DEFAULT_BACK_CAMERA', activity)

    def test_background_and_permission_callbacks_cannot_start_camera(self):
        activity = self.source('VisionActivity.kt')
        self.assertEqual(activity.count('ProcessCameraProvider.getInstance('), 1)
        self.assertIn('setOnClickListener { startFromUser() }', activity)
        permission = activity.split('override fun onRequestPermissionsResult(', 1)[1].split('private fun', 1)[0]
        self.assertNotIn('startFromUser()', permission)
        self.assertNotIn('bindCamera', permission)
        pause = activity.split('override fun onPause()', 1)[1].split('override fun', 1)[0]
        self.assertLess(pause.index('stopForForegroundLoss()'), pause.index('super.onPause()'))
        self.assertIn('Permission granted. Tap Start to open the camera.', permission)

    def test_start_and_delayed_camera_work_require_actual_foreground(self):
        activity = self.source('VisionActivity.kt')
        gate = activity.partition('private fun canUseCamera()')[2].split('private fun ', 1)[0]
        self.assertRegex(gate, r'resumed\s*&&\s*hasWindowFocus\(\)\s*&&\s*\(Build.VERSION.SDK_INT < Build.VERSION_CODES.Q \|\| topResumed\)')
        start = activity.split('private fun startFromUser(', 1)[1].split('private fun ', 1)[0]
        render = activity.split('private fun render(', 1)[1].split('private fun ', 1)[0]
        self.assertLess(start.index('!canUseCamera()'), start.index('requestPermissions('))
        for section, action in ((start.split('providerFuture.addListener({', 1)[1], 'provider.bindToLifecycle('),
                                (render, 'overlay.show(')):
            self.assertLess(section.index('requireForeground(active)'), section.index(action))

    def test_focus_or_top_resumed_loss_revokes_without_restart_on_regain(self):
        activity = self.source('VisionActivity.kt')
        for signature, revoke in (('onWindowFocusChanged(', 'if (!hasFocus) stopForForegroundLoss()'),
                                  ('onTopResumedActivityChanged(', 'if (!isTopResumedActivity) stopForForegroundLoss()')):
            callback = activity.partition('override fun ' + signature)[2].split('override fun ', 1)[0]
            self.assertIn(revoke, callback)
            self.assertNotIn('startFromUser()', callback)
            self.assertNotIn('bindToLifecycle(', callback)
        self.assertIn('topResumed = isTopResumedActivity', activity)
        self.assertIn('private fun stopForForegroundLoss() = stopSession(', activity)

    def test_private_preview_and_safe_edges(self):
        activity = self.source('VisionActivity.kt')
        creation = activity.split('override fun onCreate(', 1)[1].split('override fun onResume', 1)[0]
        self.assertIn('FLAG_SECURE', creation)
        self.assertLess(creation.index('FLAG_SECURE'), creation.index('setContentView('))
        self.assertIn('WindowInsets.Type.systemBars() or WindowInsets.Type.displayCutout()', activity)
        self.assertIn('view.setPadding(safe.left, safe.top, safe.right, safe.bottom)', activity)

    def test_stale_boxes_and_analyzer_shutdown_are_fenced(self):
        activity = self.source('VisionActivity.kt')
        stop = activity.split('private fun stopSession(', 1)[1].split('private fun', 1)[0]
        self.assertLess(stop.index('session = null'), stop.index('overlay.clear()'))
        self.assertLess(stop.index('active.cancelled = true'), stop.index('clearAnalyzer()'))
        self.assertLess(stop.index('clearAnalyzer()'), stop.index('active.executor.execute'))
        self.assertLess(stop.index('active.detector?.close()'), stop.index('active.executor.shutdown()'))
        self.assertIn('ImageAnalysis.STRATEGY_KEEP_ONLY_LATEST', activity)
        self.assertRegex(activity, r'active\.dispatch\.readFresh\(image::close\)')
        self.assertIn('postDelayed(expireFrame, remaining)', activity)
        self.assertIn('it.label == "Person"', activity)

    def test_accessible_count_tracks_only_visible_boxes(self):
        activity = self.source('VisionActivity.kt')
        self.assertIn('"Detections: 0"', activity)
        self.assertIn('accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_NONE', activity)
        self.assertIn('"Detections: ${value.size}"', activity)
        self.assertIn('show(emptyList())', activity.split('fun clear()', 1)[1].split('fun cancelTap()', 1)[0])

    def test_dispatch_age_fences_inference_and_delayed_display(self):
        activity = self.source('VisionActivity.kt')
        self.assertIn('VisionAnalysisDispatch(executor, SystemClock::elapsedRealtime', activity)
        self.assertIn('analysis.setAnalyzer(active.dispatch)', activity)
        analyze = activity.split('private fun analyze(', 1)[1].split('private fun ', 1)[0]
        render = activity.split('private fun render(', 1)[1].split('private fun ', 1)[0]
        copy = analyze.index('active.dispatch.readFresh(image::close)')
        init = analyze.index('VisionDetector(applicationContext)')
        infer = analyze.index('detector.detect(bitmap)')
        self.assertIn('!age.isFresh()', analyze[copy:init])
        self.assertIn('!age.isFresh()', analyze[init:infer])
        self.assertIn('!age.isFresh()', analyze[infer:])
        self.assertIn('Frame(age,', analyze[infer:])
        self.assertIn('active.renderPending.compareAndSet(false, true)', analyze[infer:])
        self.assertLess(render.index('val remaining = frame.age.remainingMillis()'), render.index('overlay.show('))

    def test_host_roi_and_rotation(self):
        self.run_kotlin_contract('VisionCameraGeometry.kt', 'VisionCameraPixelsTest.kt')

    def test_host_dispatch_age_and_proxy_ownership(self):
        self.run_kotlin_contract('VisionAnalysisDispatch.kt', 'VisionAnalysisDispatchTest.kt')

    def run_kotlin_contract(self, production_name, test_name, *additional_sources):
        production = [VISION / name for name in (production_name, *additional_sources)]
        for path in production:
            self.assertTrue(path.is_file(), f'Host tests need production {path.name}')
        java_home = os.environ.get('JAVA_HOME')
        java = str(Path(java_home) / 'bin/java') if java_home else shutil.which('java')
        if java is None:
            self.fail('Use the android-dev launcher or set JAVA_HOME')
        settings = (ROOT / 'android/settings.gradle.kts').read_text(encoding='utf-8')
        match = re.search(r'id\("org.jetbrains.kotlin.android"\) version "([^"]+)"', settings)
        if match is None:
            self.fail('Project Kotlin version missing')
        version = match[1]
        compiler = ('org.jetbrains.kotlin', 'kotlin-compiler-embeddable', version)
        pom = ET.parse(artifact(*compiler, 'pom'))
        namespace = {'m': 'http://maven.apache.org/POM/4.0.0'}
        jars = [artifact(*compiler)]
        for dep in pom.findall('m:dependencies/m:dependency', namespace):
            jars.append(artifact(*(dep.findtext(f'm:{key}', namespaces=namespace)
                                   for key in ('groupId', 'artifactId', 'version'))))
        jars.append(sorted((CACHE / 'org.jetbrains/annotations').glob('*/*/annotations-*.jar'))[-1])
        jars = os.pathsep.join(map(str, jars))
        with tempfile.TemporaryDirectory(prefix='vision-camera-jvm-') as output:
            subprocess.run([java, '-cp', jars, 'org.jetbrains.kotlin.cli.jvm.K2JVMCompiler',
                            '-no-stdlib', '-no-reflect', '-classpath', jars, '-d', output,
                            *map(str, production), str(ROOT / 'tool/qa' / test_name)], check=True)
            subprocess.run([java, '-cp', output + os.pathsep + jars,
                            f'com.hermesagent.hermes_android.vision.{Path(test_name).stem}Kt'], check=True)


if __name__ == '__main__':
    unittest.main()
