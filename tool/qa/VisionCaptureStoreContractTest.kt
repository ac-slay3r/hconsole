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

private fun VisionCaptureEntry.fields() = copy(rowFingerprint = null)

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
    val tags = mutableListOf("Kitchen", "陶器")
    val drafts = listOf(
        VisionCaptureDraft("Person", person.copyOf(), VisionCaptureKind.PERSON, "person", 1734000000000L),
        VisionCaptureDraft(
            "Mug", mug, VisionCaptureKind.OBJECT, "cup", 1734000000000L,
            notes = "Café ☕\nShelf 2", tags = tags, overlapsPerson = true,
        ),
    )
    val first = store.save(listOf(VisionCaptureDraft("Book", jpeg())), VisionObjectWriteLease())
    store.acknowledgeGallery()
    val saved = store.save(drafts, VisionObjectWriteLease())
    check(saved.map { it.label } == listOf("Person", "Mug"))
    check(saved.first().fields() == VisionCaptureEntry(
        saved[0].id, "Person", VisionCaptureKind.PERSON, "person", 1734000000000L,
    ))
    check(saved.last().fields() == VisionCaptureEntry(
        saved[1].id, "Mug", VisionCaptureKind.OBJECT, "cup", 1734000000000L,
        "Café ☕\nShelf 2", listOf("Kitchen", "陶器"), true,
    ))
    check((first + saved).map { it.id }.toSet().size == 3)
    drafts.first().cropJpeg.fill(0)
    tags.clear()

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

private const val LEGACY_FIRST_ID = "10000000-0000-0000-0000-000000000001"
private const val LEGACY_SECOND_ID = "10000000-0000-0000-0000-000000000002"
private const val LEGACY_TOKEN = "10000000-0000-0000-0000-000000000003"
private const val LEGACY_FIRST_LABEL = "Person"
private const val LEGACY_SECOND_LABEL = "  Café mug  "

// Golden v1 wire layout, written independently of the current store and schema constants.
private fun legacySnapshot(rows: List<Triple<String, ByteArray, ByteArray>> = listOf(
    Triple(LEGACY_FIRST_ID, LEGACY_FIRST_LABEL.encodeToByteArray(), jpeg()),
    Triple(LEGACY_SECOND_ID, LEGACY_SECOND_LABEL.encodeToByteArray(), jpeg(alternate = true)),
)): ByteArray {
    val bytes = ByteBuffer.allocate(16 + rows.sumOf { 24 + it.second.size + it.third.size })
    bytes.putInt(0x56434150).putInt(1).putInt(rows.size)
    for ((id, label, crop) in rows) {
        val uuid = UUID.fromString(id)
        bytes.putLong(uuid.mostSignificantBits).putLong(uuid.leastSignificantBits)
        bytes.putInt(label.size).putInt(crop.size).put(label).put(crop)
    }
    return bytes.putInt(CRC32().apply { update(bytes.array(), 0, bytes.position()) }.value.toInt()).array()
}

private fun legacyReadsAndAcknowledgementDoNotMigrate() = withDirectory { directory ->
    val file = directory.resolve("vision-capture-store.bin")
    val original = legacySnapshot()
    val marker = file.resolveSibling("${file.fileName}.readback")
    val abandoned = file.resolveSibling("${file.fileName}.pending")
    Files.write(file, original)
    Files.write(abandoned, original)
    Files.writeString(marker, LEGACY_TOKEN)
    val store = VisionCaptureStore(directory)
    val gallery = store.gallery()
    check(gallery.entries.map { it.fields() } == listOf(
        VisionCaptureEntry(LEGACY_FIRST_ID, LEGACY_FIRST_LABEL, VisionCaptureKind.UNKNOWN),
        VisionCaptureEntry(LEGACY_SECOND_ID, LEGACY_SECOND_LABEL, VisionCaptureKind.UNKNOWN),
    ))
    check(gallery.pendingToken == LEGACY_TOKEN)
    check(!store.acknowledgeReadback(LEGACY_FIRST_ID))
    expectFailure<VisionCapturePendingReadbackException> { store.delete(LEGACY_FIRST_ID, VisionObjectWriteLease()) }
    check(store.acknowledgeReadback(LEGACY_TOKEN))
    check(!store.delete(LEGACY_TOKEN, VisionObjectWriteLease()))
    check(store.crop(LEGACY_FIRST_ID)?.contentEquals(jpeg()) == true)
    check(store.crop(LEGACY_SECOND_ID)?.contentEquals(jpeg(alternate = true)) == true)
    check(Files.notExists(abandoned) && Files.notExists(marker))
    check(Files.readAllBytes(file).contentEquals(original))

    check(store.delete(LEGACY_FIRST_ID, VisionObjectWriteLease()))
    check(ByteBuffer.wrap(Files.readAllBytes(file)).getInt(4) == 2) { "Explicit v1 delete did not write schema 2" }
    val reopened = VisionCaptureStore(directory)
    check(reopened.entries() == gallery.entries.drop(1))
    check(reopened.crop(LEGACY_SECOND_ID)?.contentEquals(jpeg(alternate = true)) == true)
}

private fun metadataEditMigratesLegacyWithoutTouchingReferences() = withDirectory { directory ->
    val file = directory.resolve("vision-capture-store.bin")
    val original = legacySnapshot()
    Files.write(file, original)
    val objects = VisionObjectLibrary(directory, "fixture", expectedDimensions = 2)
    val reference = objects.save("Mug reference", "Reference notes", floatArrayOf(1f, 0f), jpeg(alternate = true))
    val objectFile = directory.resolve(VisionObjectLibrary.FILE_NAME)
    val referenceBytes = Files.readAllBytes(objectFile)
    val store = VisionCaptureStore(directory)
    val previous = store.gallery()
    val unusedLease = VisionObjectWriteLease()
    check(store.updateMetadata(LEGACY_TOKEN, "Missing", "", emptyList(), unusedLease) == null)
    check(unusedLease.revoke())
    check(Files.readAllBytes(file).contentEquals(original) && store.gallery() == previous)

    val tags = mutableListOf("Shelf 2", "Café")
    val edited = checkNotNull(store.updateMetadata(
        LEGACY_FIRST_ID, "Unclassified crop", "User notes", tags, VisionObjectWriteLease(),
    ))
    tags.clear()
    check(edited.fields() == VisionCaptureEntry(
        LEGACY_FIRST_ID, "Unclassified crop", VisionCaptureKind.UNKNOWN,
        notes = "User notes", tags = listOf("Shelf 2", "Café"),
    ))
    check(ByteBuffer.wrap(Files.readAllBytes(file)).getInt(4) == 2)
    val reopened = VisionCaptureStore(directory)
    check(reopened.entries() == listOf(edited, previous.entries[1]))
    check(reopened.crop(LEGACY_FIRST_ID)?.contentEquals(jpeg()) == true)
    check(reopened.crop(LEGACY_SECOND_ID)?.contentEquals(jpeg(alternate = true)) == true)
    reopened.acknowledgeGallery()
    check(Files.readAllBytes(objectFile).contentEquals(referenceBytes))
    check(VisionObjectLibrary(directory, "fixture", expectedDimensions = 2).entries() == listOf(reference))
}

private fun metadataEditRetainsTypedFieldsAndFencesStaleTokens() = withDirectory { directory ->
    val store = VisionCaptureStore(directory)
    val person = VisionCaptureDraft("Person", jpeg(), VisionCaptureKind.PERSON, "person", 0L)
    val objectCrop = VisionCaptureDraft(
        "Mug", jpeg(alternate = true), VisionCaptureKind.OBJECT, "cup", 1734000000000L,
        "Original notes", listOf("original"), overlapsPerson = true,
    )
    val saved = store.save(listOf(person, objectCrop), VisionObjectWriteLease())
    val firstToken = checkNotNull(store.gallery().pendingToken)
    val file = snapshot(directory)
    val original = Files.readAllBytes(file)
    fun edit(lease: VisionObjectWriteLease = VisionObjectWriteLease()) =
        VisionCaptureStore(directory).updateMetadata(saved[1].id, "Desk mug", "New notes", listOf("Blue"), lease)

    expectFailure<VisionCapturePendingReadbackException> { edit() }
    check(Files.readAllBytes(file).contentEquals(original))
    check(store.acknowledgeReadback(firstToken))

    val lease = VisionObjectWriteLease()
    val expected = checkNotNull(edit(lease))
    check(expected.fields() == saved[1].fields().copy(label = "Desk mug", notes = "New notes", tags = listOf("Blue")))
    val reopened = VisionCaptureStore(directory)
    val committed = reopened.gallery()
    check(committed.entries == listOf(saved[0], expected))
    check(reopened.crop(saved[0].id)?.contentEquals(person.cropJpeg) == true)
    check(reopened.crop(saved[1].id)?.contentEquals(objectCrop.cropJpeg) == true)
    val editToken = checkNotNull(committed.pendingToken)
    check(editToken != firstToken && !reopened.acknowledgeReadback(firstToken))
    check(reopened.gallery() == committed)
    expectFailure<VisionCapturePendingReadbackException> { edit() }
    check(reopened.acknowledgeReadback(editToken))
    expectStoreFailure(VisionObjectFailure.CANCELLED) { edit(lease) }
    check(reopened.gallery() == committed.copy(pendingToken = null))
}

private fun cancelledOrUncertainMetadataEditLeavesLegacyBytes() = withDirectory { directory ->
    val file = directory.resolve("vision-capture-store.bin")
    val original = legacySnapshot()
    Files.write(file, original)
    val store = VisionCaptureStore(directory)
    val previous = store.gallery()

    val revoked = VisionObjectWriteLease().also { check(it.revoke()) }
    expectStoreFailure(VisionObjectFailure.CANCELLED) {
        VisionCaptureStore(directory, beforeCommit = { error("An already revoked edit staged data") })
            .updateMetadata(LEGACY_FIRST_ID, "Updated", "Notes", listOf("Tag"), revoked)
    }
    val racingLease = VisionObjectWriteLease()
    var reachedCommitFence = false
    val revokingStore = VisionCaptureStore(directory, beforeCommit = {
        reachedCommitFence = true
        check(Files.readAllBytes(file).contentEquals(original))
        check(racingLease.revoke())
    })
    expectStoreFailure(VisionObjectFailure.CANCELLED) {
        revokingStore.updateMetadata(LEGACY_FIRST_ID, "Updated", "Notes", listOf("Tag"), racingLease)
    }
    check(reachedCommitFence)
    check(Files.readAllBytes(file).contentEquals(original))
    check(store.gallery() == previous && Files.list(directory).use { it.count() } == 1L)

    val wonLease = VisionObjectWriteLease()
    val error = IOException("Synthetic metadata commit interruption")
    val interrupted = VisionCaptureStore(directory, afterCommitClaim = {
        throw error
    })
    check(expectFailure<IOException> {
        interrupted.updateMetadata(LEGACY_FIRST_ID, "Updated", "Notes", listOf("Tag"), wonLease)
    } === error)
    check(!wonLease.revoke())
    val reopened = VisionCaptureStore(directory)
    val gallery = reopened.gallery()
    check(gallery.entries == previous.entries)
    check(Files.readAllBytes(file).contentEquals(original))
    expectFailure<VisionCapturePendingReadbackException> {
        reopened.updateMetadata(LEGACY_SECOND_ID, "Retry", "", emptyList(), VisionObjectWriteLease())
    }
    check(reopened.acknowledgeReadback(checkNotNull(gallery.pendingToken)))
    check(Files.readAllBytes(file).contentEquals(original) && reopened.gallery() == previous)
}

private fun invalidMetadataLeavesEveryByteUntouched() = withDirectory { directory ->
    val store = VisionCaptureStore(directory)
    val draft = VisionCaptureDraft("Mug", jpeg(), VisionCaptureKind.OBJECT)
    val saved = store.save(listOf(draft), VisionObjectWriteLease()).single()
    store.acknowledgeGallery()
    val file = snapshot(directory)
    val original = Files.readAllBytes(file)
    val invalidEdits = listOf(
        draft.copy(label = "\ud800"),
        draft.copy(label = "\u0000"),
        draft.copy(label = "x".repeat(81)),
        draft.copy(notes = "é".repeat(1025)),
        draft.copy(notes = "\ud800"),
        draft.copy(notes = "embedded\u0000control"),
        draft.copy(tags = List(13) { "tag $it" }),
        draft.copy(tags = listOf("é".repeat(33))),
        draft.copy(tags = listOf("Kitchen", "kitchen")),
        draft.copy(tags = listOf("")),
        draft.copy(tags = listOf(" untrimmed")),
        draft.copy(tags = listOf("double,tag")),
        draft.copy(tags = listOf("first\nsecond")),
        draft.copy(tags = listOf("first\u2028second")),
        draft.copy(tags = listOf("first\u2029second")),
        draft.copy(tags = listOf("\ud800")),
    )
    val invalidNew = invalidEdits + listOf(
        draft.copy(detectedLabel = "\ud800"),
        draft.copy(detectedLabel = " "),
        draft.copy(capturedAtMillis = -1L),
        draft.copy(capturedAtMillis = Long.MIN_VALUE),
        draft.copy(capturedAtMillis = 253402300800000L),
        draft.copy(capturedAtMillis = Long.MAX_VALUE),
    )
    for (invalid in invalidNew) {
        val lease = VisionObjectWriteLease()
        expectFailure<IllegalArgumentException> { store.save(listOf(draft, invalid), lease) }
        check(lease.revoke())
        check(Files.readAllBytes(file).contentEquals(original))
    }
    for (invalid in invalidEdits) {
        val lease = VisionObjectWriteLease()
        expectFailure<IllegalArgumentException> {
            store.updateMetadata(saved.id, invalid.label, invalid.notes, invalid.tags, lease)
        }
        check(lease.revoke())
        check(Files.readAllBytes(file).contentEquals(original))
    }
    check(Files.list(directory).use { it.count() } == 1L)
    check(VisionCaptureStore(directory).gallery() == VisionCaptureGallery(listOf(saved), null))

    val maxLabel = "鉛".repeat(80)
    val maxNotes = "📝".repeat(512)
    val maxTags = List(12) { "é".repeat(31) + it.toString().padStart(2, '0') }
    val boundary = store.save(listOf(draft.copy(
        label = maxLabel, notes = maxNotes, tags = maxTags, capturedAtMillis = 253402300799999L,
    )), VisionObjectWriteLease()).single()
    check(boundary.fields() == VisionCaptureEntry(
        boundary.id, maxLabel, VisionCaptureKind.OBJECT, capturedAtMillis = 253402300799999L,
        notes = maxNotes, tags = maxTags,
    ))
    check(VisionCaptureStore(directory).entries() == listOf(saved, boundary))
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

private enum class RevokeAt { BEFORE_CLAIM, AFTER_CLAIM, AFTER_RENAME }

private fun leaseRace(revokeAt: RevokeAt) = withDirectory { directory ->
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
    val writer = when (revokeAt) {
        RevokeAt.BEFORE_CLAIM -> VisionCaptureStore(directory, beforeCommit = hook)
        RevokeAt.AFTER_CLAIM -> VisionCaptureStore(directory, afterCommitClaim = hook)
        RevokeAt.AFTER_RENAME -> VisionCaptureStore(directory)
    }
    val lease = VisionObjectWriteLease()
    val task = FutureTask {
        val result = runCatching { writer.save(listOf(person, mug), lease) }
        if (revokeAt == RevokeAt.AFTER_RENAME) hook() // Rename finished; result not delivered yet.
        result
    }
    Thread(task).start()
    try {
        check(pause.await(10, TimeUnit.SECONDS))
        check(Files.readAllBytes(file).contentEquals(original) == (revokeAt != RevokeAt.AFTER_RENAME))
        val stage = file.resolveSibling("${file.fileName}.pending")
        val marker = file.resolveSibling("${file.fileName}.readback")
        check(Files.exists(stage) == (revokeAt != RevokeAt.AFTER_RENAME))
        check(Files.exists(marker) == (revokeAt != RevokeAt.BEFORE_CLAIM))
        check(lease.revoke() == (revokeAt != RevokeAt.AFTER_RENAME)) { "Wrong revoke result at $revokeAt" }
    } finally {
        resume.countDown()
    }
    val result = task.get(10, TimeUnit.SECONDS)
    val reopened = VisionCaptureStore(directory)
    if (revokeAt != RevokeAt.AFTER_RENAME) {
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

private fun cancellationDoesNotClearAnotherReadbackMarker() = withDirectory { directory ->
    val store = VisionCaptureStore(directory)
    val draft = VisionCaptureDraft("Existing", jpeg())
    val baseline = store.save(listOf(draft), VisionObjectWriteLease())
    store.acknowledgeGallery()
    val file = snapshot(directory)
    val original = Files.readAllBytes(file)
    val marker = file.resolveSibling("${file.fileName}.readback")
    val lease = VisionObjectWriteLease()
    val otherToken = UUID.randomUUID().toString()
    val writer = VisionCaptureStore(directory, afterCommitClaim = {
        check(Files.readString(marker) != otherToken)
        Files.writeString(marker, otherToken) // Simulate marker replacement, not a supported writer.
        check(lease.revoke())
    })
    expectStoreFailure(VisionObjectFailure.CANCELLED) { writer.save(listOf(draft), lease) }
    check(Files.readAllBytes(file).contentEquals(original))
    check(store.gallery() == VisionCaptureGallery(baseline, otherToken))
    check(store.acknowledgeReadback(otherToken))
    check(Files.list(directory).use { it.count() } == 1L)
}

private fun unreadableSnapshotsAreNeverReplaced() = withDirectory { directory ->
    val store = VisionCaptureStore(directory)
    val draft = VisionCaptureDraft("Person", jpeg())
    val existing = store.save(listOf(draft), VisionObjectWriteLease()).single()
    store.acknowledgeGallery()
    val file = snapshot(directory)
    val valid = Files.readAllBytes(file)
    val cases = listOf(
        valid.copyOf().also { it[it.lastIndex - 5] = (it[it.lastIndex - 5].toInt() xor 1).toByte() } to
            VisionObjectFailure.CORRUPT,
        valid.copyOf(13) to VisionObjectFailure.CORRUPT,
        corruptWithChecksum(valid) { putInt(32, Int.MAX_VALUE) } to VisionObjectFailure.CORRUPT,
        corruptWithChecksum(valid) { putInt(4, 3) } to VisionObjectFailure.UNRECOGNIZED_SCHEMA,
        corruptWithChecksum(legacySnapshot()) { put(36, 0xff.toByte()) } to VisionObjectFailure.CORRUPT,
    )
    for ((unreadable, failure) in cases) {
        Files.write(file, unreadable)
        Files.write(file.resolveSibling("${file.fileName}.pending"), valid)
        val reopened = VisionCaptureStore(directory)
        expectStoreFailure(failure) { reopened.entries() }
        expectStoreFailure(failure) { reopened.crop(existing.id) }
        expectStoreFailure(failure) { reopened.save(listOf(draft), VisionObjectWriteLease()) }
        expectStoreFailure(failure) { reopened.delete(existing.id, VisionObjectWriteLease()) }
        expectStoreFailure(failure) { reopened.updateMetadata(existing.id, "Edit", "", emptyList(), VisionObjectWriteLease()) }
        check(Files.readAllBytes(file).contentEquals(unreadable))
    }
}

private fun corruptWithChecksum(snapshot: ByteArray, change: ByteBuffer.() -> Unit): ByteArray = snapshot.copyOf().also {
    val data = ByteBuffer.wrap(it)
    data.change()
    data.putInt(it.size - 4, CRC32().apply { update(it, 0, it.size - 4) }.value.toInt())
}

private fun malformedV2MetadataFencesReadbackAndAllWrites() = withDirectory { directory ->
    val store = VisionCaptureStore(directory)
    val draft = VisionCaptureDraft(
        "Mug", jpeg(), VisionCaptureKind.OBJECT, "cup", 1734000000000L, "note", listOf("A", "b"),
    )
    val saved = store.save(listOf(draft), VisionObjectWriteLease()).single()
    val file = snapshot(directory)
    val token = checkNotNull(store.gallery().pendingToken)
    val marker = file.resolveSibling("${file.fileName}.readback")
    val original = Files.readAllBytes(file)
    val lengths = ByteBuffer.wrap(original)
    val fields = 36 + lengths.getInt(28) + lengths.getInt(32)
    val payload = fields + 22
    val corruptions = listOf(
        corruptWithChecksum(original) { put(fields, 3) }, // Unknown kind code.
        corruptWithChecksum(original) { put(fields + 1, 2) }, // Noncanonical flag.
        corruptWithChecksum(original) { putLong(fields + 2, -2L) },
        corruptWithChecksum(original) { putInt(fields + 10, Int.MAX_VALUE) },
        corruptWithChecksum(original) { putInt(fields + 14, -1) },
        corruptWithChecksum(original) { putInt(fields + 18, 13) },
        corruptWithChecksum(original) { put(payload, 0xff.toByte()) }, // Malformed detector-label UTF-8.
        corruptWithChecksum(original) { put(payload + 3, 0) }, // Control in notes.
        corruptWithChecksum(original) { putInt(payload + 3 + 4, 0) }, // An empty tag.
        corruptWithChecksum(original) { put(original.size - 5, 'a'.code.toByte()) }, // Duplicate tag A/a.
    )
    for (unreadable in corruptions) {
        Files.write(file, unreadable)
        expectStoreFailure(VisionObjectFailure.CORRUPT) { store.gallery() }
        expectStoreFailure(VisionObjectFailure.CORRUPT) { store.acknowledgeReadback(token) }
        expectFailure<VisionCapturePendingReadbackException> { store.save(listOf(draft), VisionObjectWriteLease()) }
        expectFailure<VisionCapturePendingReadbackException> { store.delete(saved.id, VisionObjectWriteLease()) }
        expectFailure<VisionCapturePendingReadbackException> {
            store.updateMetadata(saved.id, "Updated", "", emptyList(), VisionObjectWriteLease())
        }
        check(Files.readAllBytes(file).contentEquals(unreadable) && Files.readString(marker) == token)
    }
    Files.write(file, original)
    check(store.acknowledgeReadback(token))
    check(store.entries() == listOf(saved))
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
        expectFailure<IllegalArgumentException> { store.updateMetadata(invalid, "Edit", "", emptyList(), VisionObjectWriteLease()) }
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

private fun staleCaptureConfirmationCannotDeleteEditedRow() = withDirectory { directory ->
    val store = VisionCaptureStore(directory)
    val draft = VisionCaptureDraft("Cup", jpeg(), notes = "Original", tags = listOf("shelf"))
    val saved = store.save(listOf(draft), VisionObjectWriteLease()).single()
    store.acknowledgeGallery()
    val expected = store.gallery().entries.single()
    check(expected == saved)
    val reopened = VisionCaptureStore(directory)
    val edited = reopened.updateMetadata(saved.id, "Cup", "Edited", listOf("desk"), VisionObjectWriteLease())
    expectFailure<VisionCapturePendingReadbackException> { store.deleteIfUnchanged(expected, VisionObjectWriteLease()) }
    reopened.acknowledgeGallery()

    val file = snapshot(directory)
    val bytes = Files.readAllBytes(file)
    val staleLease = VisionObjectWriteLease()
    check(!store.deleteIfUnchanged(expected, staleLease)) { "Stale confirmation removed an edited capture" }
    check(staleLease.revoke())
    check(Files.readAllBytes(file).contentEquals(bytes))
    check(store.gallery().pendingToken == null)
    check(store.crop(saved.id)?.contentEquals(draft.cropJpeg) == true)
    val fresh = store.gallery().entries.single()
    check(fresh == edited)
    val noTokenLease = VisionObjectWriteLease()
    check(!store.deleteIfUnchanged(fresh.fields(), noTokenLease) && noTokenLease.revoke())
    check(store.deleteIfUnchanged(fresh, VisionObjectWriteLease()))
    check(store.gallery().entries.isEmpty())
    reopened.acknowledgeGallery()
    val absentLease = VisionObjectWriteLease()
    check(!store.deleteIfUnchanged(fresh, absentLease) && absentLease.revoke())
}

private fun captureConfirmationIncludesCropBytes() = withDirectory { directory ->
    val file = directory.resolve("vision-capture-store.bin")
    Files.write(file, legacySnapshot())
    val store = VisionCaptureStore(directory)
    val expected = store.entries().first()
    val replacement = legacySnapshot(listOf(
        Triple(expected.id, expected.label.encodeToByteArray(), jpeg(alternate = true)),
        Triple(LEGACY_SECOND_ID, LEGACY_SECOND_LABEL.encodeToByteArray(), jpeg(alternate = true)),
    ))
    Files.write(file, replacement)
    val lease = VisionObjectWriteLease()
    check(!store.deleteIfUnchanged(expected, lease)) { "Confirmation ignored replaced crop bytes" }
    check(lease.revoke())
    check(Files.readAllBytes(file).contentEquals(replacement) && store.gallery().pendingToken == null)
    val fresh = store.entries().first()
    check(fresh.fields() == expected.fields())
    check(store.deleteIfUnchanged(fresh, VisionObjectWriteLease()))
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

private fun expandedLegacyRecordsStillHonorTheStorageCap() = withDirectory { directory ->
    val maxBytes = 8 * 1024 * 1024
    val large = sizedJpeg(192 * 1024)
    val label = "X".encodeToByteArray()
    val lastSize = maxBytes - 16 - 43 * (24 + label.size) - 42 * large.size
    val tail = sizedJpeg(lastSize)
    val rows = (List(42) { large } + tail).mapIndexed { index, crop ->
        Triple(UUID(0, (index + 1).toLong()).toString(), label, crop)
    }
    val original = legacySnapshot(rows)
    check(original.size == maxBytes)
    val file = directory.resolve("vision-capture-store.bin")
    Files.write(file, original)
    val store = VisionCaptureStore(directory)
    val saved = store.entries()
    check(saved.map { it.id } == rows.map { it.first })
    val editLease = VisionObjectWriteLease()
    expectStoreFailure(VisionObjectFailure.STORAGE_LIMIT) {
        store.updateMetadata(saved.last().id, "X", "Notes", emptyList(), editLease)
    }
    check(editLease.revoke())
    check(Files.readAllBytes(file).contentEquals(original))
    check(VisionCaptureStore(directory).gallery() == VisionCaptureGallery(saved, null))

    check(store.delete(saved.first().id, VisionObjectWriteLease()))
    val reopened = VisionCaptureStore(directory)
    check(reopened.entries() == saved.drop(1))
    check(reopened.crop(saved.last().id)?.contentEquals(tail) == true)
    check(Files.size(file) < maxBytes)
    reopened.acknowledgeGallery()
    check(reopened.updateMetadata(saved.last().id, "X", "Notes", emptyList(), VisionObjectWriteLease())?.fields() ==
        saved.last().fields().copy(notes = "Notes"))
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
    if (args.isNotEmpty() && args[0] != "--case") haltDuringWrite(args[0], Path.of(args[1]))
    val tests = listOf(
        "lost success fences all writes after reopen" to ::lostSuccessFencesAllWritesAfterReopen,
        "abrupt process halt preserves commit boundary" to ::abruptProcessExitPreservesCommitBoundary,
        "exact acknowledgement requires readable snapshot" to ::exactAcknowledgementRequiresReadableSnapshot,
        "mixed batch exact round trip" to ::mixedBatchRoundTrips,
        "invalid second item writes nothing" to ::invalidSecondItemWritesNothing,
        "v1 reads and acknowledgement do not migrate" to ::legacyReadsAndAcknowledgementDoNotMigrate,
        "metadata edits migrate v1 without touching references" to ::metadataEditMigratesLegacyWithoutTouchingReferences,
        "metadata edit preserves typed fields and fences stale tokens" to ::metadataEditRetainsTypedFieldsAndFencesStaleTokens,
        "cancelled or uncertain edits retain v1 bytes" to ::cancelledOrUncertainMetadataEditLeavesLegacyBytes,
        "invalid metadata leaves every byte untouched" to ::invalidMetadataLeavesEveryByteUntouched,
        "abandoned stage never recovers" to ::abandonedStageNeverRecovers,
        "revocation wins before claim" to { leaseRace(RevokeAt.BEFORE_CLAIM) },
        "revocation wins after claim before rename" to { leaseRace(RevokeAt.AFTER_CLAIM) },
        "rename wins before revocation" to { leaseRace(RevokeAt.AFTER_RENAME) },
        "cancellation does not clear another marker" to ::cancellationDoesNotClearAnotherReadbackMarker,
        "unreadable snapshots are never replaced" to ::unreadableSnapshotsAreNeverReplaced,
        "malformed v2 metadata fences readback and all writes" to ::malformedV2MetadataFencesReadbackAndAllWrites,
        "delete and reject unsafe IDs" to ::deleteAndRejectUnsafeIds,
        "stale capture confirmation cannot delete edited row" to ::staleCaptureConfirmationCannotDeleteEditedRow,
        "capture confirmation includes crop bytes" to ::captureConfirmationIncludesCropBytes,
        "capacity rejects entire batches" to ::capacitiesRejectEntireBatches,
        "expanded v1 records still honor storage cap" to ::expandedLegacyRecordsStillHonorTheStorageCap,
        "symlinks cannot redirect reads or writes" to ::symlinkCannotRedirectReadsOrWrites,
        "blocked staging does not claim or modify" to ::blockedStagingDoesNotClaimOrModify,
        "delete storage failure preserves every crop" to ::deleteStorageFailurePreservesEveryCrop,
        "My Objects remain independent" to ::myObjectsRemainIndependent,
    )
    val selected = if (args.isEmpty()) tests else tests.filter { it.first == args[1] }
    require(selected.isNotEmpty()) { "No matching VisionCaptureStore contract case" }
    for ((name, test) in selected) {
        test()
        println("PASS: $name")
    }
    println("VisionCaptureStore: ${selected.size} cases passed")
}
