"""Host coverage for one-shot native inspection and its normalized crop."""
import unittest

import test_vision_camera as camera


class VisionInspectTest(unittest.TestCase):
    def source(self, name):
        return camera.VisionCameraContract().source(name)

    def test_crop_hit_testing_and_adjustment(self):
        camera.VisionCameraContract().run_kotlin_contract('VisionInspectCrop.kt', 'VisionInspectCropTest.kt')

    def test_user_capture_joins_existing_analyzer_and_is_revoked_on_stop(self):
        activity = self.source('VisionActivity.kt')
        self.assertIn('text = "Inspect"', activity)
        self.assertIn('text = "My Objects"', activity)
        self.assertIn('active.inspectRequest.compareAndSet(request, null)', activity)
        self.assertIn('CoordinateTransform(target, source)', activity)
        stop = activity.split('private fun stopSession(', 1)[1].split('private fun ', 1)[0]
        self.assertIn('active.inspectRequest.set(null)', stop)
        analyze = activity.split('private fun analyze(', 1)[1].split('private fun ', 1)[0]
        self.assertNotIn('VisionObjectEmbedder', analyze)

    def test_panels_revoked_camera_before_taking_foreground(self):
        activity = self.source('VisionActivity.kt')
        library = activity.partition('private fun openObjectLibrary()')[2].split('private fun ', 1)[0]
        publish = activity.split('private fun publishInspection(', 1)[1].split('private fun render(', 1)[0]
        for section, show in ((library, 'inspection.openLibrary()'), (publish, 'inspection.openReview(')):
            with self.subTest(panel=show):
                self.assertIn('stopSession(IDLE)', section)
                self.assertLess(section.index('stopSession(IDLE)'), section.index(show))
                self.assertNotIn('startFromUser()', section)
        stop = activity.split('private fun stopSession(', 1)[1].split('private fun ', 1)[0]
        self.assertNotIn('inspection.dismiss()', stop)
        for teardown in ('overlay.clear()', 'active.cancelled = true', 'clearAnalyzer()', 'unbind(preview, analysis)'):
            self.assertLess(stop.index('session = null'), stop.index(teardown))
        self.assertIn('inspection.dismiss()', activity.split('private fun stopForForegroundLoss()', 1)[1]
                      .split('private fun ', 1)[0])
        callback = publish.split('main.post {', 1)[1]
        for fence in ('active.frozen.compareAndSet(capture, null)', 'pendingInspect !== request',
                      '!requireForeground(active)', '!age.isFresh()', 'geometry() != active.geometry'):
            self.assertLess(callback.index(fence), callback.index('inspection.openReview('))
        render = activity.split('private fun render(', 1)[1].split('private fun ', 1)[0]
        self.assertLess(render.index('requireForeground(active)'), render.index('overlay.show('))

    def test_visible_hit_requires_frozen_frame_confirmation(self):
        activity = self.source('VisionActivity.kt')
        publish = activity.split('private fun publishInspection(', 1)[1].split('private fun render(', 1)[0]
        self.assertIn('mapped(VisionInspectCrop.around(request.x, request.y))', publish)
        self.assertLess(publish.index('detections.mapNotNull'), publish.index('visionInspectRevalidate('))
        self.assertLess(publish.index('Tap the object again to reselect it.'), publish.index('inspection.openReview('))

    def test_overlay_refresh_between_touch_down_and_up_cannot_erase_hit(self):
        activity = self.source('VisionActivity.kt')
        touch = activity.split('override fun onTouchEvent(', 1)[1].split('override fun ', 1)[0]
        self.assertIn('ACTION_DOWN', touch)
        down, up = touch.split('ACTION_UP', 1)
        self.assertIn('visionInspectHit(', down)
        self.assertIn('requestInspect(request)', up)
        self.assertNotIn('inspectBoxes()', up)
        self.assertIn('ACTION_CANCEL', touch)
        clear = activity.split('private fun clearInspectCapture()', 1)[1].split('private fun ', 1)[0]
        self.assertIn('overlay.cancelTap()', clear)

    def test_only_explicit_save_persists_review_reference(self):
        review = self.source('VisionInspectUi.kt')
        self.assertIn('"Match crop"', review)
        self.assertIn('"Save to My Objects"', review)
        self.assertIn('"Add as another view"', review)
        self.assertIn('"Delete permanently"', review)
        self.assertEqual(review.count('library.save('), 1)
        save = review.split('private fun openSave(', 1)[1].split('fun openLibrary', 1)[0]
        self.assertLess(save.index('fun submit('), save.index('encodeCropJpeg('))
        self.assertIn('library.save(chosenName, chosenNotes, reference.vector, jpeg, entry?.id, lease = lease)', save)
        self.assertIn('library.crops(entry.id)', review)
        self.assertIn('Bitmap.CompressFormat.JPEG', review)
        self.assertIn('MAX_SAVED_CROP_EDGE = 256', review)
        self.assertIn('MAX_SAVED_CROP_BYTES', review)
        self.assertNotIn('FileOutputStream', review)
        self.assertIn('VisionObjectEmbedder(context).use', review)

    def test_people_never_enter_named_matching_or_save(self):
        review = self.source('VisionInspectUi.kt')
        match = review.split('private fun matchCrop(', 1)[1].split('private fun ', 1)[0]
        self.assertLess(match.index('personRegions.any'), match.index('VisionObjectEmbedder('))
        self.assertLess(match.index('detector.detect(bitmap).any'), match.index('VisionObjectEmbedder('))
        self.assertIn('Possible match:', match)
        self.assertIn('People cannot be matched or saved', review)
