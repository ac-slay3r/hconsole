package com.hermesagent.hermes_android.vision

import android.content.Context

import java.io.ByteArrayOutputStream
import java.io.DataOutputStream
import java.io.IOException
import java.nio.ByteBuffer
import java.nio.file.Files
import java.nio.file.Path
import java.nio.file.StandardCopyOption
import java.nio.file.attribute.BasicFileAttributes
import java.util.Base64
import java.util.concurrent.Callable
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit.SECONDS
import java.util.zip.CRC32


private fun fixture(test: (Path, VisionObjectLibrary) -> Unit) {
    val directory = Files.createTempDirectory("vision-object-library-fixture-")
    try {
        test(directory, libraryAt(directory))
    } finally {
        directory.toFile().deleteRecursively()
    }
}

private fun libraryAt(directory: Path) = VisionObjectLibrary(directory, VisionObjectLibrary.MODEL_ID)

private fun Path.committed() = resolve(VisionObjectLibrary.FILE_NAME)

// Two generated solid-color 8×8 JPEGs, shared header and independent compressed pixel data.
private const val JPEG_HEADER = "/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAgGBgcGBQgHBwcJCQgKDBQNDAsLDBkSEw" +
    "8UHRofHh0aHBwgJC4nICIsIxwcKDcpLDAxNDQ0Hyc5PTgyPC4zNDL/2wBDAQkJCQwLDBgNDRgyIRwhMjIyMjIyMjIy" +
    "MjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjL/wAARCAAIAAgDASIAAhEBAxEB/8QAFQABAQAA" +
    "AAAAAAAAAAAAAAAAAAX/xAAUEAEAAAAAAAAAAAAAAAAAAAAA/8QAFQEBAQAAAAAAAAAAAAAAAAAABgf/xAAUEQEAAAAAAAA" +
    "AAAAAAAAAAAAA/9oADAMBAAIRAxEAPwC"
private val firstJpeg = Base64.getDecoder().decode(JPEG_HEADER + "WAMq6/9k=")
private val secondJpeg = Base64.getDecoder().decode(JPEG_HEADER + "MAogm/9k=")

private fun VisionObjectLibrary.saveFixture(name: String, notes: String, reference: FloatArray,
    objectId: String? = null) = save(name, notes, reference, firstJpeg, objectId)

private inline fun <reified T : Throwable> fails(block: () -> Unit) {
    val error = runCatching(block).exceptionOrNull()
    check(error is T) { "Expected ${T::class.simpleName}, got ${error?.javaClass?.simpleName}" }
}

private fun failsWith(kind: VisionObjectFailure, block: () -> Unit): VisionObjectStoreException {
    val error = runCatching(block).exceptionOrNull()
    check(error is VisionObjectStoreException && error.kind == kind) {
        "Expected store failure $kind, got ${(error as? VisionObjectStoreException)?.kind}: ${error?.message}"
    }
    return error
}

private fun persistence() = fixture { directory, library ->
    check(library.entries().isEmpty())
    val saved = library.saveFixture("Fixture mug", "Steam\n☕", floatArrayOf(3f, 4f))
    check(saved.id.isNotBlank() && saved.id != saved.name)
    check(saved.referenceCount == 1)
    val reopened = libraryAt(directory)
    check(reopened.entries() == listOf(saved))
    val changed = reopened.edit(saved.id, "Fixture cup", "Changed")
    check(changed.id == saved.id && changed.referenceCount == 1)
    check(library.entries() == listOf(changed))
    check(library.match(floatArrayOf(6f, 8f))?.name == "Fixture cup")
    check(reopened.delete(saved.id))
    check(!reopened.delete(saved.id))
    check(libraryAt(directory).entries().isEmpty())
}

private fun multipleViews() = fixture { directory, library ->
    val first = floatArrayOf(1f, 0f, 0f)
    val second = floatArrayOf(0f, 1f, 0f)
    val saved = library.saveFixture("Fixture mug", "", first)
    check(library.match(second) == null)
    check(library.saveFixture(saved.name, saved.notes, first, saved.id).referenceCount == 2)
    val third = library.saveFixture(saved.name, saved.notes, second, saved.id)
    check(third.id == saved.id && third.referenceCount == 3)
    first[0] = Float.NaN
    second[1] = Float.NaN
    check(libraryAt(directory).entries() == listOf(third))
    check(library.match(floatArrayOf(10f, 0f, 0f))?.score == 1f)
    check(library.match(floatArrayOf(0f, 10f, 0f))?.id == saved.id)
}

private fun cropRoundTripAndRemoval() = fixture { directory, library ->
    val supplied = firstJpeg.copyOf()
    val saved = library.save("Fixture object", "Notes", floatArrayOf(1f, 0f), supplied)
    supplied.fill(0)
    val reopened = libraryAt(directory)
    check(reopened.crops(saved.id).single().contentEquals(firstJpeg))
    val added = reopened.save(saved.name, saved.notes, floatArrayOf(0f, 1f), secondJpeg, saved.id)
    check(added.referenceCount == 2)
    val afterAppend = libraryAt(directory).crops(saved.id)
    check(afterAppend.size == 2 && afterAppend[0].contentEquals(firstJpeg) && afterAppend[1].contentEquals(secondJpeg))
    afterAppend[1].fill(0)
    check(reopened.crops(saved.id)[1].contentEquals(secondJpeg))
    check(reopened.delete(saved.id))
    check(libraryAt(directory).crops(saved.id).isEmpty())
    check(Files.size(directory.committed()) < firstJpeg.size)
    check(Files.list(directory).use { it.count() } == 1L)
}

private fun appendDoesNotUndoAnEdit() = fixture { directory, library ->
    val reference = floatArrayOf(1f, 0f)
    val stale = library.saveFixture("Old name", "Old notes", reference)
    val updated = libraryAt(directory).edit(stale.id, "New name", "New notes")
    val append = library.saveFixture(stale.name, stale.notes, reference, stale.id)
    check(append.copy(rowFingerprint = null) == updated.copy(referenceCount = 2, rowFingerprint = null))
    check(append.rowFingerprint != updated.rowFingerprint)
}

private fun productionDimensions() = fixture { directory, _ ->
    val context = Context(directory.toFile())
    val library = VisionObjectLibrary(context)
    fails<IllegalArgumentException> { library.saveFixture("Wrong size", "", floatArrayOf(1f, 0f)) }
    check(!Files.exists(directory.committed()))
    val reference = FloatArray(1024) { 1f }
    val saved = library.saveFixture("Fixture", "", reference)
    check(VisionObjectLibrary(context).match(reference)?.id == saved.id)
    check(VisionObjectLibrary(context).match(floatArrayOf(1f, 0f)) == null)
}

private fun ambiguityAndDuplicateNames() = fixture { _, library ->
    val first = library.saveFixture("Fixture mug", "First", floatArrayOf(1f, 0f, 0f))
    val similar = library.saveFixture("Fixture mug", "Second", floatArrayOf(0.99f, 0.14f, 0f))
    check(first.id != similar.id)
    check(library.entries() == listOf(first, similar))
    check(library.match(floatArrayOf(1f, 0f, 0f)) == null)
    val unique = library.saveFixture("Fixture pencil", "", floatArrayOf(0f, 0f, 1f))
    check(library.match(floatArrayOf(0f, 0f, 2f))?.id == unique.id)
    check(library.match(floatArrayOf(-1f, 0f, 0f)) == null)
    // A query below threshold for every entry does not match, even with a winner.
    check(library.match(floatArrayOf(0.60f, 0.48f, 0.64f)) == null)
    check(library.delete(similar.id))
    check(library.match(floatArrayOf(1f, 0f, 0f))?.id == first.id)
}

private fun staleObjectConfirmationCannotRemoveAppendedReference() = fixture { directory, library ->
    val saved = library.saveFixture("Cup", "Original", floatArrayOf(1f, 0f))
    val expected = library.entries().single()
    check(expected == saved)
    val reopened = libraryAt(directory)
    reopened.saveFixture("Ignored", "Ignored", floatArrayOf(0f, 1f), saved.id)
    val bytes = Files.readAllBytes(directory.committed())
    val staleLease = VisionObjectWriteLease()
    check(!library.deleteIfUnchanged(expected, staleLease)) { "Stale confirmation removed a newly appended reference" }
    check(staleLease.revoke())
    check(Files.readAllBytes(directory.committed()).contentEquals(bytes))
    check(library.crops(saved.id).size == 2)
    val fresh = reopened.entries().single()
    check(fresh.id == saved.id && fresh.referenceCount == 2)
    val noTokenLease = VisionObjectWriteLease()
    check(!library.deleteIfUnchanged(fresh.copy(rowFingerprint = null), noTokenLease) && noTokenLease.revoke())
    check(library.deleteIfUnchanged(fresh, VisionObjectWriteLease()))
    check(reopened.entries().isEmpty())
    val absentLease = VisionObjectWriteLease()
    check(!library.deleteIfUnchanged(fresh, absentLease) && absentLease.revoke())
}

private fun objectConfirmationIncludesReferencePayload() = fixture { directory, library ->
    library.saveFixture("Cup", "Original", floatArrayOf(1f, 0f))
    val expected = library.entries().single()
    val file = directory.committed()
    val replacement = Files.readAllBytes(file).also {
        val footer = it.size - Int.SIZE_BYTES
        val data = ByteBuffer.wrap(it)
        // Replace a normalized vector without changing any UUID, metadata, or reference count.
        data.putFloat(footer - 2 * Float.SIZE_BYTES, 0f).putFloat(footer - Float.SIZE_BYTES, 1f)
        data.putInt(footer, CRC32().apply { update(it, 0, footer) }.value.toInt())
    }
    Files.write(file, replacement)
    val lease = VisionObjectWriteLease()
    check(!library.deleteIfUnchanged(expected, lease)) { "Confirmation ignored replaced reference payload" }
    check(lease.revoke())
    check(Files.readAllBytes(file).contentEquals(replacement))
    check(library.deleteIfUnchanged(library.entries().single(), VisionObjectWriteLease()))
}

private fun dimensionAndModelMismatch() = fixture { directory, library ->
    val reference = floatArrayOf(1f, 0f)
    val saved = library.saveFixture("Fixture object", "", reference)
    val bytes = Files.readAllBytes(directory.committed())
    fails<IllegalArgumentException> { library.saveFixture("Other", "", floatArrayOf(1f, 0f, 0f)) }
    check(library.match(floatArrayOf(1f, 0f, 0f)) == null)
    val foreign = VisionObjectLibrary(directory, "fixture-foreign-model", 2)
    check(failsWith(VisionObjectFailure.INCOMPATIBLE) { foreign.entries() }.resetConfirmation == null)
    fails<IOException> { foreign.match(reference) }
    fails<IOException> { foreign.saveFixture("Other", "", reference) }
    fails<IOException> { foreign.edit(saved.id, "Other", "") }
    fails<IOException> { foreign.delete(saved.id) }
    val wrongSize = VisionObjectLibrary(directory, VisionObjectLibrary.MODEL_ID, 3)
    fails<IOException> { wrongSize.entries() }
    fails<IOException> { wrongSize.saveFixture("Other", "", floatArrayOf(1f, 0f, 0f)) }
    check(Files.readAllBytes(directory.committed()).contentEquals(bytes))
    check(library.delete(saved.id))
    fails<IllegalArgumentException> { libraryAt(directory).saveFixture("Other", "", floatArrayOf(1f, 0f, 0f)) }
}

private fun invalidInputs() = fixture { directory, library ->
    val good = floatArrayOf(1f, 0f)
    val saved = library.saveFixture("Fixture object", "", good)
    val bytes = Files.readAllBytes(directory.committed())
    for (bad in listOf(floatArrayOf(), floatArrayOf(0f, -0f), floatArrayOf(Float.NaN, 1f),
            floatArrayOf(Float.POSITIVE_INFINITY, 1f), FloatArray(VisionObjectLibrary.MAX_DIMENSIONS + 1) { 1f })) {
        fails<IllegalArgumentException> { library.saveFixture("Other", "", bad) }
        check(library.match(bad) == null)
    }
    fails<IllegalArgumentException> { library.saveFixture(" \n", "", good) }
    fails<IllegalArgumentException> { library.save("Other", "", good, byteArrayOf(1, 2, 3)) }
    failsWith(VisionObjectFailure.STORAGE_LIMIT) {
        library.save("Other", "", good, paddedJpeg(VisionObjectLibrary.MAX_CROP_BYTES + 1))
    }
    fails<IllegalArgumentException> { library.edit(saved.id, "n".repeat(VisionObjectLibrary.MAX_NAME_LENGTH + 1), "") }
    fails<IllegalArgumentException> { library.edit(saved.id, saved.name, "n".repeat(VisionObjectLibrary.MAX_NOTES_LENGTH + 1)) }
    fails<IllegalArgumentException> { library.saveFixture(saved.name, saved.notes, good, "unknown") }
    fails<IllegalArgumentException> { library.edit("unknown", "Other", "") }
    check(Files.readAllBytes(directory.committed()).contentEquals(bytes))
    check(library.match(floatArrayOf(Float.MIN_VALUE, 0f))?.id == saved.id)
    check(library.match(floatArrayOf(Float.MAX_VALUE, 0f))?.id == saved.id)
}

private fun corruptStoreCannotBeOverwritten() = fixture { directory, library ->
    val reference = floatArrayOf(1f, 0f)
    val saved = library.saveFixture("Fixture object", "", reference)
    val store = directory.committed()
    val valid = Files.readAllBytes(store)
    // Corruption in a reference with a valid checksum must still fail vector validation.
    val nan = valid.copyOf().also {
        val checksumOffset = it.size - Int.SIZE_BYTES
        val buffer = ByteBuffer.wrap(it)
        buffer.putFloat(checksumOffset - Float.SIZE_BYTES, Float.NaN)
        buffer.putInt(checksumOffset, CRC32().apply { update(it, 0, checksumOffset) }.value.toInt())
    }
    for (bad in listOf(byteArrayOf(), valid.copyOf(28), valid.copyOf().apply {
            this[lastIndex] = (this[lastIndex].toInt() xor 1).toByte()
        },
            nan, ByteArray(VisionObjectLibrary.MAX_BYTES + 1))) {
        Files.write(store, bad)
        val reopened = libraryAt(directory)
        failsWith(VisionObjectFailure.CORRUPT) { reopened.entries() }
        fails<IOException> { reopened.saveFixture("Other", "", reference) }
        fails<IOException> { reopened.edit(saved.id, "Other", "") }
        fails<IOException> { reopened.delete(saved.id) }
        check(Files.readAllBytes(store).contentEquals(bad))
    }
}

private fun unsupportedSchemaPreservesCommittedBytes() = fixture { directory, library ->
    val reference = floatArrayOf(1f, 0f)
    val saved = library.saveFixture("Fixture", "", reference)
    val committed = directory.committed()
    val bytes = Files.readAllBytes(committed)
    val checksumOffset = bytes.size - Int.SIZE_BYTES
    ByteBuffer.wrap(bytes).apply {
        putInt(Int.SIZE_BYTES, Int.MAX_VALUE)
        putInt(checksumOffset, CRC32().apply { update(bytes, 0, checksumOffset) }.value.toInt())
    }
    Files.write(committed, bytes)
    failsWith(VisionObjectFailure.UNRECOGNIZED_SCHEMA) { library.entries() }
    fails<IOException> { library.saveFixture("Other", "", reference) }
    fails<IOException> { library.edit(saved.id, "Other", "") }
    fails<IOException> { library.delete(saved.id) }
    fails<IOException> { library.reset(lease = VisionObjectWriteLease(), confirmation = null) }
    check(Files.readAllBytes(committed).contentEquals(bytes))
}

private fun schemaBitDamageIsUnrecognized() = fixture { directory, library ->
    val reference = floatArrayOf(1f, 0f)
    library.saveFixture("Fixture", "", reference)
    val committed = directory.committed()
    val bytes = Files.readAllBytes(committed)
    bytes[2 * Int.SIZE_BYTES - 1] = (bytes[2 * Int.SIZE_BYTES - 1].toInt() xor 1).toByte()
    Files.write(committed, bytes) // Do not recompute the checksum after the bit flip.
    val original = checkNotNull(failsWith(VisionObjectFailure.UNRECOGNIZED_SCHEMA) {
        library.entries()
    }.resetConfirmation)
    fails<IOException> { library.reset(lease = VisionObjectWriteLease(), confirmation = null) }
    check(Files.readAllBytes(committed).contentEquals(bytes))
    fails<IOException> { libraryAt(directory).reset(VisionObjectWriteLease(), original) }
    val attributes = Files.readAttributes(committed, BasicFileAttributes::class.java)
    val replacement = committed.resolveSibling("replacement-fixture")
    Files.setLastModifiedTime(Files.write(replacement, bytes), attributes.lastModifiedTime())
    Files.move(replacement, committed, StandardCopyOption.REPLACE_EXISTING)
    fails<IOException> { library.reset(VisionObjectWriteLease(), original) }
    check(Files.readAllBytes(committed).contentEquals(bytes))
    val confirmed = checkNotNull(failsWith(VisionObjectFailure.UNRECOGNIZED_SCHEMA) {
        library.entries()
    }.resetConfirmation)
    library.reset(VisionObjectWriteLease(), confirmed)
    check(!Files.exists(committed))
    check(library.saveFixture("Fresh", "", reference).name == "Fresh")
}

private fun resetRequiresCorruptionAndAuthorization() = fixture { directory, library ->
    val reference = floatArrayOf(1f, 0f)
    val committed = directory.committed()
    val pending = committed.resolveSibling("${committed.fileName}.pending")
    val saved = library.saveFixture("Fixture", "", reference)
    val valid = Files.readAllBytes(committed)
    val corrupt = valid.copyOf(17)
    fails<IOException> { library.reset(lease = VisionObjectWriteLease(), confirmation = null) }
    check(Files.readAllBytes(committed).contentEquals(valid))
    Files.write(committed, corrupt)
    val stale = checkNotNull(failsWith(VisionObjectFailure.CORRUPT) { library.entries() }.resetConfirmation)
    val restored = committed.resolveSibling("restored-fixture")
    Files.move(Files.write(restored, valid), committed, StandardCopyOption.REPLACE_EXISTING)
    fails<IOException> { library.reset(VisionObjectWriteLease(), stale) }
    check(library.entries() == listOf(saved))
    Files.write(committed, corrupt)
    val confirmed = checkNotNull(failsWith(VisionObjectFailure.CORRUPT) { library.entries() }.resetConfirmation)
    Files.write(pending, valid)
    val revoked = VisionObjectWriteLease()
    check(revoked.revoke())
    failsWith(VisionObjectFailure.CANCELLED) { library.reset(revoked, confirmed) }
    check(Files.readAllBytes(committed).contentEquals(corrupt))
    check(Files.readAllBytes(pending).contentEquals(valid))
    val authorized = VisionObjectWriteLease()
    library.reset(authorized, confirmed)
    check(!authorized.revoke())
    check(!Files.exists(committed) && !Files.exists(pending))
    check(library.entries().isEmpty())
    check(library.saveFixture("Fresh", "", reference).name == "Fresh")
}

private fun oldResetCannotEraseInPlaceRestoration() = fixture { directory, library ->
    val saved = library.saveFixture("Fixture", "", floatArrayOf(1f, 0f))
    val committed = directory.committed()
    val valid = Files.readAllBytes(committed)
    val corrupt = valid.copyOf().apply { this[lastIndex] = (last().toInt() xor 1).toByte() }
    val unsupported = valid.copyOf().also {
        val end = it.size - Int.SIZE_BYTES
        ByteBuffer.wrap(it).putInt(Int.SIZE_BYTES, Int.MAX_VALUE)
            .putInt(end, CRC32().apply { update(it, 0, end) }.value.toInt())
    }
    val differentCorruption = corrupt.copyOf().apply { this[lastIndex] = (last().toInt() xor 2).toByte() }
    for (replacement in listOf(valid, unsupported, differentCorruption)) {
        Files.write(committed, corrupt)
        val original = Files.readAttributes(committed, BasicFileAttributes::class.java)
        val stale = checkNotNull(failsWith(VisionObjectFailure.CORRUPT) { library.entries() }.resetConfirmation)
        Files.write(committed, replacement)
        Files.setLastModifiedTime(committed, original.lastModifiedTime())
        val current = Files.readAttributes(committed, BasicFileAttributes::class.java)
        check(current.fileKey() == original.fileKey() && current.size() == original.size() &&
            current.lastModifiedTime() == original.lastModifiedTime())
        if (replacement === differentCorruption) {
            // A newer observation cannot change what the open confirmation page authorizes.
            checkNotNull(failsWith(VisionObjectFailure.CORRUPT) { library.entries() }.resetConfirmation)
        }
        fails<IOException> { library.reset(VisionObjectWriteLease(), stale) }
        check(Files.readAllBytes(committed).contentEquals(replacement))
    }
    Files.write(committed, valid)
    check(library.entries() == listOf(saved))
}

private fun nonFileStoreCannotBeOverwritten() = fixture { directory, library ->
    val store = directory.committed()
    val missing = directory.resolve("missing-fixture")
    Files.createSymbolicLink(store, missing)
    fails<IOException> { library.entries() }
    fails<IOException> { library.saveFixture("Other", "", floatArrayOf(1f, 0f)) }
    check(Files.isSymbolicLink(store))
    check(!Files.exists(missing))
}

private fun oversizedStoreHasNoResetConfirmation() = fixture { directory, library ->
    val bytes = ByteArray(VisionObjectLibrary.MAX_BYTES + 1)
    val committed = directory.committed()
    Files.write(committed, bytes)
    check(failsWith(VisionObjectFailure.CORRUPT) { library.entries() }.resetConfirmation == null)
    ByteBuffer.wrap(bytes).putInt(0x564f424a).putInt(Int.MAX_VALUE)
    Files.write(committed, bytes)
    check(failsWith(VisionObjectFailure.UNRECOGNIZED_SCHEMA) { library.entries() }.resetConfirmation == null)
    fails<IOException> { library.reset(lease = VisionObjectWriteLease(), confirmation = null) }
    check(Files.readAllBytes(committed).contentEquals(bytes))
}

private fun objectAndViewCaps() = fixture { _, library ->
    val reference = floatArrayOf(1f, 0f)
    val saved = library.saveFixture("Fixture object", "", reference)
    repeat(VisionObjectLibrary.MAX_REFERENCES - 1) {
        library.saveFixture(saved.name, saved.notes, reference, saved.id)
    }
    failsWith(VisionObjectFailure.VIEW_LIMIT) { library.saveFixture("Would rename", "Would edit", reference, saved.id) }
    val full = library.entries().single()
    check(full.copy(rowFingerprint = null) ==
        saved.copy(referenceCount = VisionObjectLibrary.MAX_REFERENCES, rowFingerprint = null))
    check(full.rowFingerprint != saved.rowFingerprint)
    repeat(VisionObjectLibrary.MAX_OBJECTS - 1) { library.saveFixture("Other $it", "", reference) }
    failsWith(VisionObjectFailure.OBJECT_LIMIT) { library.saveFixture("Over limit", "", reference) }
    check(library.entries().size == VisionObjectLibrary.MAX_OBJECTS)
}

private fun paddedJpeg(size: Int): ByteArray {
    val buffer = ByteArrayOutputStream()
    val output = DataOutputStream(buffer)
    output.write(firstJpeg, 0, 2)
    var remaining = size - firstJpeg.size
    while (remaining > 0) {
        // Legal APP15 segments expand a valid disposable JPEG to the desired size.
        val length = minOf(remaining, 32_768)
        check(length >= 4)
        output.writeShort(0xffef)
        output.writeShort(length - 2)
        output.write(ByteArray(length - 4))
        remaining -= length
    }
    output.write(firstJpeg, 2, firstJpeg.size - 2)
    return buffer.toByteArray()
}

private fun byteCap() = fixture { directory, library ->
    val reference = floatArrayOf(1f, 0f)
    val large = paddedJpeg(VisionObjectLibrary.MAX_CROP_BYTES)
    val bytesPerView = large.size + Int.SIZE_BYTES + reference.size * Float.SIZE_BYTES
    val store = directory.committed()
    val perEntry = VisionObjectLibrary.MAX_REFERENCES
    // The per-entry headers in this fixture fit comfortably in the remainder.
    val maxViews = VisionObjectLibrary.MAX_BYTES / bytesPerView
    var saved: VisionObjectEntry? = null
    repeat(maxViews) { i ->
        saved = library.save("Fixture", "", reference, large, if (i % perEntry == 0) null else saved!!.id)
    }
    val bytes = Files.readAllBytes(store)
    check(bytes.size < VisionObjectLibrary.MAX_BYTES)
    failsWith(VisionObjectFailure.STORAGE_LIMIT) { library.save("Over limit", "", reference, large) }
    check(Files.readAllBytes(store).contentEquals(bytes))
    check(library.entries().sumOf { it.referenceCount } == maxViews)
}

private fun failedWriteAndPendingRecovery() = fixture { directory, library ->
    val reference = floatArrayOf(1f, 0f)
    val saved = library.saveFixture("Fixture object", "", reference)
    val committed = directory.committed()
    val bytes = Files.readAllBytes(committed)
    val pending = committed.resolveSibling("${committed.fileName}.pending")
    Files.createDirectory(pending)
    val obstruction = Files.write(pending.resolve("obstruction"), byteArrayOf(1))
    fails<IOException> { library.saveFixture("Other", "", reference) }
    fails<IOException> { library.edit(saved.id, "Other", "") }
    fails<IOException> { library.delete(saved.id) }
    check(Files.readAllBytes(committed).contentEquals(bytes))
    check(libraryAt(directory).entries() == listOf(saved))
    Files.delete(obstruction)
    Files.delete(pending)
    Files.write(pending, byteArrayOf(1, 2, 3))
    check(libraryAt(directory).entries() == listOf(saved))
    val edited = library.edit(saved.id, "Recovered", "")
    check(libraryAt(directory).entries() == listOf(edited))
    check(!Files.exists(pending))
    check(Files.list(directory).use { it.count() } == 1L)
}

private fun abandonedPendingIsNotRecovered() = fixture { directory, library ->
    val reference = floatArrayOf(1f, 0f)
    val committed = directory.committed()
    val pending = committed.resolveSibling("${committed.fileName}.pending")
    val saved = library.saveFixture("Committed", "", reference)
    val committedBytes = Files.readAllBytes(committed)
    library.save("Uncommitted", "", reference, secondJpeg)
    val abandonedBytes = Files.readAllBytes(committed)
    Files.write(committed, committedBytes)
    Files.write(pending, abandonedBytes)
    check(libraryAt(directory).entries() == listOf(saved))
    check(!Files.exists(pending)) { "Reopening must unlink an abandoned staged crop" }
    check(Files.readAllBytes(committed).contentEquals(committedBytes))

    Files.delete(committed)
    Files.write(pending, abandonedBytes)
    check(libraryAt(directory).match(reference) == null)
    check(!Files.exists(pending) && !Files.exists(committed))
}

private fun concurrentInstances() = fixture { directory, library ->
    val pool = Executors.newFixedThreadPool(4)
    try {
        val writes = List(16) { i -> Callable {
            libraryAt(directory).saveFixture("Fixture $i", "", floatArrayOf(1f, 0f))
        } }
        val saved = pool.invokeAll(writes).map { it.get() }
        check(library.entries().toSet() == saved.toSet())
        check(library.entries().size == writes.size)
    } finally {
        pool.shutdownNow()
    }
}

private fun verifyCommitRace(commitWins: Boolean) = fixture { directory, library ->
    val reference = floatArrayOf(1f, 0f)
    val saved = library.saveFixture("Committed", "", reference)
    val committed = directory.committed()
    val pending = committed.resolveSibling("${committed.fileName}.pending")
    val bytes = Files.readAllBytes(committed)
    val pool = Executors.newSingleThreadExecutor()
    try {
        for (operation in listOf("save", "edit", "delete")) {
            val lease = VisionObjectWriteLease()
            val reached = CountDownLatch(1)
            val resume = CountDownLatch(1)
            val pause = { reached.countDown(); check(resume.await(10, SECONDS)) }
            val writer = VisionObjectLibrary(directory, VisionObjectLibrary.MODEL_ID,
                beforeCommit = if (commitWins) null else pause,
                afterCommitClaim = if (commitWins) pause else null)
            val mutation = pool.submit(Callable {
                runCatching {
                    when (operation) {
                        "save" -> writer.save("New view", "", reference, secondJpeg, saved.id, lease = lease)
                        "edit" -> writer.edit(saved.id, "Edited", "", lease = lease)
                        else -> writer.delete(saved.id, lease = lease)
                    }
                }
            })
            try {
                check(reached.await(10, SECONDS)) { "$operation did not reach staging" }
                val staged = Files.readAllBytes(pending)
                check(staged.isNotEmpty() && !staged.contentEquals(bytes))
                check(Files.readAllBytes(committed).contentEquals(bytes))
                check(lease.isActive())
                check(lease.revoke() == !commitWins)
                check(lease.isActive() == commitWins)
            } finally {
                resume.countDown()
            }
            val result = mutation.get(10, SECONDS)
            if (commitWins) {
                check(result.isSuccess)
                val reopened = libraryAt(directory)
                when (operation) {
                    "save" -> check(reopened.crops(saved.id).last().contentEquals(secondJpeg))
                    "edit" -> check(reopened.entries().single().name == "Edited")
                    else -> check(reopened.entries().isEmpty())
                }
                Files.write(committed, bytes)
            } else {
                val error = result.exceptionOrNull()
                check(error is VisionObjectStoreException && error.kind == VisionObjectFailure.CANCELLED)
                check(Files.readAllBytes(committed).contentEquals(bytes))
                check(libraryAt(directory).entries() == listOf(saved))
            }
            check(!Files.exists(pending))
            check(!lease.revoke())
        }
    } finally {
        pool.shutdownNow()
    }
}

private fun revokeWinsBeforeCommit() = verifyCommitRace(commitWins = false)

private fun claimWinsBeforeRevoke() = verifyCommitRace(commitWins = true)

private fun recognizesModerateViewChangeButNotUnrelated() = fixture { _, library ->
    val enrolled = library.saveFixture("Fixture mug", "", floatArrayOf(1f, 0f, 0f))
    // The independent same-object photo fixture measured cosine about 0.778.
    check(library.match(floatArrayOf(0.778f, 0.628f, 0f))?.id == enrolled.id)
    check(library.match(floatArrayOf(0.60f, 0.80f, 0f)) == null)
}

fun main() {
    val cases = listOf(::abandonedPendingIsNotRecovered, ::persistence, ::multipleViews, ::cropRoundTripAndRemoval,
        ::appendDoesNotUndoAnEdit, ::productionDimensions,
        ::staleObjectConfirmationCannotRemoveAppendedReference, ::objectConfirmationIncludesReferencePayload,
        ::ambiguityAndDuplicateNames, ::recognizesModerateViewChangeButNotUnrelated, ::oldResetCannotEraseInPlaceRestoration,
        ::schemaBitDamageIsUnrecognized, ::oversizedStoreHasNoResetConfirmation,
        ::unsupportedSchemaPreservesCommittedBytes,
        ::dimensionAndModelMismatch, ::resetRequiresCorruptionAndAuthorization,
        ::invalidInputs, ::corruptStoreCannotBeOverwritten, ::nonFileStoreCannotBeOverwritten, ::objectAndViewCaps, ::byteCap,
        ::failedWriteAndPendingRecovery, ::revokeWinsBeforeCommit, ::claimWinsBeforeRevoke, ::concurrentInstances)
    for (case in cases) {
        case()
        println("PASS ${case.name}")
    }
    println("Vision object library: ${cases.size} contract cases passed")
}
