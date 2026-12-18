package com.hermesagent.hermes_android.vision

import java.util.concurrent.Executor
import java.util.concurrent.RejectedExecutionException

fun main() {
    var now = 0L
    var cancelled = false
    var rejected = false
    val queued = ArrayDeque<Runnable>()
    val worker = Executor {
        if (rejected) throw RejectedExecutionException()
        queued.addLast(it)
    }
    val dispatch = VisionAnalysisDispatch(worker, { now }, 750L) { cancelled }
    var closes = 0
    val close: () -> Unit = { closes++ }

    // A CameraX callback queued behind inference still runs to release its proxy,
    // but does not read it, including at the exact expiry boundary.
    dispatch.execute { check(dispatch.readFresh<Unit>(close) { error("Copied stale queued proxy") } == null) }
    check(closes == 0)
    now = 750L
    queued.removeFirst().run()
    check(closes == 1)

    // Separate submissions have their own clock origin; inference and UI delay
    // both consume the same budget, not a new budget at either handoff.
    var first: VisionFrameAge? = null
    var second: VisionFrameAge? = null
    dispatch.execute { first = dispatch.readFresh(close) { it } }
    now = 850L
    dispatch.execute { second = dispatch.readFresh(close) { it } }
    now = 1000L
    queued.removeFirst().run()
    queued.removeFirst().run()
    check(closes == 3)
    check(first!!.remainingMillis() == 500L && second!!.remainingMillis() == 600L)
    now = 1450L
    check(first!!.isFresh()) // Inference complete.
    now = 1500L
    check(!first!!.isFresh() && second!!.remainingMillis() == 100L) // UI finally runs.

    // A copy failure still closes once and the callback-local stamp cannot leak.
    dispatch.execute {
        val failure = runCatching { dispatch.readFresh(close) { error("Copy failed") } }.exceptionOrNull()
        check(failure?.message == "Copy failed")
    }
    queued.removeFirst().run()
    check(closes == 4)
    check(dispatch.readFresh<Unit>(close) { error("Leaked task timestamp") } == null)
    check(closes == 5)

    dispatch.execute { check(dispatch.readFresh<Unit>(close) { error("Copied after stop") } == null) }
    cancelled = true
    queued.removeFirst().run()
    check(closes == 6)

    // A submission racing with shutdown must not simply drop CameraX's Runnable.
    rejected = true
    dispatch.execute { check(dispatch.readFresh<Unit>(close) { error("Copied after shutdown") } == null) }
    check(closes == 7 && queued.isEmpty())
    cancelled = false
    check(runCatching { dispatch.execute { error("Unexpected off-worker analysis") } }
        .exceptionOrNull() is RejectedExecutionException)
}