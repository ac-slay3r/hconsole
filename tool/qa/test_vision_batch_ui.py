"""Host source contracts for batch UI boundaries (no Android runtime required)."""
import re
import unittest
from pathlib import Path


UI = (Path(__file__).resolve().parents[2] / 'android/app/src/main/kotlin/com/hermesagent/'
      'hermes_android/vision/VisionInspectUi.kt')


class VisionBatchUiTest(unittest.TestCase):
    def setUp(self):
        self.ui = UI.read_text(encoding='utf-8')

    def method(self, name):
        match = re.search(rf'\bfun (?:<\w+> )?{name}\(', self.ui)
        if match is None:
            self.fail(f'missing {name}()')
        return re.split(r'\n    (?:private |override )?fun ', self.ui[match.start():], maxsplit=1)[0]

    def test_frozen_frame_is_released_before_showing_bounded_crop_thumbnails(self):
        review = self.method('openBatchReview')
        self.assertIn('detections.take(VISION_MAX_DETECTIONS)', review)
        self.assertIn('CropImage.copyCrop(bitmap,', review)
        self.assertRegex(review, r'finally \{\s*bitmap.recycle\(\)')
        self.assertLess(review.index('finally'), review.index('showBatchReview('))
        self.assertNotIn('VisionObjectEmbedder', review)

    def test_people_are_opt_in_and_have_generic_numbered_labels(self):
        review = self.method('openBatchReview')
        self.assertIn('"Person ${++people}"', review)
        form = self.method('showBatchReview')
        self.assertIn('isChecked = !item.person && !item.overlapsPerson', form)
        self.assertIn('Include all people', form)
        self.assertIn('"Save selected ($count)"', form)
        self.assertIn('if (item.person) null else field(', form)

    def test_mixed_crops_require_their_own_opt_in(self):
        review = self.method('openBatchReview')
        self.assertRegex(review, r'personRegions = detections\.filter')
        self.assertIn('val effectiveCrop = box.crop.forReview()', review)
        self.assertIn('CropImage.copyCrop(bitmap, effectiveCrop)', review)
        self.assertIn('CropImage.overlapsPerson(bitmap, effectiveCrop, personRegions)', review)
        form = self.method('showBatchReview')
        self.assertIn('if (item.overlapsPerson)', form)
        self.assertIn('Overlaps a detected person', form)
        self.assertIn('rows.filter { it.first.person }.forEach { it.second.isChecked = group.isChecked }', form)

    def test_explicit_batch_save_encodes_only_the_selected_reviewed_crops(self):
        form = self.method('showBatchReview')
        self.assertLess(form.index('save.setOnClickListener'), form.index('saveBatch('))
        self.assertIn('item.bitmap', form)
        self.assertIn('setImageBitmap(item.bitmap)', form)
        save = self.method('saveBatch')
        self.assertLess(save.index('captureWriteNotice.needsReadback'), save.index('encodeJpeg('))
        self.assertIn('selected.map', save)
        self.assertIn('captureStore.save(drafts, lease)', save)
        self.assertIn('captureStore.gallery()', save)
        self.assertLess(save.index('saved.all {'), save.index('showBatchResult('))
        self.assertNotIn('library.', save)
        self.assertNotIn('VisionObjectEmbedder', save)
        self.assertEqual(self.ui.count('captureStore.save('), 1)
        self.assertIn('savedBatch = true', self.method('showBatchResult'))
        self.assertIn('if (savedBatch) addBatchScanAgain(page)', self.method('showCaptureGallery'))
        self.assertIn('"Scan again", ::scanAgain', self.method('addBatchScanAgain'))

    def test_capture_delete_requires_confirmation_and_its_own_readback(self):
        gallery = self.method('showCaptureGallery')
        self.assertIn('else "Saved captures"', gallery)
        self.assertIn('run(task = { captureStore.gallery() })', gallery)
        self.assertIn('readback.entries.forEach', gallery)
        self.assertIn('addCaptureAcknowledgement(', gallery)
        self.assertLess(gallery.index('readback.entries.forEach'), gallery.index('addCaptureAcknowledgement('))
        self.assertIn('readback.pendingToken', gallery)
        detail = self.method('showSavedCapture')
        self.assertIn('captureStore.crop(entry.id)', detail)
        self.assertIn('confirmCaptureDelete(entry)', detail)
        confirm = self.method('confirmCaptureDelete')
        self.assertIn('button(page, "Delete permanently")', confirm)
        self.assertIn('captureStore.delete(entry.id, lease)', confirm)
        self.assertIn('captureStore.gallery()', confirm)
        self.assertIn('notice = captureWriteNotice', confirm)
        self.assertIn('notice = captureWriteNotice', self.method('saveBatch'))
        self.assertEqual(self.ui.count('captureStore.delete('), 1)

    def test_durable_readback_requires_explicit_confirmation_of_the_displayed_token(self):
        saved = self.method('showBatchResult')
        self.assertIn('showCaptureGallery(message, verified = readback, savedBatch = true)', saved)
        self.assertLess(saved.index('Saved $count captures'), saved.index('showCaptureGallery('))
        ack = self.method('addCaptureAcknowledgement')
        self.assertIn('button(page, "Acknowledge change")', ack)
        self.assertIn('run(task = { token == null || captureStore.acknowledgeReadback(token) })', ack)
        self.assertLess(ack.index('outcome.getOrNull() == true'), ack.index('captureWriteNotice.acknowledgeReadback()'))
        self.assertIn('showCaptureGallery(', ack)
        self.assertEqual(self.ui.count('captureStore.acknowledgeReadback('), 1)
        self.assertNotIn('pendingToken', self.method('openLibrary'))

    def test_persisted_pending_change_routes_to_gallery_without_retrying_mutation(self):
        for method in ('saveBatch', 'confirmCaptureDelete'):
            with self.subTest(method=method):
                body = self.method(method)
                self.assertRegex(body, r'is VisionCapturePendingReadbackException\) openSavedCaptures\(\)')

    def test_capture_result_reports_verified_delete_and_actionable_storage_limits(self):
        confirm = self.method('confirmCaptureDelete')
        self.assertIn('"Capture deleted."', confirm)
        self.assertIn('captureStore.gallery()', confirm)
        self.assertLess(confirm.index('captureStore.gallery()'), confirm.index('"Capture deleted."'))
        errors = self.method('captureWriteError')
        self.assertIn('Delete a saved capture', errors)
        self.assertIn('Could not verify the change', errors)

    def test_low_disk_delete_failure_offers_device_storage_guidance_without_bulk_fallback(self):
        confirm = self.method('confirmCaptureDelete')
        self.assertIn('deleting = true', confirm)
        self.assertNotIn('captureStore.reset(', self.ui)
        errors = self.method('captureWriteError')
        self.assertIn('Free some device storage and try again', errors)
        self.assertIn('ENOSPC', errors)

    def test_unacknowledged_my_objects_change_blocks_ordinary_my_objects_writes(self):
        write = self.method('runWrite')
        guard = 'if (notice === writeNotice && resetConfirmation == null && showReadbackBeforeSaving()) return'
        self.assertIn(guard, write)
        self.assertLess(write.index(guard), write.index('VisionObjectWriteLease()'))


if __name__ == '__main__':
    unittest.main()
