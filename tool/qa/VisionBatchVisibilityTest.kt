package com.hermesagent.hermes_android.vision

fun main() {
    // 640x480 analysis and 160x120 preview over the same sensor area. The independently
    // rounded raw crops are [123,518) and [31,129), respectively, before scaling to the view.
    val sensorToBuffer = checkNotNull(VisionBatchTransform.read(doubleArrayOf(4.0, 0.0, 0.0,
        0.0, 4.0, 0.0, 0.0, 0.0, 1.0)))
    val analysis = VisionBatchAnalysis(sensorToBuffer, VisionBatchPixelBounds(123, 0, 518, 480), 0)
    val scale = 395.0 / 98
    val previewValues = doubleArrayOf(scale, 0.0, -31 * scale, 0.0, 4.0, 0.0, 0.0, 0.0, 1.0)
    val sensorToView = checkNotNull(VisionBatchTransform.read(previewValues))
    val view = VisionBatchRect(0.0, 0.0, 395.0, 480.0)
    val rounded = checkNotNull(analysis.visiblePixels(sensorToView, view, 395, 480))
    check(rounded == VisionBatchPixelBounds(1, 0, 393, 480)) { "Independent crops overlapped at $rounded" }
    val rightEdge = VisionInspectCrop(388f / 395, 0f, 394f / 395, 1f)
    check(rounded.rebase(rightEdge, 395, 480)?.right == 1f && rounded.right - 1 == 392) {
        "The edge object's crop must end at column 392, even after outward crop rounding"
    }
    val cameraFloat = checkNotNull(VisionBatchTransform.read(DoubleArray(9) { previewValues[it].toFloat().toDouble() }))
    val cameraBounds = checkNotNull(analysis.visiblePixels(cameraFloat, view, 395, 480))
    check(cameraBounds.left >= 1 && cameraBounds.right <= 393) { "Float coefficients must never add an edge pixel" }
    check(analysis.copy(degrees = 90).visiblePixels(sensorToView, view, 480, 395) ==
        VisionBatchPixelBounds(0, 1, 480, 393))
    check(analysis.copy(degrees = 180).visiblePixels(sensorToView, view, 395, 480) ==
        VisionBatchPixelBounds(2, 0, 394, 480))
    check(analysis.copy(degrees = 270).visiblePixels(sensorToView, view, 480, 395) ==
        VisionBatchPixelBounds(0, 2, 480, 394))
    check(analysis.copy(degrees = 45).visiblePixels(sensorToView, view, 395, 480) == null)
    check(analysis.visiblePixels(sensorToView, view, 480, 395) == null)
    check(analysis.visiblePixels(sensorToView, VisionBatchRect(1.0, 2.1, 395.0, 476.9), 395, 480) ==
        VisionBatchPixelBounds(2, 3, 393, 476))
    for ((index, bad) in listOf(0 to 0.0, 0 to Double.NaN, 1 to 0.1, 2 to Double.POSITIVE_INFINITY,
        6 to 0.0001, 8 to 0.0)) {
        check(VisionBatchTransform.read(previewValues.copyOf().apply { this[index] = bad }) == null)
    }

    val display = VisionBatchRect(0.0, 0.0, 100.0, 100.0)
    val centerFill = doubleArrayOf(1.0, 0.0, -50.25, 0.0, 1.0, 0.25, 0.0, 0.0, 1.0)
    val identity = checkNotNull(VisionBatchTransform.read(doubleArrayOf(1.0, 0.0, 0.0,
        0.0, 1.0, 0.0, 0.0, 0.0, 1.0)))
    val uncropped = VisionBatchAnalysis(identity, VisionBatchPixelBounds(0, 0, 200, 100), 0)
    val visible = checkNotNull(uncropped.visiblePixels(checkNotNull(VisionBatchTransform.read(centerFill)),
        display, 200, 100))
    check(visible == VisionBatchPixelBounds(51, 0, 150, 99)) {
        "Only entire image pixels in the inverse-mapped display rectangle may reach review: $visible"
    }
    val partial = VisionInspectCrop(0.1f, 0.2f, 0.5f, 1f)
    val rebased = checkNotNull(visible.rebase(partial, 200, 100))
    check(rebased.left == 0f && rebased.bottom == 1f && rebased.right < 1f && rebased.top > 0f)
    check(visible.rebase(VisionInspectCrop(0f, 0f, 0.25f, 1f), 200, 100) == null) { "Entirely offscreen box" }
    check(visible.rebase(VisionInspectCrop(0.2f, 0.1f, 0.28f, 1f), 200, 100) != null) {
        "A partly visible person must still be present for overlap testing"
    }

    val clippedDisplay = VisionBatchRect(20.0, 10.0, 90.0, 95.0)
    val rotated = checkNotNull(VisionBatchTransform.read(doubleArrayOf(0.0, -1.0, 100.0,
        1.0, 0.0, 0.0, 0.0, 0.0, 1.0)))
    check(uncropped.visiblePixels(rotated, clippedDisplay, 200, 100) == VisionBatchPixelBounds(10, 10, 95, 80))
    check(display.intersect(VisionBatchRect(-5.0, 15.0, 75.0, 120.0)) == VisionBatchRect(0.0, 15.0, 75.0, 100.0))
    check(display.intersect(VisionBatchRect(100.0, 0.0, 101.0, 1.0)) == null)
    check(uncropped.visiblePixels(identity, display.translate(300, 0), 200, 100) == null)
    println("Batch visible-preview fixtures passed")
}