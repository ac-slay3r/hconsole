package com.hermesagent.hermes_android.vision

fun main() {
    val a = VisionInspectBox("Person", VisionInspectCrop(0.1f, 0.1f, 0.3f, 0.3f))
    val b = VisionInspectBox("Cup", VisionInspectCrop(0.6f, 0.6f, 0.8f, 0.8f))
    val boxes = VisionOverlayBoxes<VisionInspectBox>()
    boxes.queue(listOf(a), 100, 100)
    check(boxes.visible(100, 100).isEmpty())
    boxes.draw(100, 100, true) { check(it == a) }

    // B is queued before DOWN. The next draw is held until after DOWN and UP.
    boxes.queue(listOf(b), 100, 100)
    val down = boxes.visible(100, 100)
    val hit = visionInspectHit(0.2f, 0.2f, down)
    check(hit == a) { "Queued B replaced visible A before draw" }
    check(down.filter { it.label == "Person" }.map { it.crop } == listOf(a.crop))
    check(visionInspectSelect(0.2f, 0.2f, hit, listOf(b)) {
        error("A vanished from the fresh frame; must not fall back to a background crop")
    } == null)

    boxes.draw(100, 100, true) { check(it == b) }
    check(boxes.visible(100, 100) == listOf(b))
    check(visionInspectHit(0.2f, 0.2f, down) == a) // Also survives draw between DOWN and UP.
    check(boxes.visible(200, 100).isEmpty())
    boxes.draw(200, 100, true) { error("Queued pixel bounds no longer fit the viewport") }
    check(boxes.visible(100, 100).isEmpty())

    boxes.draw(100, 100, true) {}
    boxes.queue(emptyList(), 100, 100) // Expiry queues a clear; B still visible.
    check(boxes.visible(100, 100) == listOf(b))
    boxes.draw(100, 100, false) { error("No fresh boxes to draw") }
    check(boxes.visible(100, 100).isEmpty())
    boxes.queue(listOf(a), 100, 100)
    boxes.draw(100, 100, true) {}
    boxes.clear() // Lifecycle revocation clears immediately, even without another draw.
    check(boxes.visible(100, 100).isEmpty())
    boxes.draw(100, 100, true) { error("Revoked boxes must not be redrawn") }
}