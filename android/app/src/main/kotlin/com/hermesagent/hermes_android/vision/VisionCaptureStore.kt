package com.hermesagent.hermes_android.vision

import android.content.Context
import java.io.BufferedOutputStream
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.EOFException
import java.io.IOException
import java.nio.ByteBuffer
import java.nio.channels.Channels
import java.nio.channels.FileChannel
import java.nio.charset.CharacterCodingException
import java.nio.file.Files
import java.nio.file.LinkOption.NOFOLLOW_LINKS
import java.nio.file.NoSuchFileException
import java.nio.file.Path
import java.nio.file.StandardCopyOption.ATOMIC_MOVE
import java.nio.file.StandardCopyOption.REPLACE_EXISTING
import java.nio.file.StandardOpenOption.CREATE_NEW
import java.nio.file.StandardOpenOption.READ
import java.nio.file.StandardOpenOption.WRITE
import java.nio.file.attribute.BasicFileAttributes
import java.util.UUID
import java.util.zip.CRC32
import java.util.zip.CheckedOutputStream

internal data class VisionCaptureDraft(val label: String, val cropJpeg: ByteArray)
internal data class VisionCaptureEntry(val id: String, val label: String)
internal data class VisionCaptureGallery(val entries: List<VisionCaptureEntry>, val pendingToken: String?)

internal class VisionCapturePendingReadbackException : IOException("Review Saved Captures before another write")

/** Private gallery of explicitly saved crops. It does not share the object library or its model. */
internal class VisionCaptureStore internal constructor(
    private val directory: Path,
    private val beforeCommit: (() -> Unit)? = null,
    private val afterCommitClaim: (() -> Unit)? = null,
) {
    constructor(context: Context) : this(context.noBackupFilesDir.toPath())

    private val store = directory.resolve(FILE_NAME)
    private val pending = directory.resolve("$FILE_NAME.pending")
    private val readback = directory.resolve("$FILE_NAME.readback")
    private val readbackStage = directory.resolve("$FILE_NAME.readback.pending")

    fun save(drafts: List<VisionCaptureDraft>, lease: VisionObjectWriteLease): List<VisionCaptureEntry> =
        synchronized(lock) {
            requireNoPendingReadback()
            checkActive(lease)
            require(drafts.isNotEmpty()) { "No captures selected" }
            val previous = read()
            if (drafts.size > MAX_ENTRIES - previous.size) {
                throw failure(VisionObjectFailure.OBJECT_LIMIT, "Saved capture gallery is full")
            }
            val ids = previous.mapTo(HashSet()) { it.id }
            var bytes = HEADER_AND_CRC_BYTES + previous.sumOf { it.size }
            val added = drafts.map { draft ->
                require(validLabel(draft.label)) { "Invalid capture label" }
                val labelBytes = try {
                    draft.label.encodeToByteArray(throwOnInvalidSequence = true)
                } catch (_: CharacterCodingException) {
                    throw IllegalArgumentException("Invalid capture label")
                }
                if (draft.cropJpeg.size > MAX_CROP_BYTES) throw storageLimit()
                bytes += RECORD_HEADER_BYTES + labelBytes.size + draft.cropJpeg.size
                if (bytes > MAX_BYTES) throw storageLimit()
                val jpeg = draft.cropJpeg.copyOf()
                require(isJpeg(jpeg)) { "Invalid capture JPEG" }
                var id: UUID
                do { id = UUID.randomUUID() } while (!ids.add(id))
                Record(id, draft.label, labelBytes, jpeg)
            }
            write(previous + added, lease)
            added.map { it.entry() }
        }

    fun entries(): List<VisionCaptureEntry> = synchronized(lock) { read().map { it.entry() } }

    fun gallery(): VisionCaptureGallery = synchronized(lock) {
        VisionCaptureGallery(read().map { it.entry() }, pendingReadbackToken())
    }

    fun acknowledgeReadback(token: String): Boolean = synchronized(lock) {
        if (pendingReadbackToken() != token) return@synchronized false
        read() // Verify the complete committed snapshot before clearing the exact marker.
        syncDirectory() // Persist the snapshot rename before allowing the marker to disappear.
        Files.delete(readback)
        true
    }

    fun crop(id: String): ByteArray? = synchronized(lock) {
        val uuid = parseId(id)
        // read() allocates a fresh snapshot, so returning the crop shares no mutable state.
        read().firstOrNull { it.id == uuid }?.jpeg
    }

    fun delete(id: String, lease: VisionObjectWriteLease): Boolean = synchronized(lock) {
        requireNoPendingReadback()
        val uuid = parseId(id)
        checkActive(lease)
        val previous = read()
        val remaining = previous.filterNot { it.id == uuid }
        if (remaining.size == previous.size) return@synchronized false
        write(remaining, lease)
        true
    }

    private data class Record(val id: UUID, val label: String, val labelBytes: ByteArray, val jpeg: ByteArray) {
        val size get() = RECORD_HEADER_BYTES + labelBytes.size + jpeg.size
        fun entry() = VisionCaptureEntry(id.toString(), label)
    }

    private fun requireNoPendingReadback() {
        if (pendingReadbackToken() != null) throw VisionCapturePendingReadbackException()
    }

    private fun pendingReadbackToken(): String? {
        val attrs = try {
            Files.readAttributes(readback, BasicFileAttributes::class.java, NOFOLLOW_LINKS)
        } catch (_: NoSuchFileException) {
            return null
        }
        if (!attrs.isRegularFile || attrs.size() != TOKEN_LENGTH.toLong()) throw invalidMarker()
        val bytes = ByteArray(TOKEN_LENGTH)
        DataInputStream(Files.newInputStream(readback, NOFOLLOW_LINKS)).use { file ->
            file.readFully(bytes)
            if (file.read() != -1) throw invalidMarker()
        }
        val token = bytes.decodeToString()
        try {
            if (UUID.fromString(token).toString() != token) throw invalidMarker()
        } catch (_: IllegalArgumentException) {
            throw invalidMarker()
        }
        return token
    }

    private fun writeReadbackMarker() {
        // A stopped writer can leave this temporary file, but it was not allowed to claim yet.
        if (!Files.isDirectory(readbackStage, NOFOLLOW_LINKS)) Files.deleteIfExists(readbackStage)
        var created = false
        try {
            FileChannel.open(readbackStage, CREATE_NEW, WRITE).use { file ->
                created = true
                val token = ByteBuffer.wrap(UUID.randomUUID().toString().encodeToByteArray())
                while (token.hasRemaining()) file.write(token)
                file.force(true)
            }
            Files.move(readbackStage, readback, ATOMIC_MOVE)
            syncDirectory()
        } catch (error: Exception) {
            if (created) cleanFailedStage(readbackStage, error)
            throw error
        }
    }

    private fun syncDirectory() {
        FileChannel.open(directory, READ).use { it.force(true) }
    }

    private fun read(): List<Record> {
        // With the process-wide lock held, a pending file can only be an abandoned write.
        // Never inspect or recover its contents, even if the committed snapshot is missing.
        if (!Files.isDirectory(pending, NOFOLLOW_LINKS)) Files.deleteIfExists(pending)
        val attrs = try {
            Files.readAttributes(store, BasicFileAttributes::class.java, NOFOLLOW_LINKS)
        } catch (_: NoSuchFileException) {
            return emptyList()
        }
        if (!attrs.isRegularFile || attrs.size() !in HEADER_AND_CRC_BYTES.toLong()..MAX_BYTES.toLong()) {
            throw corrupt()
        }
        val bytes = ByteArray(attrs.size().toInt())
        try {
            DataInputStream(Files.newInputStream(store, NOFOLLOW_LINKS)).use { file ->
                file.readFully(bytes)
                if (file.read() != -1) throw corrupt()
            }
        } catch (_: EOFException) {
            throw corrupt()
        }
        val end = bytes.size - Int.SIZE_BYTES
        val input = ByteBuffer.wrap(bytes)
        if (input.int != MAGIC) throw corrupt()
        if (input.int != SCHEMA) {
            throw failure(VisionObjectFailure.UNRECOGNIZED_SCHEMA, "Saved captures format is unrecognized")
        }
        if (CRC32().apply { update(bytes, 0, end) }.value.toInt() != input.getInt(end)) throw corrupt()
        input.limit(end)
        val count = input.int
        if (count !in 0..MAX_ENTRIES) throw corrupt()
        val ids = HashSet<UUID>()
        val records = List(count) {
            if (input.remaining() < RECORD_HEADER_BYTES) throw corrupt()
            val id = UUID(input.long, input.long)
            val labelLength = input.int
            val jpegLength = input.int
            if (!ids.add(id) || labelLength !in 1..MAX_LABEL_LENGTH * 3 || jpegLength !in 1..MAX_CROP_BYTES ||
                labelLength + jpegLength > input.remaining()) throw corrupt()
            val labelBytes = ByteArray(labelLength).also { input.get(it) }
            val label = try {
                labelBytes.decodeToString(throwOnInvalidSequence = true)
            } catch (_: CharacterCodingException) {
                throw corrupt()
            }
            val jpeg = ByteArray(jpegLength).also { input.get(it) }
            if (!validLabel(label) || !isJpeg(jpeg)) throw corrupt()
            Record(id, label, labelBytes, jpeg)
        }
        if (input.hasRemaining()) throw corrupt()
        return records
    }

    private fun write(records: List<Record>, lease: VisionObjectWriteLease) {
        Files.createDirectories(directory)
        var created = false
        try {
            FileChannel.open(pending, CREATE_NEW, WRITE).use { file ->
                created = true
                val checked = CheckedOutputStream(BufferedOutputStream(Channels.newOutputStream(file)), CRC32())
                val out = DataOutputStream(checked)
                out.writeInt(MAGIC)
                out.writeInt(SCHEMA)
                out.writeInt(records.size)
                for (record in records) {
                    out.writeLong(record.id.mostSignificantBits)
                    out.writeLong(record.id.leastSignificantBits)
                    out.writeInt(record.labelBytes.size)
                    out.writeInt(record.jpeg.size)
                    out.write(record.labelBytes)
                    out.write(record.jpeg)
                }
                out.writeInt(checked.checksum.value.toInt())
                out.flush()
                file.force(true)
            }
            beforeCommit?.invoke()
            // Publish the marker before an operation can win its commit claim. Only a definite
            // loss of the claim can clear it here. Commit, interruption, and I/O uncertainty all
            // leave the marker for the Activity to acknowledge after verified readback.
            writeReadbackMarker()
            if (!lease.claimCommit()) {
                Files.delete(readback)
                throw cancelled()
            }
            afterCommitClaim?.invoke()
            Files.move(pending, store, ATOMIC_MOVE, REPLACE_EXISTING)
        } catch (error: Exception) {
            if (created) cleanFailedStage(pending, error)
            throw error
        }
    }

    private fun cleanFailedStage(stage: Path, error: Exception) {
        try {
            Files.deleteIfExists(stage)
        } catch (cleanup: IOException) {
            error.addSuppressed(cleanup)
        }
    }

    // Big-endian snapshot: magic, schema, count; UUID, UTF-8 length, JPEG length, label, JPEG
    // per record; CRC32 over everything before the footer. The staging file has the same cap.
    private companion object {
        const val FILE_NAME = "vision-capture-store.bin"
        const val MAX_ENTRIES = 64
        const val MAX_LABEL_LENGTH = 80
        const val MAX_CROP_BYTES = 192 * 1024
        const val MAX_CROP_EDGE = 512
        const val MAX_BYTES = 8 * 1024 * 1024
        const val MAGIC = 0x56434150 // VCAP
        const val SCHEMA = 1
        const val HEADER_AND_CRC_BYTES = 4 * Int.SIZE_BYTES
        const val RECORD_HEADER_BYTES = 2 * Long.SIZE_BYTES + 2 * Int.SIZE_BYTES
        const val TOKEN_LENGTH = 36
        // Gallery callers share one app process; cover the entire read/modify/rename transaction.
        val lock = Any()

        fun parseId(id: String): UUID {
            require(id.length == 36) { "Invalid capture ID" }
            return UUID.fromString(id).also { require(it.toString() == id) { "Invalid capture ID" } }
        }

        fun validLabel(label: String) = label.length in 1..MAX_LABEL_LENGTH &&
            label.isNotBlank() && label.none { it.isISOControl() }

        // Validate the JPEG structure and image bounds, not the entropy-coded pixels. Walk all
        // scans through the final EOI so a truncated segment or concatenated image cannot pass.
        fun isJpeg(bytes: ByteArray): Boolean {
            if (bytes.size < 4) return false
            fun byte(offset: Int) = bytes[offset].toInt() and 0xff
            fun word(offset: Int) = (byte(offset) shl 8) or byte(offset + 1)
            if (word(0) != 0xffd8) return false
            var offset = 2
            var components = 0
            var sawScan = false
            while (offset < bytes.size) {
                if (byte(offset++) != 0xff) return false
                while (offset < bytes.size && byte(offset) == 0xff) offset++
                if (offset == bytes.size) return false
                val marker = byte(offset++)
                if (marker == 0xd9) return sawScan && offset == bytes.size
                if (offset + 2 > bytes.size) return false
                val length = word(offset)
                if (length < 2 || length > bytes.size - offset) return false
                when (marker) {
                    0xc0, 0xc1, 0xc2 -> {
                        if (components != 0 || length < 11 || byte(offset + 2) != 8 ||
                            word(offset + 3) !in 1..MAX_CROP_EDGE || word(offset + 5) !in 1..MAX_CROP_EDGE) return false
                        components = byte(offset + 7)
                        if (components !in 1..4 || length != 8 + 3 * components) return false
                    }
                    0xda -> {
                        if (length < 8) return false
                        val scanComponents = byte(offset + 2)
                        if (scanComponents !in 1..components || length != 6 + 2 * scanComponents) return false
                        offset += length
                        val scanStart = offset
                        while (offset < bytes.size) {
                            if (byte(offset) != 0xff) {
                                offset++
                                continue
                            }
                            var next = offset + 1
                            while (next < bytes.size && byte(next) == 0xff) next++
                            if (next == bytes.size) return false
                            val code = byte(next)
                            if (code != 0 && code !in 0xd0..0xd7) break
                            offset = next + 1
                        }
                        if (offset == scanStart) return false
                        sawScan = true
                        continue
                    }
                    0xc4, 0xdb, 0xdd, in 0xe0..0xef, 0xfe -> Unit // Tables, restart interval, metadata.
                    else -> return false
                }
                offset += length
            }
            return false
        }

        fun checkActive(lease: VisionObjectWriteLease) {
            if (!lease.isActive()) throw cancelled()
        }

        fun cancelled() = failure(VisionObjectFailure.CANCELLED, "Saved capture write cancelled")
        fun invalidMarker() = IOException("Saved captures readback marker is unreadable")
        fun corrupt() = failure(VisionObjectFailure.CORRUPT, "Saved capture gallery is corrupt")
        fun storageLimit() = failure(VisionObjectFailure.STORAGE_LIMIT, "Saved captures storage limit reached")
        fun failure(kind: VisionObjectFailure, message: String) = VisionObjectStoreException(kind, message)
    }
}
