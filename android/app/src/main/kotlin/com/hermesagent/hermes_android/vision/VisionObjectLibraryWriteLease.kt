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

/** One write. Revocation and commit claim compete for the same state transition. */
internal class VisionObjectWriteLease {
    private enum class State { ACTIVE, REVOKED, CLAIMED }

    private val state = AtomicReference(State.ACTIVE)

    /** A claimed write has not been cancelled and may complete. */
    fun isActive(): Boolean = state.get() != State.REVOKED

    fun revoke(): Boolean = state.compareAndSet(State.ACTIVE, State.REVOKED)

    internal fun claimCommit(): Boolean = state.compareAndSet(State.ACTIVE, State.CLAIMED)
}