package com.hermesagent.hermes_android.vision

/** UI-thread state: queuing a frame does not change what the user can hit. */
internal class VisionOverlayBoxes<T> {
    private data class Snapshot<T>(val boxes: List<T>, val width: Int, val height: Int)

    private var queued: Snapshot<T>? = null
    private var drawn: Snapshot<T>? = null
    val queuedCount get() = queued?.boxes?.size ?: 0

    fun queue(boxes: List<T>, width: Int, height: Int) {
        queued = Snapshot(boxes, width, height)
    }

    fun draw(width: Int, height: Int, fresh: Boolean, render: (T) -> Unit) {
        val next = queued?.takeIf { fresh && it.width == width && it.height == height }
        next?.boxes?.forEach(render)
        drawn = next
    }

    fun visible(width: Int, height: Int): List<T> =
        drawn?.takeIf { it.width == width && it.height == height }?.boxes.orEmpty()

    fun forgetDrawn() { drawn = null }

    fun clear() {
        queued = null
        forgetDrawn()
    }
}