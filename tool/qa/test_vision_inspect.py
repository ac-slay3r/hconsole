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
        self.assertIn('text = "Check center"', activity)
        self.assertIn('requestInspect(this@VisionActivity.overlay.centerRequest())', activity)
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
        self.assertLess(publish.index('detections.mapNotNull'), publish.index('visionInspectSelect('))
        self.assertIn('if (tapped != null && mappedHit == null) null', publish)
        self.assertLess(publish.index('Tap the object again to reselect it.'), publish.index('inspection.openReview('))
        self.assertIn('val (crop, detectedLabel) = selection', publish)
        self.assertIn('inspection.openReview(copy, crop, people, detectedLabel)', publish)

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

    def test_only_explicit_scan_again_can_restart_camera_from_review(self):
        review = self.source('VisionInspectUi.kt')
        self.assertIn('button(page, "Scan again", ::scanAgain)', review)
        scan = review.partition('private fun scanAgain()')[2].split('private fun ', 1)[0]
        self.assertIn('if (!foreground() || isBusy || !isOpen) return', scan)
        self.assertIn('onScanAgain(::dismiss)', scan)
        self.assertEqual(review.count('onScanAgain(::dismiss)'), 1)

    def test_scan_again_stays_on_result_until_camera_teardown_finishes(self):
        ui = self.source('VisionInspectUi.kt')
        activity = self.source('VisionActivity.kt')
        self.assertIn('inspection.setScanAgainReady(cameraReady && !inspection.isBusy &&', activity)
        self.assertIn('val cameraReady = canUseCamera() && !permissionPending && !closingSession && session == null', activity)
        scan = ui.partition('private fun scanAgain()')[2].split('private fun ', 1)[0]
        self.assertLess(scan.index('if (!scanAgainReady) return'), scan.index('onScanAgain(::dismiss)'))
        self.assertIn('scanAgainButton?.isEnabled = ready', ui)
        panel = ui.partition('private fun removePanel()')[2].split('private fun ', 1)[0]
        self.assertIn('scanAgainButton = null', panel)

    def test_result_shows_selected_crop_and_inline_new_object_form(self):
        ui = self.source('VisionInspectUi.kt')
        opening = ui.partition('fun openReview(')[2].split('fun back()', 1)[0]
        self.assertIn('detectedLabel: String?', opening)
        result = ui.partition('private fun showReview(')[2].split('\n    private fun ', 1)[0]
        self.assertIn('page(active.detectedLabel ?: "Selected object")', result)
        self.assertIn('showCrop(page, active, adjusting = false)', result)
        self.assertIn('field(page, "Name",', result)
        self.assertIn('button(page, "Save")', result)
        self.assertNotIn('slider(', result)
        self.assertNotIn('openSave(', result)

    def test_detection_result_does_not_focus_name_on_open(self):
        ui = self.source('VisionInspectUi.kt')
        result = ui.partition('private fun showReview(')[2].split('\n    private fun ', 1)[0]
        self.assertIn('page.isFocusableInTouchMode = true', result)
        self.assertIn('page.requestFocus()', result)
        self.assertNotIn('name.requestFocus()', result)

    def test_adjust_crop_invalidates_the_result_and_done_rechecks(self):
        ui = self.source('VisionInspectUi.kt')
        self.assertIn('button(page, "Adjust crop")', ui)
        adjust = ui.partition('private fun adjustCrop(')[2].split('\n    private fun ', 1)[0]
        self.assertIn('active.reference = null', adjust)
        self.assertLess(adjust.index('active.reference = null'), adjust.index('slider('))
        done = adjust.partition('button(page, "Done")')[2]
        self.assertIn('active.detectedLabel = null', done)
        self.assertIn('checkCrop(active)', done)

    def test_no_saved_objects_is_a_normal_result_and_matches_stay_uncertain(self):
        ui = self.source('VisionInspectUi.kt')
        match = ui.partition('private fun matchCrop(')[2].split('\n    private fun ', 1)[0]
        self.assertIn('else -> "Name and save this object."', match)
        self.assertIn('Possible match:', match)
        self.assertIn('Check that it’s the same object', match)
        self.assertNotIn('library.save(', match)
        self.assertIn('if (entries.isEmpty()) null else library.match(vector)', match)

    def test_only_explicit_save_persists_review_reference(self):
        review = self.source('VisionInspectUi.kt')
        self.assertIn('"Save"', review)
        self.assertIn('"Add another view"', review)
        self.assertIn('"Delete permanently"', review)
        self.assertEqual(review.count('library.save('), 1)
        self.assertEqual(review.count('encodeCropJpeg('), 2)  # declaration and explicit submit only
        save = review.split('private fun submit(', 1)[1].split('fun openLibrary', 1)[0]
        self.assertIn('active.reference !== reference || active.crop != reference.crop', save)
        self.assertLess(save.index('copyCrop(reference.crop)'), save.index('encodeCropJpeg(crop)'))
        self.assertIn('library.save(chosenName, chosenNotes, reference.vector, jpeg, entry?.id, lease = lease)', save)
        render = review.split('override fun onDraw(', 1)[1].split('private fun cropBounds(', 1)[0]
        self.assertIn('else if (!cropBounds(bitmap, crop, source)) return', render)
        self.assertIn('canvas.drawBitmap(bitmap, source, area, imagePaint)', render)
        crop = review.split('fun copyCrop(', 1)[1].split('private fun encodeCropJpeg(', 1)[0]
        self.assertIn('if (!cropBounds(bitmap, crop, bounds)) return null', crop)
        self.assertIn('Canvas(it).drawBitmap(bitmap, bounds,', crop)
        self.assertIn('return bounds.width() != bitmap.width || bounds.height() != bitmap.height', review)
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

    def test_appending_requires_explicit_target_selection_and_save(self):
        ui = self.source('VisionInspectUi.kt')
        choose = ui.split('private fun chooseExistingObject(', 1)[1].split('private fun submit(', 1)[0]
        self.assertIn('var entry: VisionObjectEntry? = null', choose)
        self.assertIn('add.isEnabled = false', choose)
        select, save = choose.split('add.setOnClickListener', 1)
        self.assertIn('entry = row', select)
        self.assertNotIn('submit(', select)
        self.assertIn('val selected = entry ?: return@setOnClickListener', save)
        self.assertIn('submit(active, reference, selected, result)', save)
