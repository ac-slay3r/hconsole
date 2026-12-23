package com.hermesagent.hermes_android.vision

// Minimal JVM ports for the Android UI's matchCrop worker. The Python runner
// inserts the real method, not a second implementation of recognition gating.
internal class Bitmap {
    fun recycle() = Unit
}

internal class CropImage {
    fun copyCrop(@Suppress("UNUSED_PARAMETER") crop: VisionInspectCrop): Bitmap? = Bitmap()
}

internal enum class VisionCaptureKind { PERSON, OBJECT, UNKNOWN }
internal data class VisionCaptureEntry(val kind: VisionCaptureKind, val detectedLabel: String?, val overlapsPerson: Boolean)
internal data class VisionObjectEntry(val name: String)
internal data class VisionObjectMatch(val name: String)
internal class Library {
    fun entries(): List<VisionObjectEntry> = emptyList()
    fun match(@Suppress("UNUSED_PARAMETER") vector: FloatArray): VisionObjectMatch? = null
}
internal class VisionDetector(private val fixture: Fixture) : AutoCloseable {
    fun detect(@Suppress("UNUSED_PARAMETER") bitmap: Bitmap): List<VisionDetection> = fixture.detections
    override fun close() = Unit
}
internal class VisionObjectEmbedder(private val fixture: Fixture) : AutoCloseable {
    fun embed(@Suppress("UNUSED_PARAMETER") bitmap: Bitmap): FloatArray {
        fixture.embeddings++
        return floatArrayOf(1f)
    }
    override fun close() = Unit
}
internal class Fixture(val detections: List<VisionDetection>) {
    var embeddings = 0
}
internal data class Reference(val crop: VisionInspectCrop, val vector: FloatArray, val entries: List<VisionObjectEntry>)
internal class Review(val savedCapture: VisionCaptureEntry, val detectedLabel: String? = savedCapture.detectedLabel) {
    val crop = VisionInspectCrop(0f, 0f, 1f, 1f)
    val personRegions = emptyList<VisionInspectCrop>()
    val image = CropImage()
    var message = ""
    var reference: Reference? = null
    var retry = false
}

private fun detection(label: String) = VisionDetection(label, .9f, .1f, .1f, .8f, .8f)

fun main() {
    val objectEntry = VisionCaptureEntry(VisionCaptureKind.OBJECT, "Cup", false)
    val personEntry = objectEntry.copy(kind = VisionCaptureKind.PERSON, detectedLabel = "Person")
    val scenarios = listOf(
        Triple("unadjusted matching object", Review(objectEntry), listOf(detection("cup")) to 1),
        Triple("old edit moved to blank and cleared label", Review(objectEntry, null), emptyList<VisionDetection>() to 0),
        Triple("blank saved pixels", Review(objectEntry), emptyList<VisionDetection>() to 0),
        Triple("mismatched object", Review(objectEntry), listOf(detection("Bottle")) to 0),
        Triple("ambiguous same-class objects", Review(objectEntry), listOf(detection("Cup"), detection("Cup")) to 0),
        Triple("other object in crop", Review(objectEntry), listOf(detection("Cup"), detection("Book")) to 0),
        Triple("person detected in crop", Review(objectEntry), listOf(detection("Cup"), detection("pErSoN")) to 0),
        Triple("unclassified crop", Review(objectEntry.copy(kind = VisionCaptureKind.UNKNOWN)), listOf(detection("Cup")) to 0),
        Triple("person capture", Review(personEntry), listOf(detection("Cup")) to 0),
        Triple("saved person overlap", Review(objectEntry.copy(overlapsPerson = true)), listOf(detection("Cup")) to 0),
    )
    val failures = mutableListOf<String>()
    for ((name, review, expectation) in scenarios) {
        val (detections, expected) = expectation
        val fixture = Fixture(detections)
        var updates = 0
        RecognitionWorker(fixture).matchCrop(review) { updates++ }
        if (updates != 1 || fixture.embeddings != expected || (review.reference != null) != (expected == 1)) {
            failures += "$name: expected $expected embed calls; got ${fixture.embeddings}, " +
                "reference=${review.reference != null}, updates=$updates"
        }
    }
    check(failures.isEmpty()) { failures.joinToString("\n") }
    println("Recognition gate: ${scenarios.size} scenarios passed")
}
