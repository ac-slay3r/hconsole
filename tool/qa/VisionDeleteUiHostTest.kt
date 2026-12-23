package com.hermesagent.hermes_android.vision

// Ports used by the actual confirmation closures extracted by the Python test.
internal data class VisionCaptureEntry(val id: String, val label: String)
internal data class VisionObjectEntry(val id: String, val name: String)
internal data class VisionCaptureGallery(val entries: List<VisionCaptureEntry>, val pendingToken: String?)
internal class VisionCapturePendingReadbackException : Exception()
internal class VisionObjectWriteLease
internal class Notice(var needsReadback: Boolean = false)
internal class TextView(var text: String)
internal class Page(val buttons: MutableMap<String, () -> Unit> = mutableMapOf()) {
    fun addView(@Suppress("UNUSED_PARAMETER") view: TextView) = Unit
}

internal class CaptureStore(var current: VisionCaptureEntry?) {
    var expected: VisionCaptureEntry? = null
    private var deleted = false

    fun delete(id: String, @Suppress("UNUSED_PARAMETER") lease: VisionObjectWriteLease): Boolean {
        if (current?.id != id) return false
        current = null
        deleted = true
        return true
    }
    fun deleteIfUnchanged(expected: VisionCaptureEntry, lease: VisionObjectWriteLease): Boolean {
        this.expected = expected
        return current == expected && delete(expected.id, lease)
    }
    fun gallery() = VisionCaptureGallery(listOfNotNull(current), if (deleted) "pending" else null)
}

internal class Library(var current: VisionObjectEntry?) {
    var expected: VisionObjectEntry? = null

    fun delete(id: String, @Suppress("UNUSED_PARAMETER") lease: VisionObjectWriteLease): Boolean {
        if (current?.id != id) return false
        current = null
        return true
    }
    fun deleteIfUnchanged(expected: VisionObjectEntry, lease: VisionObjectWriteLease): Boolean {
        this.expected = expected
        return current == expected && delete(expected.id, lease)
    }
    fun entries() = listOfNotNull(current)
}

fun main() {
    val errors = mutableListOf<String>()
    val displayedCapture = VisionCaptureEntry("capture-id", "Displayed crop")
    val displayedObject = VisionObjectEntry("object-id", "Displayed object")
    for (replace in listOf(true, false)) {
        val captures = CaptureStore(displayedCapture)
        val objects = Library(displayedObject)
        val captureReplacement = displayedCapture.copy(label = "Replacement")
        val objectReplacement = displayedObject.copy(name = "Replacement")
        val ui = DeleteWorker(captures, objects)
        ui.confirmCaptureDelete(displayedCapture)
        if (replace) captures.current = captureReplacement
        ui.pressDelete()
        val captureIsCorrect = if (replace) {
            captures.current === captureReplacement && ui.notice.contains("changed") && ui.refreshed
        } else captures.current == null && ui.notice == "Capture deleted."
        if (!captureIsCorrect || captures.expected !== displayedCapture) {
            errors += "capture replace=$replace: remaining=${captures.current}, notice=${ui.notice}, expected=${captures.expected}"
        }
        ui.confirmDelete(displayedObject)
        if (replace) objects.current = objectReplacement
        ui.pressDelete()
        val objectIsCorrect = if (replace) {
            objects.current === objectReplacement && ui.notice.contains("changed") && ui.refreshed
        } else objects.current == null && ui.notice == "Recognition reference deleted."
        if (!objectIsCorrect || objects.expected !== displayedObject) {
            errors += "reference replace=$replace: remaining=${objects.current}, notice=${ui.notice}, expected=${objects.expected}"
        }
    }
    check(errors.isEmpty()) { errors.joinToString("\n") }
    println("Delete confirmation: both replacements kept; unchanged entries deleted")
}
