package com.hermesagent.hermes_android.vision

import android.content.Context
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.EOFException
import java.io.IOException
import java.io.OutputStream
import java.nio.ByteBuffer
import java.nio.channels.FileChannel
import java.nio.file.Files
import java.nio.file.LinkOption
import java.nio.file.NoSuchFileException
import java.nio.file.Path
import java.nio.file.StandardCopyOption
import java.nio.file.StandardOpenOption
import java.nio.file.attribute.BasicFileAttributes
import java.security.MessageDigest
import java.util.Base64
import java.util.UUID
import java.util.zip.CRC32

data class VisionObjectEntry(
    val id: String,
    val name: String,
    val notes: String,
    val referenceCount: Int,
    internal val rowFingerprint: String? = null,
)

/** Hash the bounded, canonical record bytes without copying its crop or embedding payloads. */
internal fun visionRowFingerprint(write: (DataOutputStream) -> Unit): String {
    val digest = MessageDigest.getInstance("SHA-256")
    val sink = object : OutputStream() {
        override fun write(value: Int) = digest.update(value.toByte())
        override fun write(bytes: ByteArray, offset: Int, length: Int) = digest.update(bytes, offset, length)
    }
    write(DataOutputStream(sink))
    return Base64.getEncoder().encodeToString(digest.digest())
}

internal class VisionObjectView(val vector: FloatArray, val cropJpeg: ByteArray)

internal data class VisionObjectRecord(
    val id: UUID,
    val name: String,
    val notes: String,
    val views: List<VisionObjectView>,
) {
    fun summary() = VisionObjectEntry(id.toString(), name, notes, views.size, visionRowFingerprint { writeTo(it) })

    fun writeTo(output: DataOutputStream, beforeView: (VisionObjectView) -> Unit = {}) {
        output.writeLong(id.mostSignificantBits)
        output.writeLong(id.leastSignificantBits)
        output.writeUTF(name)
        output.writeUTF(notes)
        output.writeInt(views.size)
        for (view in views) {
            beforeView(view)
            output.writeInt(view.cropJpeg.size)
            output.write(view.cropJpeg)
            for (value in view.vector) output.writeFloat(value)
        }
    }
}

/** One no-backup file with metadata, normalized embeddings, and explicitly saved crop JPEGs. */
class VisionObjectLibrary internal constructor(
    directory: Path,
    private val modelId: String,
    private val expectedDimensions: Int? = null,
    private val beforeCommit: (() -> Unit)? = null,
    private val afterCommitClaim: (() -> Unit)? = null,
) {
    constructor(context: Context) : this(context.noBackupFilesDir.toPath(), MODEL_ID, MODEL_DIMENSIONS)

    private val store = directory.resolve(FILE_NAME)
    private val pending = directory.resolve("$FILE_NAME.pending")
    internal interface ResetConfirmation

    private inner class ResetStamp(
        val attributes: BasicFileAttributes,
        val digest: ByteArray,
        val kind: VisionObjectFailure,
    ) : ResetConfirmation {
        val library get() = this@VisionObjectLibrary
    }

    init {
        require(modelId.length in 1..64)
        require(expectedDimensions == null || expectedDimensions in 1..MAX_DIMENSIONS)
    }

    fun entries(): List<VisionObjectEntry> = synchronized(lock) {
        read().objects.map { it.summary() }
    }

    /** Create a new entry, or append to the explicit ID without changing its current metadata. */
    internal fun save(name: String, notes: String, reference: FloatArray, cropJpeg: ByteArray,
        objectId: String? = null, lease: VisionObjectWriteLease = VisionObjectWriteLease()): VisionObjectEntry =
        synchronized(lock) {
            if (!lease.isActive()) throw cancelled()
            require(reference.size in 1..MAX_DIMENSIONS) { "Invalid object embedding size" }
            if (cropJpeg.size > MAX_CROP_BYTES) {
                throw VisionObjectStoreException(VisionObjectFailure.STORAGE_LIMIT, "Object crop is too large")
            }
            val jpeg = cropJpeg.copyOf()
            require(isJpeg(jpeg)) { "Invalid object crop JPEG" }
            val state = read()
            val dimensions = state.dimensions ?: reference.size
            require(reference.size == dimensions) { "Object embedding size does not match this library" }
            val vector = requireNotNull(VisionObjectMatching.normalize(reference)) { "Invalid object embedding" }
            val view = VisionObjectView(vector, jpeg)
            val objects = state.objects.toMutableList()
            val updated = if (objectId == null) {
                val cleanName = validatedName(name, notes)
                if (objects.size >= MAX_OBJECTS) {
                    throw VisionObjectStoreException(VisionObjectFailure.OBJECT_LIMIT, "Object library is full")
                }
                var id: UUID
                do { id = UUID.randomUUID() } while (objects.any { it.id == id })
                VisionObjectRecord(id, cleanName, notes, listOf(view)).also { objects.add(it) }
            } else {
                val index = objects.indexOfFirst { it.id.toString() == objectId }
                require(index >= 0) { "Unknown object" }
                val previous = objects[index]
                if (previous.views.size >= MAX_REFERENCES) {
                    throw VisionObjectStoreException(VisionObjectFailure.VIEW_LIMIT,
                        "Object has the maximum number of reference views")
                }
                previous.copy(views = previous.views + view).also {
                    objects[index] = it
                }
            }
            write(State(dimensions, objects), lease)
            updated.summary()
        }

    /** Fresh byte arrays in the same order in which the views were saved. */
    fun crops(id: String): List<ByteArray> = synchronized(lock) {
        // read() allocates all values for this operation and no state is cached or shared.
        read().objects.firstOrNull { it.id.toString() == id }?.views?.map { it.cropJpeg }.orEmpty()
    }

    fun match(reference: FloatArray): VisionObjectMatch? = synchronized(lock) {
        val state = read()
        if (reference.size != state.dimensions || state.objects.isEmpty()) return@synchronized null
        val query = VisionObjectMatching.normalize(reference) ?: return@synchronized null
        VisionObjectMatching.best(query, state.objects)
    }

    internal fun edit(id: String, name: String, notes: String,
        lease: VisionObjectWriteLease = VisionObjectWriteLease()): VisionObjectEntry = synchronized(lock) {
        if (!lease.isActive()) throw cancelled()
        val cleanName = validatedName(name, notes)
        val state = read()
        val objects = state.objects.toMutableList()
        val index = objects.indexOfFirst { it.id.toString() == id }
        require(index >= 0) { "Unknown object" }
        val updated = objects[index].copy(name = cleanName, notes = notes)
        objects[index] = updated
        write(state.copy(objects = objects), lease)
        updated.summary()
    }

    internal fun delete(id: String, lease: VisionObjectWriteLease = VisionObjectWriteLease()): Boolean =
        deleteMatching(id, lease) { true }

    /** Only a row observed with the same metadata, crops and embeddings authorizes removal. */
    internal fun deleteIfUnchanged(expected: VisionObjectEntry, lease: VisionObjectWriteLease): Boolean =
        deleteMatching(expected.id, lease) { expected.rowFingerprint != null && it.summary() == expected }

    private fun deleteMatching(id: String, lease: VisionObjectWriteLease, matches: (VisionObjectRecord) -> Boolean): Boolean =
        synchronized(lock) {
            if (!lease.isActive()) throw cancelled()
            val state = read()
            val target = state.objects.firstOrNull { it.id.toString() == id } ?: return@synchronized false
            if (!matches(target)) return@synchronized false
            write(state.copy(objects = state.objects.filterNot { it.id == target.id }), lease)
            true
        }

    /** Erase only the exact unreadable snapshot shown by a specific confirmation prompt. */
    internal fun reset(lease: VisionObjectWriteLease, confirmation: ResetConfirmation?) = synchronized(lock) {
        if (!lease.isActive()) throw cancelled()
        val stamp = confirmation as? ResetStamp
        if (stamp == null || stamp.library !== this) {
            throw IOException("No confirmed unreadable object library to reset")
        }
        authorizeCommit(lease)
        val current = storeAttributes()
        if (!sameFile(stamp.attributes, current)) throw unsafeReset()
        val bytes = readSnapshot(current)
        val failure = try {
            decode(bytes)
            null
        } catch (error: VisionObjectStoreException) {
            error.kind
        }
        if (failure != stamp.kind || !MessageDigest.isEqual(stamp.digest, fingerprint(bytes))) throw unsafeReset()
        Files.deleteIfExists(pending) // Never follow a symlink.
        if (!sameFile(current, storeAttributes())) throw unsafeReset()
        Files.delete(store)
    }

    private data class State(val dimensions: Int?, val objects: List<VisionObjectRecord>)

    private fun read(): State {
        // The process-wide lock covers staging and rename. Anything left here is abandoned,
        // even when there is no committed file. Never inspect or recover its contents.
        if (!Files.isDirectory(pending, LinkOption.NOFOLLOW_LINKS)) Files.deleteIfExists(pending)
        val attributes = try {
            storeAttributes()
        } catch (_: NoSuchFileException) {
            return State(expectedDimensions, emptyList())
        }
        val bytes = readSnapshot(attributes)
        return try {
            decode(bytes)
        } catch (error: VisionObjectStoreException) {
            if (error.kind == VisionObjectFailure.CORRUPT || error.kind == VisionObjectFailure.UNRECOGNIZED_SCHEMA) {
                // Use the bytes that actually failed to decode, never a second read of the path.
                val unchanged = try { sameFile(attributes, storeAttributes()) } catch (_: IOException) { false }
                if (unchanged) {
                    val stamp = ResetStamp(attributes, fingerprint(bytes), error.kind)
                    throw VisionObjectStoreException(error.kind, error.message.orEmpty(), stamp)
                }
            }
            throw error
        }
    }

    private fun storeAttributes() = Files.readAttributes(store, BasicFileAttributes::class.java, LinkOption.NOFOLLOW_LINKS)

    private fun sameFile(first: BasicFileAttributes, second: BasicFileAttributes) =
        first.isRegularFile && second.isRegularFile && first.fileKey() != null &&
            first.fileKey() == second.fileKey() && first.size() == second.size() &&
            first.creationTime() == second.creationTime() && first.lastModifiedTime() == second.lastModifiedTime()

    private fun fingerprint(bytes: ByteArray) = MessageDigest.getInstance("SHA-256").digest(bytes)

    private fun unsafeReset() = IOException("Object library changed or cannot be safely erased; reopen My Objects")

    private fun readSnapshot(attributes: BasicFileAttributes): ByteArray {
        val size = attributes.size()
        if (!attributes.isRegularFile) throw corrupt()
        return try {
            DataInputStream(Files.newInputStream(store, LinkOption.NOFOLLOW_LINKS)).use { file ->
                if (size > MAX_BYTES) {
                    // Classify the header, but never authorize reset without a bounded snapshot.
                    if (file.readInt() == MAGIC && file.readInt() != SCHEMA) throw unrecognizedSchema()
                    throw corrupt()
                }
                ByteArray(size.toInt()).also {
                    file.readFully(it)
                    if (file.read() != -1) throw corrupt()
                }
            }
        } catch (_: EOFException) {
            throw corrupt()
        }
    }

    private fun decode(bytes: ByteArray): State {
        if (bytes.size < 2 * Int.SIZE_BYTES) throw corrupt()
        val header = ByteBuffer.wrap(bytes)
        if (header.int != MAGIC) throw corrupt()
        // An unknown version could be damage or a future format with different integrity rules.
        if (header.int != SCHEMA) throw unrecognizedSchema()
        try {
            val end = bytes.size - Int.SIZE_BYTES
            if (end <= 0 || checksum(bytes, end) != ByteBuffer.wrap(bytes, end, Int.SIZE_BYTES).int) {
                throw IOException()
            }
            val input = DataInputStream(ByteArrayInputStream(bytes, 0, end))
            input.readInt() // Magic and schema were checked before reading the payload.
            input.readInt()
            if (input.readUTF() != modelId) throw incompatible()
            val dimensions = input.readInt()
            if (dimensions !in 1..MAX_DIMENSIONS) throw IOException()
            if (expectedDimensions != null && dimensions != expectedDimensions) throw incompatible()
            val count = input.readInt()
            if (count !in 0..MAX_OBJECTS) throw IOException()
            val ids = HashSet<UUID>()
            val objects = List(count) {
                val id = UUID(input.readLong(), input.readLong())
                val name = input.readUTF()
                val notes = input.readUTF()
                if (!ids.add(id) || name.length !in 1..MAX_NAME_LENGTH || name != name.trim() ||
                    notes.length > MAX_NOTES_LENGTH) throw IOException()
                val views = input.readInt()
                if (views !in 1..MAX_REFERENCES) throw IOException()
                VisionObjectRecord(id, name, notes, List(views) {
                    val cropLength = input.readInt()
                    if (cropLength !in 1..MAX_CROP_BYTES ||
                        cropLength + dimensions * Float.SIZE_BYTES > input.available()) throw IOException()
                    val jpeg = ByteArray(cropLength).also { input.readFully(it) }
                    if (!isJpeg(jpeg)) throw IOException()
                    val vector = FloatArray(dimensions) { input.readFloat() }
                    if (!VisionObjectMatching.isNormalized(vector)) throw IOException()
                    VisionObjectView(vector, jpeg)
                })
            }
            if (input.read() != -1) throw IOException()
            return State(dimensions, objects)
        } catch (error: VisionObjectStoreException) {
            throw error
        } catch (_: IOException) {
            throw corrupt()
        }
    }

    private fun write(state: State, lease: VisionObjectWriteLease) {
        val buffer = ByteArrayOutputStream()
        val output = DataOutputStream(buffer)
        output.writeInt(MAGIC)
        output.writeInt(SCHEMA)
        output.writeUTF(modelId)
        output.writeInt(checkNotNull(state.dimensions))
        output.writeInt(state.objects.size)
        for (entry in state.objects) {
            entry.writeTo(output) { view ->
                val viewSize = Int.SIZE_BYTES + view.cropJpeg.size + view.vector.size * Float.SIZE_BYTES
                if (output.size() > MAX_BYTES - Int.SIZE_BYTES - viewSize) {
                    throw VisionObjectStoreException(VisionObjectFailure.STORAGE_LIMIT, "Object library storage limit reached")
                }
            }
        }
        val bytes = buffer.toByteArray()
        val crc = ByteBuffer.allocate(Int.SIZE_BYTES).putInt(checksum(bytes, bytes.size))
        crc.flip()
        var createdPending = false
        try {
            FileChannel.open(pending, StandardOpenOption.CREATE_NEW, StandardOpenOption.WRITE).use { file ->
                createdPending = true
                val payload = ByteBuffer.wrap(bytes)
                while (payload.hasRemaining()) file.write(payload)
                while (crc.hasRemaining()) file.write(crc)
                file.force(true)
            }
            // Same-directory atomic rename; never fall back to a partial/non-atomic replacement.
            authorizeCommit(lease)
            Files.move(pending, store, StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING)
        } catch (error: Exception) {
            if (createdPending) {
                try {
                    Files.deleteIfExists(pending)
                } catch (cleanupError: IOException) {
                    error.addSuppressed(cleanupError)
                }
            }
            if (error is IOException && error !is VisionObjectStoreException) {
                throw IOException("Cannot save object library", error)
            }
            throw error
        }
    }

    private fun authorizeCommit(lease: VisionObjectWriteLease) {
        beforeCommit?.invoke()
        if (!lease.claimCommit()) throw cancelled()
        afterCommitClaim?.invoke()
    }

    private fun cancelled() = VisionObjectStoreException(VisionObjectFailure.CANCELLED, "Object library write cancelled")

    private fun corrupt() = VisionObjectStoreException(VisionObjectFailure.CORRUPT, "Object library is corrupt")

    private fun unrecognizedSchema() = VisionObjectStoreException(VisionObjectFailure.UNRECOGNIZED_SCHEMA,
        "Object library schema is unrecognized")

    private fun incompatible() = VisionObjectStoreException(VisionObjectFailure.INCOMPATIBLE,
        "Object library uses an incompatible format or embedding model")

    companion object {
        // Bump on any embedding-output incompatibility, even if dimensions stay the same.
        internal const val MODEL_ID = "object-embedder-v1"
        private const val MODEL_DIMENSIONS = 1024 // Pinned MobileNetV3 Small float32 v1 output.
        internal const val FILE_NAME = "vision-object-library.bin"
        internal const val MAX_OBJECTS = 64
        internal const val MAX_REFERENCES = 8
        internal const val MAX_DIMENSIONS = 4096
        internal const val MAX_NAME_LENGTH = 80
        internal const val MAX_NOTES_LENGTH = 1000
        internal const val MAX_CROP_BYTES = 192 * 1024
        internal const val MAX_BYTES = 8 * 1024 * 1024
        private const val MAGIC = 0x564f424a // VOBJ
        private const val SCHEMA = 2
        // Activity and analyzer share one app process. Serialize whole transactions across instances.
        private val lock = Any()

        private fun validatedName(name: String, notes: String): String {
            require(name.length <= MAX_NAME_LENGTH) { "Object name is too long" }
            val clean = name.trim()
            require(clean.isNotEmpty()) { "Object name is required" }
            require(notes.length <= MAX_NOTES_LENGTH) { "Object notes are too long" }
            return clean
        }

        // Validate the JPEG envelope and image/scan headers without decoding pixels in the store.
        private fun isJpeg(bytes: ByteArray): Boolean {
            if (bytes.size < 4) return false
            fun byte(offset: Int) = bytes[offset].toInt() and 0xff
            fun word(offset: Int) = (byte(offset) shl 8) or byte(offset + 1)
            val end = bytes.size - 2
            if (word(0) != 0xffd8 || word(end) != 0xffd9) return false
            var markerOffset = 2
            var hasImage = false
            while (markerOffset < end) {
                if (byte(markerOffset++) != 0xff) return false
                while (markerOffset < end && byte(markerOffset) == 0xff) markerOffset++
                if (markerOffset + 2 >= end) return false
                val marker = byte(markerOffset++)
                if (marker == 0 || marker == 1 || marker in 0xd0..0xd9) return false
                val length = word(markerOffset)
                if (length < 2 || length > end - markerOffset) return false
                if (marker in 0xc0..0xcf && marker != 0xc4 && marker != 0xc8 && marker != 0xcc) {
                    if (length < 11 || word(markerOffset + 3) == 0 || word(markerOffset + 5) == 0) return false
                    hasImage = true
                }
                if (marker == 0xda) return hasImage && length >= 8 && markerOffset + length < end
                markerOffset += length
            }
            return false
        }

        private fun checksum(bytes: ByteArray, length: Int): Int = CRC32().apply { update(bytes, 0, length) }.value.toInt()
    }
}
