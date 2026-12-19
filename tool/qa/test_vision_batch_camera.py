"""Host source contracts for the CameraX batch action; no device required."""
import unittest

import test_vision_camera as camera


class VisionBatchCameraTest(unittest.TestCase):
    def setUp(self):
        self.activity = camera.VisionCameraContract().source('VisionActivity.kt')

    def method(self, name):
        _, found, body = self.activity.partition(f'private fun {name}(')
        self.assertTrue(found, f'Camera action must define {name}')
        return body.split('\n    private ', 1)[0]

    def callback(self, name):
        return self.activity.split(f'override fun {name}(', 1)[1].split('\n    override ', 1)[0]

    def test_explicit_action_reviews_the_one_shot_frame_not_the_overlay(self):
        create = self.callback('onCreate')
        self.assertIn('text = "Save items in view"', create)
        self.assertIn('setOnClickListener { requestBatch() }', create)
        request = self.method('requestBatch')
        self.assertIn('pendingInspect = request', request)
        self.assertIn('active.inspectRequest.set(request)', request)
        self.assertIn('main.postDelayed(captureTimeout', request)
        analyze = self.method('analyze')
        infer = analyze.index('detector.detect(bitmap)')
        claim = analyze.index('active.inspectRequest.compareAndSet(request, null)')
        self.assertLess(infer, claim)
        self.assertIn('publishInspection(active, request, source, bitmap, detections, age, exposureNanos,', analyze[claim:])
        publish = self.method('publishInspection')
        branch = publish.index('if (request is BatchRequest)')
        batch = publish[branch:publish.index('if (request !is InspectRequest)')]
        for fragment in ('clearInspectCapture()', 'visibleBoxes.isEmpty()', 'copy.recycle()',
                         'No items detected', 'return@post'):
            self.assertIn(fragment, batch)
        self.assertLess(batch.index('stopSession(IDLE)'), batch.index('inspection.openBatchReview(visibleBitmap, visibleBoxes)'))
        boxes = publish[publish.index('val current = detections.mapNotNull'):branch]
        self.assertIn('VisionInspectCrop.clipped(it.left, it.top, it.right, it.bottom)', boxes)
        self.assertIn('VisionInspectBox(it.label, crop)', boxes)
        self.assertNotRegex(boxes + batch, r'peopleOnly|latest|overlay|take\(|\.filter')

    def test_batch_requires_stable_preview_and_removes_offscreen_pixels_before_review(self):
        request = self.method('requestBatch')
        self.assertLess(request.index('batchPreview()'), request.index('active.inspectRequest.set(request)'))
        preview = self.method('batchPreview')
        self.assertIn('previewView.sensorToViewTransform', preview)
        self.assertIn('previewView.getLocalVisibleRect', preview)
        self.assertIn('TextureView', preview)
        analyze = self.method('analyze')
        self.assertIn('batchAnalysis(image)', analyze[analyze.index('active.dispatch.readFresh(image::close)'):])
        self.assertIn('info.sensorToBufferTransformMatrix', self.method('batchAnalysis'))
        visible = self.method('batchVisiblePixels')
        self.assertIn('current != request.preview', visible)
        self.assertNotRegex(visible, r'CoordinateTransform|OutputTransform')
        publish = self.method('publishInspection')
        self.assertLess(publish.index('batchVisiblePixels('), publish.index('Bitmap.createBitmap(copy,'))
        self.assertIn('visible.rebase(it.crop, copy.width, copy.height)', publish)
        self.assertLess(publish.index('Bitmap.createBitmap(copy,'), publish.index('inspection.openBatchReview('))

    def test_host_visible_preview_inverse_mapping_and_pixel_clipping(self):
        camera.VisionCameraContract().run_kotlin_contract('VisionBatchCapture.kt', 'VisionBatchVisibilityTest.kt',
                                                         'VisionInspectCrop.kt', 'VisionCameraGeometry.kt')

    def test_batch_checks_streaming_and_freshness_before_it_can_open(self):
        request = self.method('requestBatch')
        for guard in ('!canUseCamera()', '!saveItems.isEnabled', 'inspection.isOpen',
                      'geometry() != active.geometry', 'PreviewView.StreamState.STREAMING'):
            self.assertIn(guard, request)
        analyze = self.method('analyze')
        claim = analyze.index('active.inspectRequest.compareAndSet(request, null)')
        self.assertIn('request.accepts(exposureNanos)', analyze[:claim])
        read = analyze.index('active.dispatch.readFresh(image::close)')
        self.assertIn('image.imageInfo.timestamp', analyze[read:analyze.index('detector.detect(bitmap)')])
        self.assertIn('BatchRequest(SystemClock.elapsedRealtimeNanos()', request)
        self.assertLess(request.index('!active.realtimeSensorClock'), request.index('active.inspectRequest.set(request)'))
        self.assertIn('Check center', request)
        bind = self.method('startFromUser')
        self.assertIn('Camera2CameraInfo.from(camera.cameraInfo)', bind[bind.index('provider.bindToLifecycle('):])
        self.assertIn('CameraCharacteristics.SENSOR_INFO_TIMESTAMP_SOURCE_REALTIME', bind)
        publish = self.method('publishInspection')
        fences = publish[:publish.index('if (request is BatchRequest)')]
        for guard in ('active.frozen.compareAndSet(capture, null)', 'pendingInspect !== request',
                      '!requireForeground(active)', '!age.isFresh()', 'geometry() != active.geometry',
                      'PreviewView.StreamState.STREAMING', 'copy.recycle()'):
            self.assertIn(guard, fences)
        self.assertIn('!request.accepts(exposureNanos)', fences)
        self.assertIn('clearInspectCapture()', self.method('stopSession'))
        self.assertIn('active.frozen.getAndSet(null)?.bitmap?.recycle()', self.method('clearInspectCapture'))
        self.assertIn('saveItems.isEnabled = inspect.isEnabled', self.method('updateControls'))

    def test_host_sensor_exposure_must_be_after_request_and_observed_before_deadline(self):
        camera.VisionCameraContract().run_kotlin_contract('VisionBatchCapture.kt', 'VisionBatchExposureTest.kt',
                                                         'VisionInspectCrop.kt', 'VisionCameraGeometry.kt')

    def test_saved_captures_opens_with_camera_off_and_stops_live_session_first(self):
        create = self.callback('onCreate')
        self.assertIn('text = "Saved captures"', create)
        self.assertIn('setOnClickListener { openSavedCaptures() }', create)
        controls = self.method('updateControls')
        self.assertIn('savedCaptures.isEnabled = myObjects.isEnabled', controls)
        self.assertIn('myObjects.isEnabled = available && !inspection.isBusy && pendingInspect == null', controls)
        open_saved = self.method('openSavedCaptures')
        self.assertLess(open_saved.index('stopSession('), open_saved.index('inspection.openSavedCaptures()'))
        self.assertNotIn('session ?: return', open_saved)

    def test_captures_retain_a_notice_separate_from_my_objects(self):
        state = self.activity.split('class InspectionState', 1)[1].split('\n    }', 1)[0]
        self.assertIn('val writeNotice = VisionInspectWriteNotice()', state)
        self.assertIn('val captureWriteNotice = VisionInspectWriteNotice()', state)
        constructor = self.callback('onCreate').split('inspection = VisionInspectUi', 1)[1]
        self.assertIn('inspectionState.writeNotice', constructor)
        self.assertLess(constructor.index('captureWriteNotice = inspectionState.captureWriteNotice'),
                        constructor.index('onScanAgain = ::startFromUser'))
