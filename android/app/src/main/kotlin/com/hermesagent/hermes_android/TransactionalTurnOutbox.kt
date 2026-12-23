package com.hermesagent.hermes_android

import android.content.Context
import android.content.ContentValues
import android.content.pm.ApplicationInfo
import android.util.Log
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
    // V1 treated this alias as both encryption key and commitment witness.
    // Preserve its fail-closed behavior for a previously initialized store.
    private const val V1_KEY = "hconsole.turn-outbox.aes-gcm.v1"
    private const val DATA_KEY = "hconsole.turn-outbox.aes-gcm.v2"
    private const val SEALED = "hconsole.turn-outbox.committed.v2"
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
                            holdAfterKey = context.packageName == "cool.n0thing.hcon.qa" &&
                                (context.applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE) != 0 &&
                                call.argument<Boolean>("qaHoldAfterKey") == true,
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

    private fun dataAlias(store: KeyStore): String {
        if (!store.containsAlias(V1_KEY)) return DATA_KEY
        check(!store.containsAlias(DATA_KEY))
        return V1_KEY
    }

    private fun secret(store: KeyStore, alias: String, initialize: Boolean): SecretKey {
        val existing = store.getKey(alias, null)
        if (existing != null) return existing as SecretKey
        check(initialize)
        return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").apply {
            init(KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setKeySize(256)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .build())
        }.generateKey()
    }

    private fun aad(alias: String, revision: Long) = "$alias:$revision".toByteArray(Charsets.UTF_8)

    /** Seal only an authenticated, already committed row, before exposing it
     * to Dart. A failure before sealing is not a successful migration. */
    private fun sealCommittedSnapshot() {
        val store = keyStore()
        if (dataAlias(store) == DATA_KEY) {
            check(store.containsAlias(DATA_KEY))
            secret(store, SEALED, true)
        }
    }

    private fun readSnapshot(db: SQLiteDatabase): Map<String, Any>? {
        db.beginTransactionNonExclusive()
        try {
            val value = read(db)
            if (value != null) sealCommittedSnapshot()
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
                // An unsealed v2 data key is only preparation; a killed or
                // failed first write can reuse it. A seal (or the legacy v1
                // authority) means missing SQLite data must never re-import.
                check(!store.containsAlias(SEALED) && !store.containsAlias(V1_KEY))
                return@use null
            }
            val revision = row.getLong(0)
            check(revision > 0)
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            val alias = dataAlias(store)
            cipher.init(Cipher.DECRYPT_MODE, secret(store, alias, false), GCMParameterSpec(128, row.getBlob(1)))
            cipher.updateAAD(aad(alias, revision))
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

    private fun commit(db: SQLiteDatabase, expected: Long, raw: String, holdAfterKey: Boolean): Long? {
        db.beginTransaction()
        val committed: Long
        try {
            val current = read(db)?.get("revision") as Long? ?: 0L
            if (current > 0) sealCommittedSnapshot()
            if (current != expected) return null
            check(current < Long.MAX_VALUE)
            val revision = current + 1
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            val store = keyStore()
            val alias = dataAlias(store)
            val key = secret(store, alias, current == 0L)
            if (holdAfterKey && current == 0L) {
                Log.i("OutboxQa", "OUTBOX_QA_KEY_CREATED_BEFORE_SQLITE_COMMIT")
                // The emulator harness force-stops this QA process at the barrier.
                Thread.sleep(60_000)
                error("QA key barrier expired")
            }
            cipher.init(Cipher.ENCRYPT_MODE, key)
            cipher.updateAAD(aad(alias, revision))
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
            committed = revision
        } finally {
            db.endTransaction()
        }
        // The first SQLite row is now crash durable. Do not expose success
        // before the independent witness also exists. If killed here, a
        // later read authenticates the row and seals it before use.
        if (committed == 1L) sealCommittedSnapshot()
        return committed
    }
}
