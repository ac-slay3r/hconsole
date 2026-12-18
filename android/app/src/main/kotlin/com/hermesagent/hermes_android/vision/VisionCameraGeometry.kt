package com.hermesagent.hermes_android.vision

import java.nio.ByteBuffer

/** Stride-aware region copy. Output is valid until the next read on this worker. */
internal class VisionCameraRgbaCrop {
    private var scratch: ByteBuffer? = null

    fun read(source: ByteBuffer, rowStride: Int, pixelStride: Int,
        x: Int, y: Int, width: Int, height: Int, destinationStride: Int): ByteBuffer {
        require(pixelStride == 4 && x >= 0 && y >= 0 && width > 0 && height > 0)
        val rowLength = Math.multiplyExact(width, pixelStride)
        require((x.toLong() + width) * pixelStride <= rowStride && destinationStride >= rowLength)
        val first = source.position() + y.toLong() * rowStride + x.toLong() * pixelStride
        val last = first + (height - 1L) * rowStride + rowLength
        require(last <= source.limit())
        val input = source.duplicate()
        if (rowLength == rowStride && rowLength == destinationStride) {
            input.position(first.toInt()).limit(last.toInt())
            return input
        }
        val needed = Math.multiplyExact(destinationStride, height)
        val output = scratch?.takeIf { it.capacity() >= needed }
            ?: ByteBuffer.allocateDirect(needed).also { scratch = it }
        output.clear()
        output.limit(needed)
        repeat(height) { row ->
            val offset = (first + row.toLong() * rowStride).toInt()
            input.limit(offset + rowLength)
            input.position(offset)
            output.position(row * destinationStride)
            output.put(input)
        }
        output.position(0)
        return output
    }

    fun clear() { scratch = null }
}

/** Clockwise buffer rotation about the crop, translated to an origin of (0, 0). */
internal class VisionCameraRotation(rawWidth: Int, rawHeight: Int, degrees: Int) {
    val width = if (degrees == 90 || degrees == 270) rawHeight else rawWidth
    val height = if (degrees == 90 || degrees == 270) rawWidth else rawHeight
    private val w = rawWidth.toFloat()
    private val h = rawHeight.toFloat()
    val matrixValues = when (degrees) {
        0 -> floatArrayOf(1f, 0f, 0f, 0f, 1f, 0f, 0f, 0f, 1f)
        90 -> floatArrayOf(0f, -1f, h, 1f, 0f, 0f, 0f, 0f, 1f)
        180 -> floatArrayOf(-1f, 0f, w, 0f, -1f, h, 0f, 0f, 1f)
        270 -> floatArrayOf(0f, 1f, 0f, -1f, 0f, w, 0f, 0f, 1f)
        else -> error("Unsupported camera rotation")
    }
}
