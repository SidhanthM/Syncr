package dev.syncr.prototype.link

import dev.syncr.core.LinkMessage
import dev.syncr.core.PadToolMessage
import dev.syncr.core.newId
import java.io.File
import java.util.concurrent.CopyOnWriteArrayList

/** A runner's step cannot go on. */
internal class RunFailure(message: String) : Exception(message)

/** Waits until [until] holds, looking every [every] ms for at most [ms]; false when it never did. */
fun poll(ms: Long, every: Long = 25, until: () -> Boolean): Boolean {
    val end = System.nanoTime() + ms * 1_000_000
    while (true) {
        if (until()) return true
        if (System.nanoTime() > end) return false
        Thread.sleep(every)
    }
}

/** The first of the Mac log's [lines], past the first [from], whose [text] matches [pattern]; a [RunFailure] when none arrives in [ms]. */
internal fun <T> awaitLog(from: Int, pattern: String, ms: Long, every: Long = 25, text: (T) -> String, lines: () -> List<T>): T {
    val rx = Regex(pattern)
    var found: T? = null
    if (!poll(ms, every) { found = lines().drop(from).firstOrNull { rx.containsMatchIn(text(it)) }; found != null }) {
        throw RunFailure("no Mac log line /$pattern/ within ${ms / 1000}s")
    }
    return found!!
}

/** The Mac's answer to the `report` control command. */
internal class Report(val raw: String) {
    private val f = Regex("""([a-z][a-z-]*)=(\S+)""").findAll(raw.removePrefix("link: report ")).associate { it.groupValues[1] to it.groupValues[2] }
    fun str(k: String) = f[k] ?: ""
    fun int(k: String) = f[k]?.toIntOrNull() ?: -1
    val shown get() = str("shown")
    val strokes get() = int("strokes")
    val wet get() = int("wet")
    val loading get() = str("loading") == "true"
    val seq get() = str("seq").toLongOrNull() ?: -1
    val pixels get() = int("ink-pixels")
    val connected get() = int("connected")
    /** Each note the Mac holds: its sequence, and whether it is the Mac's own. */
    val notes: Map<String, Pair<Long, Boolean>> get() =
        if (str("notes") == "-") emptyMap() else str("notes").split(",").associate {
            val (id, rest) = it.split("@"); id to (rest.substringBefore(":").toLong() to it.endsWith(":mac"))
        }
    fun lastStroke(): List<Float>? = str("last-stroke").takeIf { it != "none" }?.split(",")?.map { it.toFloat() }
    override fun toString() = raw
}

/**
 * Plays [count] samples at 240 Hz in real time, [batch] to an input batch (4: the S Pen's 60 batches a second). A batch is
 * delivered when its last sample exists; [sample] gets each sample's index, its event time (monotonic ns) and whether it ends
 * its batch.
 */
internal fun playPen(count: Int, batch: Int = 4, sample: (index: Int, timeNs: Long, endOfBatch: Boolean) -> Unit) {
    val start = System.nanoTime()
    var i = 0
    while (i < count) {
        val batchEnd = minOf(i + batch, count)
        val due = start + (batchEnd - 1) * 1_000_000_000L / 240
        while (System.nanoTime() < due) Thread.sleep(0, 200_000)
        while (i < batchEnd) { sample(i, start + i * 1_000_000_000L / 240, i == batchEnd - 1); i++ }
    }
}

/**
 * One phone as a runner drives it: the real [LinkClient] with the real core's live ink queue, and what its events said, kept to
 * be asked. A runner that wants more of an event overrides [heard]; of a log line, [logged]. Both run on a link thread.
 */
internal open class PhoneDriver(
    device: String,
    val store: PairingStore,
    private val source: NoteSource,
    val outDir: File,
    endpointFor: (Pairing) -> Endpoint,
    transport: Transport = Transport.TCP,
    linkVersion: Int = Messages.VERSION,
    bluetooth: InkCarrierFactory? = null,
    /** The folder the phone keeps its finished strokes in (a phone made again on it is the app started again); none: a scratch one. */
    outbox: File? = null,
) {
    @Volatile var status = SessionStatus()
    @Volatile var target = StreamTarget()
    @Volatile var pointer = PointerStatus()
    /** tablet-tools-v1: whether the connection carries `tools`, and every `tool` the Mac sent. */
    @Volatile var toolsOn = false
    val toolsReceived = CopyOnWriteArrayList<PadToolMessage>()
    /** Every `layout` the Mac sent (native pad N.3), with the phone's clock in ms when it arrived. */
    val layouts = CopyOnWriteArrayList<Pair<Long, LinkMessage.Layout>>()
    val phases = CopyOnWriteArrayList<Phase>()
    val statuses = CopyOnWriteArrayList<SessionStatus>()
    val wanted = CopyOnWriteArrayList<String>()
    val delivered = CopyOnWriteArrayList<Pair<String, Long>>()
    val logs = CopyOnWriteArrayList<String>()
    val feed = PenFeed()
    val ids = IdPool(::newId)
    val client = LinkClient(
        ClientConfig(
            device, store, source, Clock.SYSTEM, outDir, CorePreviewOut(), feed, ::log, transport = transport, ids = ids,
            linkVersion = linkVersion, bluetooth = bluetooth,
            delivery = if (outbox == null) StrokeDelivery.scratch() else StrokeDelivery({ dev.syncr.core.StrokeOutbox.open(outbox.path) }, log = ::log),
        ),
        { p -> endpointFor(p) },
        ::take,
    )

    private fun log(line: String) {
        logs += line
        logged(line)
    }

    private fun take(event: LinkEvent) {
        when (event) {
            is LinkEvent.Status -> {
                status = event.status
                statuses += event.status
                if (phases.lastOrNull() != event.status.phase) phases += event.status.phase
            }
            is LinkEvent.Target -> target = event.target
            is LinkEvent.Pointer -> pointer = event.status
            is LinkEvent.Tools -> toolsOn = event.on
            is LinkEvent.Tool -> toolsReceived += event.tool
            is LinkEvent.Layout -> layouts += System.currentTimeMillis() to event.layout
            is LinkEvent.Wanted -> wanted += event.ids
            is LinkEvent.Delivered -> delivered += event.id to event.seq
            else -> Unit
        }
        heard(event)
    }

    protected open fun heard(event: LinkEvent) {}
    protected open fun logged(line: String) {}

    fun start() { client.notesChanged(source.list()); client.start() }
    fun stop() = client.stop(wait = true)
}
