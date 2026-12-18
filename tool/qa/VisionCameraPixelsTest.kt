package com.hermesagent.hermes_android.vision

import java.nio.ByteBuffer
import kotlin.math.abs

// Run on the host against the actual stride-copy and clockwise affine implementation.
fun main() {
    val source = ByteBuffer.allocateDirect(5 + 20 * 3)
    for (index in 0 until source.capacity()) source.put(index, index.toByte())
    source.position(5)
    val packer = VisionCameraRgbaCrop()
    fun bytes(buffer: ByteBuffer) = List(buffer.remaining()) { buffer.get().toInt() }
    check(bytes(packer.read(source, 20, 4, 1, 1, 2, 2, 8)) == (29..36).toList() + (49..56).toList())
    check(source.position() == 5 && source.limit() == source.capacity())
    check(bytes(packer.read(source, 20, 4, 0, 0, 5, 2, 20)) == (5..44).toList())
    source.limit(57) // final row does not have trailing padding
    check(bytes(packer.read(source, 20, 4, 1, 1, 2, 2, 8)).last() == 56)
    check(runCatching { packer.read(source, 20, 4, 1, 1, 3, 2, 12) }.isFailure)
    check(runCatching { packer.read(source, 20, 3, 0, 0, 2, 2, 8) }.isFailure)

    val expected = mapOf(0 to (0f to 0f), 90 to (70f to 0f), 180 to (110f to 70f), 270 to (0f to 110f))
    for ((rotation, expectedOrigin) in expected) {
        val affine = VisionCameraRotation(110, 70, rotation)
        val m = affine.matrixValues
        fun map(x: Float, y: Float) = (m[0] * x + m[1] * y + m[2]) to (m[3] * x + m[4] * y + m[5])
        check(map(0f, 0f) == expectedOrigin)
        val corners = listOf(map(0f, 0f), map(110f, 0f), map(0f, 70f), map(110f, 70f)).toSet()
        check(corners == setOf(0f to 0f, affine.width.toFloat() to 0f,
            0f to affine.height.toFloat(), affine.width.toFloat() to affine.height.toFloat()))
        val interior = map(33f, 14f)
        val expectedInterior = when (rotation) {
            0 -> 0.3f to 0.2f
            90 -> 0.8f to 0.3f
            180 -> 0.7f to 0.8f
            else -> 0.2f to 0.7f
        }
        check(abs(interior.first / affine.width - expectedInterior.first) < 1e-6)
        check(abs(interior.second / affine.height - expectedInterior.second) < 1e-6)
    }
    println("Vision camera: padded/unpadded/truncated ROI and all four crop orientations passed")
}
