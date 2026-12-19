package com.hermesagent.hermes_android.vision

import kotlin.math.ceil
import kotlin.math.floor

/** Only compare timestamps from a camera whose sensor clock is ELAPSED_REALTIME. */
internal fun visionBatchExposureIsFresh(requested: Long, exposure: Long?, now: Long,
    maxAge: Long, timeout: Long): Boolean =
    exposure != null && requested > 0L && exposure > requested && exposure <= now &&
        now - exposure < maxAge && now - requested < timeout

/** Half-open integer bounds in camera pixels. */
internal data class VisionBatchPixelBounds(val left: Int, val top: Int, val right: Int, val bottom: Int) {
    val width get() = right - left
    val height get() = bottom - top


    fun rebase(crop: VisionInspectCrop, frameWidth: Int, frameHeight: Int): VisionInspectCrop? =
        VisionInspectCrop.clipped(
            ((crop.left.toDouble() * frameWidth - left) / width).toFloat(),
            ((crop.top.toDouble() * frameHeight - top) / height).toFloat(),
            ((crop.right.toDouble() * frameWidth - left) / width).toFloat(),
            ((crop.bottom.toDouble() * frameHeight - top) / height).toFloat(),
        )
}

internal data class VisionBatchRect(val left: Double, val top: Double, val right: Double, val bottom: Double) {
    fun isValid() = left.isFinite() && top.isFinite() && right.isFinite() && bottom.isFinite() &&
        left < right && top < bottom

    fun intersect(other: VisionBatchRect): VisionBatchRect? =
        VisionBatchRect(maxOf(left, other.left), maxOf(top, other.top),
            minOf(right, other.right), minOf(bottom, other.bottom)).takeIf { it.isValid() }

    fun translate(x: Int, y: Int) = VisionBatchRect(left + x, top + y, right + x, bottom + y)
}

/** Immutable copy of an axis-preserving affine transform, possibly swapping/flipping axes. */
@ConsistentCopyVisibility
internal data class VisionBatchTransform private constructor(private val swap: Boolean,
    private val sx: Double, private val sy: Double, private val tx: Double, private val ty: Double) {
    fun map(rect: VisionBatchRect, inverse: Boolean = false): VisionBatchRect? {
        if (!rect.isValid()) return null
        fun point(x: Double, y: Double): Pair<Double, Double> = if (inverse) {
            val a = (x - tx) / sx
            val b = (y - ty) / sy
            if (swap) b to a else a to b
        } else {
            (sx * (if (swap) y else x) + tx) to (sy * (if (swap) x else y) + ty)
        }
        val (x0, y0) = point(rect.left, rect.top)
        val (x1, y1) = point(rect.right, rect.bottom)
        return VisionBatchRect(minOf(x0, x1), minOf(y0, y1), maxOf(x0, x1), maxOf(y0, y1))
            .takeIf { it.isValid() }
    }

    companion object {
        fun read(m: DoubleArray): VisionBatchTransform? {
            if (m.size != 9 || m.any { !it.isFinite() } || m[6] != 0.0 || m[7] != 0.0 || m[8] != 1.0) return null
            return when {
                m[0] != 0.0 && m[4] != 0.0 && m[1] == 0.0 && m[3] == 0.0 ->
                    VisionBatchTransform(false, m[0], m[4], m[2], m[5])
                m[0] == 0.0 && m[4] == 0.0 && m[1] != 0.0 && m[3] != 0.0 ->
                    VisionBatchTransform(true, m[1], m[3], m[2], m[5])
                else -> null // A skewed rectangle's bounding box contains offscreen pixels.
            }
        }
    }
}

/** Metadata from the same open proxy that supplied the detection bitmap. */
internal data class VisionBatchAnalysis(val sensorToBuffer: VisionBatchTransform,
    val crop: VisionBatchPixelBounds, val degrees: Int) {
    fun visiblePixels(sensorToView: VisionBatchTransform, view: VisionBatchRect,
        frameWidth: Int, frameHeight: Int): VisionBatchPixelBounds? {
        if (crop.width <= 0 || crop.height <= 0 || degrees !in listOf(0, 90, 180, 270)) return null
        val rotation = VisionCameraRotation(crop.width, crop.height, degrees)
        if (rotation.width != frameWidth || rotation.height != frameHeight) return null
        val sensor = sensorToView.map(view, inverse = true) ?: return null
        val raw = sensorToBuffer.map(sensor) ?: return null
        val cropped = raw.translate(-crop.left, -crop.top)
        val upright = VisionBatchTransform.read(rotation.matrixValues.map(Float::toDouble).toDoubleArray())
            ?.map(cropped) ?: return null
        val visible = upright.intersect(VisionBatchRect(0.0, 0.0, frameWidth.toDouble(), frameHeight.toDouble()))
            ?: return null
        // Never snap an almost-integer edge outward: a float CameraX matrix can conservatively
        // cost an extra boundary pixel. Crop before any bitmap resampling.
        return VisionBatchPixelBounds(ceil(visible.left).toInt(), ceil(visible.top).toInt(),
            floor(visible.right).toInt(), floor(visible.bottom).toInt()).takeIf { it.width > 0 && it.height > 0 }
    }
}