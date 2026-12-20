@file:Suppress("UNUSED_PARAMETER")

package com.hermesagent.hermes_android.vision

// Minimal view/bitmap ports for the real batch opening, selection, and editor closures.
internal class Bitmap(val width: Int = 100, val height: Int = 100, val sourceCrop: VisionInspectCrop? = null) {
    fun recycle() = Unit
}
internal open class View {
    var visibility = VISIBLE
    var isEnabled = true
    var parent: LinearLayout? = null
    val isShown: Boolean get() = visibility == VISIBLE && parent?.isShown != false
    private var click: (() -> Unit)? = null
    fun setOnClickListener(action: () -> Unit) { click = action }
    open fun performClick() { click?.invoke() }
    fun tap() { check(isEnabled && isShown); performClick() }
    companion object { const val VISIBLE = 0; const val GONE = 8 }
}
internal class LinearLayout(val title: String) : View() {
    constructor(context: Unit) : this("")
    class LayoutParams(width: Int, height: Int) { var gravity = 0 }
    var orientation = VERTICAL
    private val children = mutableListOf<View>()
    fun setPadding(left: Int, top: Int, right: Int, bottom: Int) = Unit
    fun addView(view: View, params: LayoutParams? = null) { children += view; view.parent = this }
    fun descendants(): Sequence<View> = sequence {
        children.forEach { view ->
            yield(view)
            if (view is LinearLayout) yieldAll(view.descendants())
        }
    }
    companion object { const val VERTICAL = 1 }
}
internal open class Text(var text: String) : View()
internal open class Button(context: Unit, attrs: Any? = null, style: Int = 0) : Text("") {
    var minHeight = 0
    var isAllCaps = false
    var contentDescription = ""
    var stateDescription = ""
    fun setTextColor(color: Int) = Unit
}
internal class CheckBox(context: Unit) : Button(context) {
    var isChecked = false
    var compoundDrawablePadding = 0
    val resources = Unit
    fun setCompoundDrawablesRelative(start: BitmapDrawable?, top: BitmapDrawable?, end: BitmapDrawable?, bottom: BitmapDrawable?) = Unit
    override fun performClick() { isChecked = !isChecked; super.performClick() }
}
internal object Color { const val WHITE = -1 }
internal object Gravity { const val END = 0 }
internal object Build { object VERSION { const val SDK_INT = 36 } }
internal object android { object R { object attr { const val borderlessButtonStyle = 0 } } }
internal class BitmapDrawable(resources: Unit, bitmap: Bitmap) {
    fun setBounds(left: Int, top: Int, right: Int, bottom: Int) = Unit
}
internal enum class VisionCaptureKind { PERSON, OBJECT, UNKNOWN }
internal class Slider(var progress: Int)
internal class CropImage(context: Unit, val frame: Bitmap, var draft: VisionInspectCrop) : View() {
    var onDrawCrop: ((VisionInspectCrop) -> Unit)? = null
    fun showCrop(crop: VisionInspectCrop, adjusting: Boolean) { draft = crop }
    companion object {
        fun copyCrop(frame: Bitmap, crop: VisionInspectCrop): Bitmap? = Bitmap(frame.width, frame.height, crop)
        fun overlapsPerson(frame: Bitmap, crop: VisionInspectCrop, people: List<VisionInspectCrop>) = people.any {
            crop.left < it.right && crop.right > it.left && crop.top < it.bottom && crop.bottom > it.top
        }
    }
}

fun main() {
    val failures = mutableListOf<String>()
    val frame = Bitmap()
    val person = VisionInspectCrop(.08f, .08f, .24f, .35f)
    val background = VisionInspectCrop(.75f, .66f, .9f, .81f)
    val objectBox = VisionInspectCrop(.45f, .38f, .6f, .58f)
    val personBox = VisionInspectBox("Person", person)
    val objectDetection = VisionInspectBox("Cup", objectBox)
    val ui = BatchWorker()
    ui.openBatchReview(frame, listOf(personBox), person.centerX to person.centerY, "Person")
    check(ui.rows() == listOf(listOf("Person", true, false, true, person))) { "Fixture did not start with selected Person" }
    ui.editFirstRow()
    ui.draw(background)
    ui.pressDone()
    val edited = ui.rows().single()
    if (edited != listOf(null, false, true, false, background)) {
        failures += "Moved Person to background: label, person, warning, selected, copied pixels=$edited"
    }
    ui.editFirstRow()
    ui.draw(person)
    ui.pressDone()
    if (ui.rows().single() != listOf(null, false, true, false, person)) {
        failures += "Moving back revived former provenance: ${ui.rows().single()}"
    }

    val point = objectBox.centerX to objectBox.centerY
    val normal = BatchWorker()
    normal.openBatchReview(frame, listOf(objectDetection), point, "Cup")
    check(normal.rows().single() == listOf("Cup", false, false, true, objectBox)) { "Valid unadjusted target lost" }

    val forced = BatchWorker()
    val forceOpen = BatchWorker::class.java.methods.singleOrNull {
        it.name == "openBatchReview" && it.parameterCount == 5
    }
    if (forceOpen != null) forceOpen.invoke(forced, frame, listOf(objectDetection), point, null, true)
    else forced.openBatchReview(frame, listOf(objectDetection), point, null)
    if (forced.rows().any { it[3] == true }) failures += "Manual fallback selected a different detected row"
    if (forced.editorFrame() !== frame || forced.editorDraft() != VisionInspectCrop.around(point.first, point.second)) {
        failures += "Manual fallback did not start at point on the exact frozen frame"
    }
    if (forced.editorFrame() === frame) {
        forced.pressDone()
        if (forced.rows().last() != listOf(null, false, false, false, VisionInspectCrop.around(point.first, point.second))) {
            failures += "Manual Done did not return an unclassified, unselected crop"
        }
    }
    check(failures.isEmpty()) { failures.joinToString("\n") }

    val mixed = BatchWorker()
    val mixedObject = VisionInspectBox("Bag", VisionInspectCrop(.15f, .2f, .33f, .45f))
    val blankDetection = VisionInspectBox("", background)
    val unknownDetection = VisionInspectBox("Unknown", background)
    mixed.openBatchReview(frame, listOf(personBox, objectDetection, mixedObject, blankDetection, unknownDetection))
    mixed.drawManual()
    mixed.pressDone()
    check(mixed.rows()[2].take(3) == listOf("Bag", false, true))
    check(mixed.rows().drop(3).map { it[0] } == listOf(null, "Unknown", null))
    fun selected() = mixed.rows().mapIndexedNotNull { index, row -> index.takeIf { row[3] == true } }
    check(selected().isEmpty())
    check(mixed.pinnedSave().text == "Save selected (0)" && !mixed.pinnedSave().isEnabled)
    val selectObjects = "Select visible objects"
    val clearSelection = "Clear selection (all crops)"
    check(!mixed.action(selectObjects).isShown && !mixed.action(clearSelection).isShown)
    mixed.choice(0).tap() // Deliberate person opt-in; no second click for the thumbnail.
    check(selected() == listOf(0) && mixed.choice(0).isChecked)
    mixed.choice(0).tap()
    check(selected().isEmpty() && !mixed.choice(0).isChecked) { "One tap must toggle exactly once" }
    mixed.choice(0).tap()
    mixed.action("Filter & selection", prefix = true).tap()
    mixed.setFilter("PEOPLE")
    check(!mixed.choice(1).isShown && !mixed.action(selectObjects).isEnabled)
    mixed.action(selectObjects).performClick() // Exercise the empty eligibility path explicitly.
    check(selected() == listOf(0)) { "Hidden object was selected under the People filter" }
    mixed.setFilter("OBJECTS")
    check(selected() == listOf(0)) { "Filter changed explicit selection" }
    check(!mixed.choice(0).isShown && mixed.pinnedSave().text == "Save selected (1)")
    mixed.choice(0).performClick()
    check(selected() == listOf(0) && mixed.choice(0).isChecked) { "Hidden crop's queued click changed selection" }
    mixed.action(selectObjects).tap()
    check(selected() == listOf(0, 1)) { "Bulk selection changed the hidden person or selected an overlap" }
    mixed.setFilter("ALL")
    mixed.action(selectObjects).performClick()
    check(selected() == listOf(0, 1)) { "Bulk selection included an unknown or manual crop" }
    mixed.choice(2).tap() // An overlap is still eligible for explicit opt-in.
    mixed.choice(5).tap()
    mixed.setFilter("PEOPLE")
    mixed.action(clearSelection).tap()
    check(selected().isEmpty()) { "Clear must include hidden selections" }
    mixed.choice(0).tap()
    mixed.setFilter("OBJECTS")
    mixed.action(selectObjects).tap()
    check(mixed.dispatched.isEmpty()) { "Filters and selection must not dispatch a save" }
    val save = mixed.pinnedSave()
    check(save.text == "Save selected (2)" && save.isEnabled)
    mixed.adjustChoice(1).tap()
    check(mixed.editorFrame() === frame && mixed.editorDraft() == objectBox)
    save.performClick()
    check(mixed.dispatched.isEmpty()) { "Detached review Save dispatched from the crop editor" }
    mixed.pressDone() // No pixel change: preserve both selections.
    mixed.pinnedSave().tap()
    check(mixed.dispatched == listOf(listOf("PERSON", "OBJECT"))) { "Save omitted a hidden selection" }
    println("Capture review: Person-to-background downgrade, no provenance revival, and focused manual fallback verified")
    println("Capture review: mixed, guarded and hidden selections verified")

    verifyPageOwnership(frame, objectDetection, background)
}

private fun verifyPageOwnership(frame: Bitmap, detection: VisionInspectBox, crop: VisionInspectCrop) {
    val failures = mutableListOf<String>()
    fun expect(condition: Boolean, message: String) { if (!condition) failures += message }
    val batch = BatchWorker()
    fun openFreshBatch() {
        batch.closePage()
        batch.openBatchReview(frame, listOf(detection))
        check(batch.title() == "Capture review")
    }
    openFreshBatch()
    val untouched = batch.rows()
    val oldReturn = batch.action("Return to camera")
    batch.drawManual()
    val oldDone = batch.action("Done")
    val oldCancel = batch.action("Cancel")
    val oldEditor = batch.editor()
    val oldDraw = checkNotNull(oldEditor.onDrawCrop)
    batch.draw(crop)
    oldCancel.tap()
    check(batch.title() == "Capture review" && batch.rows() == untouched) { "Current Cancel committed the draft" }
    oldDone.performClick()
    expect(batch.title() == "Capture review" && batch.rows() == untouched, "Detached Done modified the same batch after Cancel")

    batch.adjustChoice(0).tap()
    val currentEditor = batch.editor()
    val oldDraft = oldEditor.draft
    oldDraw(detection.crop)
    expect(oldEditor.draft == oldDraft && batch.editor() === currentEditor, "Detached draw updated its retired editor")
    oldCancel.performClick()
    expect(batch.title() == "Adjust crop" && batch.editorFrame() === frame, "Detached Cancel closed a newer editor of the same batch")

    openFreshBatch()
    val reviewScan = batch.action("Scan again")
    batch.drawManual()
    reviewScan.performClick()
    expect(batch.title() == "Draw manual crop" && batch.editorFrame() === frame && batch.restarts == 0,
        "Detached Scan closed its batch's editor and restarted the camera")

    // Rebuild the very same BatchReview to isolate page ownership from batch identity.
    openFreshBatch()
    val sameBatchReturn = batch.action("Return to camera")
    batch.drawManual()
    batch.action("Cancel").tap()
    batch.choice(0).tap()
    val selectedBeforeReturn = batch.rows()
    sameBatchReturn.performClick()
    expect(batch.title() == "Capture review" && batch.rows() == selectedBeforeReturn,
        "Detached Return dismissed a newer review of the same batch")
    openFreshBatch()
    batch.choice(0).tap()
    oldReturn.performClick()
    expect(batch.title() == "Capture review" && batch.rows() == selectedBeforeReturn,
        "Detached Return discarded a different batch's selection")
    check(batch.dispatched.isEmpty()) { "Detached actions must not save" }

    val current = BatchWorker()
    current.openBatchReview(frame, listOf(detection))
    current.drawManual()
    current.draw(crop)
    current.pressDone()
    check(current.rows().last() == listOf(null, false, false, false, crop)) { "Current Done lost its draft" }
    current.choice(0).tap()
    current.action("Return to camera").tap()
    check(current.title() == "Camera" && current.restarts == 0 && current.dispatched.isEmpty()) {
        "Current Return must leave the camera idle, without saving"
    }
    current.openBatchReview(frame, listOf(detection))
    val scan = current.action("Scan again")
    current.choice(0).tap()
    expect(scan.text == "Discard selection and scan again", "Scan does not disclose that it discards unsaved selection")
    current.choice(0).tap()
    expect(scan.text == "Scan again", "Scan label did not reset after clearing selection")
    current.choice(0).tap()
    current.setScanAgainReady(false)
    scan.performClick()
    check(!scan.isShown && current.title() == "Capture review" && current.restarts == 0)
    current.setScanAgainReady(true)
    scan.tap()
    scan.performClick()
    check(current.title() == "Camera" && current.restarts == 1 && current.dispatched.isEmpty()) {
        "Only an explicit current Scan may restart, once and without saving"
    }
    check(failures.isEmpty()) { failures.joinToString("\n") }
    println("Capture review: detached actions rejected and current navigation verified")
}
