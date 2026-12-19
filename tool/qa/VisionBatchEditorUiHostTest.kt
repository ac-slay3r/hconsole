@file:Suppress("UNUSED_PARAMETER")

package com.hermesagent.hermes_android.vision

// Minimal view and bitmap ports for the real batch opening and editor closures.
internal class Bitmap(val width: Int = 100, val height: Int = 100, val sourceCrop: VisionInspectCrop? = null) {
    fun recycle() = Unit
}
internal class LinearLayout(val title: String) {
    class LayoutParams(width: Int, height: Int)
    val actions = mutableMapOf<String, () -> Unit>()
    fun addView(view: Any, params: LayoutParams? = null) = Unit
}
internal class Text(var text: String)
internal class Slider(var progress: Int)
internal class CropImage(context: Unit, val frame: Bitmap, var draft: VisionInspectCrop) {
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
    println("Capture review: Person-to-background downgrade, no provenance revival, and focused manual fallback verified")
}
