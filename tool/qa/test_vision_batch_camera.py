"""Explicitly frozen PreviewView still and native integration contracts."""
from pathlib import Path
import re
import tempfile
import unittest

import test_vision_camera as camera


class VisionBatchCameraTest(unittest.TestCase):
    def setUp(self):
        self.contract = camera.VisionCameraContract()
        self.activity = self.contract.source('VisionActivity.kt')

    def method(self, name):
        _, found, body = self.activity.partition(f'private fun {name}(')
        self.assertTrue(found, f'Camera action must define {name}')
        return re.split(r'\n    (?:private |override )', body, maxsplit=1)[0]

    def test_camera_has_one_primary_slot_and_one_review_entry(self):
        actions = self.method('buildStageActions')
        self.assertIn('actionSlot(start, captureButton, reviewFrozen)', actions)
        self.assertIn('actionSlot(stop, cancelCapture)', actions)
        self.assertEqual(self.activity.count('inspection.openBatchReview('), 1)
        self.assertEqual(self.activity.count('::openFrozenReview'), 1)
        self.assertEqual(self.activity.count('openFrozenReview()'), 1, 'Use a single review action reference')
        self.assertNotIn('Save selected', actions)

    def test_camera_action_reachability_and_stable_wrapped_controls_on_host(self):
        # Run the actual action wiring, visibility, geometry and review methods
        # against a small measurement port and the production frozen-review gate.
        methods = ('buildPreviewChrome', 'buildStageActions', 'actionSlot', 'cameraAction',
                   'updateControls', 'showAction', 'checkGeometry', 'openFrozenReview')
        bodies = '\n'.join(f'    private fun {method}(' + self.method(method) for method in methods)
        fixture = camera.ROOT / 'tool/qa/VisionCameraControlsHostTest.kt'
        with tempfile.TemporaryDirectory(prefix='vision-camera-ui-source-') as output:
            source = Path(output) / fixture.name
            source.write_text(fixture.read_text(encoding='utf-8').replace('    // ACTIVITY_METHODS', bodies),
                              encoding='utf-8')
            self.contract.run_kotlin_contract('VisionVisibleSnapshot.kt', str(source))

    def test_live_overlay_uses_all_detections_without_a_camera_filter(self):
        self.assertNotRegex(self.activity, r'peopleOnly|People only|All objects|RadioGroup')
        self.assertIn('frame.detections.mapNotNull', self.method('render'))

    def test_capture_reviews_visible_pixels_without_the_0150_batch_readiness_gate(self):
        # The reported error came from batchPreview() (or its transform comparison on return).
        # A host can't reproduce a vendor stream, but it can prevent reintroducing that gate
        # and verify that the Android wiring feeds the snapshot, not the analysis frame, to review.
        self.assertNotIn('Preview not ready for batch', self.activity)
        self.assertNotRegex(self.activity, r'sensorToViewTransform|sensorToBufferTransformMatrix|SENSOR_INFO_TIMESTAMP_SOURCE|imageInfo\.timestamp')
        self.assertIn('cameraAction("Capture") { capturePreview() }', self.method('buildStageActions'))
        request = self.method('capturePreview')
        self.assertLess(request.index('previewView.bitmap'), request.index('stopSession('))
        self.assertIn('PreviewView.StreamState.STREAMING', request)
        self.assertIn('visible.crop', request)
        self.assertLess(request.index('showFrozenCapture('), request.index('stopSession('))
        stop = self.method('stopSession')
        self.assertLess(stop.index('active.provider?.unbind('), stop.index('detectFrozen('))
        detect = self.method('detectFrozen')
        self.assertIn('detector.detect(capture.bitmap)', detect)
        self.assertIn('capture.bitmap.copy(Bitmap.Config.ARGB_8888, false)', detect)
        self.assertIn('inspection.openBatchReview(prepared.bitmap, prepared.boxes, focus', self.method('openFrozenReview'))
        self.assertNotIn('peopleOnly', detect)
        self.assertNotIn('openBatchReview', self.method('analyze'))

    def test_cancellation_fences_late_review_and_does_not_restart_camera(self):
        self.assertIn('clearFrozenCapture()', self.method('stopSession'))
        clear = self.method('clearFrozenCapture')
        self.assertIn('capture.cancelled = true', clear)
        self.assertIn('previewHost.removeView(', clear)
        self.assertNotIn('capture.bitmap.recycle()', clear)
        self.assertIn('capture.review.cancel()?.bitmap?.recycle()', clear)
        detect = self.method('detectFrozen')
        self.assertLess(detect.index('pendingCapture !== capture'), detect.index('capture.review.complete('))
        self.assertIn('prepared?.bitmap?.recycle()', detect)
        self.assertIn('!canUseCamera()', detect)
        self.assertNotIn('startFromUser', detect)

    def test_frozen_result_does_not_wait_for_a_layout_of_the_replacement_live_view(self):
        # Stop posts a *new* PreviewView before still inference publishes. If the new view
        # has not been laid out, its geometry is null even in a correctly frozen viewport.
        detect = self.method('detectFrozen')
        self.assertIn('geometry(previewHost) != capture.geometry', detect)
        self.assertNotIn('geometry() != capture.geometry', detect)
        self.assertIn('geometry(previewHost)', self.method('checkGeometry'))

    def test_live_to_frozen_does_not_remeasure_the_camera_controls(self):
        # A wrap-content control grows if its longer replacement label wraps. This will
        # shrink the weighted preview and cause its own frozen frame to fail the guard.
        controls = self.method('updateControls')
        self.assertNotRegex(controls, r'\b(start|captureButton|reviewFrozen|stop|cancelCapture)\.text\s*=')
        self.assertIn('showAction(stop, running, available)', controls)
        self.assertIn('showAction(cancelCapture, frozen != null, available)', controls)
        self.assertIn('FrameLayout.LayoutParams(-1, -2, Gravity.CENTER_VERTICAL)', self.method('actionSlot'))
        self.assertIn('if (visible) View.VISIBLE else View.INVISIBLE', self.method('showAction'))
        self.assertIn('button.isEnabled = visible && enabled', self.method('showAction'))
        status = self.activity.split('status = text(IDLE, 14f)', 1)[1].split('controls.addView(status)', 1)[0]
        self.assertIn('setLines(2)', status)
        self.assertIn('if (actual != expected) stopSession(RESIZED)', self.method('checkGeometry'))

    def test_library_is_one_action_available_with_camera_off(self):
        self.assertIn('cameraAction("Library", ::openLibrary)', self.method('buildStageActions'))
        self.assertNotIn('text = "My Objects"', self.activity)
        self.assertNotIn('text = "Saved captures"', self.activity)
        action = self.method('openLibrary')
        self.assertLess(action.index('stopSession('), action.index('inspection.openLibrary()'))
        self.assertNotIn('session ?: return', action)

    def test_texture_can_latch_b_before_draw_and_review_needs_an_explicit_frozen_action(self):
        # A is on screen; CameraX readback may acquire B. B must now be shown as a
        # frozen still and explicitly opened, not treated as the target the user tapped in A.
        capture = self.method('capturePreview')
        self.assertLess(capture.index('previewView.bitmap'), capture.index('showFrozenCapture(capture)'))
        self.assertIn('registerFrameCommitCallback', self.method('showFrozenCapture'))
        self.assertIn('cameraAction("Review frozen frame", ::openFrozenReview)', self.method('buildStageActions'))
        detect = self.method('detectFrozen')
        self.assertNotIn('openBatchReview', detect)
        self.assertIn('detector.detect(capture.bitmap)', detect)
        review = self.method('openFrozenReview')
        self.assertLess(review.index('!canUseCamera()'), review.index('inspection.openBatchReview('))
        self.assertLess(review.index('capture.review.claim()'), review.index('inspection.openBatchReview('))
        self.assertIn('forceManual = capture.tap != null', review)
        self.assertIn('expectedLabel = null', review)

    def test_viewport_camera_stream_and_readback_are_bounded_before_allocation(self):
        request = self.method('capturePreview')
        self.assertLess(request.index('previewSnapshotBounds()'), request.index('previewView.bitmap'))
        self.assertIn('VisionSnapshotLimits.canReadBack(', self.method('previewSnapshotBounds'))
        self.assertIn('VisionSnapshotLimits.fitViewport(', self.activity)
        self.assertEqual(self.method('startFromUser').count('setResolutionFilter'), 2)
        provider = self.method('startFromUser').split('preview.setSurfaceProvider', 1)[1]
        self.assertLess(provider.index('VisionSnapshotLimits.acceptRaw('), provider.index('onSurfaceRequested(request)'))
        self.assertIn('request.willNotProvideSurface()', provider)
        self.assertLess(self.method('analyze').index('VisionSnapshotLimits.acceptRaw('),
                        self.method('analyze').index('active.pixels.read(image)'))

    def test_host_visible_snapshot_crop_and_frozen_tap_selection(self):
        self.contract.run_kotlin_contract('VisionVisibleSnapshot.kt', 'VisionVisibleSnapshotTest.kt')

    def test_captures_retain_a_notice_separate_from_my_objects(self):
        state = self.activity.split('class InspectionState', 1)[1].split('\n    }', 1)[0]
        self.assertIn('val writeNotice = VisionInspectWriteNotice()', state)
        self.assertIn('val captureWriteNotice = VisionInspectWriteNotice()', state)
        constructor = self.activity.split('inspection = VisionInspectUi', 1)[1].split('\n    }', 1)[0]
        self.assertIn('inspectionState.writeNotice', constructor)
        self.assertLess(constructor.index('captureWriteNotice = inspectionState.captureWriteNotice'),
                        constructor.index('onScanAgain = ::startFromUser'))
