package com.hermesagent.hermes_android.vision

// A host measurement port, not Android layout or accessibility instrumentation.
// INVISIBLE participates in measurement; GONE does not. Large text wraps by words.
internal open class View {
    var visibility = VISIBLE
    var isEnabled = true
    var gravity = 0
    open fun height(width: Int, charWidth: Int) = 0
    companion object {
        const val VISIBLE = 0
        const val INVISIBLE = 4
        const val GONE = 8
        const val ACCESSIBILITY_LIVE_REGION_NONE = 0
        const val IMPORTANT_FOR_ACCESSIBILITY_YES = 1
    }
}

internal open class TextView : View() {
    var text = ""
    var accessibilityLiveRegion = 0
    var importantForAccessibility = 0
    var ellipsize = 0
    private var lines: Int? = null
    fun setLines(count: Int) { lines = count }
    override fun height(width: Int, charWidth: Int): Int {
        var used = 0
        var wrapped = 1
        for (word in text.split(' ')) {
            val need = (word.length + if (used != 0) 1 else 0) * charWidth
            if (used > 0 && used + need > width) {
                wrapped++
                used = word.length * charWidth
            } else used += need
        }
        return (lines ?: wrapped) * 30
    }
}

@Suppress("UNUSED_PARAMETER")
internal class Button(context: VisionActivity) : TextView() {
    var minHeight = 0
    var contentDescription: String? = null
    private var listener: (() -> Unit)? = null
    fun setOnClickListener(action: () -> Unit) { listener = action }
    fun setAllCaps(value: Boolean) = Unit
    // Invoke the listener even if the view has since become hidden/disabled.
    fun queuedClick() = listener!!.invoke()
    override fun height(width: Int, charWidth: Int) = maxOf(minHeight, 12 + super.height(width - 16, charWidth))
}

@Suppress("UNUSED_PARAMETER")
internal class FrameLayout(context: VisionActivity) : View() {
    data class LayoutParams(val width: Int, val height: Int, val gravity: Int)
    val children = mutableListOf<Pair<View, LayoutParams>>()
    fun addView(view: View, params: LayoutParams) { children += view to params }
    override fun height(width: Int, charWidth: Int) = children.filter { it.first.visibility != GONE }
        .maxOfOrNull { (view, _) -> view.height(width, charWidth) } ?: 0
}

@Suppress("UNUSED_PARAMETER")
internal class LinearLayout(context: VisionActivity) : View() {
    data class LayoutParams(val width: Int, val height: Int, val weight: Float = 0f)
    val children = mutableListOf<Pair<View, LayoutParams>>()
    var orientation = HORIZONTAL
    private var padding = 0
    fun setBackgroundColor(color: Int) = Unit
    fun setPadding(l: Int, t: Int, r: Int, b: Int) { padding = l + r }
    fun addView(view: View, params: LayoutParams) { children += view to params }
    override fun height(width: Int, charWidth: Int): Int {
        val measured = children.filter { it.first.visibility != GONE }.map { (child, lp) ->
            if (lp.height == 0) 0 else child.height(
                if (lp.width == 0) ((width - padding) * lp.weight / children.sumOf { it.second.weight.toDouble() }).toInt()
                else width - padding, charWidth,
            )
        }
        return if (orientation == VERTICAL) measured.sum() else measured.maxOrNull() ?: 0
    }
    companion object { const val HORIZONTAL = 0; const val VERTICAL = 1 }
}

private object Color { const val BLACK = 0 }
private object Gravity { const val CENTER_VERTICAL = 16 }
private object TextUtils { object TruncateAt { const val END = 3 } }
private object Manifest { object permission { const val CAMERA = "camera" } }
private object PackageManager { const val PERMISSION_GRANTED = 0 }
private object PreviewView { enum class StreamState { IDLE, STREAMING } }

@Suppress("UNUSED_PARAMETER")
internal class VisionActivity {
    private data class Session(val geometry: Pair<Int, Int>)
    private class State<T>(var value: T)
    private class Visible {
        fun focus(tap: VisionPreviewTap) = tap.x to tap.y
    }
    private class Frozen(val geometry: Pair<Int, Int>, val tap: VisionPreviewTap?) {
        val review = VisionFrozenReview<String, Prepared>("still")
        val visible = Visible()
    }
    private data class Prepared(val bitmap: String = "still", val boxes: List<String> = emptyList())
    private val inspection = object {
        var isOpen = false
        val isBusy = false
        fun setScanAgainReady(ready: Boolean) = Unit
        fun openBatchReview(bitmap: String, boxes: List<String>, focus: Pair<Float, Float>?,
            expectedLabel: String?, forceManual: Boolean) {
            check(bitmap == "still" && expectedLabel == null)
            reviews++
            reviewFocus = focus
            manualReview = forceManual
            isOpen = true
        }
    }
    private val overlay = object {
        fun centerRequest() = VisionPreviewTap(.5f, .5f)
        fun invalidate() = Unit
    }
    private val previewView = object { val previewStreamState = State(PreviewView.StreamState.IDLE) }
    private val inspectBack = object { var isEnabled = false }
    private val previewHost = View()
    private var size = 220 to 500
    private lateinit var start: Button
    private lateinit var captureButton: Button
    private lateinit var reviewFrozen: Button
    private lateinit var stop: Button
    private lateinit var cancelCapture: Button
    private lateinit var library: Button
    private lateinit var inspect: Button
    private lateinit var detectionCount: TextView
    private val status = text("", 14f)
    private val controls = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
    private val chrome = buildPreviewChrome(previewHost)
    private var pendingCapture: Frozen? = null
    private var session: Session? = null
    private var permissionPending = false
    private var closingSession = false
    var starts = 0
        private set
    var captures = 0
        private set
    var reviews = 0
        private set
    var reviewFocus: Pair<Float, Float>? = null
        private set
    var manualReview = false
        private set
    private val IDLE = "idle"
    private val RESIZED = "resized"

    init { buildStageActions(controls); measure(); updateControls() }

    private fun text(value: String, font: Float) = TextView().apply { text = value }
    private fun dp(n: Int) = n
    private fun canUseCamera() = true
    private fun checkSelfPermission(permission: String) = PackageManager.PERMISSION_GRANTED
    private fun startViewport() = geometry().takeIf { (_, height) -> height > 0 }
    private fun geometry(view: View = previewHost) = size
    private fun clearFrozenCapture() { pendingCapture?.review?.cancel(); pendingCapture = null }
    private fun openLibrary() { stopSession(IDLE); inspection.isOpen = true; updateControls() }
    private fun startFromUser() { starts++; session = Session(size); updateControls() }
    private fun stopSession(message: String) {
        status.text = message
        clearFrozenCapture()
        session = null
        previewView.previewStreamState.value = PreviewView.StreamState.IDLE
        updateControls()
    }
    private fun capturePreview(tap: VisionPreviewTap? = null) {
        captures++
        pendingCapture = Frozen(size, tap)
        session = null
        updateControls()
    }

    fun measure(width: Int = 220, charWidth: Int = 12): Pair<Int, Int> {
        size = width to (500 - controls.height(width, charWidth) - chrome.height(width, charWidth))
        checkGeometry()
        return size
    }
    fun streaming() { previewView.previewStreamState.value = PreviewView.StreamState.STREAMING; updateControls() }
    fun complete() { check(pendingCapture!!.review.complete(Prepared())); updateControls() }
    fun submit() { pendingCapture!!.review.markSubmitted(); updateControls() }
    fun statusText() = status.text
    fun stageButtons() = listOf(start, captureButton, reviewFrozen, stop, cancelCapture, library, inspect)
    fun primarySlot() = controls.children.first().first as FrameLayout
    fun centerIsOutsidePixels(): Boolean {
        val (strip, viewport) = chrome.children.map { it.first }
        return (strip as LinearLayout).children.any { it.first === inspect } && viewport === previewHost
    }

    // ACTIVITY_METHODS
}

private fun VisionActivity.assertStage(vararg expected: String) {
    val actions = stageButtons()
    check(actions.filter { it.visibility == View.VISIBLE }.map { it.text } == expected.toList())
    check(actions.none { it.visibility != View.VISIBLE && it.isEnabled })
}

private fun checkPrimaryRoute(charWidth: Int) {
    val stage = VisionActivity()
    val stable = stage.measure(charWidth = charWidth)
    val actions = stage.stageButtons()
    val (start, capture, review, stop, cancel) = actions
    val library = actions[5]
    val center = actions[6]
    stage.assertStage("Start camera", "Library")
    check(start.isEnabled && library.isEnabled)
    check(stage.primarySlot().children.map { it.first } == listOf(start, capture, review))
    check(stage.primarySlot().children.map { it.second.gravity }.distinct() == listOf(Gravity.CENTER_VERTICAL))
    check(review.height(220, 12) > capture.height(220, 12))
    check(cancel.height(110, 8) > stop.height(110, 8))
    start.queuedClick()
    capture.queuedClick() // Not streaming yet.
    check(stage.starts == 1 && stage.captures == 0)
    stage.assertStage("Capture", "Stop camera", "Library")
    stage.streaming()
    stage.assertStage("Capture", "Stop camera", "Library", "Check center")
    check(center.contentDescription == "Check center of camera preview" && center.isEnabled && center.minHeight >= 48)
    check(stage.centerIsOutsidePixels())
    check(stage.measure(charWidth = charWidth) == stable)
    start.queuedClick()
    capture.queuedClick()
    stage.assertStage("Review frozen frame", "Cancel capture", "Library")
    check(stage.measure(charWidth = charWidth) == stable && cancel.isEnabled && !library.isEnabled && !review.isEnabled)
    stage.complete()
    repeat(3) { capture.queuedClick(); center.queuedClick(); review.queuedClick() }
    check(stage.reviews == 0 && stage.captures == 1 && stage.starts == 1)
    stage.submit()
    check(stage.measure(charWidth = charWidth) == stable && review.isEnabled && stage.reviews == 0)
    capture.queuedClick() // A queued Capture click cannot turn into Review after submission.
    check(stage.reviews == 0)
    review.queuedClick()
    review.queuedClick()
    check(stage.reviews == 1 && !stage.manualReview)
}

fun main() {
    // One scale wraps the secondary label only, another wraps the primary too.
    checkPrimaryRoute(8)
    checkPrimaryRoute(12)
    val shortcut = VisionActivity()
    shortcut.stageButtons().first().queuedClick()
    shortcut.streaming()
    shortcut.stageButtons().last().queuedClick()
    shortcut.submit() // Submission alone isn't enough, either.
    shortcut.stageButtons()[2].queuedClick()
    check(shortcut.reviews == 0)
    shortcut.complete()
    shortcut.stageButtons()[2].queuedClick()
    check(shortcut.reviews == 1 && shortcut.manualReview && shortcut.reviewFocus == (.5f to .5f))

    for (realResize in listOf(false, true)) {
        val frozen = VisionActivity()
        val actions = frozen.stageButtons()
        actions[0].queuedClick()
        frozen.streaming()
        actions[1].queuedClick()
        if (realResize) {
            frozen.measure(width = 200)
            check(frozen.statusText() == "resized")
        } else actions[4].queuedClick()
        frozen.assertStage("Start camera", "Library")
        actions[2].queuedClick()
        check(frozen.starts == 1 && frozen.reviews == 0)
    }
    println("Vision camera controls: stable compact/large-text host geometry, explicit submitted review, center and cancel passed")
}
