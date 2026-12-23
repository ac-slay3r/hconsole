package com.hermesagent.hermes_android.vision

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Rect
import android.graphics.RectF
import android.graphics.drawable.BitmapDrawable
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.system.ErrnoException
import android.system.OsConstants
import android.text.InputFilter
import android.text.InputType
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.ViewGroup
import android.view.WindowInsets
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputMethodManager
import android.widget.Button
import android.widget.CheckBox
import android.widget.EditText
import android.widget.FrameLayout
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.RadioButton
import android.widget.RadioGroup
import android.widget.ScrollView
import android.widget.SeekBar
import android.widget.TextView
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.util.concurrent.Executors
import kotlin.math.ceil
import kotlin.math.floor
import kotlin.math.roundToInt

/** In-activity pages preserve the existing camera window's actual focus gate. */
internal class VisionInspectUi(
    private val activityContext: Context,
    private val host: FrameLayout,
    private val cameraLayer: View,
    private val foreground: () -> Boolean,
    private val writeNotice: VisionInspectWriteNotice,
    private val captureWriteNotice: VisionInspectWriteNotice,
    private val onScanAgain: (() -> Unit) -> Unit,
    private val controlsChanged: () -> Unit,
) : AutoCloseable {
    private val context = activityContext.applicationContext
    private val main = Handler(Looper.getMainLooper())
    // Library access also works without a camera session. At most one job may be outstanding.
    private val worker = Executors.newSingleThreadExecutor { Thread(it, "VisionObjectInspection") }
    private val library by lazy { VisionObjectLibrary(context) }
    private val captureStore by lazy { VisionCaptureStore(context) }
    @Volatile private var generation = 0L
    private var panel: View? = null
    private var backAction: () -> Unit = ::dismiss
    private var pageWrite: PageWrite? = null
    private var review: Review? = null
    private var batch: BatchReview? = null
    private var batchEditor: CropImage? = null
    private var scanAgainButton: Button? = null
    private var scanAgainReady = false
    private var hideScanUntilReady = false
    private val thumbnails = mutableListOf<ImageView>()
    private val reviewChoices = mutableListOf<CheckBox>()
    var isBusy = false
        private set
    val isOpen get() = panel != null

    private class Review(
        val image: CropImage,
        val savedCapture: VisionCaptureEntry,
        val savedJpeg: ByteArray,
    ) {
        val crop get() = FULL_CROP
        val detectedLabel get() = savedCapture.detectedLabel
        var reference: Reference? = null
        var message = CHECKING
        var name = ""
        var notes = ""
        var showNotes = false
        var retry = false
    }

    private class Reference(val crop: VisionInspectCrop, val vector: FloatArray, val entries: List<VisionObjectEntry>)
    private class PageWrite(
        val lease: VisionObjectWriteLease,
        val status: TextView,
        val notice: VisionInspectWriteNotice,
    )

    private class BatchItem(
        var label: String,
        var detectedLabel: String?,
        var overlapsPerson: Boolean,
        var crop: VisionInspectCrop,
        var bitmap: Bitmap,
        var selected: Boolean,
    ) {
        val person get() = detectedLabel.equals("Person", ignoreCase = true)
        val eligibleForBulkSelection get() = !person && !overlapsPerson && !detectedLabel.isNullOrBlank() &&
            !detectedLabel.equals("Unknown", ignoreCase = true)

        fun visibleIn(filter: TypeFilter) = when (filter) {
            TypeFilter.ALL -> true
            TypeFilter.OBJECTS -> !person && detectedLabel != null
            TypeFilter.PEOPLE -> person
        }
    }
    private data class SelectedCrop(
        val label: String,
        val bitmap: Bitmap,
        val kind: VisionCaptureKind,
        val detectedLabel: String?,
        val capturedAtMillis: Long,
        val overlapsPerson: Boolean,
    )
    private class BatchReview(var frame: Bitmap?, val people: List<VisionInspectCrop>, val focus: Pair<Float, Float>?,
        val forceManual: Boolean) {
        val capturedAtMillis = System.currentTimeMillis()
        val items = mutableListOf<BatchItem>()
        var filter = TypeFilter.ALL
        var showSelectionTools = false

        private fun selectableInFilter(item: BatchItem) = item.visibleIn(filter) && item.eligibleForBulkSelection && !item.selected

        val canSelectVisibleObjects get() = items.any(::selectableInFilter)

        fun selectVisibleObjects() { items.forEach { if (selectableInFilter(it)) it.selected = true } }

        fun clearSelection() { items.forEach { it.selected = false } }
    }
    private enum class TypeFilter(val title: String) { ALL("All"), OBJECTS("Objects"), PEOPLE("People") }

    fun openReview(bitmap: Bitmap, crop: VisionInspectCrop, personRegions: List<VisionInspectCrop>, detectedLabel: String?) {
        // Compatibility for older camera callers; every new capture uses the same review.
        val target = detectedLabel?.let { VisionInspectBox(it, crop) }
        openBatchReview(bitmap, listOfNotNull(target) + personRegions.map { VisionInspectBox("Person", it) },
            crop.centerX to crop.centerY, detectedLabel)
    }

    fun back() {
        if (!isOpen) return
        pageWrite?.let { write ->
            // Revoke atomically: a separate active check would race the store's claim.
            if (!write.lease.revoke()) {
                write.status.text = "Finishing the change. Wait before leaving."
                return
            }
            pageWrite = null
        }
        backAction()
    }

    fun dismiss() {
        if (!isOpen) return
        retirePageWrite()
        generation++
        removePanel()
        clearRecognition()
        clearBatch()
        backAction = ::dismiss
        cameraLayer.importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_AUTO
        controlsChanged()
    }

    override fun close() {
        dismiss()
        worker.shutdown()
    }

    fun setScanAgainReady(ready: Boolean) {
        scanAgainReady = ready
        scanAgainButton?.isEnabled = ready
        if (hideScanUntilReady) scanAgainButton?.visibility = if (ready) View.VISIBLE else View.GONE
    }

    private fun scanAgain() {
        if (!foreground() || isBusy || !isOpen) return
        if (!scanAgainReady) return
        onScanAgain(::dismiss)
    }

    private fun clearBatch() {
        // A pending crop write can retain its form callback; do not retain the still through it.
        batch?.apply {
            frame = null
            items.clear()
        }
        batch = null
    }

    private fun clearRecognition() {
        review?.apply { image.release(); reference = null }
        review = null
    }

    private fun returnToCapture(active: Review) {
        if (isBusy) {
            dismiss()
            return
        }
        clearRecognition()
        showSavedCapture(active.savedCapture)
    }

    private fun showCrop(page: LinearLayout, active: Review) {
        active.image.showCrop(active.crop, adjusting = false)
        (active.image.parent as? ViewGroup)?.removeView(active.image)
        page.addView(active.image, LinearLayout.LayoutParams(-1, dp(148)))
    }

    private fun showReview(active: Review, checking: Boolean = false) {
        val page = page(active.detectedLabel ?: "Selected object") { returnToCapture(active) }
        // Show the frozen crop first; don't let the inline field take initial focus.
        page.isFocusableInTouchMode = true
        page.requestFocus()
        page.addView(label("Recognition uses the saved crop as-is. Crop adjustments are only for saving in Capture review."))
        showCrop(page, active)
        val result = status(page, active.message)
        val reference = active.reference
        val form = mutableListOf<View>()
        var keepDraft: () -> Unit = {}
        if (reference != null) {
            val name = field(page, "Name", active.name, 80)
            val save = button(page, "Save")
            form.addAll(listOf(name, save))
            val notesToggle = button(page, if (active.showNotes) "Hide notes" else "Add notes")
            val notesArea = LinearLayout(activityContext).apply {
                orientation = LinearLayout.VERTICAL
                visibility = if (active.showNotes) View.VISIBLE else View.GONE
            }
            page.addView(notesArea)
            val notes = field(notesArea, "Notes (optional)", active.notes, 800, multiline = true)
            form.addAll(listOf(notesToggle, notes))
            notesToggle.setOnClickListener {
                if (foreground() && !isBusy) {
                    active.showNotes = !active.showNotes
                    notesArea.visibility = if (active.showNotes) View.VISIBLE else View.GONE
                    notesToggle.text = if (active.showNotes) "Hide notes" else "Add notes"
                }
            }
            keepDraft = {
                active.name = name.text.toString()
                active.notes = notes.text.toString()
            }
            save.setOnClickListener {
                if (!foreground() || isBusy) return@setOnClickListener
                keepDraft()
                if (showReadbackBeforeSaving()) return@setOnClickListener
                if (active.name.isBlank()) name.error = "Enter an object name."
                else submit(active, reference, null, result) { busy -> form.forEach { it.isEnabled = !busy } }
            }
        }
        val scan = button(page, "Scan again", ::scanAgain)
        scanAgainButton = scan.takeUnless { checking }
        scan.isEnabled = !checking && scanAgainReady

        if (reference != null && reference.entries.isNotEmpty()) {
            form.add(button(page, "Add another view") { keepDraft(); chooseExistingObject(active, reference) })
        }
        if (active.retry) button(page, "Try again") { checkCrop(active) }
        button(page, "Close", ::back)
    }


    private fun checkCrop(active: Review) {
        if (!foreground() || isBusy || review !== active) return
        active.reference = null
        active.retry = false
        active.message = CHECKING
        showReview(active, checking = true)
        matchCrop(active) { showReview(active) }
    }

    private fun matchCrop(active: Review, sync: () -> Unit) {
        val selected = active.crop
        val expectedLabel = active.detectedLabel
        if (expectedLabel.isNullOrBlank() || !canUseForRecognition(active.savedCapture)) {
            active.message = if (active.savedCapture.kind == VisionCaptureKind.PERSON ||
                active.savedCapture.overlapsPerson || expectedLabel.equals("Person", ignoreCase = true)) PERSON_BLOCKED
                else OBJECT_UNCONFIRMED
            sync()
            return
        }
        val bitmap = active.image.copyCrop(selected)
        if (bitmap == null) {
            active.message = "Could not read the selected crop."
            sync()
            return
        }
        run(task = { valid ->
            try {
                if (!valid()) return@run null
                val detections = VisionDetector(context).use { detector -> detector.detect(bitmap) }
                if (!valid()) return@run null
                if (detections.any { it.label.equals("Person", ignoreCase = true) }) return@run null to PERSON_BLOCKED
                // The embedder uses the whole saved crop, not just the redetected box.
                if (!detections.singleOrNull()?.label.equals(expectedLabel, ignoreCase = true)) {
                    return@run null to OBJECT_UNCONFIRMED
                }
                val vector = VisionObjectEmbedder(context).use { embedder ->
                    if (!valid()) return@use null
                    embedder.embed(bitmap)
                } ?: return@run null
                if (!valid()) return@run null
                val entries = library.entries()
                if (!valid()) return@run null
                val possible = if (entries.isEmpty()) null else library.match(vector)
                val message = when {
                    possible != null -> "Possible match: ${possible.name}. Check that it’s the same object before adding a view."
                    else -> "Name and save this object."
                }
                Reference(selected, vector, entries) to message
            } finally {
                bitmap.recycle()
            }
        }) { outcome ->
            val inspected = outcome.getOrNull()
            active.reference = inspected?.first
            active.retry = outcome.isFailure || inspected == null
            active.message = inspected?.second ?: storeMessage(outcome.exceptionOrNull(),
                "Could not inspect the crop on device. Try again.")
            sync()
        }
    }

    private fun showReadbackBeforeSaving(): Boolean {
        if (!writeNotice.needsReadback) return false
        // Do not keep a second crop draft while the previous change is reconciled.
        dismiss()
        openLibrary()
        return true
    }

    private fun chooseExistingObject(active: Review, reference: Reference) {
        if (!foreground() || isBusy || review !== active || active.reference !== reference) return
        if (showReadbackBeforeSaving()) return
        fun backToCrop() { if (isBusy) dismiss() else showReview(active) }
        val page = page("Add another view", ::backToCrop)
        showCrop(page, active)
        page.addView(label("Choose the saved object that this crop shows."))
        val result = status(page, "")
        var entry: VisionObjectEntry? = null
        val add = button(page, "Add view")
        add.isEnabled = false
        val choices = reference.entries.map { row ->
            button(page, "Select ${row.name}") {
                if (!isBusy) {
                    entry = row
                    add.text = "Add view to ${row.name}"
                    add.isEnabled = true
                }
            }
        }
        add.setOnClickListener {
            val selected = entry ?: return@setOnClickListener
            submit(active, reference, selected, result) { busy ->
                add.isEnabled = !busy
                choices.forEach { it.isEnabled = !busy }
            }
        }
        button(page, "Back to result", ::back)
    }

    private fun submit(
        active: Review,
        reference: Reference,
        entry: VisionObjectEntry?,
        result: TextView,
        setBusy: (Boolean) -> Unit,
    ) {
        if (isBusy || !foreground() || review !== active || active.reference !== reference || active.crop != reference.crop) return
        if (showReadbackBeforeSaving()) return
        val chosenName = entry?.name ?: active.name.trim()
        val chosenNotes = entry?.notes ?: active.notes
        val jpeg = active.savedJpeg
        setBusy(true)
        runWrite(result, "Saving to My Objects…", task = { lease ->
            if (!lease.isActive()) return@runWrite null
            // Keep the exact saved JPEG and avoid duplicate views of it.
            if (entry != null && library.crops(entry.id).any { it.contentEquals(jpeg) }) {
                return@runWrite library.entries().singleOrNull { it.id == entry.id }?.let { it to false }
            }
            val saved = library.save(chosenName, chosenNotes, reference.vector, jpeg, entry?.id, lease = lease)
            check(library.entries().singleOrNull { it.id == saved.id } == saved)
            check(library.crops(saved.id).lastOrNull()?.contentEquals(jpeg) == true)
            saved to true
        }) { outcome ->
            val confirmation = outcome.getOrNull()
            if (confirmation == null) {
                val fallback = if (writeNotice.needsReadback) "Could not verify the reference change. Reopen Library to check."
                    else "Could not save this object reference."
                result.text = storeMessage(outcome.exceptionOrNull(), fallback)
                setBusy(false)
            } else {
                active.reference = null
                val (saved, added) = confirmation
                active.message = when {
                    !added -> "${saved.name} already has this view. No duplicate was saved."
                    entry == null -> "Saved recognition reference: ${saved.name}."
                    else -> "Added a view to ${saved.name}."
                }
                showReview(active)
            }
        }
    }

    /** Owns exactly one clipped still frame until review is closed or saved. */
    fun openBatchReview(
        bitmap: Bitmap,
        detections: List<VisionInspectBox>,
        focus: Pair<Float, Float>? = null,
        expectedLabel: String? = null,
        forceManual: Boolean = false,
    ) {
        if (!foreground() || isOpen || isBusy) {
            bitmap.recycle()
            return
        }
        if (bitmap.width.toLong() * bitmap.height > MAX_REVIEW_PIXELS) {
            bitmap.recycle()
            val page = page("Capture review")
            status(page, "This camera frame is too large to review. No crops were saved.")
            button(page, "Close", ::back)
            return
        }
        val seen = detections.mapNotNull { box ->
            VisionInspectCrop.clipped(box.crop.left, box.crop.top, box.crop.right, box.crop.bottom)
                ?.let { box.copy(crop = it) }
        }
        val personRegions = seen.filter { it.label.equals("Person", ignoreCase = true) }.map { it.crop }
        val point = focus?.takeIf { (x, y) -> x in 0f..1f && y in 0f..1f }
        val explicitlyTargetedPerson = expectedLabel.equals("Person", ignoreCase = true)
        val target = if (forceManual) null else point?.let { (x, y) ->
            val candidates = if (expectedLabel == null) seen else seen.filter { it.label.equals(expectedLabel, ignoreCase = true) }
            visionInspectHit(x, y, candidates)
        }
        val selectedFrameBoxes = (listOfNotNull(target) + seen.filterNot { it === target }).take(VISION_MAX_DETECTIONS)
        val active = BatchReview(bitmap, personRegions, point, forceManual)
        batch = active
        var people = 0
        var objects = 0
        for (box in selectedFrameBoxes) {
            val effectiveCrop = box.crop.forReview()
            val person = box.label.equals("Person", ignoreCase = true)
            val overlapsPerson = !person && CropImage.overlapsPerson(bitmap, effectiveCrop, personRegions)
            val crop = CropImage.copyCrop(bitmap, effectiveCrop) ?: continue
            val name = if (person) "Person ${++people}" else "${box.label.ifBlank { "Object" }} ${++objects}"
            active.items.add(BatchItem(name, box.label.takeUnless { it.isBlank() }, overlapsPerson, effectiveCrop, crop,
                selected = box === target && !overlapsPerson && (!person || explicitlyTargetedPerson)))
        }
        if (forceManual) adjustBatchCrop(active, null) else showBatchReview(active)
    }

    private fun showBatchReview(active: BatchReview) {
        if (batch !== active) return
        val footer = LinearLayout(activityContext).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(16), dp(4), dp(16), dp(8))
        }
        val page = layoutPage("Capture review", footer = footer)
        val reviewGeneration = generation
        fun currentReview() = batch === active && generation == reviewGeneration && foreground()
        fun canChangeSelection() = currentReview() && !isBusy
        page.addView(label(if (active.items.isEmpty()) "No detections in this frame. Draw a crop to save an area."
            else "Tap crops to select them. You can add names, notes, and tags in Library after saving."))
        val result = status(page, "")
        val save = button(footer, "")
        val manual = button(page, "Draw manual crop") {
            if (canChangeSelection()) adjustBatchCrop(active, active.items.firstOrNull { it.label == MANUAL_CROP })
        }
        val disclosure = button(page, "").apply { isAllCaps = false }
        val filterArea = LinearLayout(activityContext).apply { orientation = LinearLayout.VERTICAL }
        page.addView(filterArea)
        val typeOptions = LinearLayout(activityContext).apply { orientation = LinearLayout.VERTICAL }
        filterArea.addView(typeOptions)
        val selectVisible = button(filterArea, "Select visible objects")
        val clear = button(filterArea, "Clear selection (all crops)")
        val emptyFilter = label("No crops match this filter.")
        page.addView(emptyFilter)
        val rows = active.items.mapIndexed { index, item ->
            val row = LinearLayout(activityContext).apply {
                orientation = LinearLayout.VERTICAL
                setPadding(0, dp(4), 0, dp(4))
            }
            page.addView(row, LinearLayout.LayoutParams(-1, -2))
            val check = reviewCropChoice(row, item)
            val adjust = Button(activityContext, null, android.R.attr.borderlessButtonStyle).apply {
                text = "Adjust crop"
                isAllCaps = false
                minHeight = dp(48)
                setTextColor(Color.WHITE)
                contentDescription = "Adjust crop of ${item.label}"
                setOnClickListener {
                    if (canChangeSelection() && row.visibility == View.VISIBLE) adjustBatchCrop(active, active.items[index])
                }
            }
            row.addView(adjust, LinearLayout.LayoutParams(-2, -2).apply { gravity = Gravity.END })
            Triple(row, check, adjust)
        }
        val scan = addBatchScanAgain(page)
        fun syncBulk(busy: Boolean) {
            selectVisible.isEnabled = !busy && active.canSelectVisibleObjects
            clear.isEnabled = !busy && active.items.any { it.selected }
        }
        fun sync(busy: Boolean) {
            val count = active.items.count { it.selected }
            save.text = "Save selected ($count)"
            save.isEnabled = !busy && count > 0
            scan.text = if (count > 0) "Discard selection and scan again" else "Scan again"
            manual.isEnabled = !busy
            rows.forEachIndexed { index, (_, check, adjust) ->
                check.isEnabled = !busy
                check.isChecked = active.items.getOrNull(index)?.selected == true
                adjust.isEnabled = !busy
            }
            syncBulk(busy)
        }
        fun renderFilter() {
            var shown = 0
            rows.forEachIndexed { index, (row) ->
                val visible = active.items[index].visibleIn(active.filter)
                row.visibility = if (visible) View.VISIBLE else View.GONE
                if (visible) shown++
            }
            emptyFilter.visibility = if (shown == 0 && active.items.isNotEmpty()) View.VISIBLE else View.GONE
            filterArea.visibility = if (active.showSelectionTools) View.VISIBLE else View.GONE
            val title = "Filter & selection · ${active.filter.title} ($shown)"
            val state = if (active.showSelectionTools) "Expanded" else "Collapsed"
            disclosure.text = "$title ${if (active.showSelectionTools) "▴" else "▾"}"
            if (Build.VERSION.SDK_INT >= 30) {
                disclosure.contentDescription = title
                disclosure.stateDescription = state
            } else disclosure.contentDescription = "$title, $state"
        }
        typeFilter(typeOptions, active.filter, stacked = true) { filter ->
            if (!currentReview() || !active.showSelectionTools) return@typeFilter
            active.filter = filter
            renderFilter()
            syncBulk(isBusy)
        }
        disclosure.setOnClickListener {
            if (!currentReview()) return@setOnClickListener
            active.showSelectionTools = !active.showSelectionTools
            renderFilter()
        }
        selectVisible.setOnClickListener {
            if (!canChangeSelection() || !active.showSelectionTools) return@setOnClickListener
            active.selectVisibleObjects()
            sync(false)
        }
        clear.setOnClickListener {
            if (!canChangeSelection() || !active.showSelectionTools) return@setOnClickListener
            active.clearSelection()
            sync(false)
        }
        rows.forEachIndexed { index, (row, check) ->
            // The framework has already toggled the one native checkbox. Persist that value,
            // then render from the model. Programmatic sync does not dispatch click callbacks.
            check.setOnClickListener {
                if (generation != reviewGeneration) return@setOnClickListener
                if (canChangeSelection() && row.visibility == View.VISIBLE) {
                    active.items[index].selected = check.isChecked
                }
                sync(isBusy)
            }
        }
        save.setOnClickListener {
            if (!canChangeSelection()) return@setOnClickListener
            val selected = active.items.filter { it.selected }.map { item ->
                val kind = when {
                    item.person -> VisionCaptureKind.PERSON
                    item.detectedLabel != null -> VisionCaptureKind.OBJECT
                    else -> VisionCaptureKind.UNKNOWN
                }
                SelectedCrop(item.label.trim(), item.bitmap, kind, item.detectedLabel,
                    active.capturedAtMillis, item.overlapsPerson)
            }
            saveBatch(selected, result, ::sync)
        }
        renderFilter()
        sync(false)
        button(page, "Return to camera", pageAction(::back))
    }

    private fun reviewCropChoice(row: LinearLayout, item: BatchItem): CheckBox {
        val choice = if (item.overlapsPerson) "${item.label}\nMay include a detected person" else item.label
        return checkBox(row, choice).apply {
            // The crop is part of the checkbox hit target, not a second focus node.
            val limit = dp(56)
            val scale = limit.toFloat() / maxOf(item.bitmap.width, item.bitmap.height)
            val thumbnail = BitmapDrawable(resources, item.bitmap).apply {
                setBounds(0, 0, (item.bitmap.width * scale).roundToInt().coerceAtLeast(1),
                    (item.bitmap.height * scale).roundToInt().coerceAtLeast(1))
            }
            minHeight = dp(64)
            compoundDrawablePadding = dp(8)
            setCompoundDrawablesRelative(null, null, thumbnail, null)
            reviewChoices.add(this)
        }
    }

    private fun typeFilter(page: LinearLayout, initial: TypeFilter, stacked: Boolean = false, changed: (TypeFilter) -> Unit) {
        page.addView(label("Show by type"))
        val options = RadioGroup(activityContext).apply {
            orientation = if (stacked) RadioGroup.VERTICAL else RadioGroup.HORIZONTAL
        }
        val choices = TypeFilter.entries.associateBy { View.generateViewId() }
        choices.forEach { (choiceId, filter) ->
            options.addView(RadioButton(activityContext).apply {
                id = choiceId
                text = filter.title
                setTextColor(Color.WHITE)
                minHeight = dp(48)
            }, if (stacked) RadioGroup.LayoutParams(-1, -2) else RadioGroup.LayoutParams(0, -2, 1f))
            if (filter == initial) options.check(choiceId)
        }
        options.setOnCheckedChangeListener { _, id -> choices[id]?.let(changed) }
        page.addView(options)
    }

    private fun adjustBatchCrop(active: BatchReview, item: BatchItem?) {
        if (batch !== active || isBusy || !foreground()) return
        val frame = active.frame ?: return
        val original = item?.crop ?: active.focus?.let { (x, y) -> VisionInspectCrop.around(x, y) }
            ?: VisionInspectCrop.around(0.5f, 0.5f)
        var draft = original
        val page = page(if (item == null) "Draw manual crop" else "Adjust crop") { showBatchReview(active) }
        val editorGeneration = generation
        fun canEdit() = generation == editorGeneration && batch === active && foreground() && !isBusy
        if (item == null && active.forceManual) {
            page.addView(label("No detection is selected. The starting box marks the area you checked."))
        }
        page.addView(label("Drag across the image to draw a box, or use the position and size controls."))
        val image = CropImage(activityContext, frame, draft)
        batchEditor = image
        image.showCrop(draft, adjusting = true)
        page.addView(image, LinearLayout.LayoutParams(-1, dp(220)))
        val x = slider(page, "Crop horizontal center", 100, (draft.centerX * 100).roundToInt())
        val y = slider(page, "Crop vertical center", 100, (draft.centerY * 100).roundToInt())
        val size = slider(page, "Crop size", 200, 100)
        var sizeBase = original
        fun update(crop: VisionInspectCrop, resetSize: Boolean = false) {
            if (!canEdit()) return
            draft = crop.forReview()
            image.showCrop(draft, adjusting = true)
            x.progress = (draft.centerX * 100).roundToInt()
            y.progress = (draft.centerY * 100).roundToInt()
            if (resetSize) {
                sizeBase = draft
                size.progress = 100
            }
        }
        observeSlider(x) { update(draft.withCenter(it / 100f, draft.centerY)) }
        observeSlider(y) { update(draft.withCenter(draft.centerX, it / 100f)) }
        observeSlider(size) {
            val scale = if (it <= 100) 0.25f + 0.0075f * it else 1f + 0.02f * (it - 100)
            update(sizeBase.withScale(scale).withCenter(draft.centerX, draft.centerY))
        }
        image.onDrawCrop = { update(it, resetSize = true) }
        val result = status(page, "")
        button(page, "Done") {
            if (!canEdit()) return@button
            if (item != null && draft == original) {
                showBatchReview(active)
                return@button
            }
            val cropped = CropImage.copyCrop(frame, draft)
            if (cropped == null) {
                result.text = "Draw a smaller area inside this frame."
                return@button
            }
            val overlaps = CropImage.overlapsPerson(frame, draft, active.people)
            if (item == null) {
                active.items.add(BatchItem(MANUAL_CROP, null, overlaps, draft, cropped, selected = false))
            } else {
                item.crop = draft
                item.bitmap = cropped
                // Class describes only detector-confirmed pixels. Retain any prior person warning.
                item.overlapsPerson = item.overlapsPerson || item.person || overlaps
                item.detectedLabel = null
                if (item.label != MANUAL_CROP) item.label = ADJUSTED_CROP
                item.selected = false // A changed crop requires a fresh selection.
            }
            active.filter = TypeFilter.ALL
            showBatchReview(active)
        }
        button(page, "Cancel", pageAction(::back))
    }

    private fun observeSlider(bar: SeekBar, changed: (Int) -> Unit) {
        bar.setOnSeekBarChangeListener(object : SeekBar.OnSeekBarChangeListener {
            override fun onProgressChanged(view: SeekBar, value: Int, fromUser: Boolean) { if (fromUser) changed(value) }
            override fun onStartTrackingTouch(view: SeekBar) = Unit
            override fun onStopTrackingTouch(view: SeekBar) = Unit
        })
    }

    private fun saveBatch(selected: List<SelectedCrop>, result: TextView, setBusy: (Boolean) -> Unit) {
        if (!foreground() || isBusy || selected.isEmpty()) return
        if (captureWriteNotice.needsReadback) {
            openSavedCaptures()
            return
        }
        setBusy(true)
        runWrite(result, "Saving selected crops…", notice = captureWriteNotice, task = { lease ->
            // The worker holds only the selected immutable bitmaps, not the frame or the form.
            val drafts = selected.map { crop ->
                check(lease.isActive())
                VisionCaptureDraft(crop.label, encodeJpeg(crop.bitmap), kind = crop.kind,
                    detectedLabel = crop.detectedLabel, capturedAtMillis = crop.capturedAtMillis,
                    overlapsPerson = crop.overlapsPerson)
            }
            val saved = captureStore.save(drafts, lease)
            val readback = captureStore.gallery()
            val byId = readback.entries.associateBy { it.id }
            check(saved.size == drafts.size && saved.all { byId[it.id] == it })
            check(saved.zip(drafts).all { (entry, draft) ->
                entry.label == draft.label && entry.kind == draft.kind && entry.detectedLabel == draft.detectedLabel &&
                    entry.capturedAtMillis == draft.capturedAtMillis && entry.overlapsPerson == draft.overlapsPerson
            })
            check(readback.pendingToken != null)
            saved.size to readback
        }) { outcome ->
            val saved = outcome.getOrNull()
            val error = outcome.exceptionOrNull()
            if (saved != null) showBatchResult(saved.first, saved.second)
            else if (error is VisionCapturePendingReadbackException) openSavedCaptures()
            else {
                result.text = captureWriteError(error, "Could not save the selected crops.")
                setBusy(false)
            }
        }
    }

    private fun showBatchResult(count: Int, readback: VisionCaptureGallery) {
        val message = if (count == 1) "Saved 1 capture on this device." else "Saved $count captures on this device."
        showCaptureGallery(message, verified = readback, savedBatch = true)
    }

    private fun addBatchScanAgain(page: LinearLayout): Button {
        hideScanUntilReady = true
        val scan = button(page, "Scan again", pageAction(::scanAgain))
        scanAgainButton = scan
        setScanAgainReady(scanAgainReady)
        return scan
    }

    // Compatibility for older camera callers. There is only one user-facing Library.
    fun openSavedCaptures() = openLibrary()

    fun openLibrary() = showCaptureGallery()

    private fun showCaptureGallery(
        message: String? = null,
        verified: VisionCaptureGallery? = null,
        savedBatch: Boolean = false,
    ) {
        if (!foreground() || isBusy) return
        clearBatch()
        clearRecognition()
        val page = page("Library")
        page.isFocusableInTouchMode = true
        page.requestFocus()
        page.addView(label("Saved crops and recognition references stay on this device."))
        if (message != null) status(page, message)
        if (savedBatch) {
            addBatchScanAgain(page)
            button(page, "Return to camera", pageAction(::back))
        }
        val loading = status(page, "Loading Library…")
        val content = LinearLayout(activityContext).apply { orientation = LinearLayout.VERTICAL }
        page.addView(content)
        if (!savedBatch) button(page, "Close", ::back)
        val warnReferences = writeNotice.needsReadback
        run(task = {
            val captures = if (verified != null) Result.success(verified) else runCatching { captureStore.gallery() }
            val references = runCatching { library.entries() }
            captures to references
        }) { outcome ->
            page.removeView(loading)
            val (captureResult, referenceResult) = outcome.getOrElse { error ->
                Result.failure<VisionCaptureGallery>(error) to Result.failure<List<VisionObjectEntry>>(error)
            }
            val readback = captureResult.getOrNull()
            val entries = referenceResult.getOrNull()
            val pendingCaptures = readback != null && (readback.pendingToken != null || captureWriteNotice.needsReadback)
            val pendingReferences = entries != null && warnReferences
            val checkSnapshot = pendingCaptures || pendingReferences
            val warning = if (warnReferences) {
                status(content, "A recognition reference change may have finished. Check the saved references before dismissing this notice.")
            } else null
            val captureHeading = status(content, "Saved crops").apply { isAccessibilityHeading = true }
            val captures = LinearLayout(activityContext).apply { orientation = LinearLayout.VERTICAL }
            content.addView(captures)
            val captureNotice = LinearLayout(activityContext).apply { orientation = LinearLayout.VERTICAL }
            content.addView(captureNotice)
            val referencesHeading = status(content, "Recognition references (My Objects)").apply { isAccessibilityHeading = true }
            val rows = LinearLayout(activityContext).apply { orientation = LinearLayout.VERTICAL }
            content.addView(rows)
            val referenceNotice = LinearLayout(activityContext).apply { orientation = LinearLayout.VERTICAL }
            content.addView(referenceNotice)
            var filter = TypeFilter.ALL
            var query = ""
            var showReferences = readback?.entries.isNullOrEmpty() || checkSnapshot
            var referenceToggle: Button? = null
            val controls = LinearLayout(activityContext).apply { orientation = LinearLayout.VERTICAL }
            content.addView(controls, 0)
            val referenceButtons = entries.orEmpty().map { entry ->
                val views = if (entry.referenceCount == 1) "view" else "views"
                val item = LinearLayout(activityContext).apply { orientation = LinearLayout.VERTICAL }
                rows.addView(item)
                button(item, "${entry.name} · ${entry.referenceCount} $views") { edit(entry) }
                if (entry.notes.isNotBlank()) item.addView(label(entry.notes))
                entry to item
            }
            val captureButtons = readback?.entries.orEmpty().map { entry ->
                entry to button(captures, "${entry.label} · ${captureKind(entry.kind)}") { showSavedCapture(entry) }
            }
            val emptyCaptures = status(captures, "")
            val emptyReferences = status(rows, "")
            fun render() {
                val needle = query.trim()
                var shown = 0
                captureButtons.forEach { (entry, view) ->
                    val typeMatches = when (filter) {
                        TypeFilter.ALL -> true
                        TypeFilter.OBJECTS -> entry.kind == VisionCaptureKind.OBJECT
                        TypeFilter.PEOPLE -> entry.kind == VisionCaptureKind.PERSON
                    }
                    val visible = typeMatches && entry.label.contains(needle, ignoreCase = true)
                    view.visibility = if (visible) View.VISIBLE else View.GONE
                    if (visible) shown++
                }
                emptyCaptures.text = when {
                    readback == null -> "Could not load saved crops. Existing data was not changed."
                    readback.entries.isEmpty() -> "No saved crops yet."
                    shown == 0 -> "No saved crops match."
                    else -> ""
                }
                emptyCaptures.visibility = if (emptyCaptures.text.isEmpty()) View.GONE else View.VISIBLE
                captureHeading.text = if (readback == null) "Saved crops" else "Saved crops ($shown)"
                val listVisible = filter != TypeFilter.PEOPLE || entries == null
                referencesHeading.visibility = if (listVisible) View.VISIBLE else View.GONE
                referenceNotice.visibility = referencesHeading.visibility
                referenceToggle?.visibility = if (listVisible && needle.isEmpty()) View.VISIBLE else View.GONE
                rows.visibility = if (listVisible && (showReferences || needle.isNotEmpty() || entries == null)) View.VISIBLE else View.GONE
                var visibleReferences = 0
                referenceButtons.forEach { (entry, row) ->
                    val visible = entry.name.contains(needle, ignoreCase = true)
                    row.visibility = if (visible) View.VISIBLE else View.GONE
                    if (visible) visibleReferences++
                }
                emptyReferences.text = when {
                    entries == null -> storeMessage(referenceResult.exceptionOrNull(), "Could not load recognition references.")
                    entries.isEmpty() -> "No objects are saved for recognition."
                    visibleReferences == 0 -> "No recognition references match."
                    else -> ""
                }
                emptyReferences.visibility = if (emptyReferences.text.isEmpty()) View.GONE else View.VISIBLE
            }
            if (!checkSnapshot) {
                typeFilter(controls, TypeFilter.ALL) { filter = it; render() }
                field(controls, "Search by label", "", 80).apply {
                    setSingleLine(true)
                    addTextChangedListener(onTextChanged { query = it; render() })
                }
            } else status(controls, "Filters are paused while you review an unacknowledged change.")
            if (entries != null && !pendingReferences && entries.isNotEmpty()) {
                val toggle = button(content, if (showReferences) "Hide recognition references" else "Show recognition references (${entries.size})")
                referenceToggle = toggle
                content.removeView(toggle)
                content.addView(toggle, content.indexOfChild(rows))
                toggle.setOnClickListener {
                    if (!foreground() || isBusy) return@setOnClickListener
                    showReferences = !showReferences
                    toggle.text = if (showReferences) "Hide recognition references" else "Show recognition references (${entries.size})"
                    render()
                }
            }
            if (readback == null || entries == null) button(content, "Retry Library", ::openLibrary)
            val error = referenceResult.exceptionOrNull() as? VisionObjectStoreException
            val failure = error?.kind
            val confirmation = error?.resetConfirmation
            if (confirmation != null &&
                (failure == VisionObjectFailure.CORRUPT || failure == VisionObjectFailure.UNRECOGNIZED_SCHEMA)) {
                button(rows, "Reset My Objects") { confirmReset(confirmation) }
            }
            render()
            if (readback != null && pendingCaptures) {
                val notice = if (verified != null) "Review the saved crops before making another capture change."
                    else "A previous capture change may have finished. Review the saved crops before acknowledging."
                addCaptureAcknowledgement(captureNotice, readback.pendingToken, notice)
            }
            // Only the successful independent reference snapshot can clear the reference notice.
            if (entries != null && warning != null) {
                val acknowledge = button(referenceNotice, "Dismiss reference change notice")
                acknowledge.setOnClickListener {
                    if (foreground() && !isBusy) {
                        writeNotice.acknowledgeReadback()
                        openLibrary()
                    }
                }
            }
        }
    }

    private fun addCaptureAcknowledgement(page: LinearLayout, token: String?, message: String) {
        val notice = status(page, message)
        val acknowledge = button(page, "Acknowledge change")
        acknowledge.setOnClickListener {
            if (!foreground() || isBusy) return@setOnClickListener
            acknowledge.isEnabled = false
            run(task = { token == null || captureStore.acknowledgeReadback(token) }) { outcome ->
                if (outcome.getOrNull() == true) {
                    captureWriteNotice.acknowledgeReadback()
                    showCaptureGallery("Capture change acknowledged.")
                } else if (outcome.isSuccess) {
                    showCaptureGallery("Saved captures changed. Review the current list before trying again.")
                } else {
                    notice.text = "Could not acknowledge the change. Try again or reopen Library."
                    acknowledge.isEnabled = true
                }
            }
        }
    }

    private fun showSavedCapture(entry: VisionCaptureEntry) {
        if (!foreground() || isBusy) return
        val page = page("Saved crop", ::backToCaptures)
        page.isFocusableInTouchMode = true
        page.requestFocus()
        page.addView(label(captureKind(entry.kind)))
        if (entry.overlapsPerson) page.addView(label("May include a detected person"))
        entry.detectedLabel?.let { page.addView(label("Detected as $it")) }
        entry.capturedAtMillis?.let {
            page.addView(label(java.text.DateFormat.getDateTimeInstance().format(java.util.Date(it))))
        }
        val result = status(page, "Loading crop…")
        val preview = ImageView(activityContext).apply {
            contentDescription = "Saved crop: ${entry.label}"
            scaleType = ImageView.ScaleType.FIT_CENTER
            visibility = View.GONE
        }
        page.addView(preview, LinearLayout.LayoutParams(-1, dp(240)))
        val caption = field(page, "Label", entry.label, MAX_CAPTURE_LABEL).apply { setSingleLine(true) }
        val notes = field(page, "Notes (optional)", entry.notes, MAX_CAPTURE_NOTES, multiline = true)
        val tags = field(page, "Tags (comma-separated)", entry.tags.joinToString(", "), MAX_TAG_INPUT).apply { setSingleLine(true) }
        val change = status(page, "")
        button(page, "Save changes") {
            val newLabel = caption.text.toString().trim()
            val newNotes = notes.text.toString()
            val newTags = tags.text.toString().split(',').map(String::trim).filter(String::isNotEmpty)
            when {
                newLabel.isEmpty() || newLabel.any(Char::isISOControl) -> caption.error = "Enter a label on one line."
                newNotes.encodeToByteArray().size > MAX_CAPTURE_NOTES ||
                    newNotes.any { it.isISOControl() && it != '\n' && it != '\t' } -> notes.error = "Shorten the notes or remove special control characters."
                newTags.size > MAX_CAPTURE_TAGS || newTags.any { tag ->
                    tag.encodeToByteArray().size > MAX_CAPTURE_TAG_BYTES || tag.any { it.isISOControl() || it == '\u2028' || it == '\u2029' }
                } -> tags.error = "Use up to $MAX_CAPTURE_TAGS short tags, separated by commas."
                newTags.distinctBy(String::lowercase).size != newTags.size -> tags.error = "Remove duplicate tags."
                else -> saveCaptureMetadata(entry, newLabel, newNotes, newTags, change)
            }
        }
        if (canUseForRecognition(entry)) button(page, "Use for recognition") { openRecognition(entry, change) }
        button(page, "Delete capture") { if (!isBusy) confirmCaptureDelete(entry) }
        button(page, "Back to Library", ::back)
        run(task = { valid ->
            if (valid()) captureStore.crop(entry.id)?.let(::decodeCropJpeg) else null
        }, discard = { it?.recycle() }) { outcome ->
            val crop = outcome.getOrNull()
            if (crop == null) result.text = "Could not load this capture."
            else {
                result.visibility = View.GONE
                preview.setImageBitmap(crop)
                thumbnails.add(preview)
                preview.visibility = View.VISIBLE
            }
        }
    }

    private fun captureKind(kind: VisionCaptureKind): String = when (kind) {
        VisionCaptureKind.OBJECT -> "Object"
        VisionCaptureKind.PERSON -> "Person"
        VisionCaptureKind.UNKNOWN -> "Unclassified"
    }

    private fun canUseForRecognition(entry: VisionCaptureEntry): Boolean =
        entry.kind == VisionCaptureKind.OBJECT && !entry.overlapsPerson &&
            !entry.detectedLabel.isNullOrBlank() && !entry.detectedLabel.equals("Person", ignoreCase = true)

    private fun openRecognition(entry: VisionCaptureEntry, status: TextView) {
        if (isBusy || !foreground() || !canUseForRecognition(entry) || showReadbackBeforeSaving()) return
        status.text = "Opening the saved crop…"
        run(task = { valid ->
            val current = captureStore.gallery().entries.singleOrNull { it.id == entry.id }
            if (current != entry || !canUseForRecognition(current) || !valid()) return@run null
            val jpeg = captureStore.crop(entry.id) ?: return@run null
            if (!valid() || captureStore.gallery().entries.singleOrNull { it.id == entry.id } != current) return@run null
            Triple(current, jpeg, decodeCropJpeg(jpeg))
        }, discard = { it?.third?.recycle() }) { outcome ->
            val loaded = outcome.getOrNull()
            if (loaded == null) {
                status.text = "Could not use this crop for recognition. Reopen Library to check the saved crop."
            } else {
                val (current, jpeg, bitmap) = loaded
                val image = CropImage(activityContext, bitmap, FULL_CROP, sourceIsSavedCrop = true)
                val active = Review(image, current, jpeg).apply {
                    name = current.label
                    notes = current.notes
                    showNotes = notes.isNotBlank()
                }
                review = active
                checkCrop(active)
            }
        }
    }

    private fun saveCaptureMetadata(entry: VisionCaptureEntry, newLabel: String, newNotes: String,
        newTags: List<String>, status: TextView) {
        if (captureWriteNotice.needsReadback) {
            openLibrary()
            return
        }
        runWrite(status, "Saving crop details…", notice = captureWriteNotice, task = { lease ->
            val updated = captureStore.updateMetadata(entry.id, newLabel, newNotes, newTags, lease)
                ?: return@runWrite null
            val readback = captureStore.gallery()
            val actual = readback.entries.singleOrNull { it.id == entry.id }
            check(readback.pendingToken != null && actual != null && actual == updated &&
                actual.label == newLabel && actual.notes == newNotes && actual.tags == newTags &&
                actual.kind == entry.kind && actual.detectedLabel == entry.detectedLabel &&
                actual.capturedAtMillis == entry.capturedAtMillis && actual.overlapsPerson == entry.overlapsPerson)
            readback
        }) { outcome ->
            val verified = outcome.getOrNull()
            val error = outcome.exceptionOrNull()
            if (verified != null) showCaptureGallery("Crop details saved.", verified = verified)
            else if (error is VisionCapturePendingReadbackException) openLibrary()
            else status.text = captureWriteError(error, "Could not update this crop. Reopen Library to check its details.")
        }
    }

    private fun confirmCaptureDelete(entry: VisionCaptureEntry) {
        if (captureWriteNotice.needsReadback) {
            openSavedCaptures()
            return
        }
        val page = page("Delete saved capture?") { if (isBusy) dismiss() else showSavedCapture(entry) }
        page.addView(label("Permanently delete ${entry.label} from this device?"))
        val result = status(page, "")
        button(page, "Delete permanently") {
            if (captureWriteNotice.needsReadback) {
                openSavedCaptures()
                return@button
            }
            runWrite(result, "Deleting capture…", notice = captureWriteNotice, task = { lease ->
                if (!captureStore.deleteIfUnchanged(entry, lease)) return@runWrite null
                val readback = captureStore.gallery()
                check(readback.pendingToken != null && readback.entries.none { it.id == entry.id })
                readback
            }) { outcome ->
                val readback = outcome.getOrNull()
                val error = outcome.exceptionOrNull()
                if (readback != null) showCaptureGallery("Capture deleted.", verified = readback)
                else if (outcome.isSuccess) showCaptureGallery("This capture changed or is no longer available. Review the current Library.")
                else if (error is VisionCapturePendingReadbackException) openSavedCaptures()
                else result.text = captureWriteError(error, "Could not delete this capture.", deleting = true)
            }
        }
        button(page, "Cancel", ::back)
    }

    private fun backToCaptures() {
        if (isBusy) dismiss() else openSavedCaptures()
    }

    private fun captureWriteError(error: Throwable?, fallback: String, deleting: Boolean = false): String {
        // Android may expose ENOSPC as a cause or flatten it into a Java I/O error.
        if (deleting && generateSequence(error) { it.cause }.take(8).any {
                (it is ErrnoException && it.errno == OsConstants.ENOSPC) ||
                    (it is IOException && (it.message?.contains("ENOSPC", ignoreCase = true) == true ||
                        it.message?.contains("no space left on device", ignoreCase = true) == true ||
                        it.message?.contains("disk quota exceeded", ignoreCase = true) == true))
            }) return if (captureWriteNotice.needsReadback) {
            "Could not verify the deletion. Free some device storage and check Saved captures before trying again."
        } else "Could not delete this capture. Free some device storage and try again."
        if (captureWriteNotice.needsReadback) return "Could not verify the change. Check Saved captures before trying again."
        return when ((error as? VisionObjectStoreException)?.kind) {
            VisionObjectFailure.OBJECT_LIMIT, VisionObjectFailure.STORAGE_LIMIT ->
                "Saved captures is full. Delete a saved capture or select fewer crops and try again."
            else -> fallback
        }
    }

    private fun edit(entry: VisionObjectEntry) {
        if (isBusy) return
        val page = page("Edit object", ::backToLibrary)
        val name = field(page, "Object name", entry.name, 80)
        val notes = field(page, "Notes (optional)", entry.notes, 800, multiline = true)
        val result = status(page, "")
        val preview = LinearLayout(activityContext).apply { orientation = LinearLayout.VERTICAL }
        page.addView(preview)
        button(page, "Save changes") {
            val newName = name.text.toString().trim()
            val newNotes = notes.text.toString()
            if (newName.isEmpty()) name.error = "Enter an object name."
            else runWrite(result, "Saving changes…", task = { lease ->
                val updated = library.edit(entry.id, newName, newNotes, lease = lease)
                val actual = library.entries().singleOrNull { it.id == entry.id }
                check(actual != null && actual == updated && actual.name == newName && actual.notes == newNotes)
                actual
            }) { outcome ->
                if (outcome.isSuccess) showCaptureGallery("Reference details saved.")
                else result.text = storeMessage(outcome.exceptionOrNull(), "Could not update this object.")
            }
        }
        button(page, "Delete object") { if (!isBusy) confirmDelete(entry) }
        button(page, "Back to Library", ::back)
        result.text = "Loading reference crops…"
        run(task = { valid ->
            val images = mutableListOf<Bitmap>()
            try {
                if (valid()) for (jpeg in library.crops(entry.id).take(MAX_SAVED_VIEWS)) {
                    if (!valid()) break
                    images.add(decodeCropJpeg(jpeg))
                }
                images
            } catch (error: Exception) {
                images.forEach(Bitmap::recycle)
                throw error
            }
        }, discard = { images -> images.forEach(Bitmap::recycle) }) { outcome ->
            val images = outcome.getOrNull()
            result.text = when {
                images == null -> storeMessage(outcome.exceptionOrNull(), "Could not load reference crops.")
                images.isEmpty() -> "No reference crops are available."
                else -> "Saved reference crops"
            }
            images?.forEachIndexed { index, bitmap ->
                preview.addView(ImageView(activityContext).apply {
                    contentDescription = "Reference crop ${index + 1} for ${entry.name}"
                    scaleType = ImageView.ScaleType.FIT_CENTER
                    setImageBitmap(bitmap)
                    thumbnails.add(this)
                }, LinearLayout.LayoutParams(-1, dp(120)))
            }
        }
    }

    private fun confirmDelete(entry: VisionObjectEntry) {
        val page = page("Delete saved object?") { if (isBusy) dismiss() else edit(entry) }
        page.addView(label("Delete ${entry.name} and all its reference crops and notes from this device?"))
        val result = status(page, "")
        button(page, "Delete permanently") {
            runWrite(result, "Deleting object…", task = { lease ->
                if (!library.deleteIfUnchanged(entry, lease = lease)) return@runWrite false
                check(library.entries().none { it.id == entry.id })
                true
            }) { outcome ->
                if (outcome.getOrNull() == true) showCaptureGallery("Recognition reference deleted.")
                else if (outcome.isSuccess) showCaptureGallery("This recognition reference changed or is no longer available. Review the current Library.")
                else result.text = storeMessage(outcome.exceptionOrNull(), "Could not delete this object.")
            }
        }
        button(page, "Cancel", ::back)
    }

    private fun confirmReset(confirmation: VisionObjectLibrary.ResetConfirmation) {
        if (isBusy) return
        val page = page("Reset My Objects?", ::backToLibrary)
        page.addView(label("Resetting My Objects will permanently erase all saved local crops used for recognition, as well as their object names and notes. Other saved crops are kept. This cannot be undone."))
        val result = status(page, "")
        button(page, "Keep saved data", ::back)
        button(page, "Reset permanently") {
            runWrite(result, "Resetting My Objects…", resetConfirmation = confirmation, task = { lease ->
                library.reset(lease = lease, confirmation = confirmation)
                check(library.entries().isEmpty())
            }) { outcome ->
                if (outcome.isSuccess) openLibrary()
                else result.text = storeMessage(outcome.exceptionOrNull(),
                    "Could not reset My Objects. Keep saved data and reopen My Objects before trying again.")
            }
        }
    }

    private fun storeMessage(error: Throwable?, fallback: String): String = when ((error as? VisionObjectStoreException)?.kind) {
        VisionObjectFailure.VIEW_LIMIT -> "This object already has the maximum number of views. Choose a different object or save a new one."
        VisionObjectFailure.OBJECT_LIMIT -> "My Objects has reached its object limit. Add a view to an existing object or delete an object first."
        VisionObjectFailure.STORAGE_LIMIT -> "My Objects has reached its storage limit. Delete a saved object to free space before saving another reference."
        VisionObjectFailure.CORRUPT -> "My Objects is damaged. Open My Objects to see whether Reset My Objects is available."
        VisionObjectFailure.UNRECOGNIZED_SCHEMA -> "My Objects has an unrecognized file format. Your saved data was kept. You can try a compatible app version."
        VisionObjectFailure.INCOMPATIBLE -> "This app version cannot read My Objects. Your saved data was kept; use a compatible app version."
        VisionObjectFailure.CANCELLED -> "The change was cancelled before it was committed. Try again."
        else -> fallback
    }

    private fun backToLibrary() {
        if (isBusy) dismiss() else openLibrary()
    }

    private fun retirePageWrite() {
        val write = pageWrite ?: return
        pageWrite = null
        if (write.notice === captureWriteNotice) captureWriteNotice.retire(write.lease)
        else writeNotice.retire(write.lease)
    }

    private fun <T> runWrite(
        status: TextView,
        pending: String,
        notice: VisionInspectWriteNotice = writeNotice,
        resetConfirmation: VisionObjectLibrary.ResetConfirmation? = null,
        task: (VisionObjectWriteLease) -> T,
        done: (Result<T>) -> Unit,
    ) {
        if (isBusy || !foreground() || !isOpen) return
        // An unreadable list cannot be acknowledged. Only the reset bound to that exact
        // confirmed snapshot may proceed; it does not acknowledge the previous notice.
        if (notice === writeNotice && resetConfirmation == null && showReadbackBeforeSaving()) return
        val lease = VisionObjectWriteLease()
        pageWrite = PageWrite(lease, status, notice)
        status.text = pending
        run(task = { task(lease) }) { result ->
            pageWrite = null
            // A commit can succeed even when its independent readback fails.
            if (result.isFailure) notice.retire(lease)
            done(result)
        }
    }

    private fun <T> run(task: (() -> Boolean) -> T, discard: (T) -> Unit = {}, done: (Result<T>) -> Unit) {
        if (isBusy || !foreground() || !isOpen) return
        isBusy = true
        controlsChanged()
        val pageGeneration = generation
        worker.execute {
            val result = runCatching { task { generation == pageGeneration } }
            main.post {
                isBusy = false
                if (generation == pageGeneration && foreground() && isOpen) done(result)
                else result.onSuccess(discard)
                controlsChanged()
            }
        }
    }

    // Detached controls must not invoke actions against a replacement page's state.
    private fun pageAction(action: () -> Unit): () -> Unit {
        val pageGeneration = generation
        return { if (generation == pageGeneration && isOpen && foreground()) action() }
    }

    private fun page(title: String, onBack: () -> Unit = ::dismiss): LinearLayout = layoutPage(title, onBack)

    private fun layoutPage(title: String, onBack: () -> Unit = ::dismiss, footer: LinearLayout? = null): LinearLayout {
        retirePageWrite()
        generation++
        removePanel()
        backAction = onBack
        val body = LinearLayout(activityContext).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(16), dp(12), dp(16), dp(16))
        }
        val heading = label(title).apply { textSize = 22f; isAccessibilityHeading = true }
        body.addView(heading)
        val scroll = ScrollView(activityContext).apply {
            accessibilityPaneTitle = title
            isSaveFromParentEnabled = false
            importantForAutofill = View.IMPORTANT_FOR_AUTOFILL_NO_EXCLUDE_DESCENDANTS
            setBackgroundColor(Color.rgb(19, 23, 31))
            isFillViewport = true
            isClickable = true
            addView(body, FrameLayout.LayoutParams(-1, -2))
        }
        val surface = if (footer == null) scroll else LinearLayout(activityContext).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(Color.rgb(19, 23, 31))
            addView(scroll, LinearLayout.LayoutParams(-1, 0, 1f))
            addView(footer, LinearLayout.LayoutParams(-1, -2))
        }
        if (Build.VERSION.SDK_INT >= 30) {
            surface.setOnApplyWindowInsetsListener { view, insets ->
                val keyboard = insets.getInsets(WindowInsets.Type.ime()).bottom
                val bars = insets.getInsets(WindowInsets.Type.systemBars() or WindowInsets.Type.displayCutout()).bottom
                view.setPadding(0, 0, 0, (keyboard - bars).coerceAtLeast(0))
                insets
            }
        }
        cameraLayer.importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS
        host.addView(surface, FrameLayout.LayoutParams(-1, -1))
        panel = surface
        controlsChanged()
        surface.requestApplyInsets()
        return body
    }

    private fun removePanel() {
        scanAgainButton = null
        hideScanUntilReady = false
        batchEditor?.release()
        batchEditor = null
        thumbnails.forEach { it.setImageDrawable(null) }
        thumbnails.clear()
        reviewChoices.forEach { it.setCompoundDrawablesRelative(null, null, null, null) }
        reviewChoices.clear()
        panel?.let {
            val input = it.findFocus()
            if (input is EditText) {
                activityContext.getSystemService(InputMethodManager::class.java)?.hideSoftInputFromWindow(input.windowToken, 0)
                input.clearFocus()
            }
            host.removeView(it)
        }
        panel = null
    }

    private fun onTextChanged(change: (String) -> Unit) = object : android.text.TextWatcher {
        override fun beforeTextChanged(s: CharSequence?, start: Int, count: Int, after: Int) = Unit
        override fun onTextChanged(s: CharSequence?, start: Int, before: Int, count: Int) { change(s.toString()) }
        override fun afterTextChanged(s: android.text.Editable?) = Unit
    }

    private fun label(value: String) = TextView(activityContext).apply {
        text = value
        setTextColor(Color.WHITE)
        textSize = 16f
        setPadding(0, dp(4), 0, dp(4))
    }
    private fun status(page: LinearLayout, value: String) = label(value).apply {
        accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_POLITE
        page.addView(this)
    }
    private fun button(page: LinearLayout, value: String, action: (() -> Unit)? = null) = Button(activityContext).apply {
        text = value
        minHeight = dp(48)
        if (action != null) setOnClickListener { if (foreground()) action() }
        page.addView(this)
    }

    private fun checkBox(page: LinearLayout, value: String) = CheckBox(activityContext).apply {
        text = value
        setTextColor(Color.WHITE)
        minHeight = dp(48)
        page.addView(this, LinearLayout.LayoutParams(-1, -2))
    }
    private fun field(page: LinearLayout, title: String, value: String, maximum: Int, multiline: Boolean = false) =
        EditText(activityContext).apply {
            id = View.generateViewId()
            hint = title
            inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_CAP_SENTENCES or
                if (multiline) InputType.TYPE_TEXT_FLAG_MULTI_LINE else 0
            imeOptions = EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING
            setTextColor(Color.WHITE)
            setHintTextColor(Color.LTGRAY)
            filters = arrayOf(InputFilter.LengthFilter(maximum))
            setText(value)
            val inputId = id
            page.addView(label(title).apply { labelFor = inputId })
            page.addView(this)
        }
    private fun slider(page: LinearLayout, title: String, maximum: Int, value: Int) = SeekBar(activityContext).apply {
        contentDescription = title
        max = maximum
        progress = value
        minimumHeight = dp(48)
        page.addView(label(title))
        page.addView(this)
    }
    private fun dp(value: Int) = (value * activityContext.resources.displayMetrics.density).roundToInt()

    private class CropImage(context: Context, private var frame: Bitmap?, private var crop: VisionInspectCrop,
        private val sourceIsSavedCrop: Boolean = false) : View(context) {
        private val area = RectF()
        private val source = Rect()
        private var adjusting = false
        var onDrawCrop: ((VisionInspectCrop) -> Unit)? = null
        private var dragStart: Pair<Float, Float>? = null
        private val outline = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.rgb(92, 255, 177)
            style = Paint.Style.STROKE
            strokeWidth = 3f * resources.displayMetrics.density
        }
        private val imagePaint = Paint(Paint.FILTER_BITMAP_FLAG)
        init { importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO }

        fun showCrop(value: VisionInspectCrop, adjusting: Boolean) {
            crop = value
            this.adjusting = adjusting
            invalidate()
        }
        fun release() { frame = null; onDrawCrop = null; dragStart = null; invalidate() }

        override fun onTouchEvent(event: MotionEvent): Boolean {
            val draw = onDrawCrop ?: return super.onTouchEvent(event)
            if (!adjusting || area.isEmpty) return false
            val x = ((event.x - area.left) / area.width()).coerceIn(0f, 1f)
            val y = ((event.y - area.top) / area.height()).coerceIn(0f, 1f)
            when (event.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    if (!area.contains(event.x, event.y)) return false
                    dragStart = x to y
                    parent?.requestDisallowInterceptTouchEvent(true)
                }
                MotionEvent.ACTION_MOVE, MotionEvent.ACTION_UP -> {
                    val (startX, startY) = dragStart ?: return false
                    val box = VisionInspectCrop.clipped(minOf(startX, x), minOf(startY, y), maxOf(startX, x), maxOf(startY, y))
                    if (box != null && box.width >= 0.02f && box.height >= 0.02f) draw(box)
                    if (event.actionMasked == MotionEvent.ACTION_UP) {
                        dragStart = null
                        parent?.requestDisallowInterceptTouchEvent(false)
                        performClick()
                    }
                }
                MotionEvent.ACTION_CANCEL -> {
                    dragStart = null
                    parent?.requestDisallowInterceptTouchEvent(false)
                }
            }
            return true
        }

        override fun performClick(): Boolean = super.performClick()

        override fun onDraw(canvas: Canvas) {
            val bitmap = frame ?: return
            if (adjusting || (sourceIsSavedCrop && crop == FULL_CROP)) source.set(0, 0, bitmap.width, bitmap.height)
            else if (!cropBounds(bitmap, crop, source)) return
            val scale = minOf(width.toFloat() / source.width(), height.toFloat() / source.height())
            val w = source.width() * scale
            val h = source.height() * scale
            val x = (width - w) / 2f
            val y = (height - h) / 2f
            area.set(x, y, x + w, y + h)
            canvas.drawBitmap(bitmap, source, area, imagePaint)
            if (adjusting) {
                canvas.drawRect(x + crop.left * w, y + crop.top * h, x + crop.right * w, y + crop.bottom * h, outline)
            }
        }

        fun copyCrop(crop: VisionInspectCrop): Bitmap? {
            val bitmap = frame ?: return null
            if (sourceIsSavedCrop && crop == FULL_CROP) return bitmap.copy(Bitmap.Config.ARGB_8888, false)
            return copyCrop(bitmap, crop, imagePaint)
        }

        companion object {
            private fun cropBounds(bitmap: Bitmap, crop: VisionInspectCrop, bounds: Rect): Boolean {
                val left = floor(crop.left * bitmap.width).toInt().coerceIn(0, bitmap.width - 1)
                val top = floor(crop.top * bitmap.height).toInt().coerceIn(0, bitmap.height - 1)
                val right = ceil(crop.right * bitmap.width).toInt().coerceIn(left + 1, bitmap.width)
                val bottom = ceil(crop.bottom * bitmap.height).toInt().coerceIn(top + 1, bitmap.height)
                bounds.set(left, top, right, bottom)
                return bounds.width() != bitmap.width || bounds.height() != bitmap.height
            }

            fun overlapsPerson(bitmap: Bitmap, crop: VisionInspectCrop, people: List<VisionInspectCrop>): Boolean {
                val bounds = Rect()
                // Compare the same rounded source pixels shown in review and sent to JPEG.
                if (!cropBounds(bitmap, crop, bounds)) return false
                return people.any {
                    bounds.left < it.right * bitmap.width && bounds.right > it.left * bitmap.width &&
                        bounds.top < it.bottom * bitmap.height && bounds.bottom > it.top * bitmap.height
                }
            }

            fun copyCrop(bitmap: Bitmap, crop: VisionInspectCrop, paint: Paint = Paint(Paint.FILTER_BITMAP_FLAG)): Bitmap? {
                val bounds = Rect()
                if (!cropBounds(bitmap, crop, bounds)) return null
                val w = bounds.width()
                val h = bounds.height()
                val scale = (MAX_SAVED_CROP_EDGE.toFloat() / maxOf(w, h)).coerceAtMost(1f)
                val width = (w * scale).roundToInt().coerceIn(1, MAX_SAVED_CROP_EDGE)
                val height = (h * scale).roundToInt().coerceIn(1, MAX_SAVED_CROP_EDGE)
                return Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888).also {
                    Canvas(it).drawBitmap(bitmap, bounds, Rect(0, 0, width, height), paint)
                }
            }
        }
    }

    private fun encodeJpeg(bitmap: Bitmap): ByteArray {
        return ByteArrayOutputStream().use { output ->
            check(bitmap.compress(Bitmap.CompressFormat.JPEG, 80, output))
            check(output.size() in 1..MAX_SAVED_CROP_BYTES)
            output.toByteArray()
        }
    }

    private fun decodeCropJpeg(jpeg: ByteArray): Bitmap {
        check(jpeg.size in 1..MAX_SAVED_CROP_BYTES)
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeByteArray(jpeg, 0, jpeg.size, bounds)
        check(bounds.outMimeType == "image/jpeg" && bounds.outWidth in 1..MAX_SAVED_CROP_EDGE &&
            bounds.outHeight in 1..MAX_SAVED_CROP_EDGE)
        return checkNotNull(BitmapFactory.decodeByteArray(jpeg, 0, jpeg.size))
    }

    private companion object {
        val FULL_CROP = VisionInspectCrop(0f, 0f, 1f, 1f)
        const val MAX_REVIEW_PIXELS = 8_000_000L
        const val MANUAL_CROP = "Manual crop"
        const val ADJUSTED_CROP = "Adjusted crop"
        const val MAX_SAVED_CROP_EDGE = 256
        const val MAX_SAVED_CROP_BYTES = 64 * 1024
        const val MAX_SAVED_VIEWS = 8
        const val MAX_CAPTURE_LABEL = 80
        const val MAX_CAPTURE_NOTES = 2048
        const val MAX_CAPTURE_TAGS = 12
        const val MAX_CAPTURE_TAG_BYTES = 64
        const val MAX_TAG_INPUT = 800
        const val CHECKING = "Checking the selected area on device…"
        const val PERSON_BLOCKED = "Person detected. People cannot be matched or saved as recognition references."
        const val OBJECT_UNCONFIRMED = "Could not confirm one matching object in this crop. Nothing was used for recognition."
    }
}