package com.hermesagent.hermes_android.vision

import java.nio.file.Files
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

private fun testRotation(commitClaimsFirst: Boolean) {
    val directory = Files.createTempDirectory("vision-inspect-notice-")
    val file = directory.resolve(VisionObjectLibrary.FILE_NAME)
    val corruptBytes = byteArrayOf(1, 2, 3)
    Files.write(file, corruptBytes)
    val lease = VisionObjectWriteLease()
    val notice = VisionInspectWriteNotice()
    val paused = CountDownLatch(1)
    val release = CountDownLatch(1)
    val readStarted = CountDownLatch(1)
    val worker = Executors.newFixedThreadPool(2)
    try {
        val pause: () -> Unit = { paused.countDown(); check(release.await(5, TimeUnit.SECONDS)) }
        val oldLibrary = VisionObjectLibrary(directory, "test", beforeCommit = if (commitClaimsFirst) null else pause,
            afterCommitClaim = if (commitClaimsFirst) pause else null)
        val readError = runCatching { oldLibrary.entries() }.exceptionOrNull() as VisionObjectStoreException
        val confirmation = checkNotNull(readError.resetConfirmation)
        val reset = worker.submit<Result<Unit>> { runCatching { oldLibrary.reset(lease, confirmation) } }
        check(paused.await(5, TimeUnit.SECONDS))
        // Old screen retires synchronously; replacement receives the same retained metadata
        // before the claimed reset has finished, without carrying over the old screen or write.
        notice.retire(lease)
        val replacementNotice = notice
        check(replacementNotice.needsReadback == commitClaimsFirst)
        check(Files.readAllBytes(file).contentEquals(corruptBytes))
        val list = worker.submit<Result<List<VisionObjectEntry>>> {
            readStarted.countDown()
            runCatching { VisionObjectLibrary(directory, "test").entries() }
        }
        check(readStarted.await(5, TimeUnit.SECONDS))
        release.countDown()
        if (commitClaimsFirst) {
            reset.get(5, TimeUnit.SECONDS).getOrThrow()
            check(list.get(5, TimeUnit.SECONDS).getOrThrow().isEmpty())
            check(replacementNotice.needsReadback) // Finishing a list alone does not consume the banner.
            replacementNotice.acknowledgeReadback()
            check(!replacementNotice.needsReadback)
        } else {
            val error = reset.get(5, TimeUnit.SECONDS).exceptionOrNull() as VisionObjectStoreException
            check(error.kind == VisionObjectFailure.CANCELLED)
            check(list.get(5, TimeUnit.SECONDS).isFailure)
            check(Files.readAllBytes(file).contentEquals(corruptBytes))
            check(!replacementNotice.needsReadback)
        }
    } finally {
        release.countDown()
        worker.shutdownNow()
        check(worker.awaitTermination(5, TimeUnit.SECONDS))
        directory.toFile().deleteRecursively()
    }
}

fun main() {
    testRotation(commitClaimsFirst = false)
    testRotation(commitClaimsFirst = true)
    println("Vision write notice: verified pre-claim cancellation and post-claim rotation/readback")
}
