package com.hermesagent.hermes_android.vision

import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.abs

fun main() {
    val buffer = ByteBuffer.allocateDirect(24).order(ByteOrder.nativeOrder())
    writeVisionObjectEmbedderInput(intArrayOf(0xFF0080FF.toInt(), 0xFFFF0001.toInt()), buffer)
    val first = FloatArray(6) { buffer.float }
    check(first.contentEquals(floatArrayOf(0f, 128f / 255f, 1f, 1f, 0f, 1f / 255f)))
    writeVisionObjectEmbedderInput(intArrayOf(0xFF0080FF.toInt(), 0xFFFF0001.toInt()), buffer)
    check(first.contentEquals(FloatArray(6) { buffer.float }))
    println("PASS: packed RGB [0,1] and repeat input buffer reuse")

    for (blank in listOf(intArrayOf(), intArrayOf(-1, -1), intArrayOf(0, 0),
        intArrayOf(0xFF221144.toInt(), 0xFF221144.toInt()))) {
        check(runCatching { writeVisionObjectEmbedderInput(blank, buffer) }.exceptionOrNull()
            is IllegalArgumentException)
    }
    println("PASS: empty and uniformly colored input rejection")

    val vector = floatArrayOf(3f, 0f, -4f)
    normalizeVisionObjectEmbedding(vector)
    check(vector.contentEquals(floatArrayOf(0.6f, 0f, -0.8f)))
    for (scale in listOf(Float.MAX_VALUE, Float.MIN_VALUE)) {
        val extreme = floatArrayOf(scale, scale)
        normalizeVisionObjectEmbedding(extreme)
        check(extreme.all { abs(it - 0.70710677f) <= 1e-6f })
    }
    for (invalid in listOf(floatArrayOf(), floatArrayOf(0f), floatArrayOf(Float.NaN),
        floatArrayOf(Float.POSITIVE_INFINITY))) {
        check(runCatching { normalizeVisionObjectEmbedding(invalid) }.exceptionOrNull()
            is IllegalStateException)
    }
    println("PASS: finite L2 normalization; zero and nonfinite output rejection")
}
