package com.hermesagent.hermes_android.vision

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Rect
import android.graphics.RectF
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.system.ErrnoException
import android.system.OsConstants
import android.text.InputFilter
import android.text.InputType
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
    private var scanAgainButton: Button? = null
    private var scanAgainReady = false
    private var hideScanUntilReady = false
    private val thumbnails = mutableListOf<ImageView>()
    var isBusy = false
        private set
    val isOpen get() = panel != null

    private class Review(
        val image: CropImage,
        var crop: VisionInspectCrop,
        val personRegions: List<VisionInspectCrop>,
        var detectedLabel: String?,
    ) {
        var reference: Reference? = null
        var message = CHECKING
        var name = ""
        var notes = ""
        var showNotes = false
        var retry = false
        var saved = false
    }

    private class Reference(val crop: VisionInspectCrop, val vector: FloatArray, val entries: List<VisionObjectEntry>)
    private class PageWrite(
        val lease: VisionObjectWriteLease,
        val status: TextView,
        val notice: VisionInspectWriteNotice,
    )

    private class BatchItem(val label: String, val person: Boolean, val overlapsPerson: Boolean, val bitmap: Bitmap)

    fun openReview(bitmap: Bitmap, crop: VisionInspectCrop, personRegions: List<VisionInspectCrop>, detectedLabel: String?) {
        if (!foreground() || isOpen || isBusy) {
            bitmap.recycle()
            return
        }
        val initial = crop.forReview()
        val active = Review(CropImage(activityContext, bitmap, initial), initial, personRegions, detectedLabel)
        review = active
        checkCrop(active)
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
        review?.apply { image.release(); reference = null }
        review = null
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

    private fun showCrop(page: LinearLayout, active: Review, adjusting: Boolean) {
        active.image.showCrop(active.crop, adjusting)
        (active.image.parent as? ViewGroup)?.removeView(active.image)
        page.addView(active.image, LinearLayout.LayoutParams(-1, dp(if (adjusting) 220 else 148)))
    }

    private fun showReview(active: Review, checking: Boolean = false) {
        val page = page(active.detectedLabel ?: "Selected object")
        // Show the frozen crop first; don't let the inline field take initial focus.
        page.isFocusableInTouchMode = true
        page.requestFocus()
        showCrop(page, active, adjusting = false)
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
        if (!active.saved) {
            val adjust = button(page, "Adjust crop") { keepDraft(); adjustCrop(active) }
            adjust.isEnabled = !checking
            form.add(adjust)
        }
        if (reference != null && reference.entries.isNotEmpty()) {
            form.add(button(page, "Add another view") { keepDraft(); chooseExistingObject(active, reference) })
        }
        if (active.retry) button(page, "Try again") { checkCrop(active) }
        button(page, "Close", ::back)
    }

    private fun adjustCrop(active: Review) {
        if (!foreground() || isBusy || review !== active) return
        active.reference = null
        val original = active.crop
        var draft = original
        val page = page("Adjust crop") {
            checkCrop(active)
        }
        page.addView(label("Adjust the box around one object."))
        showCrop(page, active, adjusting = true)
        val x = slider(page, "Crop horizontal center", 100, (active.crop.centerX * 100).roundToInt())
        val y = slider(page, "Crop vertical center", 100, (active.crop.centerY * 100).roundToInt())
        val size = slider(page, "Crop size", 200, 100)
        fun adjust(crop: VisionInspectCrop) {
            draft = crop.forReview()
            active.image.showCrop(draft, adjusting = true)
        }
        fun observe(bar: SeekBar, changed: (Int) -> Unit) {
            bar.setOnSeekBarChangeListener(object : SeekBar.OnSeekBarChangeListener {
                override fun onProgressChanged(view: SeekBar, value: Int, fromUser: Boolean) {
                    if (fromUser) changed(value)
                }
                override fun onStartTrackingTouch(view: SeekBar) = Unit
                override fun onStopTrackingTouch(view: SeekBar) = Unit
            })
        }
        observe(x) { adjust(draft.withCenter(it / 100f, draft.centerY)) }
        observe(y) { adjust(draft.withCenter(draft.centerX, it / 100f)) }
        fun scale(progress: Int) = if (progress <= 100) 0.25f + 0.0075f * progress else 1f + 0.02f * (progress - 100)
        observe(size) {
            adjust(original.withScale(scale(it)).withCenter(draft.centerX, draft.centerY))
        }
        button(page, "Done") {
            if (draft != original) active.detectedLabel = null
            active.crop = draft
            checkCrop(active)
        }
        button(page, "Cancel", ::back)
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
        if (active.detectedLabel == "Person" || active.personRegions.any { selected.left < it.right && selected.right > it.left &&
                selected.top < it.bottom && selected.bottom > it.top }) {
            active.message = PERSON_BLOCKED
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
                val containsPerson = VisionDetector(context).use { detector ->
                    detector.detect(bitmap).any { it.label == "Person" }
                }
                if (!valid() || containsPerson) return@run null
                val vector = VisionObjectEmbedder(context).use { embedder ->
                    if (!valid()) return@use null
                    embedder.embed(bitmap)
                } ?: return@run null
                if (!valid()) return@run null
                val entries = library.entries()
                if (!valid()) return@run null
                Reference(selected, vector, entries) to (if (entries.isEmpty()) null else library.match(vector))
            } finally {
                bitmap.recycle()
            }
        }) { outcome ->
            if (active.crop == selected) {
                val inspected = outcome.getOrNull()
                active.reference = inspected?.first
                active.retry = outcome.isFailure
                val possible = inspected?.second
                active.message = when {
                    outcome.isFailure -> storeMessage(outcome.exceptionOrNull(), "Could not inspect the crop on device. Try again.")
                    inspected == null -> PERSON_BLOCKED
                    possible != null -> "Possible match: ${possible.name}. Check that it’s the same object before adding a view."
                    else -> "Name and save this object."
                }
            }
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
        showCrop(page, active, adjusting = false)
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
        val crop = active.image.copyCrop(reference.crop)
        if (crop == null) {
            result.text = "Could not prepare this crop to save."
            return
        }
        setBusy(true)
        runWrite(result, "Saving to My Objects…", task = { lease ->
            try {
                if (!lease.isActive()) return@runWrite null
                val jpeg = encodeCropJpeg(crop)
                library.save(chosenName, chosenNotes, reference.vector, jpeg, entry?.id, lease = lease)
            } finally {
                crop.recycle()
            }
        }) { outcome ->
            val saved = outcome.getOrNull()
            if (saved == null) {
                result.text = storeMessage(outcome.exceptionOrNull(), "Could not save this object reference.")
                setBusy(false)
            } else {
                active.reference = null
                active.saved = true
                active.message = if (entry == null) "Saved to My Objects: ${saved.name}" else "Added a view to ${saved.name}."
                showReview(active)
            }
        }
    }

    /** Takes ownership of one upright frozen frame; only the bounded crops outlive preparation. */
    fun openBatchReview(bitmap: Bitmap, detections: List<VisionInspectBox>) {
        if (!foreground() || isOpen || isBusy) {
            bitmap.recycle()
            return
        }
        val selectedFrameBoxes = detections.take(VISION_MAX_DETECTIONS)
        val personRegions = detections.filter { it.label.equals("Person", ignoreCase = true) }.map { it.crop }
        val page = page("Review captures")
        val result = status(page, "Preparing crops from this frame…")
        button(page, "Close", ::back)
        run(task = { valid ->
            val items = mutableListOf<BatchItem>()
            var people = 0
            var objects = 0
            try {
                for (box in selectedFrameBoxes) {
                    if (!valid()) break
                    val effectiveCrop = box.crop.forReview()
                    val person = box.label.equals("Person", ignoreCase = true)
                    val overlapsPerson = !person && CropImage.overlapsPerson(bitmap, effectiveCrop, personRegions)
                    val crop = CropImage.copyCrop(bitmap, effectiveCrop) ?: continue
                    val name = if (person) "Person ${++people}" else "${box.label.ifBlank { "Object" }} ${++objects}"
                    items.add(BatchItem(name, person, overlapsPerson, crop))
                }
                items
            } catch (error: Throwable) {
                items.forEach { it.bitmap.recycle() }
                throw error
            } finally {
                bitmap.recycle()
            }
        }, discard = { items -> items.forEach { it.bitmap.recycle() } }) { outcome ->
            val items = outcome.getOrNull()
            if (items.isNullOrEmpty()) {
                result.text = if (items == null) "Could not prepare the crops." else "No crops to review in this frame."
                addBatchScanAgain(page)
            } else showBatchReview(items)
        }
    }

    private fun showBatchReview(items: List<BatchItem>) {
        val page = page("Review captures")
        page.isFocusableInTouchMode = true
        page.requestFocus()
        page.addView(label("Select crops to keep on this device. Detected people and crops that overlap them start unselected."))
        val result = status(page, "")
        val save = button(page, "")
        val includePeople = if (items.any { it.person }) checkBox(page, "Include all people") else null
        val rows = items.map { item ->
            val row = LinearLayout(activityContext).apply {
                orientation = LinearLayout.HORIZONTAL
                setPadding(0, dp(8), 0, dp(8))
            }
            page.addView(row, LinearLayout.LayoutParams(-1, -2))
            row.addView(ImageView(activityContext).apply {
                contentDescription = "Crop of ${item.label}"
                scaleType = ImageView.ScaleType.FIT_CENTER
                setImageBitmap(item.bitmap)
                thumbnails.add(this)
            }, LinearLayout.LayoutParams(dp(80), dp(80)))
            val choices = LinearLayout(activityContext).apply {
                orientation = LinearLayout.VERTICAL
                setPadding(dp(8), 0, 0, 0)
            }
            row.addView(choices, LinearLayout.LayoutParams(0, -2, 1f))
            val choice = if (item.overlapsPerson) "Include ${item.label}\nOverlaps a detected person"
                else "Include ${item.label}"
            val check = checkBox(choices, choice).apply { isChecked = !item.person && !item.overlapsPerson }
            val name = if (item.person) null else field(choices, "Label for ${item.label}", item.label, MAX_CAPTURE_LABEL)
                .apply { setSingleLine(true) }
            Triple(item, check, name)
        }
        fun sync(busy: Boolean) {
            val count = rows.count { it.second.isChecked }
            save.text = "Save selected ($count)"
            save.isEnabled = !busy && count > 0
            includePeople?.apply {
                isChecked = rows.filter { it.first.person }.all { it.second.isChecked }
                isEnabled = !busy
            }
            rows.forEach { (_, check, name) ->
                check.isEnabled = !busy
                name?.isEnabled = !busy && check.isChecked
            }
        }
        rows.forEach { (_, check) -> check.setOnClickListener { sync(isBusy) } }
        includePeople?.let { group ->
            group.setOnClickListener {
                rows.filter { it.first.person }.forEach { it.second.isChecked = group.isChecked }
                sync(isBusy)
            }
        }
        save.setOnClickListener {
            if (!foreground() || isBusy) return@setOnClickListener
            val selected = rows.filter { it.second.isChecked }.map { (item, _, name) ->
                val label = name?.text?.toString()?.trim()?.ifBlank { item.label } ?: item.label
                label to item.bitmap
            }
            saveBatch(selected, result, ::sync)
        }
        sync(false)
        button(page, "Close", ::back)
    }

    private fun saveBatch(selected: List<Pair<String, Bitmap>>, result: TextView, setBusy: (Boolean) -> Unit) {
        if (!foreground() || isBusy || selected.isEmpty()) return
        if (captureWriteNotice.needsReadback) {
            openSavedCaptures()
            return
        }
        setBusy(true)
        runWrite(result, "Saving selected crops…", notice = captureWriteNotice, task = { lease ->
            // The worker holds only the selected immutable bitmaps, not the frame or the form.
            val drafts = selected.map { (name, crop) ->
                check(lease.isActive())
                VisionCaptureDraft(name, encodeJpeg(crop))
            }
            val saved = captureStore.save(drafts, lease)
            val readback = captureStore.gallery()
            val byId = readback.entries.associateBy { it.id }
            check(saved.size == drafts.size && saved.all { byId[it.id] == it })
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

    private fun addBatchScanAgain(page: LinearLayout) {
        hideScanUntilReady = true
        scanAgainButton = button(page, "Scan again", ::scanAgain)
        setScanAgainReady(scanAgainReady)
    }

    fun openSavedCaptures() = showCaptureGallery()

    private fun showCaptureGallery(
        message: String? = null,
        verified: VisionCaptureGallery? = null,
        savedBatch: Boolean = false,
    ) {
        if (!foreground() || isBusy) return
        val page = page(if (savedBatch) "Captures saved" else "Saved captures")
        page.addView(label("Crops you chose to keep on this device. These are separate from My Objects."))
        if (message != null) status(page, message)
        val result = status(page, "Loading saved captures…")
        val notices = LinearLayout(activityContext).apply { orientation = LinearLayout.VERTICAL }
        page.addView(notices)
        if (savedBatch) addBatchScanAgain(page)
        val rows = LinearLayout(activityContext).apply { orientation = LinearLayout.VERTICAL }
        page.addView(rows)
        button(page, "Close", ::back)
        fun showReadback(readback: VisionCaptureGallery) {
            result.text = if (readback.entries.isEmpty()) "No saved captures yet." else "Choose a capture to view it."
            readback.entries.forEach { entry -> button(rows, entry.label) { showSavedCapture(entry) } }
            val token = readback.pendingToken
            if (token != null || captureWriteNotice.needsReadback) {
                val notice = if (verified != null) "Acknowledge this result before making another capture change."
                    else "A previous capture change may have finished. Review these captures before acknowledging."
                addCaptureAcknowledgement(notices, token, notice)
            }
        }
        if (verified != null) showReadback(verified)
        else run(task = { captureStore.gallery() }) { outcome ->
            val readback = outcome.getOrNull()
            if (readback != null) showReadback(readback)
            else {
                result.text = "Could not load saved captures. Reopen Saved captures to check before trying again."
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
                    notice.text = "Change acknowledged."
                    page.removeView(acknowledge)
                } else if (outcome.isSuccess) {
                    showCaptureGallery("Saved captures changed. Review the current list before trying again.")
                } else {
                    notice.text = "Could not acknowledge the change. Try again or reopen Saved captures."
                    acknowledge.isEnabled = true
                }
            }
        }
    }

    private fun showSavedCapture(entry: VisionCaptureEntry) {
        if (!foreground() || isBusy) return
        val page = page(entry.label, ::backToCaptures)
        val result = status(page, "Loading crop…")
        val preview = ImageView(activityContext).apply {
            contentDescription = "Saved crop: ${entry.label}"
            scaleType = ImageView.ScaleType.FIT_CENTER
            visibility = View.GONE
        }
        page.addView(preview, LinearLayout.LayoutParams(-1, dp(240)))
        button(page, "Delete capture") { if (!isBusy) confirmCaptureDelete(entry) }
        button(page, "Back to Saved captures", ::back)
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
                if (!captureStore.delete(entry.id, lease)) return@runWrite null
                val readback = captureStore.gallery()
                check(readback.pendingToken != null && readback.entries.none { it.id == entry.id })
                readback
            }) { outcome ->
                val readback = outcome.getOrNull()
                val error = outcome.exceptionOrNull()
                if (readback != null) showCaptureGallery("Capture deleted.", verified = readback)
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

    fun openLibrary() {
        if (!foreground() || isBusy) return
        val page = page("My Objects")
        page.addView(label("Objects only. Saved crops, references and notes stay on this device."))
        val warning = if (writeNotice.needsReadback) {
            status(page, "A change may have finished after you left the previous screen. Check the saved objects once they load.")
        } else null
        val result = status(page, "Loading saved objects…")
        val rows = LinearLayout(activityContext).apply { orientation = LinearLayout.VERTICAL }
        page.addView(rows)
        button(page, "Close", ::back)
        run(task = { library.entries() }) { outcome ->
            val entries = outcome.getOrNull()
            result.text = when {
                entries == null -> storeMessage(outcome.exceptionOrNull(), "Could not open My Objects.")
                entries.isEmpty() -> "No saved objects. Inspect an object to add one."
                else -> "Choose an object to edit or delete it."
            }
            val error = outcome.exceptionOrNull() as? VisionObjectStoreException
            val failure = error?.kind
            val confirmation = error?.resetConfirmation
            if (confirmation != null &&
                (failure == VisionObjectFailure.CORRUPT || failure == VisionObjectFailure.UNRECOGNIZED_SCHEMA)) {
                button(rows, "Reset My Objects") { confirmReset(confirmation) }
            }
            entries?.forEach { entry ->
                val views = if (entry.referenceCount == 1) "view" else "views"
                button(rows, "${entry.name} · ${entry.referenceCount} $views") { edit(entry) }
                if (entry.notes.isNotBlank()) rows.addView(label(entry.notes))
            }
            // The shared store lock orders this successful list after the claimed write, even
            // when it was still finishing when the replacement Activity opened My Objects.
            if (entries != null && warning != null) {
                val acknowledge = button(rows, "Dismiss change notice")
                acknowledge.setOnClickListener {
                    if (foreground()) {
                        writeNotice.acknowledgeReadback()
                        page.removeView(warning)
                        rows.removeView(acknowledge)
                    }
                }
            }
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
                library.edit(entry.id, newName, newNotes, lease = lease)
            }) { outcome ->
                if (outcome.isSuccess) openLibrary()
                else result.text = storeMessage(outcome.exceptionOrNull(), "Could not update this object.")
            }
        }
        button(page, "Delete object") { if (!isBusy) confirmDelete(entry) }
        button(page, "Back to My Objects", ::back)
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
            runWrite(result, "Deleting object…", task = { lease -> library.delete(entry.id, lease = lease) }) { outcome ->
                if (outcome.getOrNull() == true) openLibrary()
                else result.text = storeMessage(outcome.exceptionOrNull(), "Could not delete this object.")
            }
        }
        button(page, "Cancel", ::back)
    }

    private fun confirmReset(confirmation: VisionObjectLibrary.ResetConfirmation) {
        if (isBusy) return
        val page = page("Reset My Objects?", ::backToLibrary)
        page.addView(label("Resetting My Objects will permanently erase all saved local crops, objects, and notes. This cannot be undone."))
        val result = status(page, "")
        button(page, "Keep saved data", ::back)
        button(page, "Reset permanently") {
            runWrite(result, "Resetting My Objects…", resetConfirmation = confirmation, task = { lease ->
                library.reset(lease = lease, confirmation = confirmation)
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
            // A capture commit can succeed even when its readback fails.
            if (notice === captureWriteNotice && result.isFailure) notice.retire(lease)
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

    private fun page(title: String, onBack: () -> Unit = ::dismiss): LinearLayout {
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
            if (Build.VERSION.SDK_INT >= 30) {
                setOnApplyWindowInsetsListener { view, insets ->
                    val keyboard = insets.getInsets(WindowInsets.Type.ime()).bottom
                    val bars = insets.getInsets(WindowInsets.Type.systemBars() or WindowInsets.Type.displayCutout()).bottom
                    view.setPadding(0, 0, 0, (keyboard - bars).coerceAtLeast(0))
                    insets
                }
            }
            setBackgroundColor(Color.rgb(19, 23, 31))
            isFillViewport = true
            isClickable = true
            addView(body, FrameLayout.LayoutParams(-1, -2))
        }
        cameraLayer.importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS
        host.addView(scroll, FrameLayout.LayoutParams(-1, -1))
        panel = scroll
        controlsChanged()
        scroll.requestApplyInsets()
        return body
    }

    private fun removePanel() {
        scanAgainButton = null
        hideScanUntilReady = false
        thumbnails.forEach { it.setImageDrawable(null) }
        thumbnails.clear()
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
        page.addView(this)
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

    private class CropImage(context: Context, private var frame: Bitmap?, private var crop: VisionInspectCrop) : View(context) {
        private val area = RectF()
        private val source = Rect()
        private var adjusting = false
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
        fun release() { frame = null; invalidate() }

        override fun onDraw(canvas: Canvas) {
            val bitmap = frame ?: return
            if (adjusting) source.set(0, 0, bitmap.width, bitmap.height)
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

    private fun encodeCropJpeg(bitmap: Bitmap): ByteArray = encodeJpeg(bitmap)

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
        const val MAX_SAVED_CROP_EDGE = 256
        const val MAX_SAVED_CROP_BYTES = 64 * 1024
        const val MAX_SAVED_VIEWS = 8
        const val MAX_CAPTURE_LABEL = 80
        const val CHECKING = "Checking the selected area on device…"
        const val PERSON_BLOCKED = "Person detected. People cannot be matched or saved. Adjust the crop around an object."
    }
}
