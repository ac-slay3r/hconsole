package com.hermesagent.hermes_android.vision

import java.io.IOException
import java.util.concurrent.atomic.AtomicReference

enum class VisionObjectFailure {
    VIEW_LIMIT, OBJECT_LIMIT, STORAGE_LIMIT, CORRUPT, UNRECOGNIZED_SCHEMA, INCOMPATIBLE, CANCELLED,
}

class VisionObjectStoreException internal constructor(
    val kind: VisionObjectFailure,
    message: String,
    internal val resetConfirmation: VisionObjectLibrary.ResetConfirmation?,
) : IOException(message) {
    constructor(kind: VisionObjectFailure, message: String) : this(kind, message, null)
}

/** One write. Legacy writes claim once; capture reservations are revocable until the rename. */
internal class VisionObjectWriteLease {
    private enum class State { ACTIVE, CAPTURE_PREPARED, REVOKED, CLAIMED }

    private val state = AtomicReference(State.ACTIVE)
    private val captureMoveInterlock = Any()

    /** A claimed write has not been cancelled and may complete. */
    fun isActive(): Boolean = state.get() != State.REVOKED

    fun revoke(): Boolean = synchronized(captureMoveInterlock) {
        state.compareAndSet(State.ACTIVE, State.REVOKED) ||
            state.compareAndSet(State.CAPTURE_PREPARED, State.REVOKED)
    }

    internal fun claimCommit(): Boolean = state.compareAndSet(State.ACTIVE, State.CLAIMED)

    internal fun prepareCaptureCommit(): Boolean = state.compareAndSet(State.ACTIVE, State.CAPTURE_PREPARED)

    internal fun finishUncertainCaptureCommit() {
        state.compareAndSet(State.CAPTURE_PREPARED, State.CLAIMED)
    }

    /** The caller must pass only the atomic move, not staging, syncs, hooks or readback. */
    internal fun commitCaptureMove(move: () -> Unit): Boolean = synchronized(captureMoveInterlock) {
        if (!state.compareAndSet(State.CAPTURE_PREPARED, State.CLAIMED)) return@synchronized false
        move()
        true
    }
}