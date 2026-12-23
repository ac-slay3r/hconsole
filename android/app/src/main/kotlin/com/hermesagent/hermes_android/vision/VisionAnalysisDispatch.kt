package com.hermesagent.hermes_android.vision

import java.util.concurrent.Executor
import java.util.concurrent.RejectedExecutionException

internal class VisionFrameAge(
    private val submittedAt: Long,
    private val maxAgeMillis: Long,
    private val monotonicMillis: () -> Long,
) {
    fun remainingMillis() = maxAgeMillis - (monotonicMillis() - submittedAt)
    fun isFresh() = remainingMillis() > 0L
}

/** CameraX owns callback delivery; the callback must run even for a stale proxy. */
internal class VisionAnalysisDispatch(
    private val worker: Executor,
    private val monotonicMillis: () -> Long,
    private val maxAgeMillis: Long,
    private val cancelled: () -> Boolean,
) : Executor {
    private val current = ThreadLocal<VisionFrameAge>()

    override fun execute(task: Runnable) {
        val age = VisionFrameAge(monotonicMillis(), maxAgeMillis, monotonicMillis)
        try {
            worker.execute {
                current.set(age)
                try {
                    task.run()
                } finally {
                    current.remove()
                }
            }
        } catch (rejected: RejectedExecutionException) {
            // After shutdown only, let CameraX finish inline. No active worker
            // stamp is needed: readFresh will only close the cancelled proxy.
            if (cancelled()) task.run() else throw rejected
        }
    }

    fun <T> readFresh(close: () -> Unit, read: (VisionFrameAge) -> T?): T? {
        try {
            if (cancelled()) return null
            val age = current.get() ?: return null
            return if (age.isFresh()) read(age) else null
        } finally {
            close()
        }
    }
}