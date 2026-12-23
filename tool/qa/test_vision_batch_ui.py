"""Host source contracts for batch UI boundaries (no Android runtime required)."""
import re
import tempfile
import unittest
from pathlib import Path

import test_vision_camera as camera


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

    def test_actual_review_and_editor_actions_preserve_explicit_selection_and_provenance(self):
        # Execute the real review/editor closures with simple view/bitmap ports on the JVM.
        item = self.ui.split('private class BatchItem(', 1)[1].split('private data class SelectedCrop', 1)[0]
        selected = self.ui.split('private data class SelectedCrop(', 1)[1].split('private class BatchReview', 1)[0]
        review = self.ui.split('private class BatchReview(', 1)[1].split('\n    fun openReview(', 1)[0]
        wrapper = '''package com.hermesagent.hermes_android.vision
            import kotlin.math.roundToInt
            @Suppress("UNUSED_PARAMETER")
            internal class BatchWorker {
                private val activityContext = Unit
                private val MAX_REVIEW_PIXELS = 8_000_000L
                private val MANUAL_CROP = "Manual crop"
                private val ADJUSTED_CROP = "Adjusted crop"
                private var batch: BatchReview? = null
                private var batchEditor: CropImage? = null
                private var currentPage = LinearLayout("Initial")
                private var currentFooter = LinearLayout("Footer")
                private var filterChanged: ((TypeFilter) -> Unit)? = null
                private val reviewChoices = mutableListOf<CheckBox>()
                private var generation = 0L
                private val isBusy = false
                private var isOpen = false
                private var backAction: () -> Unit = ::dismiss
                private var scanAgainReady = true
                private var hideScanUntilReady = false
                private var scanAgainButton: Button? = null
                var restarts = 0
                    private set
                private val onScanAgain: (() -> Unit) -> Unit = { dismiss -> restarts++; dismiss() }
                private fun foreground() = true
                private fun removePanel() {
                    scanAgainButton = null
                    hideScanUntilReady = false
                    batchEditor = null
                    reviewChoices.clear()
                    isOpen = false
                }
                private fun dismiss() {
                    generation++
                    removePanel()
                    clearBatch()
                    currentPage = LinearLayout("Camera")
                }
                private fun page(title: String, back: () -> Unit = ::dismiss) = LinearLayout(title).also {
                    generation++
                    removePanel()
                    backAction = back
                    isOpen = true
                    currentPage = it
                }
                private fun layoutPage(title: String, footer: LinearLayout) = page(title).also { currentFooter = footer }
                private fun label(text: String) = Text(text)
                private fun status(page: LinearLayout, text: String) = Text(text).also { page.addView(it) }
                private fun button(page: LinearLayout, value: String, action: (() -> Unit)? = null) =
                    Button(activityContext).apply {
                        text = value
                        if (action != null) setOnClickListener { if (foreground()) action() }
                        page.addView(this)
                    }
                private fun typeFilter(page: LinearLayout, initial: TypeFilter, stacked: Boolean, changed: (TypeFilter) -> Unit) {
                    filterChanged = changed
                }
                private fun saveBatch(selected: List<SelectedCrop>, result: Text, setBusy: (Boolean) -> Unit) {
                    dispatched.add(selected.map { it.kind.name })
                }
                private fun slider(page: LinearLayout, title: String, max: Int, value: Int) = Slider(value)
                private fun observeSlider(slider: Slider, changed: (Int) -> Unit) = Unit
                private fun dp(n: Int) = n
                private fun back() { if (isOpen) backAction() }
                fun closePage() { if (isOpen) dismiss() }
                fun title() = currentPage.title
                fun rows(): List<List<Any?>> = batch!!.items.map {
                    listOf(it.detectedLabel, it.person, it.overlapsPerson, it.selected, it.bitmap.sourceCrop)
                }
                val dispatched = mutableListOf<List<String>>()
                fun choice(index: Int) = reviewChoices[index]
                fun adjustChoice(index: Int) = currentPage.descendants().filterIsInstance<Button>()
                    .filter { it.text == "Adjust crop" }.elementAt(index)
                fun action(label: String, prefix: Boolean = false) = currentPage.descendants().filterIsInstance<Button>()
                    .single { if (prefix) it.text.startsWith(label) else it.text == label }
                fun pinnedSave() = currentFooter.descendants().filterIsInstance<Button>().single()
                fun setFilter(filter: String) = filterChanged!!.invoke(TypeFilter.valueOf(filter))
                fun drawManual() = action("Draw manual crop").tap()
                fun editFirstRow() = adjustBatchCrop(batch!!, batch!!.items.first())
                fun draw(crop: VisionInspectCrop) = batchEditor!!.onDrawCrop!!.invoke(crop)
                fun pressDone() = action("Done").tap()
                fun editorFrame() = batchEditor?.frame
                fun editorDraft() = batchEditor?.draft
                fun editor() = batchEditor!!
        '''
        with tempfile.TemporaryDirectory(prefix='vision-editor-source-') as output:
            source = Path(output) / 'BatchWorker.kt'
            methods = '\n'.join('private ' + self.method(name) for name in (
                'showBatchReview', 'reviewCropChoice', 'checkBox', 'adjustBatchCrop',
                'scanAgain', 'clearBatch', 'addBatchScanAgain', 'pageAction',
            ))
            source.write_text(wrapper + 'private class BatchItem(' + item + 'private data class SelectedCrop(' + selected
                              + 'private class BatchReview(' + review + '\n' + self.method('openBatchReview')
                              + methods + '\n' + self.method('setScanAgainReady')
                              + '\n}', encoding='utf-8')
            camera.VisionCameraContract().run_kotlin_contract(str(source), 'VisionBatchEditorUiHostTest.kt',
                                                              'VisionInspectCrop.kt', 'VisionDetectionGeometry.kt')

    def test_review_uses_one_native_checkbox_touch_target_and_no_inline_editor(self):
        form = self.method('showBatchReview')
        choice = self.method('reviewCropChoice')
        self.assertIn('checkBox(', choice)
        self.assertIn('setCompoundDrawablesRelative(', choice)
        self.assertNotIn('setOnClickListener', choice)
        self.assertEqual(1, form.count('check.setOnClickListener'))
        self.assertNotIn('setOnCheckedChangeListener', form)
        self.assertNotIn('field(', form)
        self.assertNotIn('EditText', form)
        self.assertIn('"Adjust crop"', form)
        self.assertIn('"Return to camera", pageAction(::back)', form)
        self.assertIn('addBatchScanAgain(', form)
        self.assertIn('"Label"', self.method('showSavedCapture'))

    def test_review_discloses_bulk_actions_without_a_dialog_and_keeps_save_pinned(self):
        form = self.method('showBatchReview')
        self.assertIn('layoutPage("Capture review", footer = footer)', form)
        self.assertIn('button(footer,', form)
        self.assertIn('"Select visible objects"', form)
        self.assertIn('"Clear selection (all crops)"', form)
        self.assertIn('"Filter & selection', form)
        self.assertIn('selectVisibleObjects()', form)
        self.assertIn('clearSelection()', form)
        self.assertNotIn('Dialog', form)

    def test_focused_and_empty_review_share_manual_crop_and_explicit_save(self):
        opening = self.method('openBatchReview')
        self.assertIn('focus: Pair<Float, Float>? = null', opening)
        self.assertIn('expectedLabel: String? = null', opening)
        self.assertNotIn('items.isNullOrEmpty()', opening)
        self.assertIn('showBatchReview(', opening)
        form = self.method('showBatchReview')
        self.assertIn('Draw manual crop', form)
        self.assertIn('Adjust crop', form)
        self.assertNotIn('Include all people', form)
        self.assertIn('Save selected ($count)', form)

    def test_stale_visible_target_opens_frozen_manual_editor_without_selecting_another_row(self):
        opening = self.method('openBatchReview')
        self.assertIn('forceManual: Boolean = false', opening)
        self.assertRegex(opening, r'target = if \(forceManual\) null else point\?\.let')
        self.assertIn('BatchReview(bitmap, personRegions, point', opening)
        self.assertIn('selected = box === target', opening)
        self.assertIn('if (forceManual) adjustBatchCrop(active, null)', opening)
        manual = self.method('adjustBatchCrop')
        self.assertIn('active.focus?.let { (x, y) -> VisionInspectCrop.around(x, y) }', manual)
        self.assertIn('selected = false', manual)

    def test_frame_is_bounded_and_released_on_leave_without_reaching_save(self):
        review = self.method('openBatchReview')
        self.assertIn('.take(VISION_MAX_DETECTIONS)', review)
        self.assertIn('MAX_REVIEW_PIXELS', review)
        self.assertIn('CropImage.copyCrop(bitmap,', review)
        self.assertIn('clearBatch()', self.method('dismiss'))
        self.assertIn('clearBatch()', self.method('showCaptureGallery'))
        cleanup = self.method('clearBatch')
        self.assertIn('frame = null', cleanup)
        self.assertIn('items.clear()', cleanup)
        self.assertIn('batch = null', cleanup)
        self.assertIn('batchEditor?.release()', self.method('removePanel'))
        self.assertNotIn('active.frame', self.method('saveBatch'))
        self.assertNotIn('VisionObjectEmbedder', review)

    def test_people_are_opt_in_and_have_generic_numbered_labels(self):
        review = self.method('openBatchReview')
        self.assertIn('"Person ${++people}"', review)
        self.assertIn('selected = box === target && !overlapsPerson && (!person || explicitlyTargetedPerson)', review)
        self.assertIn('expectedLabel.equals("Person", ignoreCase = true)', review)
        form = self.method('showBatchReview')
        self.assertIn('check.isChecked = active.items.getOrNull(index)?.selected == true', form)
        self.assertNotIn('Include all people', form)
        self.assertIn('"Save selected ($count)"', form)
        self.assertNotIn('field(', form)

    def test_mixed_crops_require_their_own_opt_in(self):
        review = self.method('openBatchReview')
        self.assertRegex(review, r'personRegions = seen\.filter')
        self.assertIn('val effectiveCrop = box.crop.forReview()', review)
        self.assertIn('CropImage.copyCrop(bitmap, effectiveCrop)', review)
        self.assertIn('CropImage.overlapsPerson(bitmap, effectiveCrop, personRegions)', review)
        choice = self.method('reviewCropChoice')
        self.assertIn('if (item.overlapsPerson)', choice)
        self.assertIn('May include a detected person', choice)
        adjusted = self.method('adjustBatchCrop')
        self.assertIn('item.overlapsPerson = item.overlapsPerson ||', adjusted)
        self.assertIn('item.selected = false', adjusted)

    def test_review_filter_only_changes_visibility_and_saves_all_explicit_selections(self):
        form = self.method('showBatchReview')
        filter_body = form.split('fun renderFilter()', 1)[1].split('disclosure.setOnClickListener', 1)[0]
        self.assertIn('row.visibility', filter_body)
        self.assertNotIn('.selected =', filter_body)
        self.assertNotIn('saveBatch(', filter_body)
        self.assertIn('typeFilter(typeOptions, active.filter, stacked = true)', filter_body)
        self.assertIn('active.items.count { it.selected }', form)
        self.assertIn('active.items.filter { it.selected }', form)
        self.assertNotIn('active.filter', self.method('saveBatch'))

    def test_save_preserves_detection_provenance_separately_from_editable_label(self):
        save = self.method('saveBatch')
        for field in ('kind', 'detectedLabel', 'capturedAtMillis', 'overlapsPerson'):
            self.assertRegex(save, rf'\b{field} = \w+\.{field}')
        form = self.method('showBatchReview')
        self.assertIn('VisionCaptureKind.PERSON', form)
        self.assertIn('VisionCaptureKind.UNKNOWN', form)

    def test_moving_a_detected_person_to_background_revokes_classification_and_selection(self):
        adjusted = self.method('adjustBatchCrop')
        changed = adjusted[adjusted.index('item.crop = draft'):]
        # In the reproduced case the old row was Person and the new pixels do not
        # overlap any detection. Neither fact may leave a detector-confirmed Person.
        self.assertIn('\n                item.detectedLabel = null', changed)
        self.assertNotIn('if (!item.person)', changed)
        self.assertRegex(changed, r'item\.overlapsPerson = item\.overlapsPerson \|\| item\.person \|\| overlaps')
        item = self.ui.split('private class BatchItem(', 1)[1].split('private data class SelectedCrop', 1)[0]
        self.assertNotIn('val person: Boolean', item)
        self.assertIn('val person get() = detectedLabel.equals("Person", ignoreCase = true)', item)
        self.assertIn('item.selected = false', changed)
        self.assertIn('item.label = ADJUSTED_CROP', changed)
        save = self.method('showBatchReview')
        self.assertIn('else -> VisionCaptureKind.UNKNOWN', save)
        self.assertIn('item.detectedLabel,', save)

    def test_unified_library_reads_both_sources_independently_and_searches_by_type_and_label(self):
        self.assertIn('showCaptureGallery(', self.method('openLibrary'))
        self.assertIn('openLibrary()', self.method('openSavedCaptures'))
        gallery = self.method('showCaptureGallery')
        self.assertIn('"Library"', gallery)
        self.assertIn('runCatching { captureStore.gallery() }', gallery)
        self.assertIn('runCatching { library.entries() }', gallery)
        self.assertIn('TypeFilter.ALL', gallery)
        self.assertIn('Search by label', gallery)
        self.assertIn('Recognition references', gallery)

    def test_capture_metadata_updates_require_exact_id_value_and_durable_readback(self):
        detail = self.method('showSavedCapture')
        for field in ('entry.label', 'entry.notes', 'entry.tags'):
            self.assertIn(field, detail)
        edit = self.method('saveCaptureMetadata')
        self.assertIn('notice = captureWriteNotice', edit)
        self.assertIn('captureStore.updateMetadata(entry.id,', edit)
        self.assertIn('captureStore.gallery()', edit)
        self.assertIn('it.id == entry.id', edit)
        self.assertIn('pendingToken != null', edit)
        self.assertNotIn('library.', edit)

    def test_optional_recognition_rechecks_immutable_metadata_and_screens_saved_pixels(self):
        detail = self.method('showSavedCapture')
        self.assertIn('Use for recognition', detail)
        self.assertIn('canUseForRecognition(entry)', detail)
        allowed = self.method('canUseForRecognition')
        self.assertIn('entry.kind == VisionCaptureKind.OBJECT', allowed)
        self.assertIn('!entry.overlapsPerson', allowed)
        self.assertNotIn('entry.label', allowed)
        opening = self.method('openRecognition')
        self.assertIn('captureStore.gallery()', opening)
        self.assertIn('it.id == entry.id', opening)
        self.assertIn('canUseForRecognition(current)', opening)
        self.assertIn('captureStore.crop(entry.id)', opening)
        screen = self.method('matchCrop')
        self.assertLess(screen.index('detections.singleOrNull()'), screen.index('VisionObjectEmbedder('))

    def test_explicit_batch_save_encodes_only_the_selected_reviewed_crops(self):
        form = self.method('showBatchReview')
        self.assertLess(form.index('save.setOnClickListener'), form.index('saveBatch('))
        self.assertIn('item.bitmap', form)
        self.assertIn('BitmapDrawable(resources, item.bitmap)', self.method('reviewCropChoice'))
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
        self.assertRegex(self.method('showCaptureGallery'), r'if \(savedBatch\) \{\s*addBatchScanAgain\(page\)')
        self.assertIn('"Scan again", pageAction(::scanAgain)', self.method('addBatchScanAgain'))

    def test_capture_delete_requires_confirmation_and_its_own_readback(self):
        gallery = self.method('showCaptureGallery')
        self.assertIn('"Saved crops"', gallery)
        self.assertIn('runCatching { captureStore.gallery() }', gallery)
        self.assertIn('readback?.entries.orEmpty().map', gallery)
        self.assertIn('addCaptureAcknowledgement(', gallery)
        self.assertLess(gallery.index('readback?.entries.orEmpty().map'), gallery.index('addCaptureAcknowledgement('))
        self.assertIn('readback.pendingToken', gallery)
        detail = self.method('showSavedCapture')
        self.assertIn('captureStore.crop(entry.id)', detail)
        self.assertIn('confirmCaptureDelete(entry)', detail)
        confirm = self.method('confirmCaptureDelete')
        self.assertIn('button(page, "Delete permanently")', confirm)
        self.assertIn('captureStore.deleteIfUnchanged(entry, lease)', confirm)
        self.assertIn('captureStore.gallery()', confirm)
        self.assertIn('notice = captureWriteNotice', confirm)
        self.assertIn('notice = captureWriteNotice', self.method('saveBatch'))
        self.assertEqual(self.ui.count('captureStore.deleteIfUnchanged('), 1)
        self.assertNotIn('captureStore.delete(', self.ui)

    def test_durable_readback_requires_explicit_confirmation_of_the_displayed_token(self):
        saved = self.method('showBatchResult')
        self.assertIn('showCaptureGallery(message, verified = readback, savedBatch = true)', saved)
        self.assertLess(saved.index('Saved $count captures'), saved.index('showCaptureGallery('))
        ack = self.method('addCaptureAcknowledgement')
        self.assertIn('button(page, "Acknowledge change")', ack)
        self.assertIn('run(task = { token == null || captureStore.acknowledgeReadback(token) })', ack)
        self.assertLess(ack.index('outcome.getOrNull() == true'), ack.index('captureWriteNotice.acknowledgeReadback()'))
        self.assertIn('if (!checkSnapshot)', self.method('showCaptureGallery'))
        self.assertNotIn('writeNotice.acknowledgeReadback()', ack)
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
