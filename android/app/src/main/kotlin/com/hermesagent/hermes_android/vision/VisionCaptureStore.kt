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
import java.util.Collections
import java.util.UUID
import java.util.zip.CRC32
import java.util.zip.CheckedOutputStream

internal enum class VisionCaptureKind { UNKNOWN, OBJECT, PERSON }

internal data class VisionCaptureDraft(
    val label: String,
    val cropJpeg: ByteArray,
    val kind: VisionCaptureKind = VisionCaptureKind.UNKNOWN,
    val detectedLabel: String? = null,
    val capturedAtMillis: Long? = null,
    val notes: String = "",
    val tags: List<String> = emptyList(),
    val overlapsPerson: Boolean = false,
)

internal data class VisionCaptureEntry(
    val id: String,
    val label: String,
    val kind: VisionCaptureKind = VisionCaptureKind.UNKNOWN,
    val detectedLabel: String? = null,
    val capturedAtMillis: Long? = null,
    val notes: String = "",
    val tags: List<String> = emptyList(),
    val overlapsPerson: Boolean = false,
    internal val rowFingerprint: String? = null,
)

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
                val label = encodeLabel(draft.label)
                val metadata = Metadata(
                    draft.kind,
                    draft.detectedLabel?.let(::encodeLabel),
                    draft.capturedAtMillis,
                    encodeNotes(draft.notes),
                    encodeTags(draft.tags),
                    draft.overlapsPerson,
                )
                require(validCaptureTime(metadata.capturedAtMillis)) { "Invalid capture time" }
                if (draft.cropJpeg.size > MAX_CROP_BYTES) throw storageLimit()
                bytes += RECORD_HEADER_BYTES + label.bytes.size + draft.cropJpeg.size + metadata.size
                if (bytes > MAX_BYTES) throw storageLimit()
                val jpeg = draft.cropJpeg.copyOf()
                require(isJpeg(jpeg)) { "Invalid capture JPEG" }
                var id: UUID
                do { id = UUID.randomUUID() } while (!ids.add(id))
                Record(id, label, jpeg, metadata)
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

    fun delete(id: String, lease: VisionObjectWriteLease): Boolean = deleteMatching(id, lease) { true }

    /** Only a row observed with the same metadata and crop bytes authorizes removal. */
    fun deleteIfUnchanged(expected: VisionCaptureEntry, lease: VisionObjectWriteLease): Boolean =
        deleteMatching(expected.id, lease) { expected.rowFingerprint != null && it.entry() == expected }

    private fun deleteMatching(id: String, lease: VisionObjectWriteLease, matches: (Record) -> Boolean): Boolean =
        synchronized(lock) {
            requireNoPendingReadback()
            val uuid = parseId(id)
            checkActive(lease)
            val previous = read()
            val target = previous.firstOrNull { it.id == uuid } ?: return@synchronized false
            if (!matches(target)) return@synchronized false
            write(previous.filterNot { it.id == target.id }, lease)
            true
        }

    /** Edit the user fields only. An absent ID returns null without claiming the lease. */
    fun updateMetadata(
        id: String,
        label: String,
        notes: String,
        tags: List<String>,
        lease: VisionObjectWriteLease,
    ): VisionCaptureEntry? = synchronized(lock) {
        requireNoPendingReadback()
        val uuid = parseId(id)
        checkActive(lease)
        val records = read().toMutableList()
        val index = records.indexOfFirst { it.id == uuid }
        if (index == -1) return@synchronized null
        val previous = records[index]
        val edited = previous.copy(
            label = encodeLabel(label),
            metadata = previous.metadata.copy(notes = encodeNotes(notes), tags = encodeTags(tags)),
        )
        records[index] = edited
        write(records, lease)
        edited.entry()
    }

    private class Utf8(val value: String, val bytes: ByteArray)

    private data class Record(val id: UUID, val label: Utf8, val jpeg: ByteArray, val metadata: Metadata) {
        val size get() = RECORD_HEADER_BYTES + label.bytes.size + jpeg.size + metadata.size
        fun entry() = VisionCaptureEntry(
            id.toString(), label.value, metadata.kind, metadata.detectedLabel?.value,
            metadata.capturedAtMillis, metadata.notes.value, Collections.unmodifiableList(metadata.tags.map { it.value }),
            metadata.overlapsPerson, visionRowFingerprint(::writeTo),
        )

        fun writeTo(out: DataOutputStream) {
            out.writeLong(id.mostSignificantBits)
            out.writeLong(id.leastSignificantBits)
            out.writeInt(label.bytes.size)
            out.writeInt(jpeg.size)
            out.write(label.bytes)
            out.write(jpeg)
            metadata.writeTo(out)
        }
    }

    private data class Metadata(
        val kind: VisionCaptureKind = VisionCaptureKind.UNKNOWN,
        val detectedLabel: Utf8? = null,
        val capturedAtMillis: Long? = null,
        val notes: Utf8 = Utf8("", byteArrayOf()),
        val tags: List<Utf8> = emptyList(),
        val overlapsPerson: Boolean = false,
    ) {
        val size get() = METADATA_HEADER_BYTES + (detectedLabel?.bytes?.size ?: 0) + notes.bytes.size +
            tags.sumOf { Int.SIZE_BYTES + it.bytes.size }

        fun writeTo(out: DataOutputStream) {
            out.writeByte(when (kind) {
                VisionCaptureKind.UNKNOWN -> 0
                VisionCaptureKind.OBJECT -> 1
                VisionCaptureKind.PERSON -> 2
            })
            out.writeBoolean(overlapsPerson)
            out.writeLong(capturedAtMillis ?: NO_CAPTURE_TIME)
            out.writeInt(detectedLabel?.bytes?.size ?: 0)
            out.writeInt(notes.bytes.size)
            out.writeInt(tags.size)
            detectedLabel?.let { out.write(it.bytes) }
            out.write(notes.bytes)
            for (tag in tags) {
                out.writeInt(tag.bytes.size)
                out.write(tag.bytes)
            }
        }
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

    private fun writeReadbackMarker(): String {
        // A stopped writer can leave this temporary file, but it was not allowed to rename yet.
        val token = UUID.randomUUID().toString()
        if (!Files.isDirectory(readbackStage, NOFOLLOW_LINKS)) Files.deleteIfExists(readbackStage)
        var created = false
        try {
            FileChannel.open(readbackStage, CREATE_NEW, WRITE).use { file ->
                created = true
                val payload = ByteBuffer.wrap(token.encodeToByteArray())
                while (payload.hasRemaining()) file.write(payload)
                file.force(true)
            }
            Files.move(readbackStage, readback, ATOMIC_MOVE)
            syncDirectory()
            return token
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
        val schema = input.int
        if (schema != LEGACY_SCHEMA && schema != SCHEMA) {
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
            if (!ids.add(id) || jpegLength !in 1..MAX_CROP_BYTES) throw corrupt()
            val label = readText(input, labelLength, 1..MAX_LABEL_BYTES)
            if (!validLabel(label.value) || jpegLength > input.remaining()) throw corrupt()
            val jpeg = ByteArray(jpegLength).also { input.get(it) }
            if (!isJpeg(jpeg)) throw corrupt()
            val metadata = if (schema == LEGACY_SCHEMA) Metadata() else readMetadata(input)
            Record(id, label, jpeg, metadata)
        }
        if (input.hasRemaining()) throw corrupt()
        return records
    }

    private fun write(records: List<Record>, lease: VisionObjectWriteLease) {
        // A v1 snapshot at the cap may only be rewritten if its expanded v2 records still fit.
        if (HEADER_AND_CRC_BYTES + records.sumOf { it.size } > MAX_BYTES) throw storageLimit()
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
                for (record in records) record.writeTo(out)
                out.writeInt(checked.checksum.value.toInt())
                out.flush()
                file.force(true)
            }
            beforeCommit?.invoke()
            // Publish the readback fence before preparing the one-shot lease. The reservation
            // remains revocable through the fault hook, and only the actual move is interlocked.
            val token = writeReadbackMarker()
            if (!lease.prepareCaptureCommit()) throw cancelledBeforeMove(token)
            try {
                afterCommitClaim?.invoke()
            } catch (error: Exception) {
                lease.finishUncertainCaptureCommit()
                throw error
            }
            if (!lease.commitCaptureMove { Files.move(pending, store, ATOMIC_MOVE, REPLACE_EXISTING) }) {
                throw cancelledBeforeMove(token)
            }
        } catch (error: Exception) {
            if (created) cleanFailedStage(pending, error)
            throw error
        }
    }

    private fun cancelledBeforeMove(token: String): VisionObjectStoreException = cancelled().also { error ->
        // Under the store lock: clear only our exact fence, and only if the rename never ran.
        try {
            if (pendingReadbackToken() == token) Files.delete(readback)
        } catch (cleanup: IOException) {
            error.addSuppressed(cleanup)
        }
    }

    private fun cleanFailedStage(stage: Path, error: Exception) {
        try {
            Files.deleteIfExists(stage)
        } catch (cleanup: IOException) {
            error.addSuppressed(cleanup)
        }
    }

    // Big-endian snapshot: magic, schema, count; UUID, label length, JPEG length, label, JPEG
    // per record. V2 appends kind, overlap flag, epoch millis, detector-label length, notes
    // length, tag count, detector label, notes, and length-prefixed tags to each record.
    // Text is strict UTF-8. CRC32 covers everything before the footer; staging has the same cap.
    private companion object {
        const val FILE_NAME = "vision-capture-store.bin"
        const val MAX_ENTRIES = 64
        const val MAX_LABEL_LENGTH = 80
        const val MAX_LABEL_BYTES = MAX_LABEL_LENGTH * 3
        const val MAX_NOTES_BYTES = 2048
        const val MAX_TAGS = 12
        const val MAX_TAG_BYTES = 64
        const val MAX_CROP_BYTES = 192 * 1024
        const val MAX_CROP_EDGE = 512
        const val MAX_BYTES = 8 * 1024 * 1024
        const val MAGIC = 0x56434150 // VCAP
        const val LEGACY_SCHEMA = 1
        const val SCHEMA = 2
        const val HEADER_AND_CRC_BYTES = 4 * Int.SIZE_BYTES
        const val RECORD_HEADER_BYTES = 2 * Long.SIZE_BYTES + 2 * Int.SIZE_BYTES
        const val METADATA_HEADER_BYTES = 2 + Long.SIZE_BYTES + 3 * Int.SIZE_BYTES
        const val NO_CAPTURE_TIME = -1L
        const val LAST_CAPTURE_TIME = 253402300799999L // 9999-12-31T23:59:59.999Z
        const val TOKEN_LENGTH = 36
        // Gallery callers share one app process; cover the entire read/modify/rename transaction.
        val lock = Any()

        fun parseId(id: String): UUID {
            require(id.length == 36) { "Invalid capture ID" }
            return UUID.fromString(id).also { require(it.toString() == id) { "Invalid capture ID" } }
        }

        fun validLabel(label: String) = label.length in 1..MAX_LABEL_LENGTH &&
            label.isNotBlank() && label.none { it.isISOControl() }

        // Validate the epoch range, not the current clock: a clock correction must not hide saved rows.
        fun validCaptureTime(time: Long?) = time == null || time in 0..LAST_CAPTURE_TIME

        fun validNotes(notes: String) = notes.none { it.isISOControl() && it != '\n' && it != '\t' }

        fun validTag(tag: String) = tag.isNotBlank() && tag == tag.trim() &&
            tag.none { it.isISOControl() || it == ',' || it == '\u2028' || it == '\u2029' }

        fun uniqueTags(tags: List<Utf8>) = tags.map { it.value.lowercase() }.toSet().size == tags.size

        fun encodeText(value: String, maxBytes: Int, error: String): Utf8 {
            // Bound work and allocation before strict encoding (even pure ASCII would be too long).
            require(value.length <= maxBytes) { error }
            val bytes = try {
                value.encodeToByteArray(throwOnInvalidSequence = true)
            } catch (_: CharacterCodingException) {
                throw IllegalArgumentException(error)
            }
            require(bytes.size <= maxBytes) { error }
            return Utf8(value, bytes)
        }

        fun encodeLabel(label: String): Utf8 {
            require(validLabel(label)) { "Invalid capture label" }
            return encodeText(label, MAX_LABEL_BYTES, "Invalid capture label")
        }

        fun encodeNotes(notes: String): Utf8 = encodeText(notes, MAX_NOTES_BYTES, "Invalid capture notes").also {
            require(validNotes(notes)) { "Invalid capture notes" }
        }

        fun encodeTags(tags: List<String>): List<Utf8> {
            require(tags.size <= MAX_TAGS) { "Too many capture tags" }
            return tags.map { tag ->
                encodeText(tag, MAX_TAG_BYTES, "Invalid capture tag").also {
                    require(validTag(tag)) { "Invalid capture tag" }
                }
            }.also { require(uniqueTags(it)) { "Duplicate capture tags" } }
        }

        fun readText(input: ByteBuffer, length: Int, bounds: IntRange): Utf8 {
            if (length !in bounds || length > input.remaining()) throw corrupt()
            val bytes = ByteArray(length).also { input.get(it) }
            return try {
                Utf8(bytes.decodeToString(throwOnInvalidSequence = true), bytes)
            } catch (_: CharacterCodingException) {
                throw corrupt()
            }
        }

        fun readMetadata(input: ByteBuffer): Metadata {
            if (input.remaining() < METADATA_HEADER_BYTES) throw corrupt()
            val kind = when (input.get().toInt()) {
                0 -> VisionCaptureKind.UNKNOWN
                1 -> VisionCaptureKind.OBJECT
                2 -> VisionCaptureKind.PERSON
                else -> throw corrupt()
            }
            val overlapsPerson = when (input.get().toInt()) {
                0 -> false
                1 -> true
                else -> throw corrupt()
            }
            val time = input.long.takeUnless { it == NO_CAPTURE_TIME }
            if (!validCaptureTime(time)) throw corrupt()
            val detectedLength = input.int
            val notesLength = input.int
            val tagCount = input.int
            if (tagCount !in 0..MAX_TAGS) throw corrupt()
            val detectedLabel = if (detectedLength == 0) null else {
                readText(input, detectedLength, 1..MAX_LABEL_BYTES).also {
                    if (!validLabel(it.value)) throw corrupt()
                }
            }
            val notes = readText(input, notesLength, 0..MAX_NOTES_BYTES)
            if (!validNotes(notes.value)) throw corrupt()
            val tags = List(tagCount) {
                if (input.remaining() < Int.SIZE_BYTES) throw corrupt()
                readText(input, input.int, 1..MAX_TAG_BYTES).also {
                    if (!validTag(it.value)) throw corrupt()
                }
            }
            if (!uniqueTags(tags)) throw corrupt()
            return Metadata(kind, detectedLabel, time, notes, tags, overlapsPerson)
        }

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
