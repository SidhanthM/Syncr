package dev.syncr.prototype.link

import dev.syncr.core.LinkMessage
import dev.syncr.core.FileOffer
import java.io.BufferedOutputStream
import java.io.IOException
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.security.SecureRandom
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.locks.LockSupport
import org.junit.Assert.assertTrue

/**
 * A Mac for tests: listens on 127.0.0.1, pairs with a four-digit code, asks for every note it lacks, checks each file's size
 * and hash, and records everything else. It speaks the wire from `wifi-link-v0.md` using the same codec, and nothing of the
 * phone's session logic, so a mistake in one shows up as a disagreement with the other.
 */
class FakeMac(
    private val code: String = "4242",
    private val macName: String = "Fake Mac",
    private val macId: String = MAC_ID,
    /** The link version `welcome` says (1: the phone takes pointer input and files from the Mac). */
    private val version: Int = 0,
    /** Writes leave from a thread of their own, as the real Mac's sends are queued: a Mac sending a big file still reads. */
    private val queuedWrites: Boolean = false,
    /** `welcome` says `tools` (tablet-tools-v1), when the phone offered it. */
    private val tools: Boolean = false,
) : AutoCloseable {
    private val server = ServerSocket(0, 4, InetAddress.getByName("127.0.0.1"))
    val port = server.localPort
    val endpoint get() = Endpoint("127.0.0.1", port, macName, macId)

    /** Every control message the phone sent, in order. */
    val controls = LinkedBlockingQueue<LinkMessage>()
    val previews = LinkedBlockingQueue<ByteArray>()
    val strokeChunks = LinkedBlockingQueue<ByteArray>()
    val files = ConcurrentHashMap<String, ByteArray>()
    val haveSeq = ConcurrentHashMap<String, Long>()
    val tokens: MutableSet<String> = ConcurrentHashMap.newKeySet()
    val connections = AtomicInteger()
    val hellos = LinkedBlockingQueue<LinkMessage.Hello>()

    @Volatile var epoch = 0L
    @Volatile var corruptNextFile = false
    @Volatile var acceptPreviewFrame: (ByteArray) -> Unit = {}
    @Volatile var acceptStrokeChunk: (ByteArray) -> Unit = {}
    @Volatile var hook: (LinkMessage) -> Unit = {}
    /** The Mac goes quiet without closing: no pong answers a ping (a link that died without a FIN). */
    @Volatile var mute = false
    /** Answer `hello` as a link v1 Mac that confirms pad strokes by ID (K.4), when the phone asked to be told. */
    @Volatile var keepStrokes = false
    @Volatile private var conn: Socket? = null
    private var out: BufferedOutputStream? = null
    private val lock = Any()
    private var tries = 5
    private var transfer: Triple<FileOffer, java.io.ByteArrayOutputStream, IntArray>? = null

    init {
        Thread({ acceptLoop() }, "fake-mac-accept").apply { isDaemon = true; start() }
    }

    private fun acceptLoop() {
        while (!server.isClosed) {
            val s = try { server.accept() } catch (_: IOException) { return }
            conn?.let { try { it.close() } catch (_: IOException) { } }
            s.tcpNoDelay = true
            conn = s
            connections.incrementAndGet()
            Thread({ serve(s) }, "fake-mac-conn").apply { isDaemon = true; start() }
        }
    }

    fun send(c: LinkMessage) = rawWrite(Wire.frame(c.encode()))

    /** Writes raw bytes, bypassing framing, to test how the phone handles garbage. */
    fun rawWrite(bytes: ByteArray) {
        if (queuedWrites) { outbox.put(bytes); return }
        write(bytes)
    }

    private fun write(bytes: ByteArray) = synchronized(lock) {
        val o = out ?: return
        try { o.write(bytes); o.flush() } catch (_: IOException) { }
    }

    private val outbox = LinkedBlockingQueue<ByteArray>()
    init {
        if (queuedWrites) Thread({ while (true) write(outbox.take()) }, "fake-mac-writer").apply { isDaemon = true; start() }
    }

    fun drop() { conn?.let { try { it.close() } catch (_: IOException) { } } }

    private fun serve(s: Socket) {
        synchronized(lock) { out = BufferedOutputStream(s.getOutputStream()) }
        tries = 5
        transfer = null
        val input = s.getInputStream()
        try {
            while (true) {
                val m = Wire.read(input)
                when (Wire.kind(m)) {
                    Wire.KIND_PREVIEW -> { previews += m; acceptPreviewFrame(m) }
                    Wire.KIND_STROKE -> { strokeChunks += m; acceptStrokeChunk(m) }
                    Wire.KIND_FILE -> onChunk(Wire.parseFileChunk(m))
                    Wire.KIND_CONTROL -> Messages.parse(m)?.let { controls += it; onControl(it) }
                }
            }
        } catch (_: Exception) {
            try { s.close() } catch (_: IOException) { }
        }
    }

    private fun welcome() {
        epoch++
        val keep = keepStrokes && hellos.lastOrNull()?.keep == true
        send(LinkMessage.Welcome(if (keepStrokes) maxOf(version, 1) else version, macName, macId, epoch, keep = keep, tools = tools && hellos.lastOrNull()?.tools == true))
    }

    private fun onControl(c: LinkMessage) {
        when (c) {
            is LinkMessage.Hello -> {
                hellos += c
                if (c.token != null && c.token in tokens) welcome() else send(LinkMessage.PairRequest)
            }
            is LinkMessage.Code -> {
                if (c.code == code) {
                    val token = ByteArray(32).also { SecureRandom().nextBytes(it) }.joinToString("") { "%02x".format(it) }
                    tokens += token
                    send(LinkMessage.Paired(token))
                    welcome()
                } else {
                    tries--
                    send(LinkMessage.Denied(tries))
                    if (tries <= 0) drop()
                }
            }
            is LinkMessage.Ping -> if (!mute) send(LinkMessage.Pong(c.id, c.at, System.nanoTime() / 1_000_000))
            is LinkMessage.Notes -> {
                val want = c.notes.filter { (haveSeq[it.id] ?: -1) < it.seq }.map { it.id }
                if (want.isNotEmpty()) send(LinkMessage.Want(want))
            }
            is LinkMessage.File -> transfer = Triple(c.offer, java.io.ByteArrayOutputStream(), intArrayOf(0))
            is LinkMessage.FileEnd -> finishTransfer(c)
            else -> Unit
        }
        hook(c)
    }

    private fun onChunk(chunk: Wire.FileChunk) {
        val (file, bytes, next) = transfer ?: return
        if (chunk.transfer != file.xfer || chunk.index != next[0].toLong()) { transfer = null; return }
        next[0]++
        bytes.write(chunk.data)
    }

    private fun finishTransfer(end: LinkMessage.FileEnd) {
        val (file, bytes, next) = transfer ?: return
        transfer = null
        if (end.xfer != file.xfer) return
        val data = bytes.toByteArray()
        val sha = sha256Hex(data)
        val corrupt = corruptNextFile.also { corruptNextFile = false }
        if (corrupt || data.size.toLong() != file.size || next[0].toLong() != file.chunks || sha != file.sha256) {
            send(LinkMessage.FileError(file.xfer, file.id, "hash"))
        } else {
            files[file.id] = data
            haveSeq[file.id] = file.seq
            send(LinkMessage.Have(file.id, file.seq))
        }
    }

    /**
     * Connects [client], already started, to this Mac and pairs it with the code. [phase] is the newest phase the test's listener
     * saw; [whenAsked] runs once the phone asks for the code, before the right one is typed.
     */
    fun pair(client: LinkClient, phase: () -> Phase?, whenAsked: () -> Unit = {}) {
        client.connect(endpoint)
        assertTrue("asked for a code", await { phase() == Phase.NEEDS_CODE })
        whenAsked()
        client.submitCode(code)
        assertTrue("connected", await { phase() == Phase.CONNECTED })
    }

    /** Sends the phone a note of [size] bytes (`note-in`, transfer 77) in whole chunks on its own thread, at [rate] bytes a second when given. */
    fun sendNote(size: Int, rate: Long? = null): Thread {
        val data = ByteArray(size) { (it % 249).toByte() }
        val sha = sha256Hex(data)
        val chunks = (size + Wire.FILE_CHUNK_DATA - 1) / Wire.FILE_CHUNK_DATA
        return Thread {
            send(testFile(77, "note-in", 9, size.toLong(), sha, chunks.toLong(), false))
            val start = System.nanoTime(); var sent = 0L
            for (i in 0 until chunks) {
                val n = minOf(Wire.FILE_CHUNK_DATA, size - i * Wire.FILE_CHUNK_DATA)
                if (rate != null) {
                    val due = start + sent * 1_000_000_000L / rate
                    while (System.nanoTime() < due) LockSupport.parkNanos(due - System.nanoTime())
                }
                rawWrite(Wire.frame(Wire.fileChunk(77, i.toLong(), data.copyOfRange(i * Wire.FILE_CHUNK_DATA, i * Wire.FILE_CHUNK_DATA + n))))
                sent += n
            }
            send(LinkMessage.FileEnd(77))
        }.apply { isDaemon = true; start() }
    }

    /** Waits for [condition], polling; false on timeout. */
    fun await(timeoutMs: Long = 5_000, condition: () -> Boolean): Boolean {
        val until = System.nanoTime() + timeoutMs * 1_000_000
        while (System.nanoTime() < until) {
            if (condition()) return true
            Thread.sleep(5)
        }
        return condition()
    }

    override fun close() {
        try { server.close() } catch (_: IOException) { }
        drop()
    }
}
