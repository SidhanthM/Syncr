package dev.syncr.prototype.link

import dev.syncr.core.OutboxCounts
import dev.syncr.core.StrokeOutbox
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger

/**
 * The app's one holder of finished pad strokes (deepen-link S.2): the core's [StrokeOutbox] (kept on disk until the Mac's verdict)
 * plus what the link side needs around it. It outlives the clients that come and go with the foreground, so it is made once.
 * [opener] runs on first use, never on the pen's path.
 */
class StrokeDelivery(private val opener: () -> StrokeOutbox, private val post: (Runnable) -> Unit = { it.run() }, private val log: (String) -> Unit = {}) {
    private var opened: StrokeOutbox? = null

    val box: StrokeOutbox
        @Synchronized get() = opened ?: opener().also { opened = it }

    /** The box when something already opened it; null otherwise. */
    @get:Synchronized val boxIfOpen: StrokeOutbox? get() = opened

    /** Called on the link thread with the ID of each stroke the Mac refused (after the outbox parked it). Must not block. */
    @Volatile var onRefused: (String) -> Unit = {}

    /** True once a Mac has welcomed this app run: from then on the pen is heard, and strokes are kept, through a drop. */
    @Volatile var welcomed = false

    private val connections = AtomicInteger()
    private val scheduled = AtomicBoolean()

    /** A number for the next connection, never used before in this app run (a client made later must not look like an old one). */
    fun nextConnection(): Int = connections.incrementAndGet()

    /** Writes whatever is not on disk yet, off the calling thread. Calls that arrive while one is queued share it. */
    fun persistSoon() {
        if (!scheduled.compareAndSet(false, true)) return
        post(Runnable {
            scheduled.set(false)
            persistNow()
        })
    }

    fun persistNow() {
        val r = try { box.persist() } catch (e: Exception) { log("outbox persist failed: ${e.javaClass.simpleName}"); return }
        if (r.failed > 0u) log("outbox write failed for ${r.failed} stroke(s); kept in memory and tried again later: ${r.errors.joinToString("; ")}")
        else if (r.errors.isNotEmpty()) log("outbox: ${r.errors.joinToString("; ")}")
    }

    /** Waiting, refused and bytes waiting, for the diagnostics line. Zeros before anything opened the box. */
    fun counts(): OutboxCounts = boxIfOpen?.counts() ?: OutboxCounts(0u, 0u, 0UL)

    val waiting: Int get() = counts().waiting.toInt()

    companion object {
        /** An outbox in a fresh temporary folder, opened on first use: for tests and probes. */
        fun scratch(): StrokeDelivery = StrokeDelivery({
            val dir = java.nio.file.Files.createTempDirectory("syncr-outbox-").toFile().also { it.deleteOnExit() }
            StrokeOutbox.open(dir.path)
        })
    }
}
