package dev.syncr.prototype.link

import dev.syncr.core.InkTool
import dev.syncr.core.PadPath
import dev.syncr.core.PadPathKind
import dev.syncr.core.PadPathPhase
import dev.syncr.core.PadPathSpace
import dev.syncr.core.PadTool
import dev.syncr.core.PadToolMessage
import dev.syncr.core.PenLook
import dev.syncr.core.Brush
import dev.syncr.core.BrushFamily
import dev.syncr.core.BrushSize
import dev.syncr.core.InkColour
import dev.syncr.core.SampleChannels
import dev.syncr.core.newId
import java.io.File
import java.io.IOException
import java.io.OutputStream
import java.net.InetSocketAddress
import java.net.Socket
import java.nio.file.Files
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicLong
import kotlin.math.PI
import kotlin.math.sin

/**
 * The joined test: scripted phone scenarios (the phone's real link client, a host JVM process, the core's real `export_copy`)
 * against the real Mac app over loopback. The Mac was started with `SYNCR_MAC_DEBUG_REPLAY=1` and
 * `SYNCR_MAC_DEBUG_CONTROL=<file>`; this reads its stderr log and sends it commands (see the Mac's `DebugControl.swift`:
 * `report`, `open`, `view`, ...). Every step prints `JOIN PASS <name>` or `JOIN FAIL <name>: <why>`; the run is green only
 * if none failed. Assertions use the Mac's own state (the `report` line), never sleeps; the only waits that are windows
 * rather than conditions are the ones that prove something did *not* happen, and they say so.
 */
class JoinTest(private val o: Options, private val print: (String) -> Unit) {
    class Options(
        val host: String,
        val port: Int,
        val macLog: File,
        val macControl: File,
        val macLibrary: File,
        val fixture: File,
        val timeoutMs: Long = 40_000,
    )

    private class Fail(message: String) : Exception(message)

    private val endpoint = Endpoint(o.host, o.port)
    private val phoneId = "5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c5c"
    private val work = Files.createTempDirectory("syncr-join-").toFile()
    private var failed = 0
    private lateinit var lib: Probe.Library
    private lateinit var storeFile: File
    private val sessions = ArrayList<Session>()

    /**
     * Bluetooth ink v1 B.4: the phone's carrier with the radio stood in for. A development Mac started with
     * `SYNCR_MAC_FAKE_BLUETOOTH=1` reads each loopback datagram on its `fake-bluetooth` port as one Bluetooth payload. Off (payload 0)
     * until a B step turns it on, so the other steps run with Wi-Fi alone; [delayMs] holds each payload back, [dropEvery] drops
     * every n-th, [wrongKey] spoils the key.
     */
    private inner class FakeAir : InkCarrierFactory {
        @Volatile var on = false
        @Volatile var delayMs = 0L
        @Volatile var dropEvery = 0
        @Volatile var wrongKey = false
        @Volatile var offered = 0
        val port: Int? by lazy { macLines().firstNotNullOfOrNull { Regex("link: fake-bluetooth port=(\\d+)").find(it)?.groupValues?.get(1)?.toInt() } }
        private val later = java.util.concurrent.Executors.newSingleThreadScheduledExecutor { r -> Thread(r, "join-fake-air").apply { isDaemon = true } }

        override fun open(service: String, log: (String) -> Unit): InkCarrier? {
            val to = port ?: return null
            val socket = java.net.DatagramSocket()
            val address = java.net.InetSocketAddress("127.0.0.1", to)
            return object : InkCarrier {
                override val payload get() = if (on) 512 else 0
                override fun offer(bytes: ByteArray, offset: Int, length: Int): Boolean {
                    val n = ++offered
                    if (dropEvery > 0 && n % dropEvery == 0) return true
                    val copy = bytes.copyOfRange(offset, offset + length)
                    if (wrongKey) copy[7] = (copy[7].toInt() xor 1).toByte()
                    val send = Runnable { runCatching { socket.send(java.net.DatagramPacket(copy, copy.size, address)) } }
                    if (delayMs > 0) later.schedule(send, delayMs, java.util.concurrent.TimeUnit.MILLISECONDS) else send.run()
                    return true
                }
                override val status get() = "fake air ${if (on) "on" else "off"}"
                override fun close() { socket.close() }
            }
        }

        fun reset() { delayMs = 0; dropEvery = 0; wrongKey = false }
    }
    private val air = FakeAir()

    // ------------------------------------------------------------------ the Mac, as seen from here

    private fun macLines(): List<String> = try { o.macLog.readLines() } catch (_: IOException) { emptyList() }
    private fun mark() = macLines().size
    private fun macSince(from: Int) = macLines().drop(from)

    private fun poll(ms: Long = o.timeoutMs, every: Long = 25, until: () -> Boolean): Boolean {
        val end = System.nanoTime() + ms * 1_000_000
        while (true) {
            if (until()) return true
            if (System.nanoTime() > end) return false
            Thread.sleep(every)
        }
    }

    /** The first Mac log line after [from] that matches [re]; throws if none arrives in time. */
    private fun awaitLog(from: Int, re: String, ms: Long = o.timeoutMs): String {
        val rx = Regex(re)
        var found: String? = null
        if (!poll(ms) { found = macSince(from).firstOrNull { rx.containsMatchIn(it) }; found != null }) throw Fail("no Mac log line /$re/ within ${ms / 1000}s")
        return found!!
    }

    private fun macHas(from: Int, re: String) = macSince(from).any { Regex(re).containsMatchIn(it) }

    private fun control(command: String) { o.macControl.appendText(command + "\n") }

    private class Report(val raw: String) {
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
        val notes: Map<String, Pair<Long, Boolean>> get() =
            if (str("notes") == "-") emptyMap() else str("notes").split(",").associate {
                val (id, rest) = it.split("@"); id to (rest.substringBefore(":").toLong() to it.endsWith(":mac"))
            }
        fun lastStroke(): List<Float>? = str("last-stroke").takeIf { it != "none" }?.split(",")?.map { it.toFloat() }
        override fun toString() = raw
    }

    private fun report(): Report {
        val m = mark()
        control("report")
        return Report(awaitLog(m, "^link: report ", 10_000))
    }

    private fun awaitReport(why: String, ms: Long = o.timeoutMs, cond: (Report) -> Boolean): Report {
        var last: Report? = null
        if (!poll(ms, every = 50) { last = report(); cond(last!!) }) throw Fail("$why; last Mac report: $last")
        return last!!
    }

    /** One stroke across the middle of the pen frame [f] from the pad, in canvas units. Returns the saved stroke's bounds and where they should be. */
    private fun padStrokeIn(cur: Session, f: CanvasRect): Pair<List<Float>, List<Float>> {
        val before = report().strokes
        val m = mark()
        val area = dev.syncr.prototype.tablet.PadRect(0.0, 0.0, 2000.0, 1000.0)
        val pen = StreamPen(cur.feed, cur.ids, { cur.target }, { brush(colour = InkColour.INK) })
        var started = false
        play(120) { k, t, last ->
            val u = k / 119.0
            val (x, y) = FrameMapping.toCanvas(area, f, 200 + 1600 * u, 200 + 600 * u)
            if (!started) started = pen.down(x, y, 0.6f, 0f, 0f, t, false, false, dev.syncr.core.CoordinateSpace.CANVAS) else pen.move(x, y, 0.6f, 0f, 0f, t)
            if (last && started) pen.flush()
        }
        check(started) { "the pad could not start a stroke: ${pen.problem()}" }
        check(pen.up()) { "the stroke was cancelled" }
        awaitLog(m, "link: stroke-saved note=${cur.target.noteId} stroke=")
        val r = awaitReport("the pad stroke never showed") { it.strokes == before + 1 && it.wet == 0 }
        return r.lastStroke()!! to listOf(f.x + 0.1 * f.w, f.y + 0.2 * f.h, f.x + 0.9 * f.w, f.y + 0.8 * f.h).map { it.toFloat() }
    }

    private fun macNote(id: String): Report {
        control("open $id")
        return awaitReport("the Mac did not show note $id") { it.shown == id && !it.loading }
    }

    // ------------------------------------------------------------------ the phone

    /** A socket that can be cut on cue: now, or after so many more bytes written (to land in the middle of a file transfer). */
    private class CuttingSocket : Socket() {
        private val written = AtomicLong()
        private val read = AtomicLong()
        @Volatile private var cutAt = Long.MAX_VALUE
        @Volatile private var readCutAt = Long.MAX_VALUE
        fun armIn(bytes: Long) { cutAt = written.get() + bytes }
        /** Cuts after this many more bytes have been read (to land in the middle of a file the Mac sends). */
        fun armReadIn(bytes: Long) { readCutAt = read.get() + bytes }
        fun cutNow() { try { close() } catch (_: IOException) { } }
        override fun getInputStream(): java.io.InputStream {
            val inner = super.getInputStream()
            return object : java.io.InputStream() {
                override fun read(): Int = inner.read().also { if (it >= 0) count(1) }
                override fun read(b: ByteArray, off: Int, len: Int): Int = inner.read(b, off, len).also { if (it > 0) count(it) }
                private fun count(n: Int) { if (read.addAndGet(n.toLong()) >= readCutAt) { cutNow(); throw IOException("cut on cue") } }
            }
        }
        override fun getOutputStream(): OutputStream {
            val inner = super.getOutputStream()
            return object : OutputStream() {
                override fun write(b: Int) = write(byteArrayOf(b.toByte()), 0, 1)
                override fun write(b: ByteArray, off: Int, len: Int) {
                    if (written.get() >= cutAt) { cutNow(); throw IOException("cut on cue") }
                    inner.write(b, off, len)
                    written.addAndGet(len.toLong())
                }
                override fun flush() = inner.flush()
            }
        }
    }

    private class CuttingTransport : Transport {
        @Volatile var current: CuttingSocket? = null
        override fun connect(endpoint: Endpoint, timeoutMs: Int): Socket = CuttingSocket().also {
            it.tcpNoDelay = true
            it.connect(InetSocketAddress(endpoint.host, endpoint.port), timeoutMs)
            current = it
        }
    }

    /** One link client with everything the scenarios want to see of it. */
    private inner class Session(val store: Probe.FileStore, val version: Int = 0) {
        @Volatile var status = SessionStatus()
        @Volatile var target = StreamTarget()
        @Volatile var pointer = PointerStatus()
        /** tablet-tools-v1: whether the connection carries `tools`, and every `tool` the Mac sent. */
        @Volatile var toolsOn = false
        val toolsReceived = CopyOnWriteArrayList<PadToolMessage>()
        /** Every `layout` the Mac sent (native pad N.3), with the phone's clock in ms when it arrived. */
        val layouts = CopyOnWriteArrayList<Pair<Long, dev.syncr.core.LinkMessage.Layout>>()
        val phases = CopyOnWriteArrayList<Phase>()
        val statuses = CopyOnWriteArrayList<SessionStatus>()
        val wanted = CopyOnWriteArrayList<String>()
        val delivered = CopyOnWriteArrayList<Pair<String, Long>>()
        val logs = CopyOnWriteArrayList<String>()
        val transport = CuttingTransport()
        val outDir = File(work, "out-${sessions.size}")
        val feed = PenFeed()
        val ids = IdPool(::newId)
        @Volatile var cutOnWant: Long = -1
        val client: LinkClient

        init {
            val config = ClientConfig("Syncr join test", store, lib, Clock.SYSTEM, outDir, CorePreviewOut(), feed,
                { logs += it }, transport = transport, ids = ids, linkVersion = version, bluetooth = air)
            client = LinkClient(config, { p -> endpoint.copy(name = p.macName, macId = p.macId) }, { event ->
                when (event) {
                    is LinkEvent.Status -> {
                        val status = event.status
                        this@Session.status = status; statuses += status
                        if (phases.lastOrNull() != status.phase) phases += status.phase
                    }
                    is LinkEvent.Target -> this@Session.target = event.target
                    is LinkEvent.Pointer -> pointer = event.status
                    is LinkEvent.Tools -> toolsOn = event.on
                    is LinkEvent.Tool -> toolsReceived += event.tool
                    is LinkEvent.Layout -> layouts += System.currentTimeMillis() to event.layout
                    is LinkEvent.Wanted -> {
                        wanted += event.ids
                        if (cutOnWant >= 0) { transport.current?.armIn(cutOnWant); cutOnWant = -1 }
                    }
                    is LinkEvent.Delivered -> delivered += event.id to event.seq
                    else -> Unit
                }
            })
            sessions += this
        }

        fun start() { client.notesChanged(lib.list()); client.start() }
        fun stop() = client.stop(wait = true)

        fun awaitPhase(p: Phase, ms: Long = o.timeoutMs) {
            if (!poll(ms) { status.phase == p }) throw Fail("phone stayed in ${status.phase} (${status.message}), wanted $p")
        }
    }

    /** The Mac's operation-set digests (first 12 hex characters) and operation counts, by note. */
    private fun macDigests(): Map<String, Pair<String, Long>> {
        val m = mark()
        control("report")
        val line = awaitLog(m, "^link: sync-digests", 10_000)
        return line.removePrefix("link: sync-digests").trim().split(",").filter { it.isNotBlank() }.associate {
            val (id, d, n) = it.split(":"); id to (d to n.toLong())
        }
    }

    /** Waits until the phone's and the Mac's copies of [id] hold the same set of operations. */
    private fun awaitEqual(id: String, ms: Long = o.timeoutMs) {
        var last = ""
        if (!poll(ms, every = 100) {
                val phone = lib.digest(id); val mac = macDigests()[id]
                last = "phone ${phone.digest.take(12)}:${phone.operationCount} mac ${mac?.first}:${mac?.second}"
                mac != null && mac.first == phone.digest.take(12) && mac.second == phone.operationCount.toLong()
            }) throw Fail("the phone and the Mac never agreed on note $id ($last)")
    }

    private fun newStore() = Probe.FileStore(storeFile, phoneId)

    private fun brush(family: BrushFamily = BrushFamily.PEN, colour: InkColour = InkColour.BLUE) = Brush(family, BrushSize.MEDIUM, colour)

    /** The nanosecond stamp of the sample [play] is handing out (its `timeMs` is this in ms): what a device gives as `eventTimeNanos`. */
    private var playNs = 0L

    /** Plays [count] samples at 240 Hz in real time, [batch] to a batch (4: the S Pen's 60 batches a second). */
    private fun play(count: Int, from: Int = 0, total: Int = count, batch: Int = 4, sample: (i: Int, timeMs: Long, endOfBatch: Boolean) -> Unit) {
        val start = System.nanoTime()
        var i = 0
        while (i < count) {
            val batchEnd = minOf(i + batch, count)
            val due = start + (batchEnd - 1) * 1_000_000_000L / 240
            while (System.nanoTime() < due) Thread.sleep(0, 200_000)
            while (i < batchEnd) { playNs = start + i * 1_000_000_000L / 240; sample(from + i, playNs / 1_000_000, i == batchEnd - 1); i++ }
        }
    }

    private fun channels(points: List<Triple<Float, Float, Float>>) = SampleChannels(
        points.map { it.first }, points.map { it.second }, points.map { it.third },
        points.indices.map { (it * 1000L / 240).toUInt() }, null, null)

    private fun curve(i: Int, n: Int = 240): Triple<Float, Float, Float> {
        val u = i / (n - 1f)
        return Triple(600f + 1800f * u, 1000f + 250f * sin(u * 2 * PI).toFloat(), 0.2f + 0.7f * sin(u * PI).toFloat())
    }


    // ------------------------------------------------------------------ typed text, keystroke to visible (latency-v1 T.1)

    private fun pct(v: List<Long>, p: Double): Long = if (v.isEmpty()) -1 else v.sorted()[minOf(v.size - 1, (v.size * p).toInt())]
    private fun summary(v: List<Long>) = "p50=${pct(v, 0.5)} p95=${pct(v, 0.95)} max=${v.maxOrNull() ?: -1} ms n=${v.size}"

    /** The Mac types [n] letters [gapMs] apart through its editor; per letter, ms until the phone's library holds it. */
    private fun macToPhone(note: String, n: Int, gapMs: Int): List<Long> {
        val base = lib.documentTextOf(note).length
        lib.arrivals.clear(); lib.watch = note
        val m = mark()
        control("type-burst $n $gapMs")
        awaitLog(m, "ack type-burst", n * gapMs + 10_000L)
        val typed = macSince(m).mapNotNull { Regex("""link: typed i=(\d+) epoch=(\d+)""").find(it)?.destructured?.let { (i, e) -> i.toInt() to e.toLong() } }.toMap()
        check(typed.size == n) { "the Mac typed ${typed.size} of $n letters" }
        check(poll(10_000, 5) { lib.arrivals.any { it.second >= base + n } }) { "the last Mac letter never reached the phone (library text ${lib.arrivals.lastOrNull()}, wanted ${base + n})" }
        lib.watch = null
        if (System.getenv("SYNCR_JOIN_TEXT_TRACE") == "1") {
            val t0 = typed.getValue(1)
            print("JOIN trace Mac typed (ms since first key): " + (1..n).joinToString(" ") { "${typed.getValue(it) - t0}" })
            print("JOIN trace phone library arrivals: " + lib.arrivals.joinToString(" ") { "${it.first - t0}:${it.second - base}" })
            for (l in macSince(m)) Regex("""epoch=(\d+)""").find(l)?.let { e -> if (l.contains("push") || l.contains("have-in") || l.contains("out-file") || l.contains("announce")) print("JOIN trace mac ${e.groupValues[1].toLong() - t0} ${l.substringAfter("link: ").substringBefore(" epoch").take(70)}") }
        }
        return (1..n).map { i -> lib.arrivals.first { it.second >= base + i }.first - typed.getValue(i) }
    }

    /** How the phone's editor commits typed text: the delay before the next save, from the clock, the first unsaved keystroke and the last save. */
    private fun interface TextCommit { fun delayMs(now: Long, dirtySince: Long, lastCommit: Long): Long }

    /**
     * The phone types [n] letters [gapMs] apart and commits them as its editor would; per letter, ms until the Mac's editor shows
     * it. The commit schedule is kept by a polling thread, not a scheduled executor: macOS stretches a background JVM's timers by
     * up to ~100 ms, which the phone's editor (a coroutine `delay` on Android's main looper) does not suffer.
     */
    private fun phoneToMac(note: String, n: Int, gapMs: Int, commit: TextCommit): List<Long> {
        val base = lib.documentTextOf(note).length
        val m = mark()
        val keys = LongArray(n)
        val lock = Any()
        var text = lib.documentTextOf(note)
        var dirtySince = 0L; var lastCommit = 0L; var due = Long.MAX_VALUE
        val commits = java.util.concurrent.CopyOnWriteArrayList<Long>()
        val late = java.util.concurrent.CopyOnWriteArrayList<Long>()
        val costs = java.util.concurrent.CopyOnWriteArrayList<String>()
        fun commitNow() {
            val t = synchronized(lock) { late += System.currentTimeMillis() - due; dirtySince = 0; due = Long.MAX_VALUE; lastCommit = System.currentTimeMillis(); text }
            val t0 = System.nanoTime()
            lib.typeText(note, t); commits += System.currentTimeMillis()
            val t1 = System.nanoTime()
            val listed = lib.list()
            val t2 = System.nanoTime()
            current.client.notesChanged(listed)
            costs += "${(t1 - t0) / 1_000_000}+${(t2 - t1) / 1_000_000}"
        }
        val typing = java.util.concurrent.atomic.AtomicBoolean(true)
        val committer = Thread {
            while (typing.get()) {
                val ready = synchronized(lock) { dirtySince != 0L && System.currentTimeMillis() >= due }
                if (ready) try { commitNow() } catch (e: Exception) { print("JOIN info commit failed: $e") } else Thread.sleep(0, 200_000)
            }
        }.apply { isDaemon = true; start() }
        val start = System.nanoTime()
        for (i in 1..n) {
            val at = start + (i - 1) * gapMs * 1_000_000L
            while (System.nanoTime() < at) Thread.sleep(0, 200_000)
            val now = System.currentTimeMillis()
            synchronized(lock) { text += "p"; keys[i - 1] = now; if (dirtySince == 0L) dirtySince = now; due = now + commit.delayMs(now, dirtySince, lastCommit) }
        }
        val settled = poll(15_000, 5) { macSince(m).any { l -> Regex("""link: editor-text len=(\d+)""").find(l)?.groupValues?.get(1)?.toInt()?.let { it >= base + n } == true } }
        typing.set(false); committer.join(1_000)
        check(settled) { "the last phone letter never showed in the Mac's editor (${macSince(m).filter { it.contains("editor-text") }.takeLast(2)}, wanted length ${base + n})" }
        if (System.getenv("SYNCR_JOIN_TEXT_TRACE") == "1") {
            print("JOIN trace phone commits (ms since first key): " + commits.joinToString(" ") { "${it - keys[0]}" })
            print("JOIN trace phone commit cost, save+list ms: " + costs.joinToString(" "))
            print("JOIN trace phone commit lateness against the throttle's schedule, ms: " + late.joinToString(" "))
            for (l in macSince(m)) Regex("""epoch=(\d+)""").find(l)?.let { e -> if (l.contains("file-in") || l.contains("delta-merged") || l.contains("editor-text") || l.contains("have-in") || l.contains("out-file")) print("JOIN trace mac ${e.groupValues[1].toLong() - keys[0]} ${l.substringAfter("link: ").substringBefore(" epoch").take(60)}") }
        }
        val seen = macSince(m).mapNotNull { Regex("""link: editor-text len=(\d+) epoch=(\d+)""").find(it)?.destructured?.let { (l, e) -> l.toInt() to e.toLong() } }
        return (1..n).map { i -> seen.first { it.first >= base + i }.second - keys[i - 1] }
    }

    // ------------------------------------------------------------------ native pad N.0: how late the phone's copy is, and whether it keeps coming

    /** One measured series: ms from an edit to the phone's copy holding it; [lost] edits did not arrive within the wait. */
    private class Series { val ms = CopyOnWriteArrayList<Long>(); @Volatile var lost = 0; fun add(v: Long) { if (v < 0) lost++ else ms += v } }
    private val n0Series = LinkedHashMap<String, Series>()
    private fun n0(name: String) = synchronized(n0Series) { n0Series.getOrPut(name) { Series() } }

    private fun n0Out(): File = (System.getenv("SYNCR_JOIN_N0_OUT")?.let(::File) ?: File(work, "n0")).also { it.mkdirs() }

    /** The host's load and power, to stand beside every number. */
    private fun hostState(): String = try {
        fun sh(vararg cmd: String) = ProcessBuilder(*cmd).redirectErrorStream(true).start().let { pr -> pr.inputStream.bufferedReader().readText().also { pr.waitFor() } }
        val load = Regex("load averages?: ([\\d., ]+)").find(sh("/usr/bin/uptime"))?.groupValues?.get(1)?.trim() ?: "?"
        val power = sh("/usr/bin/pmset", "-g", "batt").lineSequence().firstOrNull()?.removePrefix("Now drawing from ")?.trim() ?: "?"
        "load $load, $power"
    } catch (e: Exception) { "unknown (${e.message})" }

    private fun n0Report(name: String) {
        val s = n0(name); val v = s.ms.toList()
        print("JOIN info N0 $name: ${summary(v)} lost=${s.lost}")
        print("JOIN metric N0.$name p50=${pct(v, 0.5)} p95=${pct(v, 0.95)} max=${v.maxOrNull() ?: -1} ms n=${v.size}")
        File(n0Out(), "latency-$name.csv").writeText(v.joinToString("\n") + "\n")
    }

    /** The wall-clock time of the first merge into the traced note, after trace entry [from], that left the copy with [live] live and [dead] erased strokes at least; -1 if none in [ms]. */
    private fun copyHeld(from: Int, live: Int, dead: Int, ms: Long = 10_000): Long {
        var at = -1L
        poll(ms, every = 2) { at = lib.strokeTrace.drop(from).firstOrNull { it.live >= live && it.dead >= dead }?.atMs ?: -1L; at >= 0 }
        return at
    }

    private fun stampEpoch(from: Int): Long = Regex("epoch=(\\d+)").find(awaitLog(from, "^link: stamp epoch=", 10_000))!!.groupValues[1].toLong()
    private fun deadCount(note: String) = lib.snapshot(note).strokes.count { it.tombstone }

    /** The Mac's first push of [note] at or after [epoch]: when its commit went out to the phone. */
    private fun pushedAt(from: Int, note: String, epoch: Long): Long =
        macSince(from).mapNotNull { Regex("link: push id=$note epoch=(\\d+)").find(it)?.groupValues?.get(1)?.toLong() }.firstOrNull { it >= epoch } ?: -1L

    /** The pad writes one stroke across 600 canvas units from ([x0], [y0]) in real time; returns the wall-clock time just before pen-up. */
    private fun padStroke(cur: Session, x0: Float, y0: Float, samples: Int = 120): Long {
        val pen = StreamPen(cur.feed, cur.ids, { cur.target }, { brush(colour = InkColour.INK) })
        var started = false
        play(samples) { k, t, last ->
            val u = k / (samples - 1f)
            val x = x0 + 600f * u; val y = y0 + 80f * sin(u * 2 * PI).toFloat()
            if (!started) started = pen.down(x, y, 0.5f, 0f, 0f, t, false, false, dev.syncr.core.CoordinateSpace.CANVAS, timeNs = playNs) else pen.move(x, y, 0.5f, 0f, 0f, t, playNs)
            if (last && started) pen.flush()
        }
        check(started) { "the pad could not start a stroke: ${pen.problem()}" }
        val up = System.currentTimeMillis()
        check(pen.up()) { "the stroke was cancelled" }
        return up
    }

    /** One pad stroke and how long its copy took: [name] gets pen-up to the phone's copy, `$name-push` pen-up to the Mac's push. */
    private fun timedPadStroke(cur: Session, note: String, name: String, y0: Float) {
        val from = lib.strokeTrace.size; val base = lib.strokeCount(note); val m = mark()
        val up = padStroke(cur, 800f, y0)
        val at = copyHeld(from, base + 1, 0)
        n0(name).add(if (at < 0) -1 else at - up)
        pushedAt(m, note, up).let { if (it >= 0) n0("$name-push").add(it - up) }
    }

    /** A Mac typed letter burst: the existing per-keystroke measure. */
    private fun timedMacTyping(note: String, name: String, n: Int, gapMs: Int) { macToPhone(note, n, gapMs).forEach { n0(name).add(it) } }

    private fun timedMacStroke(note: String, name: String, x: Int, row: Int) {
        val from = lib.strokeTrace.size; val base = lib.strokeCount(note); val m = mark()
        control("stamp sync-stroke $note $x $row")
        val at0 = stampEpoch(m)
        val at = copyHeld(from, base + 1, 0)
        n0(name).add(if (at < 0) -1 else at - at0)
        pushedAt(m, note, at0).let { if (it >= 0) n0("$name-push").add(it - at0) }
    }

    private var gestures = 0
    /** An erase made on the Mac (its own `ink-path` code, not the phone's) across the stroke `sync-stroke` made at ([x], [row]). */
    private fun timedMacErase(note: String, name: String, x: Int, row: Int) {
        val id = "n0-erase-${++gestures}"; val y = 1200 + row
        val from = lib.strokeTrace.size; val dead = deadCount(note)
        control("ink-path erase begin $id ${x - 40},$y")
        val m = mark(); control("stamp ink-path erase end $id ${x + 640},$y")
        val at0 = stampEpoch(m)
        awaitLog(m, "ack ink-path", 10_000)
        val at = copyHeld(from, 0, dead + 1)
        n0(name).add(if (at < 0) -1 else at - at0)
        pushedAt(m, note, at0).let { if (it >= 0) n0("$name-push").add(it - at0) }
    }

    /** The Mac's note with the pad in front of it: the state the contract asks about. */
    private fun padInFront(cur: Session, note: String) {
        macNote(note)
        run { val m = mark(); control("front"); awaitLog(m, "ack front", 10_000) }
        cur.client.wishes.pad(true)
        check(poll { cur.target.usable && cur.target.noteId == note }) { "no writable pad target on $note (${cur.target})" }
        lib.traceNote = note
    }

    /** The slots for Mac strokes to be erased: two columns, one every 250 units down. */
    private fun slot(k: Int) = (if (k % 2 == 0) 100 else 800) to (k / 2) * 250

    private fun addMacStrokes(note: String, name: String, n: Int, timed: Boolean) {
        for (k in 0 until n) {
            val (x, row) = slot(k)
            if (timed) timedMacStroke(note, name, x, row) else {
                val from = lib.strokeTrace.size; val base = lib.strokeCount(note)
                control("sync-stroke $note $x $row")
                check(copyHeld(from, base + 1, 0) >= 0) { "a Mac stroke never reached the phone's copy" }
            }
            if (timed) Thread.sleep(700)
        }
        awaitReport("the Mac does not hold every stroke yet") { it.strokes >= lib.strokeCount(note) }
    }

    /** The pad writes stroke after stroke (0.5 s each, 0.1 s between) on its own thread while [body] runs; the pen-up times are returned. */
    private fun <T> whileWriting(cur: Session, ups: MutableList<Long>, body: () -> T): T {
        val stop = java.util.concurrent.atomic.AtomicBoolean(false)
        val problem = java.util.concurrent.atomic.AtomicReference<Throwable?>(null)
        val writer = Thread {
            var k = 0
            try { while (!stop.get()) { ups += padStroke(cur, 800f, 4000f + 40f * (k++ % 25)); Thread.sleep(100) } } catch (e: Throwable) { problem.set(e) }
        }.apply { isDaemon = true; start() }
        try { return body() } finally { stop.set(true); writer.join(5_000); problem.get()?.let { throw Fail("the pad's writer failed: $it") } }
    }

    private lateinit var current: Session

    /**
     * The phone's hitch recorder (hitch-hunt-v1), from the debug source set: installed for the whole run, as a development build has
     * it, unless `SYNCR_HITCH_OFF=1` (the latency harness's recorder-off side). Found by name so this file also compiles without it.
     */
    private val hitchTap: LinkTap? = if (System.getenv("SYNCR_HITCH_OFF") == "1") null else runCatching {
        Class.forName("dev.syncr.prototype.link.HitchTap").getConstructor(Function0::class.java).newInstance(null) as LinkTap
    }.getOrNull()

    // ------------------------------------------------------------------ the script

    /**
     * SYNCR_JOIN_ONLY: run only the steps named (their first word), comma or space separated; `latency` is the latency
     * harness's set (`code/shared/latency/run.sh`): pairing, the first sync, a Mac note, a v1 phone, then `t` and `L`.
     * `latency-pointer` is the same set with `P` (the trackpad through the real Mac) in place of `t` and `L`; name both to run all three.
     */
    private val only: Set<String>? = System.getenv("SYNCR_JOIN_ONLY")?.split(',', ' ')?.filter { it.isNotBlank() }?.flatMap {
        when (it) {
            "latency" -> listOf("a1", "a2", "c1", "f1", "j0", "t", "L")
            "latency-pointer" -> listOf("a1", "a2", "c1", "f1", "j0", "P")
            "hitch" -> listOf("a1", "a2", "c1", "f1", "j0", "H1", "H1b", "H1c", "H2", "H2b", "H3", "H4", "H6")
            "ble" -> listOf("a1", "a2", "c1", "f1", "j0", "B1", "B2", "B3", "K1")
            else -> listOf(it)
        }
    }?.toSet()

    /** One line per measured series, for the latency harness: `JOIN metric <name> p50=… p95=… max=… n=…` (ms). */
    private fun metric(name: String, v: List<Long>) = print("JOIN metric $name ${summary(v)}")

    /** A step that runs only when `SYNCR_JOIN_ONLY` names it: the native pad N.0 measurements take minutes and leave the pad on, so the full test skips them. */
    private fun namedStep(name: String, body: () -> Unit) { if (only != null) step(name, body) }

    private fun step(name: String, body: () -> Unit) {
        if (only != null && name.substringBefore(' ') !in only) return
        try { body(); print("JOIN PASS $name") }
        catch (f: Fail) { failed++; print("JOIN FAIL $name: ${f.message}") }
        catch (e: Exception) {
            failed++; print("JOIN FAIL $name: ${e.javaClass.simpleName}: ${e.message}")
            if (System.getenv("SYNCR_JOIN_TRACE") == "1") e.stackTrace.take(8).forEach { print("JOIN trace   at $it") }
        }
    }

    private fun check(ok: Boolean, why: () -> String) { if (!ok) throw Fail(why()) }

    fun run(): Boolean {
        LinkTaps.tap = hitchTap
        print("JOIN info phone hitch recorder ${if (hitchTap != null) "on" else "off"}")
        val root = File(work, "library").also { it.mkdirs() }
        o.fixture.listFiles()!!.filter { it.extension == "syncr" || it.name == "library.sqlite3" }.forEach { it.copyTo(File(root, it.name)) }
        lib = Probe.Library(root)
        storeFile = File(work, "pairing.properties")
        try {
            val notes = lib.list().sortedBy { it.id }
            check(notes.size >= 2) { "the fixture library needs two notes" }
            val note1 = notes[0].id
            val note2 = notes[1].id
            val seq1 = notes[0].seq
            val seq2 = notes[1].seq
            val sheet1 = lib.sheetOf(note1)
            print("JOIN library notes=${notes.joinToString(",") { "${it.id}@${it.seq}" }}")
            var s = Session(newStore())
            var code = ""

            step("a1 first pairing: the Mac shows four digits, a wrong code is refused with tries left") {
                val m = mark()
                s.start(); s.client.connect(endpoint)
                s.awaitPhase(Phase.NEEDS_CODE)
                val line = awaitLog(m, """link: pairing-code (\d{4}) phone="Syncr join test"""")
                code = Regex("""pairing-code (\d{4})""").find(line)!!.groupValues[1]
                val wrong = "%04d".format((code.toInt() + 1) % 10_000)
                s.client.submitCode(wrong)
                check(poll { s.status.triesLeft == 4 }) { "no 'denied left=4' after a wrong code (status ${s.status})" }
                check(s.status.phase == Phase.NEEDS_CODE) { "left NEEDS_CODE after a wrong code" }
                check(!macHas(m, "link: paired ")) { "the Mac paired on a wrong code" }
            }
            step("a2 first pairing: the right code pairs, the phone stores the token, the Mac connects it") {
                val m = mark()
                s.client.submitCode(code)
                s.awaitPhase(Phase.CONNECTED)
                awaitLog(m, """link: paired phone="Syncr join test" id=$phoneId""")
                awaitLog(m, """link: connected phone="Syncr join test" id=$phoneId epoch=""")
                check(s.store.pairing() != null) { "the phone did not store the pairing" }
                check(Probe.FileStore(storeFile, phoneId).pairing() != null) { "the pairing did not reach the phone's store file" }
            }
            step("c1 initial sync: both fixture notes install on the Mac at the phone's sequence") {
                for (n in notes) awaitLog(0, """link: note-installed id=${n.id} seq=${n.seq}$""")
                check(s.wanted.toSet() == notes.map { it.id }.toSet()) { "the Mac wanted ${s.wanted}" }
                check(poll { s.delivered.size >= notes.size }) { "the phone saw ${s.delivered.size} have messages" }
                val r = report()
                for (n in notes) check(r.notes[n.id]?.first == n.seq && r.notes[n.id]?.second == false) { "Mac library ${r.str("notes")} does not hold ${n.id}@${n.seq} as a phone copy" }
            }
            step("c2 the synced notes render on the Mac with every stroke") {
                for (n in notes) {
                    val expect = lib.strokeCount(n.id)
                    val r = macNote(n.id)
                    check(r.strokes == expect) { "note ${n.id}: the Mac renders ${r.strokes} strokes, the phone has $expect" }
                    check(expect > 0) { "fixture note ${n.id} has no strokes" }
                    val b = r.lastStroke()!!
                    control("view 0 ${maxOf(0f, b[1] - 100)} 1")
                    val seen = awaitReport("note ${n.id} drew no pixels") { it.pixels > 0 && it.str("view").startsWith("0.0,") }
                    print("JOIN info c2 note=${n.id} strokes=${r.strokes} ink-pixels=${seen.pixels} seq=${r.seq}")
                }
            }

            step("b reconnect with the stored token: no code is asked, nothing is re-sent") {
                s.stop()
                val m = mark()
                s = Session(newStore())
                s.start(); s.client.connect(endpoint)
                s.awaitPhase(Phase.CONNECTED)
                awaitLog(m, """link: connected phone="Syncr join test"""")
                check(Phase.NEEDS_CODE !in s.phases) { "the phone asked for a code again (phases ${s.phases})" }
                check(!macHas(m, "link: pairing-code")) { "the Mac asked for a code on a stored token" }
                // A window, not a condition: nothing is meant to follow, so wait long enough for a `want` to have arrived.
                Thread.sleep(1_500)
                check(s.wanted.isEmpty()) { "the Mac asked for ${s.wanted} although it holds them" }
                check(!macHas(m, "note-installed")) { "a note was installed again" }
            }

            step("d changed note re-syncs (new sequence, one more stroke); the unchanged note is not re-sent") {
                s.wanted.clear()
                val before = report().notes
                val m = mark()
                lib.addStroke(note1, newId(), channels(List(240) { curve(it) }), brush(colour = InkColour.INK))
                val now = lib.list()
                val newSeq = now.first { it.id == note1 }.seq
                check(newSeq > seq1) { "the phone's sequence did not rise ($seq1 to $newSeq)" }
                s.client.notesChanged(now)
                awaitLog(m, """link: note-installed id=$note1 seq=$newSeq$""")
                check(poll { s.delivered.any { it.first == note1 && it.second == newSeq } }) { "the phone never saw have for $note1@$newSeq" }
                check(s.wanted == listOf(note1)) { "the Mac wanted ${s.wanted}, expected only $note1" }
                check(!macHas(m, "note-installed id=$note2")) { "the unchanged note was installed again" }
                check(before[note2]?.first == seq2 && report().notes[note2]?.first == seq2) { "the unchanged note's copy moved" }
                val r = macNote(note1)
                check(r.seq == newSeq) { "the Mac's copy is at ${r.seq}, expected $newSeq" }
                check(r.strokes == lib.strokeCount(note1)) { "the Mac has ${r.strokes} strokes, the phone ${lib.strokeCount(note1)}" }
            }

            step("e mirror: a previewed stroke, then its saved copy lands: ink is neither lost nor doubled") {
                val m = mark()
                s.client.wishes.viewing(note1)
                awaitLog(m, "link: viewing id=$note1")
                val base = awaitReport("the Mac did not follow the phone to $note1") { it.shown == note1 && !it.loading && it.wet == 0 }
                val n = base.strokes
                val mirror = CanvasMirror(s.feed, s.ids)
                val id = mirror.begin(note1, sheet1, brush(), 1f, 0f, 0f, hasTilt = false, hasOrientation = false)
                    ?: throw Fail("the link refused to start a mirrored stroke (${s.status})")
                val points = List(240) { curve(it) }
                play(240) { i, t, last -> val p = points[i]; mirror.sample(p.first, p.second, p.third, 0f, 0f, t); if (last) mirror.flush() }
                mirror.end()
                awaitReport("the live preview never reached the Mac's wet layer") { it.wet == 1 && it.strokes == n }
                val line = s.logs.size
                // The phone saves the stroke under the ID it previewed, and the note's copy follows 1.5 s later (note still open).
                lib.addStroke(note1, id, channels(points), brush())
                val newSeq = lib.list().first { it.id == note1 }.seq
                val installMark = mark()
                s.client.notesChanged(lib.list())
                // Sample the Mac through the landing: every report must show the stroke exactly once, as wet ink or as saved ink.
                var landed: Report? = null
                val ok = poll {
                    val r = report()
                    check(!(r.strokes == n && r.wet == 0)) { "ink lost: $r" }
                    check(!(r.strokes == n + 1 && r.wet > 0)) { "ink doubled: $r" }
                    if (r.strokes == n + 1 && r.wet == 0 && r.seq == newSeq && !r.loading) { landed = r; true } else false
                }
                check(ok) { "the new copy never replaced the preview; last $landed" }
                awaitLog(installMark, """note-installed id=$note1 seq=$newSeq$""")
                print("JOIN info e strokes ${n} -> ${landed!!.strokes}, wet ${landed!!.wet}")
                s.client.notesChanged(lib.list())
                s.client.wishes.viewing(null)
            }

            step("f1 Tablet Stream: pad on with no Mac note open creates one and offers it as the target") {
                // The Mac follows the phone to the note it views, and a phone note is writable on the Mac now (link v1), so the
                // pad would write into it. This step is about the Mac having no note open: close every tab first.
                control("sync-close-tabs")
                awaitReport("the Mac still shows a note after its tabs were closed") { it.shown == "none" }
                val m = mark()
                val before = report()
                check(before.notes.values.none { it.second }) { "a Mac-created note already exists" }
                s.client.wishes.pad(true)
                awaitLog(m, "link: pad on=true")
                check(poll { s.target.usable }) { "the Mac gave no writable target (${s.target})" }
                val r = awaitReport("the Mac did not show its new note") { it.shown == s.target.noteId && !it.loading }
                check(r.notes[s.target.noteId]?.second == true) { "the target is not a Mac-created note: ${r.str("notes")}" }
                check(r.notes.values.count { it.second } == 1) { "pad on created ${r.notes.values.count { it.second }} notes" }
            }
            step("f2 Tablet Stream: a pen stroke and a highlighter stroke are saved in the Mac note") {
                val target = s.target
                for ((i, family) in listOf(BrushFamily.PEN, BrushFamily.HIGHLIGHTER).withIndex()) {
                    val m = mark()
                    val pen = StreamPen(s.feed, s.ids, { s.target }, { brush(family, InkColour.INK) })
                    var started = false
                    play(240) { k, t, last ->
                        val u = k / 239f
                        val x = 600f + 3600f * u; val y = 800f + 600f * i + 500f * sin(u * 3 * PI).toFloat(); val p = 0.25f + 0.6f * sin(u * PI).toFloat()
                        if (!started) started = pen.down(x, y, p, 0f, 0f, t, false, false) else pen.move(x, y, p, 0f, 0f, t)
                        if (last && started) pen.flush()
                    }
                    check(started) { "the pad could not start a stroke: ${pen.problem()}" }
                    pen.up()
                    awaitLog(m, "link: stroke-saved note=${target.noteId} stroke=")
                    awaitReport("$family: expected ${i + 1} saved strokes and no wet ink") { it.shown == target.noteId && it.strokes == i + 1 && it.wet == 0 }
                }
            }
            step("f3 Tablet Stream: a cancelled stroke leaves nothing") {
                val target = s.target
                val m = mark()
                val pen = StreamPen(s.feed, s.ids, { s.target }, { brush(colour = InkColour.INK) })
                var started = false
                play(80) { k, t, last ->
                    val x = 700f + 20f * k; val y = 2400f
                    if (!started) started = pen.down(x, y, 0.5f, 0f, 0f, t, false, false) else pen.move(x, y, 0.5f, 0f, 0f, t)
                    if (last) pen.flush()
                }
                check(started) { "the pad could not start a stroke: ${pen.problem()}" }
                awaitReport("the pad stroke was never drawn live") { it.wet == 1 }
                pen.cancel()
                awaitReport("the cancelled stroke stayed on the Mac's wet layer") { it.wet == 0 }
                // A window: nothing is meant to follow the cancel, so give a stray commit time to show up.
                Thread.sleep(1_000)
                val r = report()
                check(r.strokes == 2 && r.wet == 0 && r.shown == target.noteId) { "after a cancel the Mac shows $r" }
                check(!macHas(m, "stroke-saved")) { "a cancelled stroke was saved" }
            }
            step("f4 Tablet Stream: with the Mac view scrolled and zoomed the stroke lands at the right canvas place") {
                val target = s.target
                val rev = target.rev
                control("view 1200 800 2")
                check(poll { s.target.rev > rev }) { "the Mac sent no new target revision after the view changed (rev ${s.target.rev})" }
                val m = mark()
                val pen = StreamPen(s.feed, s.ids, { s.target }, { brush(colour = InkColour.INK) })
                var started = false
                play(120) { k, t, last ->
                    val u = k / 119f
                    val x = 800f + 2800f * u; val y = 600f + 1800f * u
                    if (!started) started = pen.down(x, y, 0.6f, 0f, 0f, t, false, false) else pen.move(x, y, 0.6f, 0f, 0f, t)
                    if (last && started) pen.flush()
                }
                check(started) { "the pad could not start a stroke: ${pen.problem()}" }
                pen.up()
                awaitLog(m, "link: stroke-saved note=${target.noteId} stroke=")
                val r = awaitReport("the third stroke never showed") { it.strokes == 3 && it.wet == 0 }
                val b = r.lastStroke()!!
                // view-relative (x, y) over zoom 2 from (1200, 800): x 1600..3000, y 1100..2000, plus the pen's width.
                val want = listOf(1600f, 1100f, 3000f, 2000f)
                val off = b.zip(want).map { (a, w) -> Math.abs(a - w) }
                print("JOIN info f4 stroke bounds=${b.joinToString(",")} expected~${want.joinToString(",")} off=${off.joinToString(",") { "%.1f".format(it) }}")
                check(off.all { it <= 40f }) { "the stroke's canvas bounds ${b} are not near $want" }
                control("view 0 0 1")
            }
            step("f5 Tablet Stream: pad off, and pad on again with a Mac note open creates no second note") {
                val m = mark()
                s.client.wishes.pad(false)
                awaitLog(m, "link: pad on=false")
                s.client.wishes.pad(true)
                awaitLog(m, "link: pad on=true")
                val r = report()
                check(r.notes.values.count { it.second } == 1) { "the Mac now has ${r.notes.values.count { it.second }} Mac-created notes" }
                s.client.wishes.pad(false)
            }

            step("g1 connection dropped mid-file-transfer: no partial note, the transfer completes after reconnect") {
                // Make note 2 large: six long, smooth strokes of 8,000 samples each (a hand-written page of dense ink).
                repeat(6) { k ->
                    val pts = List(8_000) { i ->
                        val u = i / 7_999f
                        Triple(300f + 4200f * u, 400f + 300f * k + 120f * sin(u * 60f * PI.toFloat()), 0.5f + 0.3f * sin(u * 9f))
                    }
                    lib.addStroke(note2, newId(), channels(pts), brush())
                }
                val now = lib.list()
                val newSeq = now.first { it.id == note2 }.seq
                val size = File(work, "probe-size.syncr").also { f -> lib.exportCopy(note2, f) }.let { val n = it.length(); it.delete(); n }
                print("JOIN info g1 note2 export=$size bytes seq $seq2 -> $newSeq")
                check(size > 400_000) { "the big note is only $size bytes, too small to cut mid-transfer" }
                val m = mark()
                s.wanted.clear(); s.delivered.clear()
                s.cutOnWant = 150_000
                val connections = macSince(0).count { it.contains("link: connected phone=") }
                s.client.notesChanged(now)
                val aborted = awaitLog(m, """link: transfer-aborted id=$note2 received=(\d+) of=(\d+) partial-file-removed=""")
                print("JOIN info g1 $aborted")
                check(aborted.endsWith("partial-file-removed=true")) { "the Mac kept the partial file: $aborted" }
                val staging = File(o.macLibrary, ".incoming-link")
                // Between the abort and the next connection nothing may be installed (what follows is the retry, after reconnect).
                val afterAbort = macSince(m).dropWhile { !it.contains("transfer-aborted id=$note2") }.drop(1)
                check(afterAbort.takeWhile { !it.contains("link: connected phone=") }.none { it.contains("note-installed id=$note2") }) { "the note was installed from a cut transfer" }
                // The phone reconnects by itself (1 s backoff) and offers the note again.
                awaitLog(m, """link: note-installed id=$note2 seq=$newSeq$""")
                check(macSince(0).count { it.contains("link: connected phone=") } > connections) { "no second connection was made" }
                s.awaitPhase(Phase.CONNECTED)
                check(poll { s.delivered.any { it.first == note2 && it.second == newSeq } }) { "the phone never saw have for $note2@$newSeq" }
                val r = macNote(note2)
                check(r.seq == newSeq && r.strokes == lib.strokeCount(note2)) { "after the retry the Mac has seq ${r.seq}, ${r.strokes} strokes; phone ${lib.strokeCount(note2)}" }
                check(staging.listFiles().orEmpty().isEmpty()) { "staging not empty after completion" }
            }

            step("g2 connection dropped mid-mirrored-stroke: no ghost ink, the link recovers and mirrors again") {
                control("open $note1")
                awaitReport("note1 shown") { it.shown == note1 && !it.loading }
                s.client.wishes.viewing(note1)
                val m = mark()
                val mirror = CanvasMirror(s.feed, s.ids)
                mirror.begin(note1, sheet1, brush(), 1f, 0f, 0f, false, false) ?: throw Fail("no mirrored stroke")
                val points = List(240) { curve(it) }
                val socket = s.transport.current!!
                play(240) { i, t, last ->
                    val p = points[i]; mirror.sample(p.first, p.second, p.third, 0f, 0f, t)
                    if (last) mirror.flush()
                    if (i == 99) { check(poll(5_000) { report().wet == 1 }) { "the half stroke never showed on the Mac (phone log: ${s.logs.takeLast(14)})" }; socket.cutNow() }
                }
                mirror.end()
                awaitLog(m, "link: disconnected phone=")
                awaitReport("ghost ink stayed on the Mac after the drop") { it.wet == 0 }
                awaitLog(m, "link: connected phone=")
                s.awaitPhase(Phase.CONNECTED)
                val after = awaitReport("the Mac shows ink after the reconnect") { it.connected == 1 && it.shown == note1 && !it.loading }
                // A window: the stroke's remaining frames went to a connection that never saw its Begin; none may be drawn.
                Thread.sleep(1_000)
                val r = report()
                check(r.wet == 0 && r.strokes == after.strokes) { "after the reconnect the Mac shows wet=${r.wet} strokes=${r.strokes} (before: ${after.strokes})" }
                // Recovery: a new mirrored stroke is drawn live again.
                val id = mirror.begin(note1, sheet1, brush(colour = InkColour.INK), 1f, 0f, 0f, false, false) ?: throw Fail("no stroke after reconnect")
                play(60) { i, t, last -> val p = curve(i); mirror.sample(p.first, p.second + 400, p.third, 0f, 0f, t); if (last) mirror.flush() }
                mirror.end()
                awaitReport("a mirrored stroke ($id) did not draw after the reconnect") { it.wet == 1 }
                s.client.wishes.viewing(null)
            }

            step("g3 connection dropped mid-Stream-stroke: nothing partial is saved, the pad works after reconnect") {
                // Ended previews of the mirrored strokes above wait up to 10 s for a copy that never comes; start from a clean layer.
                awaitReport("an earlier preview never expired") { it.wet == 0 }
                s.client.wishes.pad(true)
                check(poll { s.target.usable }) { "no target" }
                val target = s.target
                val base = awaitReport("the Mac note") { it.shown == target.noteId && !it.loading }
                val m = mark()
                val socket = s.transport.current!!
                val pen = StreamPen(s.feed, s.ids, { s.target }, { brush(colour = InkColour.INK) })
                var started = false
                play(160) { k, t, last ->
                    val x = 700f + 20f * k; val y = 2700f
                    if (!started) started = pen.down(x, y, 0.5f, 0f, 0f, t, false, false) else pen.move(x, y, 0.5f, 0f, 0f, t)
                    if (last) pen.flush()
                    if (k == 79) { check(poll(5_000) { report().wet == 1 }) { "the half pad stroke never showed (phone log: ${s.logs.takeLast(14)})" }; socket.cutNow() }
                }
                // The pen lifts after the link is already gone; the stroke must not be half-saved.
                pen.up()
                awaitLog(m, "link: disconnected phone=")
                awaitReport("ghost ink stayed on the Mac after the drop") { it.wet == 0 }
                awaitLog(m, "link: connected phone=")
                s.awaitPhase(Phase.CONNECTED)
                check(poll { s.target.usable && s.target.noteId == target.noteId }) { "no target after reconnect (${s.target})" }
                awaitReport("the Mac shows ink after the reconnect") { it.connected == 1 && it.wet == 0 }
                Thread.sleep(1_000) // a window: whatever the phone resends after the reconnect has had time to arrive
                val r = report()
                print("JOIN info g3 strokes before=${base.strokes} after=${r.strokes} wet=${r.wet} saved-lines=${macSince(m).count { it.contains("stroke-saved") }}")
                check(r.wet == 0) { "ghost ink: $r" }
                check(r.strokes == base.strokes) { "the Mac saved ${r.strokes - base.strokes} stroke(s) of a stroke whose connection died" }
                // Recovery: a whole stroke works on the new connection.
                val m2 = mark()
                val pen2 = StreamPen(s.feed, s.ids, { s.target }, { brush(colour = InkColour.INK) })
                var up = false
                play(60) { k, t, last ->
                    if (!up) up = pen2.down(900f + 20f * k, 2800f, 0.5f, 0f, 0f, t, false, false) else pen2.move(900f + 20f * k, 2800f, 0.5f, 0f, 0f, t)
                    if (last && up) pen2.flush()
                }
                check(up) { "the pad cannot start a stroke after the reconnect: ${pen2.problem()}" }
                pen2.up()
                awaitLog(m2, "link: stroke-saved note=${target.noteId} stroke=")
                s.client.wishes.pad(false)
            }

            step("h1 Mac forgets the phone: the phone learns, and reconnecting asks for a code again") {
                val m = mark()
                control("forget-phones")
                check(poll { s.store.pairing() == null }) { "the phone kept its token after the Mac forgot it" }
                check(poll { s.status.phase == Phase.IDLE }) { "the phone is in ${s.status.phase} (${s.status.message})" }
                check(Probe.FileStore(storeFile, phoneId).pairing() == null) { "the phone's store file still holds a pairing" }
                s.client.connect(endpoint)
                s.awaitPhase(Phase.NEEDS_CODE)
                val c = Regex("""pairing-code (\d{4})""").find(awaitLog(m, "link: pairing-code "))!!.groupValues[1]
                s.client.submitCode(c)
                s.awaitPhase(Phase.CONNECTED)
                check(s.store.pairing() != null) { "no new pairing stored" }
            }
            step("h2 phone forgets the Mac: reconnecting asks for a code again") {
                val m = mark()
                s.client.forget()
                check(s.store.pairing() == null) { "the pairing survived forget" }
                s.client.connect(endpoint)
                s.awaitPhase(Phase.NEEDS_CODE)
                val c = Regex("""pairing-code (\d{4})""").find(awaitLog(m, "link: pairing-code "))!!.groupValues[1]
                s.client.submitCode(c)
                s.awaitPhase(Phase.CONNECTED)
                awaitLog(m, "link: paired phone=")
            }


            // ---------------------------------------------------------------- link v1: two-way sync (sync-v1.md)
            s.stop()
            var cur = Session(newStore(), 1)
            var macNoteId = ""
            fun connectV1() {
                cur = Session(newStore(), 1)
                cur.start(); cur.client.connect(endpoint)
                cur.awaitPhase(Phase.CONNECTED)
            }
            step("j0 a v1 phone connects: the Mac sends its notes list, the Mac-made note installs on the phone, every digest agrees") {
                macNoteId = report().notes.entries.first { it.value.second }.key
                cur.start(); cur.client.connect(endpoint)
                cur.awaitPhase(Phase.CONNECTED)
                check(poll { lib.hasNote(macNoteId) }) { "the Mac-made note $macNoteId never reached the phone" }
                for (id in listOf(note1, note2, macNoteId)) awaitEqual(id)
                print("JOIN info j0 phone holds ${lib.list().size} notes; Mac-made note ${macNoteId} has ${lib.liveStrokes(macNoteId).size} strokes")
            }
            step("j1 a phone note is adopted, then typed into on the Mac: the phone receives the text operation") {
                control("sync-text $note1 hello")
                check(poll { lib.snapshot(note1).textBlocks.any { !it.tombstone && it.text.contains("hello") } }) { "the typed text never reached the phone" }
                awaitEqual(note1)
            }
            step("j2 a Mac note with text, ink and a margin note appears on the phone with all of it") {
                control("sync-text $macNoteId note")
                check(poll { lib.snapshot(macNoteId).textBlocks.any { !it.tombstone } }) { "the Mac's text block never reached the phone" }
                control("sync-margin $macNoteId")
                check(poll { lib.snapshot(macNoteId).companionItems.any { it.body is dev.syncr.core.CompanionBody.MarginNote } }) { "the margin note never reached the phone" }
                val strokes = lib.liveStrokes(macNoteId).size
                check(strokes >= 3) { "the phone holds $strokes of the Mac note's strokes" }
                awaitEqual(macNoteId)
            }
            step("j3 both sides change different strokes while disconnected; after reconnect the digests are equal and both moves are in") {
                cur.stop()
                val strokes = lib.liveStrokes(note1)
                check(strokes.size >= 2) { "note1 has ${strokes.size} strokes" }
                val first = strokes.first().id; val last = strokes.last().id
                val m = mark()
                lib.moveStroke(note1, first, 11.0)
                control("sync-move $note1 last 22")
                awaitLog(m, "ack sync-move $note1")
                val conflictsBefore = report().int("conflicts")
                connectV1()
                awaitEqual(note1)
                val snap = lib.snapshot(note1)
                check(snap.strokes.first { it.id == first }.transform.tx == 11.0) { "the phone's own move was lost" }
                check(snap.strokes.first { it.id == last }.transform.tx == 22.0) { "the Mac's move did not reach the phone" }
                check(report().int("conflicts") == conflictsBefore) { "a conflict was recorded for changes that do not overlap" }
            }
            step("j4 the same stroke is moved on both sides: the Mac keeps its move, a conflict file appears, the phone rebases with a backup") {
                cur.stop()
                val first = lib.liveStrokes(note1).first().id
                val phoneOp = lib.moveStroke(note1, first, 7.0)
                val m = mark()
                control("sync-move $note1 first 100")
                awaitLog(m, "ack sync-move $note1")
                connectV1()
                awaitLog(m, """link: sync-conflict note=$note1 rejected=1""")
                val file = File(o.macLibrary, ".mac/sync-conflicts/$note1/$phoneOp.json")
                check(poll { file.isFile }) { "no conflict file at $file" }
                val text = file.readText()
                check(text.contains("stale base") && text.contains("\"canonical_hex\"") && text.contains("\"payload_json\"") && text.contains("\"author_id\"")) { "the conflict file lacks fields: ${text.take(200)}" }
                check(poll { lib.rebaseBackups(lib.root, note1).isNotEmpty() }) { "the phone wrote no backup, so it did not rebase" }
                awaitEqual(note1)
                check(lib.snapshot(note1).strokes.first { it.id == first }.transform.tx == 100.0) { "the Mac's version did not win on the phone" }
                check(macHas(m, "sync-conflict")) { "the Mac did not log the conflict" }
                print("JOIN info j4 conflict file ${file.name} (${text.length} bytes), phone backups ${lib.rebaseBackups(lib.root, note1).map { it.name }}")
            }
            step("j5a a connection cut while the Mac sends a big note changes nothing on the phone; the transfer completes after reconnect") {
                val before = lib.digest(note2)
                val tmp = cur.outDir
                cur.transport.current!!.armReadIn(150_000)
                val m = mark()
                control("sync-bulk $note2 6")
                // The cut is seen on the Mac (the phone may already be reconnected by the time this thread looks at its own status).
                awaitLog(m, "link: disconnected phone=")
                // The phone is either untouched or holds the whole transfer (the Mac now announces at once, so the phone may already
                // have reconnected and completed it by now): never a part of it.
                val now = lib.digest(note2)
                check(now == before || now.operationCount == before.operationCount + 6u) { "the phone's note holds part of a cut transfer: before ${before.operationCount} operations, now ${now.operationCount}" }
                // A staging file may be the transfer already restarted after the reconnect (the Mac announces at once now); a leftover of
                // the cut one would never go.
                check(poll(15_000, 20) { tmp.listFiles().orEmpty().none { it.name.startsWith("in-") } }) { "a partial file stayed on the phone: ${tmp.list()?.toList()}" }
                cur.awaitPhase(Phase.CONNECTED)
                awaitEqual(note2)
                check(lib.digest(note2) != before) { "the big note never arrived" }
                check(tmp.listFiles().orEmpty().none { it.name.startsWith("in-") }) { "a staging file stayed after the transfer" }
            }
            step("j5b a connection cut while the phone sends a big note changes nothing on the Mac; the transfer completes after reconnect") {
                repeat(6) { k ->
                    val pts = List(8_000) { i ->
                        val u = i / 7_999f
                        Triple(300f + 4200f * u, 400f + 300f * k + 120f * sin(u * 60f * PI.toFloat()), 0.5f + 0.3f * sin(u * 9f))
                    }
                    lib.addStroke(note1, newId(), channels(pts), brush())
                }
                val m = mark()
                val before = macDigests()[note1]!!
                cur.cutOnWant = 150_000
                cur.client.notesChanged(lib.list())
                val aborted = awaitLog(m, """link: transfer-aborted id=$note1 received=(\d+) of=(\d+) partial-file-removed=true""")
                print("JOIN info j5b $aborted")
                check(macDigests()[note1] == before || macDigests()[note1]!!.second >= before.second) { "the Mac's note went backwards" }
                cur.awaitPhase(Phase.CONNECTED)
                awaitEqual(note1)
                check(File(o.macLibrary, ".incoming-link").listFiles().orEmpty().isEmpty()) { "Mac staging not empty" }
            }
            step("j6 200 randomised connect and cut cycles: every operation is applied once, nothing is lost, both sides converge") {
                cur.stop()
                awaitEqual(note1)
                val base = lib.digest(note1).operationCount.toLong()
                val rnd = java.util.Random(20261116)
                var phoneAdds = 0; var macAdds = 0
                val started = System.nanoTime()
                repeat(200) { n ->
                    val c = Session(newStore(), 1)
                    c.start(); c.client.connect(endpoint)
                    check(poll(15_000, 5) { c.status.phase == Phase.CONNECTED }) { "cycle $n: no connection (${c.status})" }
                    val roll = rnd.nextInt(4)
                    if (roll == 0 || roll == 3) { lib.addStroke(note1, newId(), channels(List(20) { curve(it, 20) }), brush()); phoneAdds++; c.client.notesChanged(lib.list()) }
                    if (roll == 1 || roll == 3) { control("sync-stroke $note1 ${rnd.nextInt(3000)}"); macAdds++ }
                    Thread.sleep(rnd.nextInt(150).toLong())
                    if (rnd.nextBoolean()) c.transport.current?.cutNow()
                    c.stop()
                }
                print("JOIN info j6 200 cycles in ${(System.nanoTime() - started) / 1_000_000_000}s: phone added $phoneAdds strokes, Mac $macAdds")
                connectV1()
                cur.client.notesChanged(lib.list())
                val expect = base + phoneAdds + macAdds
                var last = ""
                check(poll(90_000, every = 250) {
                    val mac = macDigests()[note1]; val phone = lib.digest(note1)
                    last = "phone ${phone.digest.take(12)}:${phone.operationCount} mac ${mac?.first}:${mac?.second} expected $expect ops"
                    mac != null && mac.first == phone.digest.take(12) && mac.second == expect && phone.operationCount.toLong() == expect
                }) { "no convergence: $last" }
                val ids = lib.snapshot(note1).strokes.map { it.id }
                check(ids.size == ids.toSet().size) { "a stroke appears twice on the phone" }
                print("JOIN info j6 converged: $last")
            }
            step("j7 a note in the phone's Recently deleted is neither wanted from nor pushed to the phone") {
                cur.stop()
                lib.deleteNote(note2)
                val m = mark()
                connectV1()
                control("sync-stroke $note2 300")
                awaitLog(m, "ack sync-stroke $note2")
                // A window: nothing is meant to follow, so give an announcement and a transfer time to show up.
                Thread.sleep(2_000)
                check(!lib.hasNote(note2)) { "the deleted note came back to the phone" }
                check(!macHas(m, "link: announce ids=.*$note2")) { "the Mac announced a note the phone deleted" }
                check(cur.logs.none { it.contains("copy-") && it.contains(note2) }) { "the phone took a copy of its deleted note" }
            }

            step("t typed text reaches the other device fast: keystroke to visible, both ways, during a burst and after the last key") {
                current = cur
                val baseline = System.getenv("SYNCR_JOIN_TEXT_BASELINE") == "1"
                val mode = if (baseline) "baseline" else "throttled"
                // A text note by default; SYNCR_JOIN_TEXT_NOTE=heavy types into the note the earlier steps loaded with ~200 strokes.
                val typing = if (System.getenv("SYNCR_JOIN_TEXT_NOTE") == "heavy") note1 else macNoteId
                macNote(typing)
                // A person types into the front window; an app behind others gets its timers coalesced by the system.
                run { val m = mark(); control("front"); awaitLog(m, "ack front", 10_000) }
                // The first letters make the document block on the Mac and let it reach the phone, so both sides hold the same text.
                control("insert \"seed \"")
                check(poll { lib.documentTextOf(typing).contains("seed") }) { "the Mac's first words never reached the phone" }
                run { val m = mark(); control("typing-latency 30"); print("JOIN info t Mac editor: " + awaitLog(m, "^link: typing-latency", 30_000).removePrefix("link: ")) }
                Thread.sleep(1_500)
                val commit = if (baseline) TextCommit { _, _, _ -> 600 } else TextCommit { now, since, last -> dev.syncr.prototype.ui.TypingThrottle.delayMs(now, since, last) }
                val macDuring = ArrayList<Long>(); val macLast = ArrayList<Long>(); val macFirst = ArrayList<Long>()
                val phoneDuring = ArrayList<Long>(); val phoneLast = ArrayList<Long>(); val phoneFirst = ArrayList<Long>()
                repeat(8) {
                    val a = macToPhone(typing, 15, 100)
                    macDuring += a; macLast += a.last(); macFirst += a.first()
                    Thread.sleep(1_500)
                    val b = phoneToMac(typing, 15, 100, commit)
                    phoneDuring += b; phoneLast += b.last(); phoneFirst += b.first()
                    Thread.sleep(1_500)
                }
                print("JOIN info t mode=$mode Mac to phone, every keystroke: ${summary(macDuring)}")
                print("JOIN info t mode=$mode Mac to phone, first key of a burst: ${summary(macFirst)}")
                print("JOIN info t mode=$mode Mac to phone, last key of a burst: ${summary(macLast)}")
                print("JOIN info t mode=$mode phone to Mac, every keystroke: ${summary(phoneDuring)}")
                print("JOIN info t mode=$mode phone to Mac, first key of a burst: ${summary(phoneFirst)}")
                print("JOIN info t mode=$mode phone to Mac, last key of a burst: ${summary(phoneLast)}")
                metric("text.mac-to-phone.every", macDuring); metric("text.mac-to-phone.last", macLast)
                metric("text.phone-to-mac.every", phoneDuring); metric("text.phone-to-mac.last", phoneLast)
                awaitEqual(typing)
                // Latency-v1 T.6, both ways (remaining-v1 L.4). Phone to Mac's first hop is this test's stand-in for the phone's editor:
                // the real throttle and core calls, committed on the throttle's schedule (see phoneToMac); the app's own key-to-commit
                // is measured on the emulator (TextTrace). SYNCR_JOIN_TEXT_ENFORCE=0 only reports.
                if (System.getenv("SYNCR_JOIN_TEXT_ENFORCE") != "0") {
                    check(pct(macDuring, 0.95) <= 300) { "Mac to phone, during typing: p95 ${pct(macDuring, 0.95)} ms is over 300" }
                    check(pct(macLast, 0.95) <= 250) { "Mac to phone, after the last key: p95 ${pct(macLast, 0.95)} ms is over 250" }
                    check(pct(phoneDuring, 0.95) <= 300) { "phone to Mac, during typing: p95 ${pct(phoneDuring, 0.95)} ms is over 300" }
                    check(pct(phoneLast, 0.95) <= 250) { "phone to Mac, after the last key: p95 ${pct(phoneLast, 0.95)} ms is over 250" }
                }
            }


            step("L pad ink in Stream mode: pen event to socket write on the phone, phone frame to Mac presented, idle and while a large note syncs") {
                // Mac drawable presented times need the window on screen and in front.
                macNote(macNoteId)
                run { val m = mark(); control("front"); awaitLog(m, "ack front", 10_000) }
                cur.client.wishes.pad(true)
                check(poll { cur.target.usable && cur.target.noteId == macNoteId }) { "no writable pad target on $macNoteId (${cur.target})" }
                fun num(s: String, k: String) = Regex("$k=([\\d.]+)").find(s)?.groupValues?.get(1)
                fun strokes(label: String): Pair<Double, Double> {
                    run { val m = mark(); control("latency-reset"); awaitLog(m, "ack latency-reset", 10_000) }
                    cur.client.latencyLog.penToWrite.clear(); cur.client.latencyLog.eventToPump.clear()
                    PenTrace.clear()
                    repeat(5) { n ->
                        val pen = StreamPen(cur.feed, cur.ids, { cur.target }, { brush(BrushFamily.PEN, InkColour.INK) })
                        var started = false
                        play(240) { k, t, last ->
                            val u = k / 239f
                            val x = 600f + 3600f * u; val y = 600f + 300f * n + 200f * sin(u * 3 * PI).toFloat()
                            if (!started) started = pen.down(x, y, 0.5f, 0f, 0f, t, false, false, timeNs = playNs) else pen.move(x, y, 0.5f, 0f, 0f, t, playNs)
                            if (last && started) { if (PenTrace.enabled) PenTrace.flushNs = System.nanoTime(); pen.flush() }
                        }
                        check(started) { "the pad could not start a stroke: ${pen.problem()}" }
                        pen.up()
                        Thread.sleep(400)
                    }
                    Thread.sleep(600) // presented handlers trail the last frame
                    val phone = cur.client.latencyLog.penToWrite.summary()
                    val pumped = cur.client.latencyLog.eventToPump.summary()
                    val mac = run { val m = mark(); control("latency-report"); awaitLog(m, "^link: latency-report ", 10_000) }
                    print("JOIN info L $label phone pen-event-to-pump $pumped pen-event-to-socket-write $phone | mac ${mac.substringAfter("latency-report ")}")
                    if (PenTrace.enabled) print("JOIN info L $label phone pen stages ${PenTrace.summary()}")
                    print("JOIN metric pad.$label.pen-to-write p50=${num(phone, "p50")} p95=${num(phone, "p95")} max=${num(phone, "max")} ms n=${num(phone, "n")}")
                    print("JOIN metric pad.$label.event-to-pump p50=${num(pumped, "p50")} p95=${num(pumped, "p95")} max=${num(pumped, "max")} ms n=${num(pumped, "n")}")
                    print("JOIN metric pad.$label.pump-to-presented p50=${num(mac, "p50")} p95=${num(mac, "p95")} max=${num(mac, "max")} ms n=${num(mac, "n")}")
                    // The Mac's own stages from its receive time (no clock offset in them): the part of the figure above that is the Mac's.
                    val stages = mac.substringAfter("from-receive (p50/p95 ms) ", "").substringBefore(" | clock-offset")
                    for (st in Regex("""([a-z]+(?:-[a-z]+)*) ([\d.]+)/([\d.]+)""").findAll(stages)) {
                        if (st.groupValues[1].contains("handler")) continue
                        print("JOIN metric pad.$label.receive-to-${st.groupValues[1]} p50=${st.groupValues[2]} p95=${st.groupValues[3]} max=null ms n=null")
                    }
                    print("JOIN fallback pad.$label ${num(mac, "handler-time-frames") ?: 0}")
                    check((num(mac, "n")?.toDoubleOrNull() ?: 0.0) > 0) { "the Mac presented no phone frame with a known clock offset: $mac" }
                    return (num(phone, "p95")?.toDoubleOrNull() ?: 0.0) to (num(mac, "p95")?.toDoubleOrNull() ?: 0.0)
                }
                val idle = strokes("idle")
                // A large note goes from the Mac to the phone while the pad writes: 200 long strokes (several MB) on note1 (j7 leaves note2 in the phone's Recently deleted).
                val m = mark()
                control("sync-bulk $note1 200")
                awaitLog(m, "link: ack sync-bulk $note1", 120_000)
                awaitLog(m, "link: out-file id=$note1 ", 30_000)
                val big = num(macSince(m).last { it.contains("out-file id=$note1 ") }, "size")
                strokes("bulk")
                print("JOIN info L bulk: the Mac's copy of $note1 is $big bytes; it had ${if (macHas(m, "have-in id=$note1")) "already" else "not yet"} been confirmed when the strokes ended")
                cur.client.wishes.pad(false)
                awaitEqual(note1, 120_000)
            }

            // ---- native pad v1 N.0: three facts before anything is built (tasks/contracts/native-pad-v1.md). Measurement only.
            // N1: with the pad in front of a Mac note, do Mac edits keep reaching the phone's copy (SYNCR_JOIN_N1_SECONDS, default 240)?
            // N2: how late is the copy, with the pen idle and with the pen writing? N3: how far apart are the two layouts?
            namedStep("N1 native pad: with the pad in front, edits made on the Mac keep reaching the phone's copy for the whole run") {
                current = cur
                val seconds = System.getenv("SYNCR_JOIN_N1_SECONDS")?.toIntOrNull() ?: 240
                print("JOIN info N0 N1 host: ${hostState()}; $seconds s")
                macNote(macNoteId)
                run { val m = mark(); control("front"); awaitLog(m, "ack front", 10_000) }
                control("insert \"seed \"")
                check(poll { lib.documentTextOf(macNoteId).contains("seed") }) { "the Mac's first words never reached the phone" }
                padInFront(cur, macNoteId)
                val m0 = mark()
                val connections = cur.statuses.size
                val start = System.currentTimeMillis()
                var cycle = 0
                var slotOf = HashMap<Int, Pair<Int, Int>>()
                while (System.currentTimeMillis() - start < seconds * 1000L) {
                    val (x, row) = slot(cycle % 20)
                    // The cycle: a stroke from the pad; three letters typed on the Mac; a Mac stroke; the Mac erases the stroke of one cycle ago.
                    timedPadStroke(cur, macNoteId, "N1.pad-up-to-copy", 4000f + 40f * (cycle % 25))
                    timedMacTyping(macNoteId, "N1.mac-typed-to-copy", 3, 250)
                    if (cycle > 0) slotOf[cycle - 1]?.let { (px, prow) ->
                        awaitReport("the Mac does not hold the stroke it is to erase") { it.strokes >= lib.strokeCount(macNoteId) }
                        timedMacErase(macNoteId, "N1.mac-erase-to-copy", px, prow)
                    }
                    timedMacStroke(macNoteId, "N1.mac-stroke-to-copy", x, row); slotOf[cycle] = x to row
                    check(cur.target.usable && cur.target.noteId == macNoteId) { "the pad lost its target during cycle $cycle: ${cur.target}" }
                    check(cur.status.phase == Phase.CONNECTED) { "the phone left CONNECTED during cycle $cycle (${cur.status.phase}: ${cur.status.message})" }
                    Thread.sleep(2_000)
                    cycle++
                }
                val ran = (System.currentTimeMillis() - start) / 1000
                awaitEqual(macNoteId, 30_000)
                for (name in listOf("N1.pad-up-to-copy", "N1.pad-up-to-copy-push", "N1.mac-typed-to-copy", "N1.mac-stroke-to-copy", "N1.mac-stroke-to-copy-push", "N1.mac-erase-to-copy", "N1.mac-erase-to-copy-push")) n0Report(name)
                val reconnects = macSince(m0).count { it.contains("link: connected phone=") }
                print("JOIN info N0 N1: ran $ran s in $cycle cycles with the pad in front; digests equal at the end; Mac accepted $reconnects new connections; phone statuses ${cur.statuses.size - connections} new")
                check(reconnects == 0) { "the connection was remade $reconnects times during the run" }
                for (name in listOf("N1.pad-up-to-copy", "N1.mac-typed-to-copy", "N1.mac-stroke-to-copy", "N1.mac-erase-to-copy")) check(n0(name).lost == 0) { "$name: ${n0(name).lost} edits never reached the copy" }
                print("JOIN info N0 N1 host after: ${hostState()}")
            }

            namedStep("N2 native pad: how late is the phone's copy (pen-up on the pad, a Mac edit), with the pen idle and with the pen writing") {
                current = cur
                val tag = System.getenv("SYNCR_JOIN_N2_TAG") ?: "N2"
                print("JOIN info N0 $tag host: ${hostState()}")
                padInFront(cur, macNoteId)
                check(poll { lib.documentTextOf(macNoteId).contains("seed") || run { control("insert \"seed \""); false } }) { "no document text" }
                run { val m = mark(); control("front"); awaitLog(m, "ack front", 10_000) }
                // ---- the pen idle: nothing else is happening on the pad
                print("JOIN info N0 $tag idle begins")
                repeat(20) { k -> timedPadStroke(cur, macNoteId, "$tag.idle.pad-up-to-copy", 4000f + 40f * (k % 25)); Thread.sleep(1_500) }
                timedMacTyping(macNoteId, "$tag.idle.mac-typed-to-copy", 40, 800)
                addMacStrokes(macNoteId, "$tag.idle.mac-stroke-to-copy", 20, timed = true)
                for (k in 0 until 20) { val (x, row) = slot(k); timedMacErase(macNoteId, "$tag.idle.mac-erase-to-copy", x, row); Thread.sleep(1_200) }
                // ---- the pen writing: strokes of 0.5 s with 0.1 s between, on the pad, for the whole of the Mac edits
                print("JOIN info N0 $tag writing begins; host ${hostState()}")
                addMacStrokes(macNoteId, "$tag.setup", 20, timed = false)
                n0("$tag.setup").ms.clear()
                val ups = CopyOnWriteArrayList<Long>()
                // Pad strokes add live strokes and Mac erases turn live ones into erased ones: live plus erased only grows with the pad's strokes.
                val from = lib.strokeTrace.size; val base = lib.strokeCount(macNoteId) + deadCount(macNoteId)
                whileWriting(cur, ups) {
                    timedMacTyping(macNoteId, "$tag.writing.mac-typed-to-copy", 40, 800)
                    for (k in 0 until 20) { val (x, row) = slot(k); timedMacErase(macNoteId, "$tag.writing.mac-erase-to-copy", x, row); Thread.sleep(1_200) }
                }
                val n = ups.size
                check(poll(15_000) { lib.strokeCount(macNoteId) + deadCount(macNoteId) >= base + n }) { "the copy holds ${lib.strokeCount(macNoteId) + deadCount(macNoteId) - base} of the $n strokes the pad wrote" }
                val trace = lib.strokeTrace.drop(from)
                for ((k, up) in ups.toList().withIndex()) n0("$tag.writing.pad-up-to-copy").add(trace.firstOrNull { it.live + it.dead >= base + k + 1 }?.atMs?.minus(up) ?: -1L)
                for (name in n0Series.keys.filter { it.startsWith("$tag.") && !it.endsWith(".setup") }.toList()) n0Report(name)
                print("JOIN info N0 $tag host after: ${hostState()}; the writing phase wrote $n pad strokes")
                awaitEqual(macNoteId, 30_000)
            }

            namedStep("N3 native pad: the Mac's layout of fixture notes against the phone's typesetting with the Mac's metrics, in canvas units") {
                current = cur
                val out = n0Out()
                print("JOIN info N0 N3 host: ${hostState()}")
                val fixtures = NativePadLayout.makeFixtures(lib)
                val m = mark()
                cur.client.notesChanged(lib.list())
                for (f in fixtures) awaitLog(m, """link: note-installed id=${f.id} seq=""", 60_000)
                control("ai-drawings on")
                run { val d = mark(); control("front"); awaitLog(d, "ack front", 10_000) }
                val summary = ArrayList<String>()
                for (f in fixtures) {
                    macNote(f.id)
                    control("view 0 0 1")
                    val file = File(work, "layout-${f.name}.json")
                    fun settled(): NativePadLayout.Dump {
                        var last: NativePadLayout.Dump? = null
                        var stable = 0
                        check(poll(60_000, every = 500) {
                            file.delete(); val d0 = mark(); control("layout-dump ${file.absolutePath}"); awaitLog(d0, "ack layout-dump", 10_000)
                            val d = NativePadLayout.parse(file.readText())
                            val same = last?.let { l -> l.cards.size == d.cards.size && l.lines.size == d.lines.size && l.lines.zip(d.lines).all { (a, b) -> a.top == b.top } && l.cards.zip(d.cards).all { (a, b) -> a.x == b.x && a.y == b.y } } == true
                            stable = if (same) stable + 1 else 0
                            last = d
                            d.cards.size >= f.cards && d.lines.isNotEmpty() && stable >= 2
                        }) { "the Mac's layout of ${f.name} never settled with ${f.cards} cards: ${last?.cards?.size} cards" }
                        return last!!
                    }
                    // As the Mac first draws the note after opening it, then after it places its cards again from the text as it is.
                    val atOpen = settled()
                    file.copyTo(File(out, "mac-layout-${f.name}-at-open.json"), overwrite = true)
                    control("reflow")
                    Thread.sleep(500)
                    val d = settled()
                    file.copyTo(File(out, "mac-layout-${f.name}.json"), overwrite = true)
                    run {
                        val before = atOpen.cards.associateBy { it.id }
                        val moved = d.cards.mapNotNull { c -> before[c.id]?.let { Math.max(Math.abs(it.x - c.x), Math.abs(it.y - c.y)) } }
                        print("JOIN info N0 N3 ${f.name}: the Mac's cards between opening the note and a reflow: ${moved.size} compared, worst move ${"%.1f".format(moved.maxOrNull() ?: 0.0)} units, ${moved.count { it > 12 }} moved over 12")
                    }
                    val snapshot = lib.snapshot(f.id)
                    val metrics = NativePadLayout.metrics(d)
                    run {
                        val editorTops = d.lines.associate { it.start to it.top }
                        val diffs = d.marginLines.mapNotNull { l -> editorTops[l.first]?.let { it - l.third } }
                        print("JOIN info N0 N3 ${f.name}: the lines the Mac hands its margin layout: ${d.marginLines.size} (the editor shows ${d.lines.size}); against the editor's own lines, ${diffs.size} share a start, worst top difference ${"%.1f".format(diffs.maxOfOrNull { Math.abs(it) } ?: 0.0)}")
                    }
                    print("JOIN info N0 N3 ${f.name}: Mac text scale ${d.textScale}, line spacing ${"%.3f".format(d.lineSpacing)}, column ${d.columnLeft}..${d.columnRight} (text width ${d.textWidth}), ${d.lines.size} lines, cards ${d.cards.groupingBy { it.kind }.eachCount()}, free blocks ${d.free.size}")
                    val macHeights = d.cards.associate { it.id to it.h.toFloat() }
                    val rows = ArrayList<String>()
                    rows += "kind,variant,index,start,mac_top,phone_top,dy"
                    fun variant(label: String, shaper: dev.syncr.prototype.notes.Shaper, policy: dev.syncr.core.MarginPolicy, heights: Map<String, Float>?) {
                        val r = NativePadLayout.compare("${f.name}/$label", d, NativePadLayout.scene(snapshot, shaper, policy, heights), snapshot)
                        print("JOIN info N0 N3 ${r.summary}")
                        summary += "${f.name},$label,${r.maxLine},${r.maxCard},${r.brokenParagraphs}"
                        if (label in listOf("mac-breaks-mac-heights", "own-breaks-desktop", "own-breaks-phone-policy")) rows += r.rows
                        r.rows.filter { it.startsWith("#,") && it.contains("break differs") }.take(12).forEach { print("JOIN info N0 N3   ${it.removePrefix("#,")}") }
                        if (label == "mac-breaks-mac-heights" || label == "own-breaks-desktop") r.rows.filter { it.startsWith("#,") && !it.contains("break differs") }.forEach { print("JOIN info N0 N3   ${it.removePrefix("#,")}") }
                    }
                    // The vertical formula alone: the Mac's own breaks and the Mac's own card heights.
                    variant("mac-breaks-mac-heights", NativePadLayout.AdvanceShaper(metrics, 1f, forced = true), dev.syncr.core.MarginPolicy.DESKTOP, macHeights)
                    // What the pad would draw: the phone's breaks (by the Mac's advances), the phone's card heights, the Mac's lanes.
                    variant("own-breaks-desktop", NativePadLayout.AdvanceShaper(metrics, 1f), dev.syncr.core.MarginPolicy.DESKTOP, null)
                    // What the notes screen draws today: the right lane only.
                    variant("own-breaks-phone-policy", NativePadLayout.AdvanceShaper(metrics, 1f), dev.syncr.core.MarginPolicy.PHONE, null)
                    // A wider or narrower font than the Mac's: the phone's own font is not measurable on a host.
                    for (scale in listOf(0.94f, 0.97f, 1.03f, 1.06f)) variant("font-x$scale", NativePadLayout.AdvanceShaper(metrics, scale), dev.syncr.core.MarginPolicy.DESKTOP, null)
                    NativePadLayout.write(out, "layout-${f.name}.csv", rows)
                }
                NativePadLayout.write(out, "layout-summary.csv", listOf("fixture,variant,worst_line_dy,worst_card_d,mac_lines_without_phone_start") + summary)
                print("JOIN info N0 N3 files in $out")
            }

            namedStep("N4 native pad: where the pad places each text line, card and margin note against where the Mac has them, in canvas units") {
                current = cur
                val out = n0Out()
                print("JOIN info N0 N4 host: ${hostState()}")
                val fixtures = NativePadLayout.makeFixtures(lib)
                val m = mark()
                cur.client.notesChanged(lib.list())
                for (f in fixtures) awaitLog(m, """link: note-installed id=${f.id} seq=""", 60_000)
                control("ai-drawings on")
                run { val d = mark(); control("front"); awaitLog(d, "ack front", 10_000) }
                cur.client.wishes.pad(true)
                cur.client.wishes.padWish(PadWish(local = true, aspect = 2.0))
                val summary = ArrayList<String>()
                val rows = ArrayList<String>()
                rows += "kind,label,index,start,mac,phone,dy,dx"
                val file = File(work, "layout-n4.json")

                /** The Mac's layout dump once the layout message the phone holds says the same (lines, tops, cards), and that message. */
                fun settled(f: NativePadLayout.Fixture, blockId: String, why: String): Pair<NativePadLayout.Dump, dev.syncr.core.LinkMessage.Layout> {
                    var last: Pair<NativePadLayout.Dump, dev.syncr.core.LinkMessage.Layout>? = null
                    var detail = "no layout message yet"
                    check(poll(60_000, every = 400) {
                        file.delete(); val d0 = mark(); control("layout-dump ${file.absolutePath}"); awaitLog(d0, "ack layout-dump", 10_000)
                        val d = NativePadLayout.parse(file.readText())
                        val msg = cur.layouts.lastOrNull { it.second.note == f.id }?.second
                        if (msg == null) return@poll false
                        val block = msg.blocks.firstOrNull { it.id == blockId }
                        val macCards = d.cards.filter { it.id.isNotEmpty() && it.kind != "DrawingCard" }
                        val sameLines = block != null && block.starts.size == d.lines.size && block.starts.indices.all { block.starts[it].toInt() == d.lines[it].start && Math.abs(block.tops[it] - d.lines[it].top) < 0.06 }
                        val sameCards = macCards.all { c -> msg.cards.firstOrNull { it.id == c.id }?.let { Math.abs(it.x - c.x) < 0.06 && Math.abs(it.y - c.y) < 0.06 && Math.abs(it.w - c.w) < 0.06 && Math.abs(it.h - c.h) < 0.06 } == true }
                        detail = "lines ${block?.starts?.size}/${d.lines.size} same=$sameLines, cards ${msg.cards.size}/${macCards.size} same=$sameCards"
                        last = d to msg
                        sameLines && sameCards && macCards.size >= f.cards && d.lines.isNotEmpty()
                    }) { "the layout message never agreed with the Mac's own layout of ${f.name} $why ($detail)" }
                    return last!!
                }

                fun measure(f: NativePadLayout.Fixture, label: String, d: NativePadLayout.Dump, msg: dev.syncr.core.LinkMessage.Layout, dumpFile: String? = null) {
                    val snapshot = lib.snapshot(f.id)
                    val metrics = NativePadLayout.metrics(d)
                    val shaper = NativePadLayout.AdvanceShaper(metrics, 1f)
                    // What the pad drew before this build (the phone's own layout, the Mac's lanes: N.0's variant B), and what it draws now.
                    val own = NativePadLayout.compare("$label/own", d, NativePadLayout.scene(snapshot, shaper, dev.syncr.core.MarginPolicy.DESKTOP), snapshot)
                    val sceneWith = NativePadLayout.scene(snapshot, shaper, dev.syncr.core.MarginPolicy.PHONE, null, dev.syncr.prototype.notes.MacLayout(msg))
                    val placed = NativePadLayout.compare("$label/placed", d, sceneWith, snapshot)
                    val glyphs = NativePadLayout.glyphs("$label/placed", d, sceneWith)
                    val ownGlyphs = NativePadLayout.glyphs("$label/own", d, NativePadLayout.scene(snapshot, shaper, dev.syncr.core.MarginPolicy.DESKTOP))
                    val bytes = macSince(0).lastOrNull { it.contains("link: layout note=${f.id}") && it.contains("scale=${msg.scale}") }?.substringAfter("bytes=")?.trim()
                    print("JOIN info N0 N4 ${own.summary}")
                    print("JOIN info N0 N4 ${placed.summary}")
                    print("JOIN info N0 N4 $label message: ${msg.blocks.sumOf { it.starts.size }} lines in ${msg.blocks.size} blocks, ${msg.cards.size} cards, $bytes bytes on the wire, scale ${msg.scale}")
                    print("JOIN info N0 N4 $label glyphs placed: ${glyphs.matched} of ${glyphs.lines} Mac lines matched, ${glyphs.unmatched} with words and no text drawn, worst baseline ${"%.1f".format(glyphs.worstBaseline)}, worst x ${"%.1f".format(glyphs.worstX)} over ${glyphs.xChecked} lines")
                    print("JOIN info N0 N4 $label glyphs own:    ${ownGlyphs.matched} of ${ownGlyphs.lines} Mac lines matched, ${ownGlyphs.unmatched} with words and no text drawn, worst baseline ${"%.1f".format(ownGlyphs.worstBaseline)}, worst x ${"%.1f".format(ownGlyphs.worstX)}")
                    placed.rows.filter { it.startsWith("#,") }.forEach { print("JOIN info N0 N4   ${it.removePrefix("#,")}") }
                    rows += own.rows.filter { !it.startsWith("#,") } + placed.rows.filter { !it.startsWith("#,") } + glyphs.rows
                    summary += "$label,${own.maxLine},${own.maxCard},${placed.maxLine},${placed.maxCard},${placed.brokenParagraphs},${glyphs.worstBaseline},${glyphs.worstX},${glyphs.unmatched},${msg.blocks.sumOf { it.starts.size }},${msg.cards.size},$bytes"
                    if (dumpFile != null) file.copyTo(File(out, dumpFile), overwrite = true)
                    check(placed.maxLine <= 12.0 && placed.maxCard <= 12.0 && placed.brokenParagraphs == 0) { "$label: ${placed.summary}" }
                    check(glyphs.unmatched == 0 && glyphs.worstBaseline <= 12.0 && glyphs.worstX <= 12.0) { "$label: glyphs: ${glyphs.unmatched} unmatched, worst baseline ${glyphs.worstBaseline}, worst x ${glyphs.worstX}" }
                }

                for (f in fixtures) {
                    macNote(f.id)
                    control("view 0 0 1")
                    val docId = lib.snapshot(f.id).textBlocks.first { it.role == dev.syncr.core.TextRole.DOCUMENT && !it.tombstone }.id
                    // As the Mac first draws the note after opening it, then after it places its cards again from the text as it is: the pad hears both.
                    settled(f, docId, "at open")
                    control("reflow"); Thread.sleep(500)
                    val (d, msg) = settled(f, docId, "after a reflow")
                    measure(f, f.name, d, msg, "mac-layout-n4-${f.name}.json")
                    if (f.name == "one") {
                        // A non-default Mac text size: the message carries it, the glyphs follow it and the lines are where the Mac has them.
                        control("text-size 130")
                        check(poll(30_000, every = 300) { cur.layouts.lastOrNull { it.second.note == f.id }?.second?.scale == 1.3 }) { "no layout message at text size 130" }
                        val (d130, msg130) = settled(f, docId, "at text size 130")
                        measure(f, "${f.name}@130", d130, msg130, "mac-layout-n4-${f.name}-130.json")
                        control("text-size 100")
                        check(poll(30_000, every = 300) { cur.layouts.lastOrNull { it.second.note == f.id }?.second?.scale == 1.0 }) { "no layout message back at text size 100" }
                        settled(f, docId, "back at text size 100")
                    }
                }

                // How soon the message follows a Mac edit, and how many a burst of typing sends. One fixture note, the Mac typing into its document.
                val one = fixtures.first { it.name == "one" }
                val oneDoc = lib.snapshot(one.id).textBlocks.first { it.role == dev.syncr.core.TextRole.DOCUMENT && !it.tombstone }.id
                macNote(one.id)
                val follow = ArrayList<Long>()
                repeat(12) { k ->
                    val t0 = System.currentTimeMillis()
                    control("insert \"w$k \"")
                    val ok = poll(10_000, every = 5) {
                        val block = cur.layouts.lastOrNull { it.second.note == one.id }?.second?.blocks?.firstOrNull { it.id == oneDoc }
                        block != null && block.stamp == dev.syncr.core.layoutTextStamp(lib.documentTextOf(one.id))
                    }
                    follow += if (ok) System.currentTimeMillis() - t0 else -1L
                    Thread.sleep(700)
                }
                print("JOIN info N0 N4 a Mac edit to the layout message agreeing with the phone's copy of the text: ${summary(follow.filter { it >= 0 })} lost=${follow.count { it < 0 }}")
                check(follow.none { it < 0 }) { "a Mac edit never produced a layout message that agrees with the copy" }
                Thread.sleep(1_000)
                val sentBefore = macLines().count { it.contains("link: layout note=${one.id}") }; val gotBefore = cur.layouts.size
                val burst = mark()
                control("type-burst 60 50")
                awaitLog(burst, "ack type-burst", 20_000)
                Thread.sleep(1_000)
                val sent = macLines().count { it.contains("link: layout note=${one.id}") } - sentBefore
                print("JOIN info N0 N4 a 3 s burst of 60 typed letters, 50 ms apart: the Mac sent $sent layout messages, the phone received ${cur.layouts.size - gotBefore}")
                check(sent in 1..16) { "a 3 s typing burst sent $sent layout messages" }
                awaitEqual(one.id, 30_000)
                NativePadLayout.write(out, "layout-n4.csv", rows)
                NativePadLayout.write(out, "layout-n4-summary.csv", listOf("fixture,own_worst_line,own_worst_card,placed_worst_line,placed_worst_card,placed_missing,glyph_worst_baseline,glyph_worst_x,glyph_unmatched,lines,cards,bytes") + summary)
                print("JOIN info N0 N4 files in $out")
            }

            // ---- hitch-hunt-v1 H.6: the recorder tells the truth. A 60 ms stall at each of four places in turn, in a 3 s pad stroke whose
            // samples go one to a frame (so a frame's lateness measures the stall to within 4 ms), is one hitch with the right cause, a
            // stall within 10 ms of 60 and red marks over the samples it held; ten 10 s strokes with no stall have none.
            val tap = hitchTap
            fun hitchSetup() {
                macNote(macNoteId)
                run { val m = mark(); control("front"); awaitLog(m, "ack front", 10_000) }
                if (!cur.target.usable) cur.client.wishes.pad(true)
                check(poll { cur.target.usable && cur.target.noteId == macNoteId }) { "no writable pad target on $macNoteId (${cur.target})" }
                check(tap != null) { "the phone's hitch recorder is not installed (debug classes missing, or SYNCR_HITCH_OFF=1)" }
                run { val m = mark(); control("hitch-reset"); awaitLog(m, "ack hitch-reset", 10_000) }
            }
            fun hitchStroke(seconds: Int, row: Int, during: (Int) -> Unit = {}) {
                val pen = StreamPen(cur.feed, cur.ids, { cur.target }, { brush(BrushFamily.PEN, InkColour.INK) })
                var started = false
                val n = seconds * 240
                play(n, batch = 1) { k, t, last ->
                    during(k)
                    val u = k / (n - 1f)
                    val x = 400f + 4000f * u; val y = 500f + 160f * (row % 12) + 60f * sin(u * 9 * PI).toFloat()
                    if (!started) started = pen.down(x, y, 0.5f, 0f, 0f, t, false, false, timeNs = playNs) else pen.move(x, y, 0.5f, 0f, 0f, t, playNs)
                    if (last && started) pen.flush()
                }
                check(started) { "the pad could not start a stroke: ${pen.problem()}" }
                check(pen.up()) { "the stroke was cancelled" }
            }
            /** The Mac's `hitch-report` once it has analysed [strokes] strokes. */
            fun hitchReport(strokes: Int): String {
                var line = ""
                check(poll(15_000, every = 250) {
                    val m = mark(); control("hitch-report"); line = awaitLog(m, "^link: hitch-report ", 10_000)
                    Regex("strokes=(\\d+)").find(line)?.groupValues?.get(1)?.toInt() == strokes
                }) { "the Mac never analysed $strokes strokes: $line" }
                return line
            }
            class Found(val cause: String, val detail: String, val gap: Double, val stall: Double, val marks: IntRange, val penSpan: Double, val phonePause: Double)
            fun hitches(line: String) = Regex("""\[cause=(\S+) detail=(\S+) gap=([\d.]+) stall=([\d.-]+) marks=(\d+)-(\d+) pen-span=([\d.-]+) phone-pause=([\d.-]+)]""").findAll(line).map {
                val g = it.groupValues
                Found(g[1], g[2], g[3].toDouble(), g[4].toDouble(), g[5].toInt() until g[6].toInt(), g[7].toDouble(), g[8].toDouble())
            }.toList()
            fun switch(name: String, on: Boolean) { val m = mark(); control("hitch-switch $name ${if (on) "on" else "off"}"); awaitLog(m, "ack hitch-switch $name", 10_000) }
            val stalls = listOf(
                Triple("H1", "phone-write", Pair("phone", "long_write")),
                Triple("H2", "read", Pair("link", null)),
                Triple("H3", "ingest", Pair("mac-ingest", null)),
                Triple("H4", "main", Pair("mac-main", "injected_stall")),
            )
            for ((name, place, want) in stalls) {
                step("$name hitch recorder: a 60 ms stall at $place is one hitch named ${want.first}${want.second?.let { " ($it)" } ?: ""}, its stall within 10 ms, its samples marked red") {
                    hitchSetup()
                    // The datagrams carry the ink around a stalled stream read (H2b) and, with the stream's own writer thread, a stalled
                    // phone write (H1b): the stream alone shows the stall.
                    val streamOnly = place == "read" || place == "phone-write"
                    if (streamOnly) switch("datagrams-off", true)
                    if (place == "phone-write") tap!!.javaClass.getMethod("armWriteStall", Int::class.java, Int::class.java).invoke(tap, 60, 1500)
                    else run { val m = mark(); control("hitch-stall $place 60 1500"); awaitLog(m, "ack hitch-stall $place", 10_000) }
                    try { hitchStroke(3, 0) } finally { if (streamOnly) switch("datagrams-off", false) }
                    val line = hitchReport(1)
                    print("JOIN info $name ${line.substringAfter("hitch-report ")}")
                    val found = hitches(line)
                    check(line.contains("ring=phone")) { "the phone's ring never joined the Mac's record: $line" }
                    check(found.size == 1) { "${found.size} hitches, wanted exactly one: $line" }
                    val h = found[0]
                    check(h.cause == want.first) { "cause ${h.cause} (${h.detail}), wanted ${want.first}: $line" }
                    want.second?.let { check(h.detail == it) { "detail ${h.detail}, wanted $it: $line" } }
                    check(kotlin.math.abs(h.stall - 60) <= 10) { "stall ${h.stall} ms, wanted 60 +/- 10: $line" }
                    check(h.gap > 33.4) { "gap ${h.gap} ms is under the threshold: $line" }
                    check((Regex("marks=(\\d+)").find(line)?.groupValues?.get(1)?.toInt() ?: 0) >= 1) { "no red mark was made: $line" }
                    // The samples sent during the stall: the pen time the marked samples cover is the stall, give or take a frame or two.
                    check(h.penSpan in 40.0..95.0) { "the marked samples cover ${h.penSpan} ms of pen time, wanted about 60: $line" }
                }
            }
            /** The frames of the report's one stroke that each path brought first: stream, datagram, Bluetooth. */
            fun paths(line: String) = Regex("paths=(\\d+)/(\\d+)/(\\d+)").find(line)?.groupValues?.drop(1)?.map(String::toInt) ?: listOf(-1, -1, -1)
            step("H1b stream writer: with the datagram path on, a 60 ms stall in the phone's stream write is no hitch (the link thread goes on, the datagrams bring the ink)") {
                hitchSetup()
                tap!!.javaClass.getMethod("armWriteStall", Int::class.java, Int::class.java).invoke(tap, 60, 1500)
                hitchStroke(3, 0)
                val line = hitchReport(1)
                print("JOIN info H1b ${line.substringAfter("hitch-report ")}")
                // The stall's own causes are the phone and the link; a Mac display hitch on a loaded host is another matter (H6 notes the same).
                val stalled = hitches(line).filter { it.cause == "phone" || it.cause == "link" }
                check(stalled.isEmpty()) { "a phone or link hitch although the link thread no longer waits on the stream: $line" }
                check(paths(line)[1] > 600) { "the datagrams did not carry the stroke: $line" }
            }
            step("H1c stream writer: a phone note change of one chunk mid-stroke, with the phone's stream write stalled 60 ms, is no hitch (the link thread takes no chunk it cannot hand over, so the datagrams go on)") {
                hitchSetup()
                tap!!.javaClass.getMethod("armWriteStall", Int::class.java, Int::class.java).invoke(tap, 60, 1500)
                var changed = false
                // Frame 1500 is where the stall is armed: the phone's note changes a few frames before, so its one chunk is ready during it.
                hitchStroke(3, 1) { k -> if (k == 1490 && !changed) { changed = true; lib.addStroke(note1, newId(), channels(List(20) { curve(it, 20) }), brush()); cur.client.notesChanged(lib.list()) } }
                val line = hitchReport(1)
                print("JOIN info H1c ${line.substringAfter("hitch-report ")}")
                val stalled = hitches(line).filter { it.cause == "phone" || it.cause == "link" }
                check(stalled.isEmpty()) { "a phone or link hitch with a note chunk waiting on the stalled stream: $line" }
                check(paths(line)[1] > 600) { "the datagrams did not carry the stroke: $line" }
            }
            step("H2b hitch recorder: with the datagram path on, a 60 ms stall of the Mac's stream read is no hitch (the datagrams bring the ink)") {
                hitchSetup()
                run { val m = mark(); control("hitch-stall read 60 1500"); awaitLog(m, "ack hitch-stall read", 10_000) }
                hitchStroke(3, 0)
                val line = hitchReport(1)
                print("JOIN info H2b ${line.substringAfter("hitch-report ")}")
                check(hitches(line).isEmpty()) { "a hitch although the datagrams were on: $line" }
            }
            // ---- Bluetooth ink v1 B.4: the third path on loopback (the fake air above in place of the radio).
            /** Runs [body] with the fake air on, set up by [setup] before it turns on; waits for the phone to take the third path. */
            fun withAir(setup: () -> Unit = {}, body: () -> Unit) {
                check(air.port != null) { "the Mac has no fake-bluetooth port (SYNCR_MAC_FAKE_BLUETOOTH=1 on a development build)" }
                check(poll { cur.logs.any { it.startsWith("third path: looking") } }) { "the Mac never offered Bluetooth to this connection" }
                val seen = cur.logs.count { it.startsWith("third path on:") }
                air.offered = 0
                setup()
                air.on = true
                try {
                    check(poll { cur.logs.count { it.startsWith("third path on:") } > seen }) { "the phone never turned the third path on" }
                    body()
                } finally {
                    // Off first, and only once the phone has paused the path its settings go back: the stroke's last frames may still
                    // be queued when the body returns.
                    val paused = cur.logs.count { it.startsWith("third path paused") }
                    air.on = false
                    poll { cur.logs.count { it.startsWith("third path paused") } > paused }
                    air.reset()
                }
            }
            step("B1 Bluetooth carrier: with the datagrams off and the Mac's stream read stalled 60 ms, the Bluetooth payloads bring the ink: no hitch") {
                hitchSetup()
                switch("datagrams-off", true)
                try {
                    withAir {
                        run { val m = mark(); control("hitch-stall read 60 1500"); awaitLog(m, "ack hitch-stall read", 10_000) }
                        hitchStroke(3, 0)
                    }
                } finally { switch("datagrams-off", false) }
                val line = hitchReport(1)
                print("JOIN info B1 ${line.substringAfter("hitch-report ")}")
                check(hitches(line).isEmpty()) { "a hitch although Bluetooth was carrying the ink: $line" }
                check(paths(line)[2] > 0) { "Bluetooth brought no frame first: $line" }
                check(Regex("samples=720 ").containsMatchIn(line)) { "the stroke did not arrive whole: $line" }
            }
            step("B2 Bluetooth carrier: late (40 ms) and missing (every other) Bluetooth payloads change nothing: no hitch, every sample, no frame by Bluetooth") {
                hitchSetup()
                withAir({ air.delayMs = 40; air.dropEvery = 2 }) {
                    hitchStroke(3, 0)
                    Thread.sleep(200) // the late payloads land after the stroke
                }
                val line = hitchReport(1)
                print("JOIN info B2 ${line.substringAfter("hitch-report ")}")
                check(hitches(line).isEmpty()) { "late Bluetooth payloads made a hitch: $line" }
                check(Regex("samples=720 ").containsMatchIn(line)) { "the stroke did not arrive whole: $line" }
                check(paths(line)[2] == 0) { "a 40 ms late payload was first: $line" }
            }
            step("B3 Bluetooth carrier: payloads with another key are dropped unread (the datagrams off, so only the key keeps them out)") {
                hitchSetup()
                switch("datagrams-off", true)
                try { withAir({ air.wrongKey = true }) { hitchStroke(3, 0) } } finally { switch("datagrams-off", false) }
                print("JOIN info B3 payloads offered ${air.offered}")
                val line = hitchReport(1)
                print("JOIN info B3 ${line.substringAfter("hitch-report ")}")
                check(paths(line)[2] == 0 && paths(line)[1] == 0) { "a payload with the wrong key was taken: $line" }
                check(Regex("samples=720 ").containsMatchIn(line)) { "the stroke did not arrive whole: $line" }
            }
            step("K1 skip rule: with the datagrams off, every other Bluetooth payload lost and the Mac's stream read stalled 60 ms, the payloads that came are drawn past the holes: no hitch, every sample") {
                hitchSetup()
                switch("datagrams-off", true)
                try {
                    withAir({ air.dropEvery = 2 }) {
                        run { val m = mark(); control("hitch-stall read 60 1500"); awaitLog(m, "ack hitch-stall read", 10_000) }
                        hitchStroke(3, 0)
                    }
                } finally { switch("datagrams-off", false) }
                val line = hitchReport(1)
                print("JOIN info K1 ${line.substringAfter("hitch-report ")}")
                check(hitches(line).isEmpty()) { "a hitch although the frames past each hole were drawn: $line" }
                check(paths(line)[2] > 0) { "Bluetooth brought no frame first: $line" }
                check(Regex("samples=720 ").containsMatchIn(line)) { "the stroke did not arrive whole: $line" }
            }
            step("H6 hitch recorder: ten 10 s strokes with no stall have no hitch; the trial summary says so") {
                hitchSetup()
                run { val m = mark(); control("hitch-trial start join-no-stall"); awaitLog(m, "ack hitch-trial start", 10_000) }
                repeat(10) { k -> hitchStroke(10, k); Thread.sleep(300) }
                val line = hitchReport(10)
                val m = mark(); control("hitch-trial end")
                val trial = awaitLog(m, "^link: hitch-trial ", 20_000)
                print("JOIN info H6 ${trial.substringAfter("link: ")}")
                val found = hitches(line)
                // The phone here is a host JVM, which now and then stops whole for tens of ms (its pen player stops with it). Such a hitch is
                // true: it is allowed only as a Phone hitch that the phone's own record of its link thread stopping (as long, give or take
                // 10 ms) backs up. Any Mac or link hitch fails the step.
                val unexplained = found.filterNot { it.cause == "phone" && kotlin.math.abs(it.phonePause - it.stall) <= 10 }
                for (h in found) print("JOIN info H6 hitch cause=${h.cause}/${h.detail} gap=${h.gap} stall=${h.stall} phone-link-thread-pause=${h.phonePause}")
                check(unexplained.isEmpty()) { "${unexplained.size} hitches with no stall: ${unexplained.joinToString { "${it.cause}/${it.detail} gap=${it.gap} stall=${it.stall} phone-pause=${it.phonePause}" }}" }
                check(trial.contains("strokes=10 hitches=${found.size}")) { "the trial summary does not count ten strokes and ${found.size} hitches: $trial" }
                check(Regex("ring=phone").findAll(line).count() == 10) { "the phone's ring did not join every stroke: $line" }
            }

            step("P trackpad packets through the real Mac: 120 a second for 2 s, idle and while the Mac sends a large note; the Mac stamps each stage and builds every event without posting one") {
                // The Mac's debug sink: pointer mode for this phone with no consent sheet, every event built as in production and none posted.
                // Arm it first: a `pointermode on` that arrives before it would open the consent sheet.
                run { val m = mark(); control("pointer-arm"); check(awaitLog(m, "^link: (ack pointer-arm|pointer-arm refused)").contains("ack")) { "the Mac would not arm its pointer sink" } }
                cur.client.wishes.pointer(true)
                check(poll { cur.pointer.ready }) { "pointer mode never became ready: ${cur.pointer}" }
                fun stage(section: String, name: String, mac: String): String {
                    val part = Regex("$section \\(ms\\):(.*?)(\\||$)").find(mac)?.groupValues?.get(1) ?: ""
                    val m = Regex("$name p50=([\\d.-]+) p95=([\\d.-]+) max=([\\d.-]+) n=(\\d+)").find(part) ?: return "p50=null p95=null max=null ms n=null"
                    return "p50=${m.groupValues[1]} p95=${m.groupValues[2]} max=${m.groupValues[3]} ms n=${m.groupValues[4]}"
                }
                fun packets(label: String) {
                    run { val m = mark(); control("pointer-reset"); awaitLog(m, "ack pointer-reset", 10_000) }
                    val count = 240 // 120 a second for 2 s, as a finger on the pad sends them
                    val start = System.nanoTime()
                    for (k in 0 until count) {
                        val due = start + k * 1_000_000_000L / 120
                        while (System.nanoTime() < due) Thread.sleep(0, 200_000)
                        cur.client.pointerInput(PointerInput(dx = if (k % 8 < 4) 2.0 else -2.0, dy = if (k % 16 < 8) 1.0 else -1.0))
                    }
                    Thread.sleep(800)
                    val mac = run { val m = mark(); control("pointer-report"); awaitLog(m, "^link: pointer-report ", 10_000) }
                    print("JOIN info P $label phone sent $count packets | mac ${mac.substringAfter("pointer-report ")}")
                    print("JOIN metric pointer.$label.receive-to-decoded ${stage("from-read", "decoded", mac)}")
                    print("JOIN metric pointer.$label.receive-to-injector ${stage("from-read", "injector", mac)}")
                    print("JOIN metric pointer.$label.receive-to-built ${stage("from-read", "built", mac)}")
                    print("JOIN metric pointer.$label.send-to-built ${stage("from-send", "built", mac)}")
                    // On loopback the phone (a host JVM) and the Mac share one monotonic clock, so the true offset is 0: this line is what the
                    // ping offset's error cannot move. Both carry the phone's whole-ms stamp (up to 1 ms read early).
                    print("JOIN metric pointer.$label.send-to-built-offset0 ${stage("from-send-offset-0", "built", mac)}")
                    print("JOIN info P $label receive-to-... stages have no clock offset in them; send-to-built uses the ping offset (clock-offset in the line above) and the phone's whole-ms stamp")
                    check((Regex("packets=(\\d+)").find(mac)?.groupValues?.get(1)?.toIntOrNull() ?: 0) > 0) { "the Mac built no trackpad packet: $mac" }
                    check(cur.pointer.ready) { "the phone's pointer mode went off during the $label run (a packet waited over 200 ms): ${cur.pointer}; $mac" }
                }
                packets("idle")
                // A large note goes from the Mac to the phone while the packets go the other way (the same bulk as the pad's).
                val m = mark()
                control("sync-bulk $note1 200")
                awaitLog(m, "link: ack sync-bulk $note1", 120_000)
                awaitLog(m, "link: out-file id=$note1 ", 30_000)
                packets("bulk")
                cur.client.wishes.pointer(false)
                run { val d = mark(); control("pointer-disarm"); awaitLog(d, "ack pointer-disarm", 10_000) }
                awaitEqual(note1, 120_000)
            }

            // ---------------------------------------------------------------- the pad's Local mode (rework-v1 §V)
            step("p1 Local mode: the Mac answers padmode with a pen frame of the pad's shape inside its view") {
                macNote(macNoteId)
                control("view 0 0 1.5")
                cur.client.wishes.pad(true)
                cur.client.wishes.padWish(PadWish(local = true, aspect = 2.0))
                check(poll { cur.target.usable && cur.target.frame != null && cur.target.view?.x == 0.0 }) { "no pen frame in the target, or the view never settled: ${cur.target}" }
                val f = cur.target.frame!!; val v = cur.target.view!!
                print("JOIN info p1 frame=$f view=$v page=${cur.target.pageHeight}")
                check(Math.abs(f.w / f.h - 2.0) < 0.01) { "the frame is not the pad's shape: $f" }
                check(f.x >= maxOf(0.0, v.x) - 0.5 && f.right <= v.right + 0.5 && f.y >= v.y - 0.5 && f.bottom <= v.bottom + 0.5) { "the frame $f is outside the view $v" }
            }
            step("p2 Local mode: a frame request is answered, and a stroke in canvas units lands inside the frame at the mapped place") {
                val v = cur.target.view!!
                val want = CanvasRect(maxOf(0.0, v.x) + 300, v.y + 200, 1000.0, 500.0)
                cur.client.requestFrame(want)
                fun near(a: CanvasRect, b: CanvasRect) = Math.abs(a.x - b.x) < 1 && Math.abs(a.y - b.y) < 1 && Math.abs(a.w - b.w) < 1 && Math.abs(a.h - b.h) < 1
                check(poll { cur.target.frame?.let { near(it, want) } == true }) { "asked for $want, the Mac says ${cur.target.frame}" }
                val f = cur.target.frame!!
                val before = report().strokes
                val m = mark()
                val area = dev.syncr.prototype.tablet.PadRect(0.0, 0.0, 2000.0, 1000.0)
                val pen = StreamPen(cur.feed, cur.ids, { cur.target }, { brush(colour = InkColour.INK) })
                var started = false
                play(120) { k, t, last ->
                    val u = k / 119.0
                    val (x, y) = FrameMapping.toCanvas(area, f, 200 + 1600 * u, 200 + 600 * u)
                    if (!started) started = pen.down(x, y, 0.6f, 0f, 0f, t, false, false, dev.syncr.core.CoordinateSpace.CANVAS) else pen.move(x, y, 0.6f, 0f, 0f, t)
                    if (last && started) pen.flush()
                    // The Mac scrolls while the pen is down: the stroke keeps the frame it began with.
                    if (k == 60) control("view 0 40 1.5")
                }
                check(started) { "the pad could not start a stroke: ${pen.problem()}" }
                check(pen.up()) { "the stroke was cancelled by the Mac's scroll" }
                awaitLog(m, "link: stroke-saved note=${cur.target.noteId} stroke=")
                val r = awaitReport("the Local stroke never showed") { it.strokes == before + 1 && it.wet == 0 }
                val b = r.lastStroke()!!
                val wantBounds = listOf(f.x + 0.1 * f.w, f.y + 0.2 * f.h, f.x + 0.9 * f.w, f.y + 0.8 * f.h).map { it.toFloat() }
                val off = b.zip(wantBounds).map { (a, w) -> Math.abs(a - w) }
                print("JOIN info p2 stroke bounds=${b.joinToString(",")} expected~${wantBounds.joinToString(",")} off=${off.joinToString(",") { "%.1f".format(it) }}")
                check(off.all { it <= 40f }) { "the stroke's canvas bounds $b are not near $wantBounds" }
                control("view 0 0 1.5")
            }
            step("p4 a frame asked for below the view makes the Mac's view follow; the frame stays in sight") {
                val v = cur.target.view!!; val f = cur.target.frame!!
                cur.client.requestFrame(CanvasRect(f.x, v.bottom + 200, f.w, f.h))
                check(poll { cur.target.frame != f }) { "the Mac did not answer the request" }
                Thread.sleep(300)
                val t = cur.target; val nf = t.frame!!; val nv = t.view!!
                print("JOIN info p4 view ${v.y} -> ${nv.y}, frame ${f.y} -> ${nf.y}")
                check(nf.y >= nv.y - 0.5 && nf.bottom <= nv.bottom + 0.5 && nf.y > f.y) { "frame $nf is not inside the view $nv, or did not move down" }
            }
            step("p4b the pen frame at full view and at actual size: a stroke lands inside it at the mapped place (the moved frame is p2)") {
                macNote(macNoteId)
                control("view 0 0 1.5")
                check(poll { cur.target.view?.y == 0.0 && cur.target.frame != null }) { "the view did not settle: ${cur.target}" }
                fun landed(label: String) {
                    val f = cur.target.frame!!
                    val (b, want) = padStrokeIn(cur, f)
                    val off = b.zip(want).map { (a, w) -> Math.abs(a - w) }
                    print("JOIN info p4b $label frame=$f stroke bounds=${b.joinToString(",")} off=${off.joinToString(",") { "%.1f".format(it) }}")
                    check(off.all { it <= 40f }) { "$label: the stroke's bounds $b are not near $want inside $f" }
                }
                cur.client.requestFrame(CanvasRect(0.0, 0.0, 99_999.0, 49_999.0))
                val v = cur.target.view!!
                val most = minOf(v.right - maxOf(0.0, v.x), v.h * 2.0)
                check(poll { cur.target.frame?.let { it.w > most - 2 } == true }) { "asked for the whole view, the Mac says ${cur.target.frame} (view $v, largest $most)" }
                landed("full view")
                cur.client.requestFrame(CanvasRect(0.0, 0.0, 1.0, 1.0))
                check(poll { cur.target.frame?.let { Math.abs(it.w - FrameMapping.MIN_WIDTH) < 0.5 } == true }) { "asked for the smallest, the Mac says ${cur.target.frame}" }
                landed("actual size")
            }
            step("p4c the pen frame follows the Mac's scrolling") {
                control("view 0 100 1.5")
                check(poll { cur.target.view?.y == 100.0 }) { "view: ${cur.target.view}" }
                Thread.sleep(150)
                val f1 = cur.target.frame!!
                control("view 0 500 1.5")
                check(poll { cur.target.view?.y == 500.0 }) { "view: ${cur.target.view}" }
                check(poll { cur.target.frame?.let { Math.abs(it.y - (f1.y + 400)) < 2 && Math.abs(it.w - f1.w) < 0.5 } == true }) { "the frame did not follow a 400 unit scroll: $f1 -> ${cur.target.frame}" }
                control("view 0 0 1.5")
                check(poll { cur.target.view?.y == 0.0 }) { "view: ${cur.target.view}" }
            }
            step("p4e a canvas has no edge: the pen frame goes past 4800 and below the origin, and a stroke lands there") {
                val m = mark()
                control("newcanvas Pad canvas")
                val id = Regex("ack newcanvas (\\S+)").find(awaitLog(m, "ack newcanvas "))!!.groupValues[1]
                macNote(id)
                check(poll { cur.target.noteId == id && cur.target.usable && cur.target.frame != null }) { "no pen frame on the canvas: ${cur.target}" }
                check(cur.target.pageHeight == null) { "a canvas reported a page: ${cur.target.pageHeight}" }
                val want = CanvasRect(7000.0, 3000.0, 1000.0, 500.0)
                cur.client.requestFrame(want)
                fun near(a: CanvasRect, b: CanvasRect) = Math.abs(a.x - b.x) < 1 && Math.abs(a.y - b.y) < 1 && Math.abs(a.w - b.w) < 1 && Math.abs(a.h - b.h) < 1
                check(poll { cur.target.frame?.let { near(it, want) } == true }) { "asked for $want past the old page, the Mac says ${cur.target.frame} (view ${cur.target.view})" }
                val f = cur.target.frame!!; val v = cur.target.view!!
                check(f.x >= v.x - 0.5 && f.right <= v.right + 0.5 && f.y >= v.y - 0.5 && f.bottom <= v.bottom + 0.5) { "the frame $f is outside the view $v" }
                val (b, wantBounds) = padStrokeIn(cur, f)
                val off = b.zip(wantBounds).map { (a, w) -> Math.abs(a - w) }
                print("JOIN info p4e canvas frame=$f view=$v stroke bounds=${b.joinToString(",")} off=${off.joinToString(",") { "%.1f".format(it) }}")
                check(off.all { it <= 40f }) { "the stroke's bounds $b are not near $wantBounds" }
                // And the other way: to the left of and above the origin.
                val neg = CanvasRect(-3000.0, -2000.0, 800.0, 400.0)
                cur.client.requestFrame(neg)
                check(poll { cur.target.frame?.let { near(it, neg) } == true }) { "asked for $neg, the Mac says ${cur.target.frame}" }
                macNote(macNoteId)
                check(poll { cur.target.noteId == macNoteId && cur.target.frame != null && cur.target.pageHeight != null }) { "the page came back without its extent: ${cur.target}" }
            }
            step("p4f Read on the pad: the Mac scrolls and zooms, and nothing is written") {
                macNote(macNoteId)
                control("view 0 0 1.5")
                val before = report()
                val m = mark()
                cur.client.wishes.padWish(PadWish(local = false, aspect = 2.0, read = true))
                check(poll { cur.target.frame == null && cur.target.view?.y == 0.0 }) { "the frame stayed in Read: ${cur.target}" }
                val v0 = cur.target.view!!
                cur.client.requestScroll(0.0, 200.0, 1.0)
                check(poll { (cur.target.view?.y ?: 0.0) > v0.y + 50 }) { "the Mac's view did not scroll: $v0 -> ${cur.target.view}" }
                val v1 = cur.target.view!!
                cur.client.requestScroll(0.0, 0.0, 2.0)
                check(poll { cur.target.view?.let { it.w < v1.w * 0.6 } == true }) { "the Mac's view did not zoom: $v1 -> ${cur.target.view}" }
                val v2 = cur.target.view!!
                val after = report()
                print("JOIN info p4f view ${v0.y},${v0.w} -> ${v1.y} -> ${v2.w}; strokes ${before.strokes} -> ${after.strokes}, seq ${before.seq} -> ${after.seq}")
                check(after.strokes == before.strokes && after.seq == before.seq && !macHas(m, "stroke-saved")) { "Read wrote something: $before -> $after" }
                // Back to Edit: the place is kept and the pen frame returns.
                cur.client.wishes.padWish(PadWish(local = true, aspect = 2.0))
                check(poll { cur.target.frame != null }) { "no pen frame after switching back to Edit" }
                check(Math.abs(cur.target.view!!.y - v2.y) < 1 && Math.abs(cur.target.view!!.w - v2.w) < 1) { "the place was lost: $v2 -> ${cur.target.view}" }
                control("view 0 0 1.5")
            }
            // ---------------------------------------------------------------- the pad's tools (tablet-tools-v1 W.4)
            // The Mac side needs two debug-control commands (DebugControl.swift): `padtool` answers `link: pad-tool tool=<t> pen=<p> lassobox=<b>`,
            // `padtool-set <tool>` changes the Mac's tool the way its bar does (and so sends `tool`). Everything else is the pad's own messages.
            run {
                val toolSizes = mapOf(InkTool.FOUNTAIN to BrushSize.MEDIUM, InkTool.BALLPOINT to BrushSize.SMALL, InkTool.FINELINER to BrushSize.SMALL, InkTool.HIGHLIGHTER to BrushSize.LARGE)
                val toolInks = mapOf(InkTool.FOUNTAIN to "named:INK", InkTool.BALLPOINT to "named:BLUE", InkTool.FINELINER to "oklch:0.62,0.15,25.5", InkTool.HIGHLIGHTER to "named:ORANGE")
                fun wire(tool: PadTool, pen: PenLook = PenLook.FOUNTAIN, lassoBox: Boolean = false) = PadToolMessage(tool, pen, toolSizes, toolInks, lassoBox, 0)
                fun inkState(): String { val m = mark(); control("ink-state"); return awaitLog(m, "^link: ink-state ", 10_000).removePrefix("link: ") }
                fun macTool(): String { val m = mark(); control("padtool"); return awaitLog(m, "^link: pad-tool ", 10_000) }
                fun sendPath(kind: PadPathKind, pts: List<Pair<Double, Double>>, id: String, space: PadPathSpace = PadPathSpace.CANVAS) {
                    val t = cur.target
                    val rev = if (space == PadPathSpace.VIEW) t.rev else null
                    fun msg(phase: PadPathPhase, p: List<Pair<Double, Double>>) =
                        PadPath(kind, id, t.noteId!!, t.sheetId!!, space, rev, p.flatMap { listOf(it.first, it.second) }, phase)
                    cur.client.sendPath(msg(PadPathPhase.BEGIN, pts.take(1)))
                    pts.drop(1).dropLast(1).chunked(6).forEach { cur.client.sendPath(msg(PadPathPhase.MOVE, it)); Thread.sleep(20) }
                    cur.client.sendPath(msg(PadPathPhase.END, pts.takeLast(1)))
                }
                step("w1 tools: both sides carry them, and a tool chosen on the phone is the Mac's tool") {
                    cur.client.wishes.padWish(PadWish(local = true, aspect = 2.0))
                    check(poll { cur.toolsOn }) { "the connection does not carry tools" }
                    macNote(macNoteId)
                    check(poll { cur.target.usable && cur.target.frame != null }) { "no pen frame: ${cur.target}" }
                    cur.client.wishes.tool(wire(PadTool.PEN))
                    check(poll(10_000) { macTool().contains("tool=pen ") }) { "the Mac never took the phone's pen: ${macTool()}" }
                    cur.client.wishes.tool(wire(PadTool.ERASER, pen = PenLook.FINELINER, lassoBox = true))
                    check(poll(10_000) { macTool().let { it.contains("tool=eraser ") && it.contains("pen=fineliner") && it.contains("lassobox=true") } }) { "the Mac did not follow the phone's tool: ${macTool()}" }
                }
                step("w2 tools: a tool chosen on the Mac reaches the phone") {
                    control("padtool-set lasso")
                    check(poll(10_000) { cur.toolsReceived.lastOrNull()?.tool == PadTool.LASSO }) { "the phone never heard the Mac's lasso: ${cur.toolsReceived.map { it.tool }}" }
                    control("padtool-set highlighter")
                    check(poll(10_000) { cur.toolsReceived.lastOrNull()?.tool == PadTool.HIGHLIGHTER }) { "the phone never heard the Mac's highlighter: ${cur.toolsReceived.map { it.tool }}" }
                    check(cur.toolsReceived.last().inks.keys.containsAll(InkTool.entries)) { "the Mac's state is missing inks: ${cur.toolsReceived.last()}" }
                }
                var original = emptyList<Float>()
                fun box(state: String): List<Double>? = Regex("""box=(-?[\d.]+),(-?[\d.]+),(-?[\d.]+),(-?[\d.]+)""").find(state)?.groupValues?.drop(1)?.map { it.toDouble() }
                var before = 0
                var movedFrom = emptyList<Double>()
                var movedTo = emptyList<Double>()
                step("w3 erase: a path across a stroke takes it off the Mac's page") {
                    val f = cur.target.frame!!
                    val (b, _) = padStrokeIn(cur, f)
                    original = b
                    before = awaitReport("the pad stroke is not drawn") { it.pixels > 0 }.pixels
                    val y = ((b[1] + b[3]) / 2).toDouble()
                    val path = (0..20).map { k -> (b[0] - 40 + k * (b[2] - b[0] + 80) / 20.0) to y }
                    sendPath(PadPathKind.ERASE, path, "join-erase-1")
                    val after = awaitReport("the erased stroke is still drawn ($before ink pixels before)") { it.pixels < before }.pixels
                    print("JOIN info w3 ink pixels $before -> $after; ${inkState()}")
                    sendPath(PadPathKind.ERASE, path, "join-erase-2") // nothing left under it: harmless
                }
                step("w4 select, then move: a freeform lasso path around a stroke, then a path that begins inside the box, moves it") {
                    cur.client.wishes.tool(wire(PadTool.LASSO, lassoBox = false))
                    check(poll(10_000) { macTool().let { it.contains("tool=lasso ") && it.contains("lassobox=false") } }) { "the Mac did not take Freeform: ${macTool()}" }
                    val f = cur.target.frame!!
                    val (b, _) = padStrokeIn(cur, f)
                    val pad = 60.0
                    val ring = listOf(b[0] - pad to b[1] - pad, b[2] + pad to b[1] - pad, b[2] + pad to b[3] + pad, b[0] - pad to b[3] + pad, b[0] - pad to b[1] - pad + 1)
                        .map { (x, y) -> x.toDouble() to y.toDouble() }
                    sendPath(PadPathKind.SELECT, ring, "join-select-1")
                    var state = ""
                    check(poll(10_000, every = 200) { state = inkState(); state.contains("selection=1") }) { "the lasso selected nothing: $state" }
                    val at = box(state) ?: throw Fail("no selection box in: $state")
                    check(at[0] < b[0] + 1 && at[2] > b[2] - 1 && at[1] < b[1] + 1 && at[3] > b[3] - 1) { "the box $at does not hold the stroke ${b}" }
                    val cx = (at[0] + at[2]) / 2; val cy = (at[1] + at[3]) / 2
                    val dx = 300.0; val dy = 100.0
                    sendPath(PadPathKind.SELECT, (0..10).map { k -> (cx + dx * k / 10) to (cy + dy * k / 10) }, "join-select-2")
                    check(poll(20_000, every = 200) { state = inkState(); box(state)?.let { Math.abs(it[0] - (at[0] + dx)) < 3 && Math.abs(it[1] - (at[1] + dy)) < 3 } == true && state.contains("busy=false") }) {
                        "the selection did not move by ($dx, $dy) from $at: $state"
                    }
                    movedFrom = at; movedTo = box(state)!!
                    print("JOIN info w4 box $at -> $movedTo; stroke bounds ${report().lastStroke()}")
                }
                step("w5 history: the pad's undo puts the moved stroke back, redo moves it again") {
                    fun boxIs(want: List<Double>): Boolean { val state = inkState(); return state.contains("busy=false") && box(state)?.let { b -> b.indices.all { Math.abs(b[it] - want[it]) < 3 } } == true }
                    cur.client.sendHistory(false)
                    check(poll(20_000, every = 200) { boxIs(movedFrom) }) { "undo did not put the stroke back at $movedFrom: ${inkState()}" }
                    cur.client.sendHistory(true)
                    check(poll(20_000, every = 200) { boxIs(movedTo) }) { "redo did not move it again to $movedTo: ${inkState()}" }
                    cur.client.sendHistory(false)
                    check(poll(20_000, every = 200) { boxIs(movedFrom) }) { "a second undo did not put it back: ${inkState()}" }
                }
            }

            step("p5 whole view again: the frame goes; the second path was offered and the connection lost or doubled nothing") {
                cur.client.wishes.padWish(PadWish(local = false, aspect = 2.0))
                check(poll { cur.target.frame == null && cur.target.view != null }) { "the frame stayed after padmode local=false: ${cur.target}" }
                cur.client.wishes.pad(false)
                check(cur.logs.any { it.startsWith("second path on") }) { "the phone was never offered the datagram path; logs: ${cur.logs.filter { it.contains("path") }}" }
                val m = mark()
                cur.stop()
                val line = awaitLog(m, "link: second-path frames=")
                print("JOIN info p5 mac: $line; phone: ${cur.logs.lastOrNull { it.startsWith("second path closed") }}")
                control("view 0 0 1")
            }

            step("k rehearsal: the phone fixtures (two canvas notes, one pre-canvas v1 note) are adopted, edited on both sides and synced; every stroke is compared by count, ID and sample bytes") {
                cur.stop()
                val repo = File("../../core")
                val extra = listOf(File(repo, "fixtures/legacy-v1/note-v1.syncr")).filter { it.isFile }
                extra.forEach { it.copyTo(File(lib.root, it.name), overwrite = true) }
                val ids = lib.list().map { it.id }.filter { it != macNoteId }
                val before = ids.associateWith { lib.strokeBytes(it) }
                print("JOIN rehearsal notes=${ids.size} strokes-before=${before.values.sumOf { it.size }} per-note=${before.map { "${it.key.takeLast(6)}:${it.value.size}" }}")
                connectV1()
                // adopt every note, then edit on both sides while connected and while apart
                for (id in ids) check(poll { macDigests()[id] != null }) { "note $id was never adopted by the Mac" }
                for (id in ids) awaitEqual(id)
                cur.stop()
                for (id in ids) {
                    lib.addStroke(id, newId(), channels(List(30) { curve(it, 30) }), brush())
                    control("sync-stroke $id 2500")
                    if (lib.liveStrokes(id).size >= 2) lib.moveStroke(id, lib.liveStrokes(id).first().id, 5.0)
                }
                connectV1()
                cur.client.notesChanged(lib.list())
                for (id in ids) awaitEqual(id)
                // compare against the Mac's own file: a copy of it (the Mac holds the writer lock on the library)
                var total = 0
                for (id in ids) {
                    val dir = Files.createTempDirectory(work.toPath(), "macview").toFile()
                    // The Mac names a document it created or imported by its kind (file types); older ones stay `.syncr`.
                    val macFile = listOf("syncr", "snote", "scanvas").map { File(o.macLibrary, "$id.$it") }.first { it.isFile }
                    macFile.copyTo(File(dir, macFile.name))
                    val mac = Probe.Library(dir)
                    val macBytes = mac.strokeBytes(id); val phoneBytes = lib.strokeBytes(id)
                    mac.close()
                    check(macBytes.keys == phoneBytes.keys) { "note $id: stroke IDs differ (Mac ${macBytes.size}, phone ${phoneBytes.size})" }
                    for ((k, v) in phoneBytes) check(v.contentEquals(macBytes[k])) { "note $id stroke $k: sample bytes differ" }
                    for ((k, v) in before[id]!!) check(phoneBytes[k]?.contentEquals(v) == true && macBytes[k]?.contentEquals(v) == true) { "note $id: original stroke $k changed or lost" }
                    total += phoneBytes.size
                    print("JOIN rehearsal note=${id.takeLast(8)} strokes before=${before[id]!!.size} after=${phoneBytes.size} ids-equal=true bytes-equal=true originals-intact=true")
                }
                print("JOIN rehearsal ok: ${ids.size} notes, $total strokes compared, ${before.values.sumOf { it.size }} originals intact on both sides")
            }

            step("i latency lines print on both sides") {
                val m = mark()
                cur.stop()
                awaitLog(0, """link: latency \[[a-z ]+\] phone-pump-to-mac-presented p50=[\d.]+ p95=[\d.]+ max=[\d.]+ ms n=\d+ rtt-last=[\d.]+ ms rtt-best=[\d.]+ ms \(""")
                awaitLog(m, "link: disconnected phone=")
                val phone = sessions.flatMap { it.logs }.filter { it.startsWith("latency ") }
                check(phone.any { it.contains("round-trip") && it.contains("pen-event-to-socket-write") && it.contains("excludes:") }) { "no phone latency line; logs: ${sessions.flatMap { it.logs }.take(5)}" }
                print("JOIN info i phone: ${phone.last()}")
                print("JOIN info i mac: ${macLines().last { it.startsWith("link: latency") }}")
                val tokens = sessions.mapNotNull { it.store.pairing()?.token } + (runCatching { Probe.FileStore(storeFile, phoneId).pairing()?.token }.getOrNull()?.let { listOf(it) } ?: emptyList())
                check(tokens.none { t -> macLines().any { it.contains(t) } }) { "the Mac log contains a pairing token" }
            }
        } finally {
            sessions.forEach { try { it.stop() } catch (_: Exception) { } }
            try { lib.close() } catch (_: Exception) { }
            work.deleteRecursively()
        }
        print(if (failed == 0) "JOIN done ok" else "JOIN FAIL $failed step(s) failed")
        return failed == 0
    }
}
