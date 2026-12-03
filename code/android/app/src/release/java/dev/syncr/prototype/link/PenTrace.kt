package dev.syncr.prototype.link

/** Release builds record nothing: the pen-to-write trace is in `src/debug`. [enabled] is false at compile time, so no stamp is taken. */
object PenTrace {
    const val enabled = false
    var wokeNs: Long
        get() = 0L
        set(value) {}
    var flushNs: Long
        get() = 0L
        set(value) {}
    fun clear() {}
    fun summary() = ""
    internal fun record(stamps: LongArray, poppedNs: Long, writtenNs: Long) {}
}
