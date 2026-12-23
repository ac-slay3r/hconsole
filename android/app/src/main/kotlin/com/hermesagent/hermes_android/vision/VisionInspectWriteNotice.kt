package com.hermesagent.hermes_android.vision

/** Main-thread UI metadata. Retains neither the lease nor the contents of the write. */
internal class VisionInspectWriteNotice {
    var needsReadback = false
        private set

    fun retire(lease: VisionObjectWriteLease) {
        // If the worker won the claim, publish before the old Activity yields the main thread.
        if (!lease.revoke()) needsReadback = true
    }

    fun acknowledgeReadback() {
        needsReadback = false
    }
}