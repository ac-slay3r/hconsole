package com.hermesagent.hermes_android.vision

import android.content.Context
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Rect
import java.io.FileInputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.channels.FileChannel
import org.tensorflow.lite.DataType
import org.tensorflow.lite.Interpreter
import org.tensorflow.lite.InterpreterApi
import org.tensorflow.lite.Tensor

/** Local CPU feature extraction for an object crop. Create and use off the UI thread. */
class VisionObjectEmbedder(context: Context) : AutoCloseable {
    private val frame = Bitmap.createBitmap(INPUT_SIDE, INPUT_SIDE, Bitmap.Config.ARGB_8888)
    private val canvas = Canvas(frame)
    private val target = Rect(0, 0, INPUT_SIDE, INPUT_SIDE)
    private val paint = Paint(Paint.FILTER_BITMAP_FLAG)
    private val pixels = IntArray(INPUT_SIDE * INPUT_SIDE)
    private val input = ByteBuffer.allocateDirect(pixels.size * 3 * Float.SIZE_BYTES).order(ByteOrder.nativeOrder())
    private var interpreter: Interpreter? = openInterpreter(context)

    /** Returns a new L2-unit vector; throws for a recycled, hardware, or flat-color image. */
    @Synchronized
    fun embed(bitmap: Bitmap): FloatArray {
        val engine = checkNotNull(interpreter) { "Vision object embedder is closed" }
        require(!bitmap.isRecycled) { "Cannot embed a recycled bitmap" }
        require(bitmap.config != Bitmap.Config.HARDWARE) { "Object embedding requires a software bitmap" }
        try {
            // Resize the entire user-selected crop and composite transparent pixels on black.
            frame.eraseColor(Color.BLACK)
            canvas.drawBitmap(bitmap, null, target, paint)
            frame.getPixels(pixels, 0, INPUT_SIDE, 0, 0, INPUT_SIDE, INPUT_SIDE)
            writeVisionObjectEmbedderInput(pixels, input)
            val feature = FloatArray(EMBEDDING_SIZE)
            engine.run(input, arrayOf(feature))
            normalizeVisionObjectEmbedding(feature)
            return feature
        } finally {
            frame.eraseColor(Color.BLACK)
            pixels.fill(0)
            input.clear()
            while (input.remaining() >= Long.SIZE_BYTES) input.putLong(0L)
        }
    }

    @Synchronized
    override fun close() {
        val engine = interpreter ?: return
        interpreter = null
        try {
            engine.close()
        } finally {
            frame.recycle()
        }
    }

    companion object {
        const val MODEL_VERSION = "mediapipe-mobilenet-v3-small-float32-v1"
        const val EMBEDDING_SIZE = 1024

        private const val INPUT_SIDE = 224
        private const val MODEL_PATH = "vision/object_embedder.tflite"
        private const val MODEL_BYTES = 4_117_670L

        private fun openInterpreter(context: Context): Interpreter {
            // .tflite assets are stored uncompressed. Map only this asset's span, not the APK.
            val model = context.assets.openFd(MODEL_PATH).use { asset ->
                check(asset.length == MODEL_BYTES) { "Unexpected bundled object embedder size" }
                FileInputStream(asset.fileDescriptor).use { file ->
                    file.channel.map(FileChannel.MapMode.READ_ONLY, asset.startOffset, asset.length)
                        .order(ByteOrder.nativeOrder())
                }
            }
            val options = Interpreter.Options()
                .setRuntime(InterpreterApi.Options.TfLiteRuntime.FROM_APPLICATION_ONLY)
                .setUseXNNPACK(true)
                .setNumThreads(2)
            val engine = Interpreter(model, options)
            try {
                engine.allocateTensors()
                check(engine.inputTensorCount == 1 && engine.outputTensorCount == 1) {
                    "Unexpected object embedder tensor count"
                }
                engine.getInputTensor(0).requireSpec("serving_default_inputs:0", 1, INPUT_SIDE, INPUT_SIDE, 3)
                engine.getOutputTensor(0).requireSpec("StatefulPartitionedCall:0", 1, EMBEDDING_SIZE)
            } catch (failure: Throwable) {
                engine.close()
                throw failure
            }
            return engine
        }

        private fun Tensor.requireSpec(name: String, vararg dimensions: Int) {
            check(name() == name && dataType() == DataType.FLOAT32 && shape().contentEquals(dimensions)) {
                "Unexpected object embedder tensor contract"
            }
        }
    }
}
