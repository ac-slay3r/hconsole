package com.hermesagent.hermes_android.vision

import kotlin.math.abs

fun main() {
    val outer = VisionInspectCrop(0.1f, 0.1f, 0.9f, 0.9f)
    val inner = VisionInspectCrop(0.3f, 0.3f, 0.5f, 0.7f)
    val visible = listOf(VisionInspectBox("Person", outer), VisionInspectBox("Cup", inner))
    check(visionInspectHit(0.4f, 0.4f, visible) == visible[1])
    check(visionInspectHit(0.5f, 0.5f, emptyList()) == null)
    check(visionInspectHit(0f, 1f, visible) == null)
    val edge = VisionInspectCrop.around(0f, 1f)
    check(edge.left == 0f && edge.bottom == 1f && abs(edge.width - 0.4f) < 0.001f)
    val moved = inner.withCenter(1f, 0f)
    check(moved.right == 1f && moved.top == 0f && abs(moved.height - inner.height) < 0.001f)
    val tiny = inner.withScale(0.01f)
    check(tiny.width >= 0.079f && tiny.height >= tiny.width)
    val large = inner.withScale(100f)
    check(large.left >= 0f && large.top >= 0f && large.right <= 1f && large.bottom <= 1f)
    check(VisionInspectCrop.clipped(1.2f, 0f, 2f, 0.5f) == null)
    check(VisionInspectCrop.clipped(-1f, 0f, 0.5f, 0.5f)?.left == 0f)
    val full = VisionInspectCrop(0f, 0f, 1f, 1f).forReview()
    check(full.left > 0f && full.top > 0f && full.right < 1f && full.bottom < 1f)
    check(inner.forReview() == inner)

    // With no visible hit, prefer the tightest fresh box under the source-space tap.
    val fresh = visionInspectSelect(0.4f, 0.4f, null, visible) { error("Detected object must win") }
    check(fresh?.crop == inner && fresh.detectedLabel == "Cup")
    val fallback = visionInspectSelect(0f, 1f, null, visible) { edge }
    check(fallback?.crop == edge && fallback.detectedLabel == null)
    check(visionInspectSelect(0f, 1f, null, visible) { null } == null)

    // All coordinates are from the same fixed viewport, mapped into the current source.
    val old = VisionInspectBox("Cup", inner)
    val stationary = VisionInspectBox("Cup", VisionInspectCrop(0.31f, 0.3f, 0.51f, 0.71f))
    val movedAway = VisionInspectBox("Cup", VisionInspectCrop(0.6f, 0.3f, 0.8f, 0.7f))
    val holdsTapButMoved = VisionInspectBox("Cup", VisionInspectCrop(0.39f, 0.3f, 0.61f, 0.7f))
    fun confirmed(x: Float, vararg boxes: VisionInspectBox) =
        visionInspectSelect(x, 0.4f, old, boxes.toList()) { error("A visible hit must not fall back") }
    val confirmed = confirmed(0.4f, stationary)
    check(confirmed?.crop == stationary.crop && confirmed.detectedLabel == "Cup")
    check(confirmed(0.4f, movedAway) == null)
    check(confirmed(0.4f, holdsTapButMoved) == null)
    check(confirmed(0.4f, stationary.copy(label = "Bottle")) == null)
    check(confirmed(0.4f) == null)
    check(confirmed(0.305f, stationary) == null)
    check(confirmed(0.4f, stationary, old) == null)
}
