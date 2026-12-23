package com.hermesagent.hermes_android.vision

import java.nio.ByteBuffer
import kotlin.math.sqrt

internal fun writeVisionObjectEmbedderInput(pixels: IntArray, input: ByteBuffer) {
    require(pixels.isNotEmpty()) { "Object crop is empty" }
    val first = pixels[0] and 0xFFFFFF
    var hasDetail = false
    input.clear()
    for (pixel in pixels) {
        val rgb = pixel and 0xFFFFFF
        hasDetail = hasDetail || rgb != first
        // The pinned model metadata specifies RGB, mean=0 and std=255.
        input.putFloat((rgb ushr 16) / 255f)
        input.putFloat((rgb ushr 8 and 0xFF) / 255f)
        input.putFloat((rgb and 0xFF) / 255f)
    }
    require(hasDetail) { "Object crop is blank" }
    input.flip()
}

internal fun normalizeVisionObjectEmbedding(embedding: FloatArray) {
    var squaredNorm = 0.0
    for (value in embedding) {
        check(value.isFinite()) { "Object embedder returned a nonfinite value" }
        squaredNorm += value.toDouble() * value
    }
    check(squaredNorm > 0.0) { "Object embedder returned a zero vector" }
    val norm = sqrt(squaredNorm)
    for (i in embedding.indices) embedding[i] = (embedding[i] / norm).toFloat()
}
