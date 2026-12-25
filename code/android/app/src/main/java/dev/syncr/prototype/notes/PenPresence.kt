package dev.syncr.prototype.notes

/**
 * Whether the S Pen is out: from the holster broadcast, or, until one is ever seen in this process, any stylus event within
 * [RECENT_MS]. An inserted pen is never out. Single field accesses, safe on the pen's path.
 */
class PenPresence(private val clock: () -> Long) {
    @Volatile private var inserted: Boolean? = null
    @Volatile private var lastStylus = NEVER

    /** The holster broadcast: the pen went into (true) or came out of (false) its holster. */
    fun holster(inserted: Boolean) { this.inserted = inserted }

    /** A stylus hover or touch event arrived. */
    fun stylusSeen() { lastStylus = clock() }

    fun out(): Boolean {
        inserted?.let { return !it }
        val seen = lastStylus
        return seen != NEVER && clock() - seen <= RECENT_MS
    }

    companion object {
        const val RECENT_MS = 120_000L
        private const val NEVER = Long.MIN_VALUE
        /** The process-wide state the editors share. */
        val shared = PenPresence { android.os.SystemClock.elapsedRealtime() }
    }
}
