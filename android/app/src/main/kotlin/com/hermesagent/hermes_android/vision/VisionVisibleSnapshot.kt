package com.hermesagent.hermes_android.vision

import kotlin.math.sqrt

/** Half-open bounds in the upright preview still, with no scaling involved. */
internal data class VisionPreviewRect(val left: Int, val top: Int, val right: Int, val bottom: Int) {
    val width get() = right - left
    val height get() = bottom - top
}

internal data class VisionPreviewTap(val x: Float, val y: Float)

internal class VisionVisibleSnapshot private constructor(val crop: VisionPreviewRect) {
    // Live taps supply a position, not a detection identity: a readback can acquire a
    // different frame, including a different object of the very same class at that point.
    fun focus(tap: VisionPreviewTap): Pair<Float, Float>? {
        if (!tap.x.isFinite() || !tap.y.isFinite() || tap.x < crop.left || tap.x >= crop.right ||
            tap.y < crop.top || tap.y >= crop.bottom) return null
        return (tap.x - crop.left) / crop.width to (tap.y - crop.top) / crop.height
    }

    companion object {
        fun select(viewWidth: Int, viewHeight: Int, bitmapWidth: Int, bitmapHeight: Int,
            visible: VisionPreviewRect): VisionVisibleSnapshot? {
            if (!VisionSnapshotLimits.acceptRaw(viewWidth, viewHeight) ||
                bitmapWidth != viewWidth || bitmapHeight != viewHeight) return null
            val crop = VisionPreviewRect(maxOf(0, visible.left), maxOf(0, visible.top),
                minOf(viewWidth, visible.right), minOf(viewHeight, visible.bottom))
            return if (crop.right > crop.left && crop.bottom > crop.top) VisionVisibleSnapshot(crop) else null
        }
    }
}

internal object VisionSnapshotLimits {
    // Well below the 8 MP review ceiling. Each ARGB_8888 allocation is at most 8 MiB,
    // including CameraX's intermediate raw TextureView bitmap and transformed output.
    const val MAX_FRAME_PIXELS = 2_097_152L
    private const val MAX_EDGE = 2048

    fun acceptRaw(width: Int, height: Int) = width in 1..MAX_EDGE && height in 1..MAX_EDGE &&
        width.toLong() * height <= MAX_FRAME_PIXELS

    fun fitViewport(width: Int, height: Int): Pair<Int, Int> {
        if (width <= 0 || height <= 0) return 0 to 0
        if (acceptRaw(width, height)) return width to height
        val scale = minOf(MAX_EDGE.toDouble() / maxOf(width, height),
            sqrt(MAX_FRAME_PIXELS.toDouble() / (width.toLong() * height)))
        return (width * scale).toInt().coerceAtLeast(1) to (height * scale).toInt().coerceAtLeast(1)
    }

    fun canReadBack(viewWidth: Int, viewHeight: Int, textureWidth: Int, textureHeight: Int) =
        acceptRaw(viewWidth, viewHeight) && acceptRaw(textureWidth, textureHeight)
}

/** UI-thread gate: one source frame, a draw submission, then a separate user action. */
internal class VisionFrozenReview<Pixels : Any, Prepared : Any>(val pixels: Pixels) {
    private var submitted = false
    private var closed = false
    private var prepared: Prepared? = null
    val isReady get() = submitted && !closed && prepared != null

    fun markSubmitted() { if (!closed) submitted = true }

    fun complete(result: Prepared): Boolean {
        if (closed || prepared != null) return false
        prepared = result
        return true
    }

    fun claim(): Prepared? = if (isReady) cancel() else null

    fun cancel(): Prepared? {
        closed = true
        return prepared.also { prepared = null }
    }
}

// CameraX may return a blank bitmap; TextureView's untouched ARGB buffer is transparent.
// Fail closed on all-black output too (including an entirely dark scene).
internal fun visionSnapshotPixelHasSignal(argb: Int): Boolean =
    argb ushr 24 != 0 && (argb and 0x00ffffff) != 0
