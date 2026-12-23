package com.hermesagent.hermes_android.vision

import kotlin.math.roundToInt

data class VisionDetection(
    val label: String,
    val score: Float,
    val left: Float,
    val top: Float,
    val right: Float,
    val bottom: Float,
)

internal const val VISION_INPUT_SIZE = 320
internal const val VISION_MAX_DETECTIONS = 25
private const val MIN_DETECTION_SCORE = 0.5f

// TensorFlow's verified sparse COCO label map. Null entries preserve upstream holes.
private val COCO_LABELS = arrayOf(
    "Person", "Bicycle", "Car", "Motorcycle", "Airplane", "Bus", "Train", "Truck", "Boat", "Traffic light",
    "Fire hydrant", null, "Stop sign", "Parking meter", "Bench", "Bird", "Cat", "Dog", "Horse", "Sheep",
    "Cow", "Elephant", "Bear", "Zebra", "Giraffe", null, "Backpack", "Umbrella", null, null,
    "Handbag", "Tie", "Suitcase", "Frisbee", "Skis", "Snowboard", "Sports ball", "Kite", "Baseball bat", "Baseball glove",
    "Skateboard", "Surfboard", "Tennis racket", "Bottle", null, "Wine glass", "Cup", "Fork", "Knife", "Spoon",
    "Bowl", "Banana", "Apple", "Sandwich", "Orange", "Broccoli", "Carrot", "Hot dog", "Pizza", "Donut",
    "Cake", "Chair", "Couch", "Potted plant", "Bed", null, "Dining table", null, null, "Toilet",
    null, "TV", "Laptop", "Mouse", "Remote", "Keyboard", "Cell phone", "Microwave", "Oven", "Toaster",
    "Sink", "Refrigerator", null, "Book", "Clock", "Vase", "Scissors", "Teddy bear", "Hair drier", "Toothbrush",
)

/** The actual integer destination rectangle, reused to undo scale and padding. */
internal data class VisionLetterbox(val width: Int, val height: Int, val left: Int, val top: Int) {
    fun decode(
        boxes: Array<FloatArray>,
        classes: FloatArray,
        scores: FloatArray,
        count: Float,
    ): List<VisionDetection> {
        if (!count.isFinite() || count < 1f || count > VISION_MAX_DETECTIONS) return emptyList()
        val n = count.toInt()
        if (n.toFloat() != count || n > boxes.size || n > classes.size || n > scores.size) {
            return emptyList()
        }
        return buildList {
            for (i in 0 until n) {
                val modelClass = classes[i]
                if (!modelClass.isFinite() || modelClass < 0f || modelClass >= COCO_LABELS.size) continue
                val classIndex = modelClass.toInt()
                if (modelClass != classIndex.toFloat()) continue
                val label = COCO_LABELS[classIndex] ?: continue
                val score = scores[i]
                if (!score.isFinite() || score !in MIN_DETECTION_SCORE..1f) continue
                val box = boxes[i]
                if (box.size != 4 || box.any { !it.isFinite() } ||
                    box[0] >= box[2] || box[1] >= box[3]
                ) continue
                val y1 = unpad(box[0], top, height)
                val x1 = unpad(box[1], left, width)
                val y2 = unpad(box[2], top, height)
                val x2 = unpad(box[3], left, width)
                if (x1 >= x2 || y1 >= y2) continue
                add(VisionDetection(label, score, x1, y1, x2, y2))
            }
        }
    }

    private fun unpad(value: Float, offset: Int, extent: Int): Float =
        ((value.coerceIn(0f, 1f) * VISION_INPUT_SIZE - offset) / extent).coerceIn(0f, 1f)

    companion object {
        operator fun invoke(bitmapWidth: Int, bitmapHeight: Int): VisionLetterbox {
            require(bitmapWidth > 0 && bitmapHeight > 0) { "Invalid vision frame dimensions" }
            val scale = VISION_INPUT_SIZE.toDouble() / maxOf(bitmapWidth, bitmapHeight)
            val width = (bitmapWidth * scale).roundToInt().coerceIn(1, VISION_INPUT_SIZE)
            val height = (bitmapHeight * scale).roundToInt().coerceIn(1, VISION_INPUT_SIZE)
            return VisionLetterbox(width, height, (VISION_INPUT_SIZE - width) / 2, (VISION_INPUT_SIZE - height) / 2)
        }
    }
}
