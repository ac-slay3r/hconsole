"""Host contracts for native tap-to-detect; no Android device required."""
import unittest

import test_vision_camera as camera


class VisionTapCameraUiTest(unittest.TestCase):
    def test_touch_reads_drawn_boxes_not_the_queued_frame(self):
        activity = camera.VisionCameraContract().source('VisionActivity.kt')
        self.assertIn('boxes.visible(width, height)', activity,
                      'hit testing must not consult queued boxes before onDraw')
        draw = activity.split('override fun onDraw(', 1)[1].split('private class Session(', 1)[0]
        self.assertLess(draw.index('boxes.draw('), draw.index('canvas.drawRect(rect, outline)'))
        expire = activity.split('private val expireFrame', 1)[1].split('private val displayListener', 1)[0]
        self.assertIn('overlay.show(emptyList())', expire)

    def test_held_draw_and_frozen_frame_selection(self):
        camera.VisionCameraContract().run_kotlin_contract(
            'VisionOverlayBoxes.kt', 'VisionOverlayBoxesTest.kt', 'VisionInspectCrop.kt')

    def test_scan_again_waits_for_replacement_layout_and_revalidates_before_dismissal(self):
        source = camera.VisionCameraContract().source
        activity = source('VisionActivity.kt')
        controls = activity.split('private fun updateControls()', 1)[1].split('private fun ', 1)[0]
        self.assertIn('startViewport() != null', controls,
                      'completed teardown alone does not make the replacement layout ready')
        viewport = activity.split('private fun startViewport()', 1)[1].split('private fun ', 1)[0]
        for guard in ('previewView.isLaidOut', 'geometry() ?: return null', 'previewView.viewPort ?: return null'):
            self.assertIn(guard, viewport)
        install = activity.split('private fun installPreview()', 1)[1].split('private fun ', 1)[0]
        self.assertIn('if (previewView === view && !isDestroyed) updateControls()', install)
        self.assertNotIn('startFromUser', install)
        start = activity.split('private fun startFromUser(', 1)[1].split('private fun ', 1)[0]
        self.assertLess(start.index('startViewport() ?: run'), start.index('dismissReview?.invoke()'))
        scan = source('VisionInspectUi.kt').split('private fun scanAgain()', 1)[1].split('private fun ', 1)[0]
        self.assertIn('onScanAgain(::dismiss)', scan)
        self.assertNotIn('dismiss()', scan)

    def test_frozen_detection_supplies_review_crop_and_label(self):
        activity = camera.VisionCameraContract().source('VisionActivity.kt')
        publish = activity.split('private fun publishInspection(', 1)[1].split('private fun render(', 1)[0]
        self.assertIn('transform.mapPoints(tap)', publish)
        self.assertIn('visionInspectSelect(', publish)
        self.assertIn('request.visiblePeople.mapNotNull(::mapped)', publish)
        self.assertIn('current.filter { it.label == "Person" }', publish)
        review = 'inspection.openReview(copy, crop, people, detectedLabel)'
        self.assertLess(publish.index('stopSession(IDLE)'), publish.index(review))
        self.assertIn('onScanAgain = ::startFromUser', activity)

    def test_preview_explains_tap_and_offers_check_center_without_boxes(self):
        activity = camera.VisionCameraContract().source('VisionActivity.kt')
        self.assertIn('Tap an object in the preview', activity)
        self.assertIn('text = "Check center"', activity)
        self.assertIn('requestInspect(this@VisionActivity.overlay.centerRequest())', activity)
        center = activity.split('fun centerRequest()', 1)[1].split('private fun ', 1)[0]
        self.assertIn('InspectRequest(0.5f, 0.5f,', center)
        self.assertIn('visiblePeople', center)
        controls = activity.split('private fun updateControls()', 1)[1].split('private fun ', 1)[0]
        self.assertNotIn('latest', controls)
        self.assertNotIn('boxes', controls)
        draw = activity.split('override fun onDraw(', 1)[1].split('private class Session(', 1)[0]
        self.assertLess(draw.index('canvas.drawCircle('), draw.index('latest?.age?.isFresh()'))

    def test_drag_cancel_or_second_finger_does_not_capture(self):
        activity = camera.VisionCameraContract().source('VisionActivity.kt')
        touch = activity.split('override fun onTouchEvent(', 1)[1].split('override fun ', 1)[0]
        self.assertIn('scaledTouchSlop', activity)
        self.assertIn('MotionEvent.ACTION_MOVE ->', touch)
        move, _, up = touch.partition('MotionEvent.ACTION_UP ->')
        self.assertIn('if (!staysWithinTapSlop(event, request)) cancelTap()', move)
        self.assertIn('MotionEvent.ACTION_POINTER_DOWN, MotionEvent.ACTION_CANCEL -> cancelTap()', touch)
        self.assertLess(up.index('staysWithinTapSlop(event, request)'), up.index('requestInspect(request)'))
