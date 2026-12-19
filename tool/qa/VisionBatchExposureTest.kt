package com.hermesagent.hermes_android.vision

fun main() {
    val tap = 1_000_000_000L
    val maxFrameAge = 750_000_000L
    val timeout = 1_500_000_000L
    fun accepts(sensor: Long?, now: Long) = visionBatchExposureIsFresh(tap, sensor, now, maxFrameAge, timeout)

    check(!accepts(tap - 1, tap + 100)) { "CameraX can submit a cached pre-tap frame after the tap" }
    check(!accepts(tap, tap + 100)) { "An exposure in the same nanosecond cannot prove post-tap capture" }
    check(!accepts(null, tap + 100)) { "A missing or untrusted sensor timestamp is not a fresh frame" }
    check(!accepts(Long.MAX_VALUE, tap + 100)) { "A future timestamp cannot come from this exposure" }
    check(accepts(tap + 1, tap + 1)) { "An already-exposed post-tap frame is eligible" }
    check(!accepts(tap + 1, tap + 1 + maxFrameAge)) { "Age must stay below the frame budget through publication" }
    check(!accepts(tap + timeout - 1, tap + timeout)) { "A blocked UI cannot publish after the request deadline" }
    println("Batch exposure fixtures passed")
}