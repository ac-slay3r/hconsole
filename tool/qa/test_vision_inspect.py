"""Host coverage for one-shot native inspection and its normalized crop."""
import tempfile
import unittest
from pathlib import Path

import test_vision_camera as camera


class VisionInspectTest(unittest.TestCase):
    def source(self, name):
        return camera.VisionCameraContract().source(name)

    def test_crop_hit_testing_and_adjustment(self):
        camera.VisionCameraContract().run_kotlin_contract('VisionInspectCrop.kt', 'VisionInspectCropTest.kt')

    def test_actual_recognition_worker_embeds_only_one_confirmed_saved_object(self):
        ui = self.source('VisionInspectUi.kt')
        match = 'fun matchCrop(' + ui.split('private fun matchCrop(', 1)[1].split('\n    private fun ', 1)[0]
        eligible = ui.split('private fun canUseForRecognition(', 1)[1].split('\n    private fun ', 1)[0]
        wrapper = '''package com.hermesagent.hermes_android.vision
            internal class RecognitionWorker(private val context: Fixture) {
                private val library = Library()
                private val PERSON_BLOCKED = "Person"
                private val OBJECT_UNCONFIRMED = "Unconfirmed"
                private fun storeMessage(error: Throwable?, fallback: String) = error?.message ?: fallback
                private fun <T> run(task: (() -> Boolean) -> T, done: (Result<T>) -> Unit) {
                    done(runCatching { task { true } })
                }
        '''
        with tempfile.TemporaryDirectory(prefix='vision-recognition-source-') as output:
            source = Path(output) / 'RecognitionWorker.kt'
            source.write_text(wrapper + 'private fun canUseForRecognition(' + eligible + match + '\n}',
                              encoding='utf-8')
            camera.VisionCameraContract().run_kotlin_contract(
                str(source), 'VisionRecognitionUiHostTest.kt', 'VisionInspectCrop.kt', 'VisionDetectionGeometry.kt')

    def test_teardown_releases_the_camera_and_dismisses_review_on_foreground_loss(self):
        activity = self.source('VisionActivity.kt')
        stop = activity.split('private fun stopSession(', 1)[1].split('private fun ', 1)[0]
        self.assertNotIn('inspection.dismiss()', stop)
        for teardown in ('overlay.clear()', 'active.cancelled = true', 'clearAnalyzer()', 'unbind(preview, analysis)'):
            self.assertLess(stop.index('session = null'), stop.index(teardown))
        self.assertIn('inspection.dismiss()', activity.split('private fun stopForForegroundLoss()', 1)[1]
                      .split('private fun ', 1)[0])
        analyze = activity.split('private fun analyze(', 1)[1].split('private fun ', 1)[0]
        self.assertNotIn('VisionObjectEmbedder', analyze)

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
        self.assertIn('showCrop(page, active)', result)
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

    def test_only_capture_review_offers_crop_adjustment(self):
        ui = self.source('VisionInspectUi.kt')
        form = ui.split('private fun showReview(', 1)[1].split('\n    private fun ', 1)[0]
        batch = ui.split('private fun showBatchReview(', 1)[1].split('\n    private fun ', 1)[0]
        preview = ui.split('private fun showCrop(', 1)[1].split('\n    private fun ', 1)[0]
        self.assertNotIn('Adjust crop', form)
        self.assertIn('Capture review', form)
        self.assertIn('adjusting = false', preview)
        self.assertNotIn('fun adjustCrop(', ui)
        self.assertNotIn('active.crop =', ui)
        self.assertIn('text = "Adjust crop"', batch)
        self.assertIn('adjustBatchCrop(active, active.items[index])', batch)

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
        save = review.split('private fun submit(', 1)[1].split('fun openLibrary', 1)[0]
        self.assertIn('active.reference !== reference || active.crop != reference.crop', save)
        self.assertIn('val jpeg = active.savedJpeg', save)
        self.assertNotIn('encodeJpeg(', save.split('fun openBatchReview(', 1)[0])
        self.assertIn('library.save(chosenName, chosenNotes, reference.vector, jpeg, entry?.id, lease = lease)', save)
        render = review.split('override fun onDraw(', 1)[1].split('private fun cropBounds(', 1)[0]
        self.assertIn('else if (!cropBounds(bitmap, crop, source)) return', render)
        self.assertIn('canvas.drawBitmap(bitmap, source, area, imagePaint)', render)
        crop = review.split('fun copyCrop(', 1)[1].split('private fun encodeJpeg(', 1)[0]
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
        self.assertLess(match.index('active.savedCapture.overlapsPerson'), match.index('VisionObjectEmbedder('))
        self.assertLess(match.index('detections.any'), match.index('VisionObjectEmbedder('))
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
