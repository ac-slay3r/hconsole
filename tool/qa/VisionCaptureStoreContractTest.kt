package com.hermesagent.hermes_android.vision

import android.content.Context
import java.io.IOException
import java.nio.ByteBuffer
import java.nio.file.Files
import java.nio.file.FileSystemException
import java.nio.file.Path
import java.util.Base64
import java.util.UUID
import java.util.concurrent.CountDownLatch
import java.util.concurrent.FutureTask
import java.util.concurrent.TimeUnit
import java.util.zip.CRC32

// Two synthetic 8×6 solid-color JPEGs, pre-encoded so the host needs no JPEG codec.
private const val JPEG_HEADER = "/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAgGBgcGBQgHBwcJCQgKDBQNDAsLDBkSEw" +
    "8UHRofHh0aHBwgJC4nICIsIxwcKDcpLDAxNDQ0Hyc5PTgyPC4zNDL/2wBDAQkJCQwLDBgNDRgyIRwhMjIyMjIyMjIy" +
    "MjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjL/wAARCAAGAAgDASIAAhEBAxEB/8QAFQABAQAAAAAAAAAAAAAAAAAAAA"
private fun jpeg(alternate: Boolean = false): ByteArray = Base64.getDecoder().decode(JPEG_HEADER +
    if (alternate) "P/xAAUEAEAAAAAAAAAAAAAAAAAAAAA/8QAFQEBAQAAAAAAAAAAAAAAAAAABAb/xAAUEQEAAAAAAAAAAAAAAAAAAAAA/9oADAMBAAIRAxEAPwCYAKFf/9k="
    else "X/xAAUEAEAAAAAAAAAAAAAAAAAAAAA/8QAFQEBAQAAAAAAAAAAAAAAAAAABgf/xAAUEQEAAAAAAAAAAAAAAAAAAAAA/9oADAMBAAIRAxEAPwCUAIqG/9k=")

private fun withDirectory(test: (Path) -> Unit) {
    val directory = Files.createTempDirectory("vision-capture-")
    try {
        test(directory)
    } finally {
        directory.toFile().deleteRecursively()
    }
}

private fun lostSuccessFencesAllWritesAfterReopen() = withDirectory { directory ->
    val draft = VisionCaptureDraft("Cup", jpeg())
    VisionCaptureStore(directory).save(listOf(draft), VisionObjectWriteLease()) // Result not consumed.
    val reopened = VisionCaptureStore(directory)
    val gallery = reopened.gallery()
    val saved = gallery.entries.single()
    val token = checkNotNull(gallery.pendingToken)
    val file = snapshot(directory)
    val original = Files.readAllBytes(file)
    expectFailure<VisionCapturePendingReadbackException> { reopened.save(listOf(draft), VisionObjectWriteLease()) }
    expectFailure<VisionCapturePendingReadbackException> { reopened.delete(saved.id, VisionObjectWriteLease()) }
    expectFailure<VisionCapturePendingReadbackException> { reopened.delete(UUID.randomUUID().toString(), VisionObjectWriteLease()) }
    check(Files.readAllBytes(file).contentEquals(original))
    check(checkNotNull(reopened.crop(saved.id)).contentEquals(draft.cropJpeg))
    check(!reopened.acknowledgeReadback(UUID.randomUUID().toString()))
    check(reopened.gallery() == gallery)
    check(reopened.acknowledgeReadback(token))
    check(reopened.delete(saved.id, VisionObjectWriteLease()))
    val deleted = VisionCaptureStore(directory).gallery()
    check(deleted.entries.isEmpty())
    check(deleted.pendingToken != null && deleted.pendingToken != token)
    check(!reopened.acknowledgeReadback(token))
    expectFailure<VisionCapturePendingReadbackException> { reopened.save(listOf(draft), VisionObjectWriteLease()) }
    check(reopened.gallery() == deleted)
    check(reopened.acknowledgeReadback(deleted.pendingToken))
    check(reopened.gallery().pendingToken == null)
}

private fun VisionCaptureStore.acknowledgeGallery() {
    check(acknowledgeReadback(checkNotNull(gallery().pendingToken)))
}

private fun abruptProcessExitPreservesCommitBoundary() {
    for (phase in listOf("before-claim", "after-claim", "after-commit")) withDirectory { directory ->
        val store = VisionCaptureStore(directory)
        val baseline = store.save(listOf(VisionCaptureDraft("Book", jpeg())), VisionObjectWriteLease())
        store.acknowledgeGallery()
        val file = snapshot(directory)
        val original = Files.readAllBytes(file)
        val child = ProcessBuilder(
            Path.of(System.getProperty("java.home"), "bin", "java").toString(),
            "-cp", System.getProperty("java.class.path"),
            "com.hermesagent.hermes_android.vision.VisionCaptureStoreContractTestKt", phase, directory.toString(),
        ).inheritIO().start()
        try {
            check(child.waitFor(15, TimeUnit.SECONDS)) { "Child did not reach $phase" }
            check(child.exitValue() == SIMULATED_DEATH) { "Child failed to halt at $phase" }
        } finally {
            if (child.isAlive) child.destroyForcibly()
        }

        val reopened = VisionCaptureStore(directory)
        val gallery = reopened.gallery()
        if (phase == "after-commit") {
            check(gallery.entries.take(1) == baseline)
            check(gallery.entries.drop(1).map { it.label } == listOf("Person", "Cup"))
        } else {
            check(gallery.entries == baseline)
            check(Files.readAllBytes(file).contentEquals(original))
        }
        if (phase == "before-claim") {
            check(gallery.pendingToken == null)
        } else {
            val token = checkNotNull(gallery.pendingToken)
            expectFailure<VisionCapturePendingReadbackException> {
                reopened.delete(baseline.single().id, VisionObjectWriteLease())
            }
            check(reopened.acknowledgeReadback(token))
        }
        check(reopened.gallery() == gallery.copy(pendingToken = null))
        check(Files.list(directory).use { it.count() } == 1L)
    }
}

private const val SIMULATED_DEATH = 87

private fun haltDuringWrite(phase: String, directory: Path): Nothing {
    val halt: () -> Unit = { Runtime.getRuntime().halt(SIMULATED_DEATH) }
    val store = when (phase) {
        "before-claim" -> VisionCaptureStore(directory, beforeCommit = halt)
        "after-claim" -> VisionCaptureStore(directory, afterCommitClaim = halt)
        "after-commit" -> VisionCaptureStore(directory)
        else -> error("Unknown exit phase: $phase")
    }
    store.save(listOf(VisionCaptureDraft("Person", jpeg()), VisionCaptureDraft("Cup", jpeg())), VisionObjectWriteLease())
    check(phase == "after-commit") { "Missed pause at $phase" }
    halt()
    error("Runtime.halt unexpectedly returned")
}

private fun exactAcknowledgementRequiresReadableSnapshot() = withDirectory { directory ->
    val store = VisionCaptureStore(directory)
    val draft = VisionCaptureDraft("Cup", jpeg())
    val saved = store.save(listOf(draft), VisionObjectWriteLease())
    val token = checkNotNull(store.gallery().pendingToken)
    val file = snapshot(directory)
    val original = Files.readAllBytes(file)
    Files.write(file, original.copyOf(13))
    expectStoreFailure(VisionObjectFailure.CORRUPT) { store.acknowledgeReadback(token) }
    expectFailure<VisionCapturePendingReadbackException> { store.save(listOf(draft), VisionObjectWriteLease()) }
    check(Files.readAllBytes(file).contentEquals(original.copyOf(13)))
    Files.write(file, original)
    check(store.gallery() == VisionCaptureGallery(saved, token))
    check(store.acknowledgeReadback(token))
}

private fun mixedBatchRoundTrips() = withDirectory { directory ->
    val store = VisionCaptureStore(Context(directory.toFile()))
    check(store.entries().isEmpty())
    val person = jpeg()
    val mug = jpeg(alternate = true)
    val drafts = listOf(VisionCaptureDraft("Person", person.copyOf()), VisionCaptureDraft("Mug", mug))
    val first = store.save(listOf(VisionCaptureDraft("Book", jpeg())), VisionObjectWriteLease())
    store.acknowledgeGallery()
    val saved = store.save(drafts, VisionObjectWriteLease())
    check(saved.map { it.label } == listOf("Person", "Mug"))
    check((first + saved).map { it.id }.toSet().size == 3)
    drafts.first().cropJpeg.fill(0)

    val reopened = VisionCaptureStore(directory)
    check(reopened.entries() == first + saved)
    val personBytes = checkNotNull(reopened.crop(saved[0].id))
    check(personBytes.contentEquals(person))
    check(checkNotNull(reopened.crop(saved[1].id)).contentEquals(mug))
    personBytes.fill(0)
    check(checkNotNull(reopened.crop(saved[0].id)).contentEquals(person))
    reopened.acknowledgeGallery()
    check(Files.list(directory).use { it.count() } == 1L)
}

private inline fun <reified T : Throwable> expectFailure(run: () -> Unit): T {
    val error = runCatching(run).exceptionOrNull()
    check(error is T) { "Expected ${T::class.simpleName}, got $error" }
    return error
}

private fun invalidSecondItemWritesNothing() = withDirectory { directory ->
    val store = VisionCaptureStore(directory)
    val person = VisionCaptureDraft("Person", jpeg())
    // Both ends look like a JPEG, but the first scan terminates before the actual end.
    val broken = VisionCaptureDraft("Cup", jpeg() + jpeg(alternate = true))
    expectFailure<IllegalArgumentException> { store.save(listOf(person, broken), VisionObjectWriteLease()) }
    check(Files.list(directory).use { it.count() } == 0L)

    val old = store.save(listOf(person), VisionObjectWriteLease())
    store.acknowledgeGallery()
    val file = Files.list(directory).use { it.iterator().next() }
    val original = Files.readAllBytes(file)
    expectFailure<IllegalArgumentException> { store.save(listOf(person, broken), VisionObjectWriteLease()) }
    check(Files.readAllBytes(file).contentEquals(original))
    check(VisionCaptureStore(directory).entries() == old)
}

private fun snapshot(directory: Path): Path = Files.list(directory).use { paths ->
    paths.filter { it.fileName.toString().endsWith(".bin") }.findFirst().orElseThrow()
}

private fun abandonedStageNeverRecovers() = withDirectory { directory ->
    val store = VisionCaptureStore(directory)
    val saved = store.save(listOf(VisionCaptureDraft("Mug", jpeg())), VisionObjectWriteLease())
    store.acknowledgeGallery()
    val file = snapshot(directory)
    val pending = file.resolveSibling("${file.fileName}.pending")
    Files.copy(file, pending)
    check(VisionCaptureStore(directory).entries() == saved)
    check(Files.notExists(pending)) { "Abandoned stage retained alongside the committed file" }

    Files.move(file, pending)
    check(VisionCaptureStore(directory).entries().isEmpty())
    check(Files.notExists(pending)) { "Abandoned stage retained with no committed file" }
}

private fun leaseRace(revokeBeforeClaim: Boolean) = withDirectory { directory ->
    val store = VisionCaptureStore(directory)
    val person = VisionCaptureDraft("Person", jpeg())
    val mug = VisionCaptureDraft("Mug", jpeg(alternate = true))
    val baseline = store.save(listOf(person), VisionObjectWriteLease())
    store.acknowledgeGallery()
    val file = snapshot(directory)
    val original = Files.readAllBytes(file)

    val pause = CountDownLatch(1)
    val resume = CountDownLatch(1)
    val hook = {
        pause.countDown()
        check(resume.await(10, TimeUnit.SECONDS))
    }
    val writer = if (revokeBeforeClaim) VisionCaptureStore(directory, beforeCommit = hook)
        else VisionCaptureStore(directory, afterCommitClaim = hook)
    val lease = VisionObjectWriteLease()
    val task = FutureTask { runCatching { writer.save(listOf(person, mug), lease) } }
    Thread(task).start()
    try {
        check(pause.await(10, TimeUnit.SECONDS))
        check(Files.readAllBytes(file).contentEquals(original))
        check(Files.list(directory).use { it.count() } == if (revokeBeforeClaim) 2L else 3L)
        check(lease.revoke() == revokeBeforeClaim)
    } finally {
        resume.countDown()
    }
    val result = task.get(10, TimeUnit.SECONDS)
    val reopened = VisionCaptureStore(directory)
    if (revokeBeforeClaim) {
        check((result.exceptionOrNull() as? VisionObjectStoreException)?.kind == VisionObjectFailure.CANCELLED)
        check(Files.readAllBytes(file).contentEquals(original))
        check(reopened.entries() == baseline)
        check(reopened.gallery().pendingToken == null)
    } else {
        val added = result.getOrThrow()
        check(added.map { it.label } == listOf("Person", "Mug"))
        check(reopened.entries() == baseline + added)
        expectFailure<VisionCapturePendingReadbackException> { reopened.save(listOf(mug), VisionObjectWriteLease()) }
        reopened.acknowledgeGallery()
        expectStoreFailure(VisionObjectFailure.CANCELLED) { reopened.save(listOf(mug), lease) }
        check(reopened.entries() == baseline + added)
    }
    check(Files.list(directory).use { it.count() } == 1L)
}

private fun expectStoreFailure(kind: VisionObjectFailure, run: () -> Unit) {
    val error = expectFailure<VisionObjectStoreException>(run)
    check(error.kind == kind) { "Expected $kind, got ${error.kind}" }
    check(error.resetConfirmation == null)
}

private fun unreadableSnapshotsAreNeverReplaced() = withDirectory { directory ->
    val store = VisionCaptureStore(directory)
    val draft = VisionCaptureDraft("Person", jpeg())
    val existing = store.save(listOf(draft), VisionObjectWriteLease()).single()
    store.acknowledgeGallery()
    val file = snapshot(directory)
    val valid = Files.readAllBytes(file)
    val invalidLengthWithChecksum = valid.copyOf().also {
        val data = ByteBuffer.wrap(it)
        data.putInt(32, Int.MAX_VALUE) // The first JPEG length in schema 1.
        data.putInt(it.size - 4, CRC32().apply { update(it, 0, it.size - 4) }.value.toInt())
    }
    val cases = listOf(
        valid.copyOf().also { it[it.lastIndex - 5] = (it[it.lastIndex - 5].toInt() xor 1).toByte() } to
            VisionObjectFailure.CORRUPT,
        valid.copyOf(13) to VisionObjectFailure.CORRUPT,
        invalidLengthWithChecksum to VisionObjectFailure.CORRUPT,
        valid.copyOf().also { ByteBuffer.wrap(it).putInt(4, 2) } to VisionObjectFailure.UNRECOGNIZED_SCHEMA,
    )
    for ((unreadable, failure) in cases) {
        Files.write(file, unreadable)
        Files.write(file.resolveSibling("${file.fileName}.pending"), valid)
        val reopened = VisionCaptureStore(directory)
        expectStoreFailure(failure) { reopened.entries() }
        expectStoreFailure(failure) { reopened.crop(existing.id) }
        expectStoreFailure(failure) { reopened.save(listOf(draft), VisionObjectWriteLease()) }
        expectStoreFailure(failure) { reopened.delete(existing.id, VisionObjectWriteLease()) }
        check(Files.readAllBytes(file).contentEquals(unreadable))
    }
}

private fun deleteAndRejectUnsafeIds() = withDirectory { directory ->
    val store = VisionCaptureStore(directory)
    val entries = store.save(
        listOf(VisionCaptureDraft("Person", jpeg()), VisionCaptureDraft("Cup", jpeg(alternate = true))),
        VisionObjectWriteLease(),
    )
    store.acknowledgeGallery()
    val file = snapshot(directory)
    val original = Files.readAllBytes(file)
    for (invalid in listOf("../../vision-object-library.bin", "/${file.fileName}", "1-1-1-1-1", "")) {
        expectFailure<IllegalArgumentException> { store.crop(invalid) }
        expectFailure<IllegalArgumentException> { store.delete(invalid, VisionObjectWriteLease()) }
    }
    val unknown = UUID.randomUUID().toString()
    check(store.crop(unknown) == null)
    check(!store.delete(unknown, VisionObjectWriteLease()))
    val lease = VisionObjectWriteLease()
    expectStoreFailure(VisionObjectFailure.CANCELLED) {
        VisionCaptureStore(directory, beforeCommit = { check(lease.revoke()) }).delete(entries[0].id, lease)
    }
    check(Files.readAllBytes(file).contentEquals(original))

    check(store.delete(entries[0].id, VisionObjectWriteLease()))
    val reopened = VisionCaptureStore(directory)
    check(reopened.entries() == entries.drop(1))
    check(reopened.crop(entries[0].id) == null)
    check(checkNotNull(reopened.crop(entries[1].id)).contentEquals(jpeg(alternate = true)))
    reopened.acknowledgeGallery()
    check(reopened.delete(entries[1].id, VisionObjectWriteLease()))
    check(VisionCaptureStore(directory).entries().isEmpty())
}

private fun sizedJpeg(size: Int): ByteArray {
    val jpeg = jpeg()
    return ByteBuffer.allocate(size).apply {
        put(jpeg, 0, 2)
        var padding = size - jpeg.size
        while (padding != 0) {
            // Add legal JPEG comment segments, leaving room for each segment's marker and length.
            val span = if (padding > 65537) minOf(65537, padding - 4) else padding
            check(span >= 4)
            putShort(0xfffe.toShort())
            putShort((span - 2).toShort())
            position(position() + span - 4)
            padding -= span
        }
        put(jpeg, 2, jpeg.size - 2)
    }.array()
}

private fun capacitiesRejectEntireBatches() = withDirectory { directory ->
    val store = VisionCaptureStore(directory)
    val draft = VisionCaptureDraft("Mug", jpeg())
    val itemLimit = 192 * 1024
    val large = VisionCaptureDraft("Person", sizedJpeg(itemLimit))
    val oversized = VisionCaptureDraft("Person", sizedJpeg(itemLimit + 1))
    expectStoreFailure(VisionObjectFailure.STORAGE_LIMIT) { store.save(listOf(draft, oversized), VisionObjectWriteLease()) }
    check(store.entries().isEmpty())
    val original = store.save(List(42) { large }, VisionObjectWriteLease())
    store.acknowledgeGallery()
    expectStoreFailure(VisionObjectFailure.STORAGE_LIMIT) { store.save(listOf(draft, large), VisionObjectWriteLease()) }
    check(store.entries() == original)

    val rest = store.save(List(22) { draft }, VisionObjectWriteLease())
    store.acknowledgeGallery()
    expectStoreFailure(VisionObjectFailure.OBJECT_LIMIT) { store.save(listOf(draft), VisionObjectWriteLease()) }
    check(store.entries() == original + rest)
}

private fun symlinkCannotRedirectReadsOrWrites() = withDirectory { directory ->
    val store = VisionCaptureStore(directory)
    val draft = VisionCaptureDraft("Cup", jpeg())
    store.save(listOf(draft), VisionObjectWriteLease())
    store.acknowledgeGallery()
    val file = snapshot(directory)
    val other = file.resolveSibling("other-data")
    val validBytes = Files.readAllBytes(file)
    Files.move(file, other)
    Files.createSymbolicLink(file, other.fileName)
    expectStoreFailure(VisionObjectFailure.CORRUPT) { store.entries() }
    expectStoreFailure(VisionObjectFailure.CORRUPT) { store.save(listOf(draft), VisionObjectWriteLease()) }
    check(Files.isSymbolicLink(file))
    check(Files.readAllBytes(other).contentEquals(validBytes))
}

private fun blockedStagingDoesNotClaimOrModify() = withDirectory { directory ->
    val store = VisionCaptureStore(directory)
    val draft = VisionCaptureDraft("Cup", jpeg())
    val saved = store.save(listOf(draft), VisionObjectWriteLease()).single()
    store.acknowledgeGallery()
    val file = snapshot(directory)
    val stage = Files.createDirectory(file.resolveSibling("${file.fileName}.pending"))
    val contents = Files.write(stage.resolve("keep"), byteArrayOf(1, 2))
    val original = Files.readAllBytes(file)
    val lease = VisionObjectWriteLease()
    expectFailure<IOException> { store.save(listOf(draft), lease) }
    check(lease.revoke())
    val deleteLease = VisionObjectWriteLease()
    expectFailure<IOException> { store.delete(saved.id, deleteLease) }
    check(deleteLease.revoke())
    check(Files.readAllBytes(file).contentEquals(original))
    check(Files.readAllBytes(contents).contentEquals(byteArrayOf(1, 2)))
    check(store.entries() == listOf(saved))
}

private fun deleteStorageFailurePreservesEveryCrop() = withDirectory { directory ->
    val store = VisionCaptureStore(directory)
    val drafts = listOf(VisionCaptureDraft("Person", jpeg()), VisionCaptureDraft("Cup", jpeg(alternate = true)))
    val saved = store.save(drafts, VisionObjectWriteLease())
    store.acknowledgeGallery()
    val file = snapshot(directory)
    val original = Files.readAllBytes(file)
    for (claimed in listOf(false, true)) {
        val noSpace = FileSystemException(file.toString(), null, "No space left on device")
        val hook: () -> Unit = { throw noSpace }
        val writer = if (claimed) VisionCaptureStore(directory, afterCommitClaim = hook)
            else VisionCaptureStore(directory, beforeCommit = hook)
        val lease = VisionObjectWriteLease()
        check(expectFailure<FileSystemException> { writer.delete(saved[0].id, lease) } === noSpace)
        check(lease.revoke() == !claimed)
        check(Files.readAllBytes(file).contentEquals(original))
        val reopened = VisionCaptureStore(directory)
        val gallery = reopened.gallery()
        check(gallery.entries == saved)
        check(saved.zip(drafts).all { (entry, draft) -> reopened.crop(entry.id)?.contentEquals(draft.cropJpeg) == true })
        if (claimed) {
            expectFailure<VisionCapturePendingReadbackException> {
                reopened.delete(saved[0].id, VisionObjectWriteLease())
            }
            check(reopened.acknowledgeReadback(checkNotNull(gallery.pendingToken)))
        } else {
            check(gallery.pendingToken == null)
        }
        check(Files.list(directory).use { it.count() } == 1L)
    }
}

private fun myObjectsRemainIndependent() = withDirectory { directory ->
    val objects = VisionObjectLibrary(directory, "fixture", expectedDimensions = 2)
    val objectEntry = objects.save("Real mug", "Private note", floatArrayOf(1f, 0f), jpeg())
    val objectFile = directory.resolve(VisionObjectLibrary.FILE_NAME)
    val original = Files.readAllBytes(objectFile)
    val gallery = VisionCaptureStore(directory)
    check(gallery.entries().isEmpty())
    val person = gallery.save(listOf(VisionCaptureDraft("Person", jpeg(alternate = true))), VisionObjectWriteLease()).single()
    gallery.acknowledgeGallery()
    check(gallery.delete(person.id, VisionObjectWriteLease()))
    check(Files.readAllBytes(objectFile).contentEquals(original))
    check(objects.entries() == listOf(objectEntry))
}

fun main(args: Array<String>) {
    if (args.isNotEmpty()) haltDuringWrite(args[0], Path.of(args[1]))
    val tests = listOf(
        "lost success fences all writes after reopen" to ::lostSuccessFencesAllWritesAfterReopen,
        "abrupt process halt preserves commit boundary" to ::abruptProcessExitPreservesCommitBoundary,
        "exact acknowledgement requires readable snapshot" to ::exactAcknowledgementRequiresReadableSnapshot,
        "mixed batch exact round trip" to ::mixedBatchRoundTrips,
        "invalid second item writes nothing" to ::invalidSecondItemWritesNothing,
        "abandoned stage never recovers" to ::abandonedStageNeverRecovers,
        "revocation wins before claim" to { leaseRace(revokeBeforeClaim = true) },
        "claim wins before revocation" to { leaseRace(revokeBeforeClaim = false) },
        "unreadable snapshots are never replaced" to ::unreadableSnapshotsAreNeverReplaced,
        "delete and reject unsafe IDs" to ::deleteAndRejectUnsafeIds,
        "capacity rejects entire batches" to ::capacitiesRejectEntireBatches,
        "symlinks cannot redirect reads or writes" to ::symlinkCannotRedirectReadsOrWrites,
        "blocked staging does not claim or modify" to ::blockedStagingDoesNotClaimOrModify,
        "delete storage failure preserves every crop" to ::deleteStorageFailurePreservesEveryCrop,
        "My Objects remain independent" to ::myObjectsRemainIndependent,
    )
    for ((name, test) in tests) {
        test()
        println("PASS: $name")
    }
    println("VisionCaptureStore: ${tests.size} cases passed")
}
