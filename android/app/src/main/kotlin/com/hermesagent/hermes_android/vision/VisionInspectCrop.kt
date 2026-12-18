package com.hermesagent.hermes_android.vision

/** An area in upright, normalized viewport or frozen-frame coordinates. */
internal data class VisionInspectCrop(val left: Float, val top: Float, val right: Float, val bottom: Float) {
    val width get() = right - left
    val height get() = bottom - top
    val centerX get() = (left + right) / 2f
    val centerY get() = (top + bottom) / 2f

    fun withCenter(x: Float, y: Float) = at(x, y, width, height)

    // Even a full-viewport detector box cannot become a full camera frame reference.
    fun forReview() = if (width > 0.98f && height > 0.98f) withScale(0.96f) else this

    fun withScale(scale: Float): VisionInspectCrop {
        val boundedScale = scale.coerceIn(minOf(0.08f / minOf(width, height), 1f / maxOf(width, height)),
            1f / maxOf(width, height))
        return at(centerX, centerY, (width * boundedScale).coerceAtMost(1f), (height * boundedScale).coerceAtMost(1f))
    }

    companion object {
        fun around(x: Float, y: Float) = at(x, y, 0.4f, 0.4f)

        fun clipped(l: Float, t: Float, r: Float, b: Float): VisionInspectCrop? {
            if (!l.isFinite() || !t.isFinite() || !r.isFinite() || !b.isFinite()) return null
            val left = l.coerceIn(0f, 1f)
            val top = t.coerceIn(0f, 1f)
            val right = r.coerceIn(0f, 1f)
            val bottom = b.coerceIn(0f, 1f)
            return if (right > left && bottom > top) VisionInspectCrop(left, top, right, bottom) else null
        }

        private fun at(x: Float, y: Float, width: Float, height: Float): VisionInspectCrop {
            val left = (x - width / 2f).coerceIn(0f, 1f - width)
            val top = (y - height / 2f).coerceIn(0f, 1f - height)
            return VisionInspectCrop(left, top, (left + width).coerceAtMost(1f), (top + height).coerceAtMost(1f))
        }
    }
}

internal data class VisionInspectBox(val label: String, val crop: VisionInspectCrop)
internal data class VisionInspectSelection(val crop: VisionInspectCrop, val detectedLabel: String?)

internal fun visionInspectHit(x: Float, y: Float, boxes: List<VisionInspectBox>): VisionInspectBox? =
    boxes.filter { it.crop.contains(x, y) }.minByOrNull { it.crop.area }

/** Select in frozen-frame coordinates. A visible hit must confirm uniquely or be retried. */
internal fun visionInspectSelect(x: Float, y: Float, visibleHit: VisionInspectBox?,
    current: List<VisionInspectBox>, fallback: () -> VisionInspectCrop?): VisionInspectSelection? {
    val box = if (visibleHit != null) {
        current.singleOrNull { box ->
            box.label == visibleHit.label && box.crop.contains(x, y) &&
                visibleHit.crop.overlapsSignificantly(box.crop)
        } ?: return null
    } else {
        visionInspectHit(x, y, current)
    }
    return if (box != null) VisionInspectSelection(box.crop, box.label)
        else fallback()?.let { VisionInspectSelection(it, null) }
}

private val VisionInspectCrop.area get() = width * height
private fun VisionInspectCrop.contains(x: Float, y: Float) = x in left..right && y in top..bottom

private fun VisionInspectCrop.overlapsSignificantly(other: VisionInspectCrop): Boolean {
    val intersection = (minOf(right, other.right) - maxOf(left, other.left)).coerceAtLeast(0f) *
        (minOf(bottom, other.bottom) - maxOf(top, other.top)).coerceAtLeast(0f)
    // At least half the union must agree, so an unrelated nearby box (or large enclosing box) fails.
    return intersection >= 0.5f * (area + other.area - intersection)
}
