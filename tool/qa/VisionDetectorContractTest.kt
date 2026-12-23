package com.hermesagent.hermes_android.vision

import kotlin.math.abs

/** Host JVM contract tests: compile together with VisionDetectionGeometry.kt. */
fun main() {
    fun eq(expected: Float, actual: Float) = check(abs(expected - actual) < 0.00001f) {
        "Expected $expected, found $actual"
    }
    val wide = VisionLetterbox(640, 320)
    check(wide == VisionLetterbox(320, 160, 0, 80))
    val tall = VisionLetterbox(320, 640)
    check(tall == VisionLetterbox(160, 320, 80, 0))
    val odd = VisionLetterbox(7, 3)
    check(odd == VisionLetterbox(320, 137, 0, 91))
    check(VisionLetterbox(Int.MAX_VALUE, 1).height == 1)

    fun decode(
        transform: VisionLetterbox,
        boxes: Array<FloatArray>,
        classes: FloatArray = FloatArray(boxes.size),
        scores: FloatArray = FloatArray(boxes.size) { 0.9f },
        count: Float = boxes.size.toFloat(),
    ) = transform.decode(boxes, classes, scores, count)

    val clippedWide = decode(wide, arrayOf(floatArrayOf(0.2f, -0.2f, 0.6f, 0.75f))).single()
    check(clippedWide.label == "Person")
    eq(0.9f, clippedWide.score)
    eq(0f, clippedWide.left)
    eq(0f, clippedWide.top)
    eq(0.75f, clippedWide.right)
    eq(0.7f, clippedWide.bottom)

    val clippedTall = decode(tall, arrayOf(floatArrayOf(0.2f, 0.35f, 1.25f, 0.65f))).single()
    eq(0.2f, clippedTall.left)
    eq(0.2f, clippedTall.top)
    eq(0.8f, clippedTall.right)
    eq(1f, clippedTall.bottom)

    val fullOdd = decode(odd, arrayOf(floatArrayOf(91f / 320f, 0f, 228f / 320f, 1f))).single()
    eq(0f, fullOdd.top)
    eq(1f, fullOdd.bottom)
    val full = arrayOf(floatArrayOf(0f, 0f, 1f, 1f))
    check(decode(wide, full, floatArrayOf(0f), floatArrayOf(0.50f)).size == 1)
    check(decode(wide, full, floatArrayOf(1f)).single().label == "Bicycle")
    check(decode(wide, full, floatArrayOf(12f)).single().label == "Stop sign")
    check(decode(wide, full, floatArrayOf(89f)).single().label == "Toothbrush")
    for (clazz in listOf(11f, 25f, 82f, 90f, -1f, 0.1f, Float.NaN, Float.POSITIVE_INFINITY)) {
        check(decode(wide, full, floatArrayOf(clazz)).isEmpty())
    }
    for (score in listOf(0.49f, 1.01f, -0.1f, Float.NaN, Float.POSITIVE_INFINITY)) {
        check(decode(wide, full, scores = floatArrayOf(score)).isEmpty())
    }
    for (count in listOf(-1f, 0f, 0.5f, 2f, Float.NaN, Float.POSITIVE_INFINITY, Float.MAX_VALUE)) {
        check(decode(wide, full, count = count).isEmpty())
    }
    for (box in listOf(
        floatArrayOf(0f, 0f, 0.2f, 1f), // Entirely in padding.
        floatArrayOf(0.7f, 0.2f, 0.3f, 0.8f), // Inverted.
        floatArrayOf(0f, 1.1f, 1f, 2f), // Entirely outside the frame.
        floatArrayOf(0f, 0f, Float.POSITIVE_INFINITY, 1f),
        floatArrayOf(0f, 0f, 1f, Float.NaN),
        floatArrayOf(0f, 0f, 1f),
    )) check(decode(wide, arrayOf(box)).isEmpty())
    val boxes = Array(25) { full[0] }
    check(decode(wide, boxes).size == 25)
    check(decode(wide, boxes, count = 1f).size == 1)
    check(decode(wide, Array(26) { full[0] }).isEmpty())
    check(decode(wide, boxes, classes = FloatArray(24)).isEmpty())
    println("PASS: vision letterbox, clipping, validated count/score/coordinates, sparse COCO labels")
}
