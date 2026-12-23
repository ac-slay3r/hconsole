package com.hermesagent.hermes_android.vision

import android.content.Context
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Rect
import java.nio.ByteBuffer
import java.nio.ByteOrder
import org.tensorflow.lite.DataType
import org.tensorflow.lite.Interpreter
import org.tensorflow.lite.InterpreterApi
import org.tensorflow.lite.Tensor

/** CPU-only inference on software bitmaps. Call off the UI thread. */
class VisionDetector(context: Context) : AutoCloseable {
    private val frame = Bitmap.createBitmap(VISION_INPUT_SIZE, VISION_INPUT_SIZE, Bitmap.Config.ARGB_8888)
    private val canvas = Canvas(frame)
    private val destination = Rect()
    private val paint = Paint(Paint.FILTER_BITMAP_FLAG)
    private val pixels = IntArray(VISION_INPUT_SIZE * VISION_INPUT_SIZE)
    private val input = ByteBuffer.allocateDirect(pixels.size * 3).order(ByteOrder.nativeOrder())
    private val inputs: Array<Any> = arrayOf(input)
    private val boxes = arrayOf(Array(VISION_MAX_DETECTIONS) { FloatArray(4) })
    private val classes = arrayOf(FloatArray(VISION_MAX_DETECTIONS))
    private val scores = arrayOf(FloatArray(VISION_MAX_DETECTIONS))
    private val count = FloatArray(1)
    private val outputs = mapOf<Int, Any>(0 to boxes, 1 to classes, 2 to scores, 3 to count)
    private var interpreter: Interpreter? = openInterpreter(context)

    @Synchronized
    fun detect(bitmap: Bitmap): List<VisionDetection> {
        val engine = checkNotNull(interpreter) { "Vision detector is closed" }
        if (bitmap.isRecycled || bitmap.config == Bitmap.Config.HARDWARE) return emptyList()
        val layout = VisionLetterbox(bitmap.width, bitmap.height)
        destination.set(layout.left, layout.top, layout.left + layout.width, layout.top + layout.height)
        frame.eraseColor(Color.BLACK)
        canvas.drawBitmap(bitmap, null, destination, paint)
        frame.getPixels(pixels, 0, VISION_INPUT_SIZE, 0, 0, VISION_INPUT_SIZE, VISION_INPUT_SIZE)
        input.clear()
        for (pixel in pixels) {
            input.put((pixel ushr 16).toByte())
            input.put((pixel ushr 8).toByte())
            input.put(pixel.toByte())
        }
        input.rewind()
        engine.runForMultipleInputsOutputs(inputs, outputs)
        return layout.decode(boxes[0], classes[0], scores[0], count[0])
    }

    @Synchronized
    override fun close() {
        val engine = interpreter ?: return
        interpreter = null
        try {
            engine.close()
        } finally {
            frame.recycle()
            pixels.fill(0)
            input.clear()
            while (input.hasRemaining()) input.put(0)
            for (box in boxes[0]) box.fill(0f)
            classes[0].fill(0f)
            scores[0].fill(0f)
            count.fill(0f)
        }
    }

    private companion object {
        const val MODEL_PATH = "vision/efficientdet_lite0_detection.tflite"
        const val MODEL_BYTES = 4_561_184

        fun openInterpreter(context: Context): Interpreter {
            // Load directly into bounded memory; compressed APK assets also work.
            val model = ByteBuffer.allocateDirect(MODEL_BYTES).order(ByteOrder.nativeOrder())
            context.assets.open(MODEL_PATH).use { stream ->
                val chunk = ByteArray(16 * 1024)
                while (model.hasRemaining()) {
                    val length = stream.read(chunk, 0, minOf(chunk.size, model.remaining()))
                    check(length > 0) { "Truncated bundled vision model" }
                    model.put(chunk, 0, length)
                }
                check(stream.read() == -1) { "Unexpected bundled vision model size" }
            }
            model.rewind()
            val options = Interpreter.Options()
                .setRuntime(InterpreterApi.Options.TfLiteRuntime.FROM_APPLICATION_ONLY)
                .setUseXNNPACK(true)
                .setNumThreads(2)
            val engine = Interpreter(model, options)
            try {
                engine.allocateTensors()
                check(engine.inputTensorCount == 1 && engine.outputTensorCount == 4) {
                    "Unexpected vision model tensor count"
                }
                engine.getInputTensor(0).requireSpec(
                    "serving_default_images:0", DataType.UINT8, 1, VISION_INPUT_SIZE, VISION_INPUT_SIZE, 3,
                )
                engine.getOutputTensor(0).requireSpec("StatefulPartitionedCall:3", DataType.FLOAT32, 1, VISION_MAX_DETECTIONS, 4)
                engine.getOutputTensor(1).requireSpec("StatefulPartitionedCall:2", DataType.FLOAT32, 1, VISION_MAX_DETECTIONS)
                engine.getOutputTensor(2).requireSpec("StatefulPartitionedCall:1", DataType.FLOAT32, 1, VISION_MAX_DETECTIONS)
                engine.getOutputTensor(3).requireSpec("StatefulPartitionedCall:0", DataType.FLOAT32, 1)
            } catch (failure: Throwable) {
                engine.close()
                throw failure
            }
            return engine
        }

        fun Tensor.requireSpec(name: String, type: DataType, vararg dimensions: Int) {
            check(name() == name && dataType() == type && shape().contentEquals(dimensions)) {
                "Unexpected vision model tensor contract"
            }
        }
    }
}
