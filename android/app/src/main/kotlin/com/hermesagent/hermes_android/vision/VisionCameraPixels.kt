package com.hermesagent.hermes_android.vision

import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Matrix
import android.graphics.PixelFormat
import androidx.camera.core.ImageProxy

/** Worker-confined camera pixels; no proxy buffer is kept beyond read(). */
internal class VisionCameraPixels : AutoCloseable {
    private val packing = VisionCameraRgbaCrop()
    private var cropped: Bitmap? = null
    private var upright: Bitmap? = null
    private val canvas = Canvas()
    private val matrix = Matrix()
    private var lastDegrees = -1

    fun read(image: ImageProxy): Bitmap {
        require(image.format == PixelFormat.RGBA_8888)
        val crop = image.cropRect
        require(crop.left >= 0 && crop.top >= 0 && crop.right <= image.width && crop.bottom <= image.height)
        val width = crop.width()
        val height = crop.height()
        val degrees = image.imageInfo.rotationDegrees
        val old = cropped
        val inputChanged = old == null || old.width != width || old.height != height
        val input = reuse(old, width, height).also { cropped = it }
        val plane = image.planes.single()
        input.copyPixelsFromBuffer(packing.read(plane.buffer, plane.rowStride, plane.pixelStride,
            crop.left, crop.top, width, height, input.rowBytes))
        if (degrees == 0) return input
        if (inputChanged || lastDegrees != degrees || upright == null) {
            val rotation = VisionCameraRotation(width, height, degrees)
            canvas.setBitmap(null)
            upright = reuse(upright, rotation.width, rotation.height)
            canvas.setBitmap(upright)
            matrix.setValues(rotation.matrixValues)
            lastDegrees = degrees
        }
        canvas.drawBitmap(input, matrix, null)
        return requireNotNull(upright)
    }

    private fun reuse(existing: Bitmap?, width: Int, height: Int): Bitmap {
        if (existing != null && existing.width == width && existing.height == height) return existing
        existing?.recycle()
        return Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888).apply {
            // CameraX writes opaque RGBA; use replacement, not source-over accumulation.
            setHasAlpha(false)
        }
    }

    override fun close() {
        canvas.setBitmap(null)
        cropped?.recycle()
        upright?.recycle()
        cropped = null
        upright = null
        lastDegrees = -1
        packing.clear()
    }
}
