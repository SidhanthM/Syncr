package dev.syncr.prototype.link

/**
 * Where the phone's pen-to-write time goes (deepen-link-v2 L.1), stage by stage. Debug builds only (`src/release` holds a no-op of the same name): [enabled] is a constant read
 * once from `SYNCR_PEN_TRACE=1` (never set in the app), so in a normal run every stamp below is a branch the JIT removes and
 * nothing is recorded. The pen ring itself (`PenFeed`) is not touched: the harness that plays the pen stamps [flushNs] itself just before
 * it flushes a batch. Stages of one samples frame, each from the one before (µs):
 *  - publish: the last sample's event time to the harness flushing the batch (its own timer overshoot: not a cost of the app);
 *  - wake: publish to the link thread returning from its park (0 when it was not parked);
 *  - loop: to the link thread taking the slot from the ring (its loop: inbox, gate, sync tick, the control queue);
 *  - core: packing the batch and the core's `samples` call;
 *  - pop: to the frame coming back out of the core's queue (`pop`);
 *  - write: the socket write.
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
