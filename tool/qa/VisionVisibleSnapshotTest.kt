package com.hermesagent.hermes_android.vision

import kotlin.math.abs

fun main() {
    val full = VisionPreviewRect(0, 0, 300, 180)
    val visible = VisionPreviewRect(30, 20, 270, 140)
    check(VisionVisibleSnapshot.select(300, 180, 300, 180, full)?.crop == full)
    val snapshot = checkNotNull(VisionVisibleSnapshot.select(300, 180, 300, 180, visible))
    check(snapshot.crop == visible && snapshot.crop.width == 240 && snapshot.crop.height == 120)
    // CameraX 1.5.3 can return a raw texture bitmap if the display transform is not ready.
    check(VisionVisibleSnapshot.select(300, 180, 640, 480, visible) == null)
    check(VisionVisibleSnapshot.select(300, 180, 300, 180, VisionPreviewRect(-20, 180, 340, 200)) == null)
    check(VisionVisibleSnapshot.select(300, 180, 300, 180, VisionPreviewRect(-20, -1, 340, 200))?.crop == full)
    check(snapshot.focus(VisionPreviewTap(29.9f, 50f)) == null)
    check(snapshot.focus(VisionPreviewTap(270f, 50f)) == null)
    check(snapshot.focus(VisionPreviewTap(Float.NaN, 50f)) == null)
    val center = checkNotNull(snapshot.focus(VisionPreviewTap(150f, 90f)))
    check(center.first == 0.5f && abs(center.second - 70f / 120f) < 0.0001f)

    val frameA = intArrayOf(0xffaa0000.toInt(), 0xff0000aa.toInt()) // Person shown at touch-down.
    val frameB = intArrayOf(0xff003300.toInt(), 0xff330033.toInt()) // Queued before readback, now a chair.
    val freeze = VisionFrozenReview<IntArray, Pair<IntArray, String>>(frameB)
    val staleFocus = snapshot.focus(VisionPreviewTap(90f, 50f))
    check(staleFocus == (0.25f to 0.25f)) { "Keep B available for a manual crop of the tapped area" }
    check(freeze.pixels === frameB && !freeze.pixels.contentEquals(frameA))
    val detectB = freeze.pixels.copyOf() to "Chair"
    check(freeze.claim() == null) // No rendered frame and no inference.
    check(freeze.complete(detectB))
    check(freeze.claim() == null) // Inference before B's draw does not make review available.
    freeze.markSubmitted()
    check(freeze.isReady)
    val opened = checkNotNull(freeze.claim()) // Separate user action; review pixels are exactly B.
    check(opened.first.contentEquals(frameB) && opened.second == "Chair")
    check(freeze.claim() == null && !freeze.complete(detectB))

    val cancelled = VisionFrozenReview<IntArray, String>(frameB)
    cancelled.markSubmitted()
    check(cancelled.claim() == null) // Draw before inference is also safe.
    check(cancelled.cancel() == null)
    check(!cancelled.complete("late result") && cancelled.claim() == null)
    val cancelPrepared = VisionFrozenReview<IntArray, String>(frameB)
    check(cancelPrepared.complete("prepared copy"))
    check(cancelPrepared.cancel() == "prepared copy")
    cancelPrepared.markSubmitted()
    check(cancelPrepared.claim() == null)

    val limits = VisionSnapshotLimits
    check(limits.fitViewport(1080, 1430) == (1080 to 1430))
    check(limits.fitViewport(0, 1430) == (0 to 0))
    check(limits.canReadBack(1080, 1430, 1920, 1080))
    check(!limits.canReadBack(1080, 1430, 4096, 3072)) // Raw texture alone is too large.
    check(!limits.canReadBack(7680, 7616, 1920, 1080)) // >223 MiB if allocated as ARGB.
    check(!limits.canReadBack(2048, 1200, 1920, 1080)) // Area alone is too large.
    check(!limits.canReadBack(2049, 400, 1920, 1080)) // Edge alone is too long.
    check(limits.acceptRaw(2048, 1024) && !limits.acceptRaw(2048, 1025))
    for ((w, h) in listOf(7680 to 7616, 7616 to 7680, 100_000 to 100,
        Int.MAX_VALUE to Int.MAX_VALUE, 1 to Int.MAX_VALUE, 1024 to 2049)) {
        val (fitW, fitH) = limits.fitViewport(w, h)
        check(fitW <= w && fitH <= h && limits.canReadBack(fitW, fitH, 640, 480))
    }
    check(!visionSnapshotPixelHasSignal(0)) // Untouched ARGB buffer from failed TextureView read.
    check(!visionSnapshotPixelHasSignal(0xff000000.toInt())) // Also reject opaque black.
    check(visionSnapshotPixelHasSignal(0xff000001.toInt())) // Preserve very dark, valid pixels.
}
