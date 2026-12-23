"""Host contracts for native tap-to-detect; no Android device required."""
import unittest

import test_vision_camera as camera


class VisionTapCameraUiTest(unittest.TestCase):
    def test_check_center_is_a_labeled_preview_action_outside_the_pixel_surface(self):
        activity = camera.VisionCameraContract().source('VisionActivity.kt')
        position = activity.find('private fun buildPreviewChrome(')
        self.assertGreaterEqual(position, 0, 'Place Check center in the preview, not the bottom camera controls')
        chrome = activity[position:].split('\n    private ', 1)[0]
        self.assertIn('cameraAction("Check center")', chrome)
        self.assertIn('contentDescription = "Check center of camera preview"', chrome)
        self.assertLess(chrome.index('addView(inspect,'), chrome.index('addView(viewport,'))
        self.assertNotRegex(chrome, r'Dialog|PopupWindow|startActivity|requestFocus')

    def test_live_overlay_draws_boxes_but_tap_cannot_use_them_as_frozen_identity(self):
        activity = camera.VisionCameraContract().source('VisionActivity.kt')
        touch = activity.split('override fun onTouchEvent(', 1)[1].split('override fun ', 1)[0]
        self.assertNotIn('boxes.', touch)
        self.assertNotIn('visionInspectHit(', touch)
        draw = activity.split('private inner class BoxOverlay', 1)[1].split('override fun onDraw(', 1)[1]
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

    def test_preview_explains_tap_and_offers_check_center_without_boxes(self):
        activity = camera.VisionCameraContract().source('VisionActivity.kt')
        self.assertIn('Tap the preview', activity)
        self.assertIn('cameraAction("Check center")', activity)
        self.assertIn('capturePreview(this@VisionActivity.overlay.centerRequest())', activity)
        center = activity.split('fun centerRequest()', 1)[1].split('private fun ', 1)[0]
        self.assertIn('VisionPreviewTap(width / 2f, height / 2f)', center)
        controls = activity.split('private fun updateControls()', 1)[1].split('private fun ', 1)[0]
        self.assertNotIn('latest', controls)
        self.assertNotIn('boxes', controls)
        draw = activity.split('private inner class BoxOverlay', 1)[1].split('override fun onDraw(', 1)[1]
        self.assertLess(draw.index('canvas.drawCircle('), draw.index('latest?.age?.isFresh()'))

    def test_overlay_refresh_between_touch_down_and_up_cannot_retarget_the_manual_focus(self):
        activity = camera.VisionCameraContract().source('VisionActivity.kt')
        touch = activity.split('override fun onTouchEvent(', 1)[1].split('override fun ', 1)[0]
        down, up = touch.split('ACTION_UP', 1)
        self.assertIn('tap = VisionPreviewTap(event.x, event.y)', down)
        self.assertIn('capturePreview(request)', up)
        self.assertNotIn('VisionPreviewTap(', up)
        stop = activity.split('private fun stopSession(', 1)[1].split('private fun ', 1)[0]
        self.assertIn('overlay.cancelTap()', stop)

    def test_drag_cancel_or_second_finger_does_not_capture(self):
        activity = camera.VisionCameraContract().source('VisionActivity.kt')
        touch = activity.split('override fun onTouchEvent(', 1)[1].split('override fun ', 1)[0]
        self.assertIn('scaledTouchSlop', activity)
        self.assertIn('MotionEvent.ACTION_MOVE ->', touch)
        move, _, up = touch.partition('MotionEvent.ACTION_UP ->')
        self.assertIn('if (!staysWithinTapSlop(event, request)) cancelTap()', move)
        self.assertIn('MotionEvent.ACTION_POINTER_DOWN, MotionEvent.ACTION_CANCEL -> cancelTap()', touch)
        self.assertLess(up.index('staysWithinTapSlop(event, request)'), up.index('capturePreview(request)'))
