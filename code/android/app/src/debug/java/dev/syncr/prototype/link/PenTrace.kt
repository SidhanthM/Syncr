package dev.syncr.prototype.link

/**
 * Where the phone's pen-to-write time goes. Debug builds only (`src/release` has a no-op); [enabled] reads `SYNCR_PEN_TRACE=1`
 * once (never set in the app). The harness stamps [flushNs]; `PenFeed` is untouched. Stages, each from the one before (µs):
 * - publish: last sample's event to the harness flush (its timer overshoot, not an app cost)
 * - wake: to the link thread returning from park (0 if not parked)
 * - loop: to it taking the slot from the ring
 * - core: packing and the core's `samples` call
 * - pop: frame back out of the core's queue
 * - write: the socket write
 */
object PenTrace {
    @JvmField val enabled: Boolean = System.getenv("SYNCR_PEN_TRACE") == "1"

    val publish = LatencyStats()
    val wake = LatencyStats()
    val loop = LatencyStats()
    val core = LatencyStats()
    val pop = LatencyStats()
    val write = LatencyStats()

    /** Link thread: when it last returned from a park (ns). */
    @JvmField var wokeNs = 0L

    /** The pen harness (a test, never the app): when it last flushed a batch into the ring (ns). Read by the link thread. */
    @Volatile @JvmField var flushNs = 0L

    fun clear() { listOf(publish, wake, loop, core, pop, write).forEach { it.clear() } }

    fun summary() = "publish ${publish.summary()} | wake ${wake.summary()} | loop ${loop.summary()} | core ${core.summary()} | " +
        "pop ${pop.summary()} | write ${write.summary()}"

    /** One frame's stamps (ns), oldest first: event, publish, drain, queued; then popped and written at the write. */
    internal fun record(stamps: LongArray, poppedNs: Long, writtenNs: Long) {
        val (event, published, drained, queued) = stamps
        val woke = stamps[4]
        publish.add((published - event) / 1000)
        if (woke in published..drained) { wake.add((woke - published) / 1000); loop.add((drained - woke) / 1000) }
        else { wake.add(0); loop.add((drained - published) / 1000) }
        core.add((queued - drained) / 1000)
        pop.add((poppedNs - queued) / 1000)
        write.add((writtenNs - poppedNs) / 1000)
    }
}
