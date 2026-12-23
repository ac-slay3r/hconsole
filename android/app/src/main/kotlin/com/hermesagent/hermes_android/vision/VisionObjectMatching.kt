package com.hermesagent.hermes_android.vision

import kotlin.math.abs
import kotlin.math.sqrt

data class VisionObjectMatch(val id: String, val name: String, val score: Float)

internal object VisionObjectMatching {
    // Initial possible-match threshold: the small public fixture set measured
    // ~0.78 for another photo of the same cup. This is not an identity guarantee.
    private const val MIN_SCORE = 0.75
    private const val MIN_WINNER_MARGIN = 0.08

    fun normalize(vector: FloatArray): FloatArray? {
        // Snapshot the caller's array: no mutable reference escapes or is retained.
        val copy = vector.copyOf()
        val normSquared = squaredNorm(copy)
        if (!normSquared.isFinite() || normSquared <= 0.0) return null
        val norm = sqrt(normSquared)
        for (i in copy.indices) copy[i] = (copy[i] / norm).toFloat()
        return copy
    }

    fun isNormalized(vector: FloatArray): Boolean = abs(squaredNorm(vector) - 1.0) <= 1e-5

    private fun squaredNorm(vector: FloatArray): Double {
        var sum = 0.0
        for (value in vector) sum += value.toDouble() * value
        return sum
    }

    fun best(query: FloatArray, objects: List<VisionObjectRecord>): VisionObjectMatch? {
        var winner: VisionObjectRecord? = null
        var best = Double.NEGATIVE_INFINITY
        var runnerUp = Double.NEGATIVE_INFINITY
        for (entry in objects) {
            // Each object contributes one score, so its own views do not compete.
            var score = -1.0
            for (view in entry.views) {
                var cosine = 0.0
                for (i in query.indices) cosine += query[i].toDouble() * view.vector[i]
                score = maxOf(score, cosine.coerceIn(-1.0, 1.0))
            }
            if (score > best) {
                runnerUp = best
                best = score
                winner = entry
            } else {
                runnerUp = maxOf(runnerUp, score)
            }
        }
        val match = winner ?: return null
        if (best < MIN_SCORE || best - runnerUp < MIN_WINNER_MARGIN) return null
        return VisionObjectMatch(match.id.toString(), match.name, best.toFloat())
    }
}
