package dev.syncr.prototype.link

/**
 * p50 / p95 / max of the last [capacity] values. Three of them are kept: pen event to pump, pen event to socket write, and ping round
 * trip (wifi-link-v0 §3.2). The Mac separately reports phone pump to Mac presented. [guard] is the monitor it is read and written
 * under: two that are always written together share one, so the pair costs one lock.
 */
class LatencyStats(private val capacity: Int = 4096, guard: Any? = null) {
    private val values = LongArray(capacity)
    private var count = 0
    private var next = 0
    internal val guard: Any = guard ?: this

    fun add(micros: Long) = synchronized(guard) { put(micros) }

    /** With [guard] held. */
    internal fun put(micros: Long) {
        values[next] = micros
        next = (next + 1) % capacity
        if (count < capacity) count++
    }

    fun clear() = synchronized(guard) { count = 0; next = 0 }

    fun size() = synchronized(guard) { count }

    /** "n=12 p50=0.812ms p95=2.104ms max=3.409ms" (values are kept in microseconds), or "n=0". */
    fun summary(): String = synchronized(guard) {
        if (count == 0) return "n=0"
        val sorted = values.copyOf(count).also { it.sort() }
        fun at(p: Double) = sorted[((count - 1) * p).toInt()]
        return "n=$count p50=${ms(at(0.5))} p95=${ms(at(0.95))} max=${ms(sorted[count - 1])}"
    }

    private fun ms(micros: Long) = "%.3fms".format(java.util.Locale.ROOT, micros / 1000.0)
}

class LatencyLog(private val context: () -> String = { "radio=host/unavailable" }, private val log: (String) -> Unit) {
    /** Pen event to the stream write of its frame. */
    val penToWrite = LatencyStats()
    /** Pen event to the link thread taking its batch from the ring: where the frame's `sent_ms`, and the Mac's figure, start (improve-v1 C2). */
    val eventToPump = LatencyStats(guard = penToWrite.guard)
    val roundTrip = LatencyStats()

    /** Link thread, one written frame: both pen figures under one lock. */
    fun penFrame(eventToPumpUs: Long, eventToWriteUs: Long) = synchronized(penToWrite.guard) { eventToPump.put(eventToPumpUs); penToWrite.put(eventToWriteUs) }

    /** Logged at the end of a stroke and of a session. */
    fun report(label: String) {
        log("latency $label: pen-event-to-pump ${eventToPump.summary()} | pen-event-to-socket-write ${penToWrite.summary()} | round-trip ${roundTrip.summary()} | " +
            "${context()} | excludes: digitiser, display scan-out, Mac decode and present (the Mac logs phone-pump-to-mac-presented, from the pump on)")
    }
}
