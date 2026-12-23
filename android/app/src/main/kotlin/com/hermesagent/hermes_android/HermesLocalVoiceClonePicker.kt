package com.hermesagent.hermes_android

import android.app.Activity
import android.content.ContentResolver
import android.content.Intent
import android.os.CancellationSignal
import android.os.Handler
import android.os.Looper
import androidx.activity.result.ActivityResultRegistry
import androidx.activity.result.contract.ActivityResultContracts
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.io.InputStream
import java.util.UUID
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicReference

/** Reads one SAF document into memory without acquiring a persisted URI grant. */
internal class HermesLocalVoiceClonePicker(
    private val resolver: ContentResolver,
    registry: ActivityResultRegistry,
) : MethodChannel.MethodCallHandler {
    private class Request(val result: MethodChannel.Result) {
        val cancellation = CancellationSignal()
        val stream = AtomicReference<InputStream?>()
        var reading = false
    }

    private val main = Handler(Looper.getMainLooper())
    private val worker = Executors.newSingleThreadExecutor()
    // Channel, activity results and lifecycle callbacks all arrive on main.
    private var pending: Request? = null
    private var closed = false
    // The registry owns this request code, avoiding collisions with plugins.
    // A new handler must never consume a previous Activity's selection.
    private val launcher = registry.register(
        "$CHANNEL/${UUID.randomUUID()}",
        ActivityResultContracts.StartActivityForResult(),
    ) { selection -> onSelection(selection.resultCode, selection.data) }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        if (call.method != "pickWavBytes") {
            result.notImplemented()
            return
        }
        if (closed || pending != null) {
            result.error("wav_picker_unavailable", null, null)
            return
        }
        val request = Request(result)
        pending = request
        try {
            launcher.launch(
                Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                    addCategory(Intent.CATEGORY_OPENABLE)
                    type = "audio/*"
                    putExtra(
                        Intent.EXTRA_MIME_TYPES,
                        arrayOf("audio/wav", "audio/x-wav", "audio/wave", "audio/vnd.wave"),
                    )
                },
            )
        } catch (_: Exception) {
            complete(request, error = "wav_picker_unavailable")
        }
    }

    private fun onSelection(resultCode: Int, data: Intent?) {
        val request = pending ?: return
        if (request.reading) return
        if (resultCode == Activity.RESULT_CANCELED) {
            complete(request)
            return
        }
        val uri = data?.data
        if (resultCode != Activity.RESULT_OK || uri?.scheme != ContentResolver.SCHEME_CONTENT) {
            complete(request, error = "wav_read_failed")
            return
        }
        request.reading = true
        worker.execute {
            val bytes = try {
                resolver.openAssetFileDescriptor(uri, "r", request.cancellation)?.use { descriptor ->
                    val input = descriptor.createInputStream()
                    request.stream.set(input)
                    try {
                        request.cancellation.throwIfCanceled()
                        readBoundedWav(input)
                    } finally {
                        request.stream.getAndSet(null)?.close()
                    }
                }
            } catch (_: Exception) {
                // Provider exceptions can include the URI or its display name.
                null
            }
            main.post {
                if (bytes == null) {
                    complete(request, error = "wav_read_failed")
                } else {
                    complete(request, bytes)
                }
            }
        }
    }

    private fun complete(request: Request, bytes: ByteArray? = null, error: String? = null) {
        if (pending !== request) return
        pending = null
        if (error == null) request.result.success(bytes) else request.result.error(error, null, null)
    }

    fun close() {
        closed = true
        launcher.unregister()
        val request = pending
        if (request != null) complete(request, error = "wav_picker_unavailable")
        worker.shutdownNow()
        if (request?.reading == true) {
            // Closing a pipe or canceling a remote provider must not block main.
            Thread {
                try {
                    request.stream.getAndSet(null)?.close()
                } catch (_: Exception) {
                    // The I/O worker may already have closed it.
                }
                try {
                    request.cancellation.cancel()
                } catch (_: Exception) {
                    // The provider may already have disconnected.
                }
            }.start()
        }
    }

    companion object {
        const val CHANNEL = "hermes/local_voice_clone_picker"
    }
}

// Keep this transport cap in sync with LocalVoiceCloneSample.maxWavBytes.
internal const val MAX_LOCAL_VOICE_WAV_BYTES = 30 * 48000 * 2 + 64 * 1024

internal fun readBoundedWav(input: InputStream): ByteArray {
    val output = ByteArrayOutputStream()
    val scratch = ByteArray(DEFAULT_BUFFER_SIZE)
    while (true) {
        if (Thread.currentThread().isInterrupted) throw IOException("WAV read canceled")
        val remaining = MAX_LOCAL_VOICE_WAV_BYTES - output.size()
        // Consume at most one byte beyond the cap to distinguish EOF from overflow.
        val count = input.read(scratch, 0, minOf(scratch.size, remaining + 1))
        if (count < 0) return output.toByteArray()
        if (count == 0 || count > remaining) throw IOException("Invalid WAV size")
        output.write(scratch, 0, count)
    }
}
