package com.hermesagent.hermes_android

import android.content.Context
import android.content.ContentValues
import android.database.sqlite.SQLiteDatabase
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.security.KeyStore
import java.util.concurrent.Executors
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/** The revision is a CAS token, not a session identifier. Never reset the row. */
internal object TransactionalTurnOutbox {
    private const val CHANNEL = "hconsole/transactional_turn_outbox"
    private const val KEY = "hconsole.turn-outbox.aes-gcm.v1"
    private const val TABLE = "outbox_snapshot"
    private const val CHUNK = 256 * 1024
    private const val MAX_CIPHERTEXT = 64 * 1024 * 1024
    private val executor = Executors.newSingleThreadExecutor()

    fun attach(context: Context, messenger: BinaryMessenger) {
        val file = File(context.noBackupFilesDir, "turn-outbox-v1.sqlite")
        MethodChannel(messenger, CHANNEL).setMethodCallHandler { call, result ->
            if (call.method != "read" && call.method != "commit") {
                result.notImplemented()
                return@setMethodCallHandler
            }
            executor.execute {
                try {
                    val value = SQLiteDatabase.openOrCreateDatabase(file.absolutePath, null) {
                        // Never delete a corrupt outbox via Android's default handler.
                    }.use { db ->
                        db.rawQuery("PRAGMA journal_mode=DELETE", null).use {
                            check(it.moveToFirst() && it.getString(0).equals("delete", ignoreCase = true))
                        }
                        db.execSQL("PRAGMA synchronous=FULL")
                        db.rawQuery("PRAGMA synchronous", null).use {
                            check(it.moveToFirst() && it.getInt(0) >= 2)
                        }
                        db.execSQL("CREATE TABLE IF NOT EXISTS $TABLE " +
                            "(id INTEGER PRIMARY KEY CHECK(id=1), revision INTEGER NOT NULL, iv BLOB NOT NULL, payload BLOB NOT NULL)")
                        if (call.method == "read") readSnapshot(db) else commit(
                            db,
                            requireNotNull(call.argument<Number>("revision")).toLong(),
                            requireNotNull(call.argument<String>("payload")),
                        )
                    }
                    result.success(value)
                } catch (_: Exception) {
                    // Never disclose draft contents, filesystem paths or key errors.
                    result.error("outbox_unavailable", "The encrypted turn outbox is unavailable", null)
                }
            }
        }
    }

    private fun keyStore() = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }

    private fun secret(store: KeyStore, initialize: Boolean): SecretKey {
        val existing = store.getKey(KEY, null)
        if (existing != null) return existing as SecretKey
        check(initialize)
        return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").apply {
            init(KeyGenParameterSpec.Builder(KEY, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setKeySize(256)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .build())
        }.generateKey()
    }

    private fun aad(revision: Long) = "$KEY:$revision".toByteArray(Charsets.UTF_8)

    private fun readSnapshot(db: SQLiteDatabase): Map<String, Any>? {
        db.beginTransactionNonExclusive()
        try {
            val value = read(db)
            db.setTransactionSuccessful()
            return value
        } finally {
            db.endTransaction()
        }
    }

    // Read one consistent version without hitting Android CursorWindow's
    // per-row limit after maintaining many exact terminal witnesses.
    private fun read(db: SQLiteDatabase): Map<String, Any>? =
        db.rawQuery("SELECT revision,iv,length(payload) FROM $TABLE WHERE id=1", null).use { row ->
            val store = keyStore()
            if (!row.moveToFirst()) {
                // A key without a row is not first launch. In particular, do
                // not resurrect the legacy snapshot if the DB was lost.
                check(!store.containsAlias(KEY))
                return@use null
            }
            val revision = row.getLong(0)
            check(revision > 0)
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.DECRYPT_MODE, secret(store, false), GCMParameterSpec(128, row.getBlob(1)))
            cipher.updateAAD(aad(revision))
            val size = row.getInt(2)
            check(size in 17..MAX_CIPHERTEXT)
            val payload = ByteArray(size)
            var offset = 0
            while (offset < size) {
                val length = minOf(CHUNK, size - offset)
                db.rawQuery(
                    "SELECT substr(payload,?,?) FROM $TABLE WHERE id=1",
                    arrayOf((offset + 1).toString(), length.toString()),
                ).use { chunk ->
                    check(chunk.moveToFirst())
                    val bytes = chunk.getBlob(0)
                    check(bytes.size == length)
                    bytes.copyInto(payload, offset)
                }
                offset += length
            }
            mapOf("revision" to revision, "payload" to String(cipher.doFinal(payload), Charsets.UTF_8))
        }

    private fun commit(db: SQLiteDatabase, expected: Long, raw: String): Long? {
        db.beginTransaction()
        try {
            val current = read(db)?.get("revision") as Long? ?: 0L
            if (current != expected) return null
            check(current < Long.MAX_VALUE)
            val revision = current + 1
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.ENCRYPT_MODE, secret(keyStore(), current == 0L))
            cipher.updateAAD(aad(revision))
            val content = raw.toByteArray(Charsets.UTF_8)
            check(content.size in 1..(MAX_CIPHERTEXT - 16))
            val values = ContentValues().apply {
                put("id", 1)
                put("revision", revision)
                put("iv", cipher.iv)
                put("payload", cipher.doFinal(content))
            }
            if (current == 0L) db.insertOrThrow(TABLE, null, values)
            else check(db.update(TABLE, values, "id=1", null) == 1)
            db.setTransactionSuccessful()
            return revision
        } finally {
            // No success crosses the platform channel until COMMIT returns.
            db.endTransaction()
        }
    }
}
