package dev.syncr.prototype.link

import dev.syncr.core.LinkMessage
import dev.syncr.core.SyncMemory
import java.io.File
import java.io.OutputStream
import java.nio.file.Files
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** Remaining-v1 L.5: incoming chunks are written and hashed on the files thread; the link thread only checks their order. */
class SyncReceiverFilesTest {
    private val temp: File = Files.createTempDirectory("syncr-files-").toFile()
    private val clock = FakeClock()
    private val out = FakeOut()
    private val feed = PenFeed(clock)
    private val scheduler = SendScheduler(out, FeedPump(feed, out, clock))
    private val loop = FakeLoop()
    private val notes = NotesFixture()
    private val files = ArrayDeque<Runnable>()
    private var disk: BulkDisk = BulkDisk.REAL
    private val receiver = SyncReceiver(notes, scheduler, loop, clock, temp, disk = object : BulkDisk {
        override fun write(out: OutputStream, data: ByteArray) = disk.write(out, data)
    }, files = { files += it })

    @After fun tearDown() { temp.deleteRecursively() }

    private fun sent(): List<LinkMessage> = generateSequence { scheduler.next() }.mapNotNull { Messages.parse(it) }.toList()

    private fun offer(data: ByteArray, chunk: Int): List<ByteArray> {
        val sha = sha256Hex(data)
        val n = (data.size + chunk - 1) / chunk
        receiver.onFile(testOffer(5, "n1", 2, data.size.toLong(), sha, n.toLong(), false))
        return (0 until n).map { i -> Wire.fileChunk(5, i.toLong(), data.copyOfRange(i * chunk, minOf(data.size, (i + 1) * chunk))) }
    }

    @Test fun chunksWaitForTheFilesThreadAndTheNoteIsAppliedOnlyOnceAllAreWritten() {
        receiver.onWelcome(v1 = true)
        val data = ByteArray(5000) { (it % 7).toByte() }
        offer(data, 2000).forEach(receiver::onChunk)
        assertEquals(5000L, receiver.backlog.get()) // checked and queued, nothing written on the link thread
        receiver.onFileEnd(5)
        loop.runPosted()
        assertTrue(notes.copiesApplied.isEmpty())
        while (files.isNotEmpty()) files.removeFirst().run()
        assertEquals(0L, receiver.backlog.get())
        loop.runPosted()
        assertEquals(listOf("n1"), notes.copiesApplied)
        assertTrue(sent().any { it is LinkMessage.Have && it.id == "n1" })
    }

    @Test fun aDeltaRefusedWhileTheEditorStoresIsTriedAgainNotFetchedWhole() {
        // remaining-v1 L.4, found on the emulator: a refusal mid-typing used to ask for the whole note, which was refused too.
        var attempts = 0
        var busy = 0
        val source = object : NoteSource by notes {
            // The editor stages a store just as the first merge runs, and has stored it a moment later.
            override fun editing(id: String) = attempts == 1 && busy++ < 2
            override fun applyDelta(id: String, file: File): CopyOutcome =
                if (++attempts == 1) CopyOutcome.Refused("the note has unsaved changes") else CopyOutcome.Applied(3, NoteDigest("a".repeat(64), 3), "delta")
        }
        val r = SyncReceiver(source, scheduler, loop, clock, temp)
        r.onWelcome(v1 = true, delta = true)
        val data = ByteArray(300) { 1 }
        val sha = sha256Hex(data)
        r.onFile(testOffer(8, "n1", 2, 300, sha, 1, delta = true))
        r.onChunk(Wire.fileChunk(8, 0, data))
        r.onFileEnd(8)
        loop.runPosted()
        val out = sent()
        assertEquals(2, attempts)
        assertTrue("applied on the second try: $out", out.any { it is LinkMessage.Have && it.id == "n1" })
        assertTrue("nothing asked for the whole note: $out", out.none { it is LinkMessage.Want || it is LinkMessage.FileError })
    }

    @Test fun aWriteThatFailsRefusesTheFileAtItsEnd() {
        receiver.onWelcome(v1 = true)
        disk = object : BulkDisk { override fun write(out: OutputStream, data: ByteArray) = throw java.io.IOException("full") }
        offer(ByteArray(3000), 1000).forEach(receiver::onChunk)
        receiver.onFileEnd(5)
        while (files.isNotEmpty()) files.removeFirst().run()
        loop.runPosted()
        while (files.isNotEmpty()) files.removeFirst().run()
        assertTrue(notes.copiesApplied.isEmpty())
        assertTrue(sent().any { it is LinkMessage.FileError && it.reason == "write" })
        assertEquals(0, temp.listFiles()!!.size)
        assertTrue(!receiver.busy)
    }

    // ---- what refuses a file as it arrives (improve-v1 A3) ----

    /** Offers 3,000 bytes as three chunks of 1,000 under transfer 5. */
    private val data = ByteArray(3000) { (it % 11).toByte() }

    private fun offered(sha: String = sha256Hex(data), size: Long = 3000): List<ByteArray> {
        receiver.onWelcome(v1 = true)
        receiver.onFile(testOffer(5, "n1", 2, size, sha, 3, false))
        return (0 until 3).map { Wire.fileChunk(5, it.toLong(), data.copyOfRange(it * 1000, (it + 1) * 1000)) }
    }

    private fun drainDisk() {
        repeat(2) { while (files.isNotEmpty()) files.removeFirst().run(); loop.runPosted() }
    }

    /** Exactly one `file_error` for [reason], no note applied, nothing left staged, and the receiver is free. */
    private fun assertRefused(reason: String) {
        drainDisk()
        assertEquals(listOf(LinkMessage.FileError(5, "n1", reason)), sent().filterIsInstance<LinkMessage.FileError>())
        assertTrue(notes.copiesApplied.isEmpty())
        assertEquals(0, temp.listFiles()!!.size)
        assertTrue(!receiver.busy)
        assertEquals(0L, receiver.backlog.get())
    }

    @Test fun aChunkOutOfOrderRefusesTheFile() {
        val chunks = offered()
        receiver.onChunk(chunks[0]); receiver.onChunk(chunks[2]); receiver.onChunk(chunks[1]); receiver.onFileEnd(5)
        assertRefused("chunk")
    }

    @Test fun moreBytesThanTheOfferRefusesTheFile() {
        val chunks = offered(size = 2999)
        chunks.forEach(receiver::onChunk)
        assertRefused("chunk")
    }

    @Test fun aChunkPastTheOfferedCountRefusesTheFile() {
        val chunks = offered(size = 3001)
        chunks.forEach(receiver::onChunk)
        receiver.onChunk(Wire.fileChunk(5, 3, ByteArray(1)))
        assertRefused("chunk")
    }

    @Test fun anEndWithAChunkMissingRefusesTheFile() {
        offered().take(2).forEach(receiver::onChunk)
        receiver.onFileEnd(5)
        assertRefused("size")
    }

    @Test fun bytesThatDoNotHashToTheOfferRefuseTheFile() {
        offered(sha = "0".repeat(64)).forEach(receiver::onChunk)
        receiver.onFileEnd(5)
        assertRefused("hash")
    }

    @Test fun anOverLongChunkRefusesTheFile() {
        offered()
        val long = ByteArray(Wire.FILE_HEADER + Wire.FILE_CHUNK_DATA + 1)
        Wire.fileChunk(5, 0, ByteArray(1)).copyInto(long)
        receiver.onChunk(long)
        assertRefused("chunk")
    }

    @Test fun anotherTransfersChunkAndEndAreIgnored() {
        val chunks = offered()
        receiver.onChunk(Wire.fileChunk(4, 0, ByteArray(10))); receiver.onFileEnd(4)
        chunks.forEach(receiver::onChunk)
        receiver.onChunk(Wire.fileChunk(4, 1, ByteArray(10)))
        receiver.onFileEnd(5)
        drainDisk()
        assertEquals(listOf("n1"), notes.copiesApplied)
        assertTrue(sent().none { it is LinkMessage.FileError })
    }

    /** No sender writes an empty chunk, and the Mac's framing never took one: since the core judges chunks, neither side does. */
    @Test fun anEmptyChunkRefusesTheFile() {
        receiver.onWelcome(v1 = true)
        receiver.onFile(testOffer(5, "n1", 2, 3000, sha256Hex(data), 3, false))
        receiver.onChunk(Wire.fileChunk(5, 0, data.copyOfRange(0, 1000)))
        receiver.onChunk(Wire.fileChunk(5, 1, ByteArray(1)).copyOf(Wire.FILE_HEADER)) // the header alone: the writer makes none
        receiver.onChunk(Wire.fileChunk(5, 2, data.copyOfRange(1000, 3000)))
        receiver.onFileEnd(5)
        assertRefused("chunk")
    }

    /**
     * The core refuses by name a hash given before the end (N4). The adapter cannot get there on its own, so the plan is made to
     * disagree with it: with the hash still to come, the same transfer starts again behind the adapter's back. The error must be
     * caught here, since the link thread catches only IO and runtime errors.
     */
    @Test fun aHashGivenOutOfOrderIsCaughtAndRefusesTheFile() {
        val logs = ArrayList<String>()
        val engine = SyncEngine(notes, scheduler, loop, clock, temp, { logs += it }, { _, _ -> }, {}, BulkDisk.REAL, { files += it }, null, SyncMemory())
        val r = SyncReceiver(engine)
        r.onWelcome(v1 = true)
        val offer = testOffer(5, "n1", 2, 3000, sha256Hex(data), 3, false)
        r.onFile(offer)
        (0 until 3).forEach { r.onChunk(Wire.fileChunk(5, it.toLong(), data.copyOfRange(it * 1000, (it + 1) * 1000))) }
        r.onFileEnd(5)
        engine.plan.closed(); engine.plan.connected(1, false, false); engine.plan.peerFile(offer)
        drainDisk()
        assertEquals(listOf(LinkMessage.FileError(5, "n1", "order")), sent().filterIsInstance<LinkMessage.FileError>())
        assertTrue(logs.toString(), logs.any { it.startsWith("incoming-order id=n1 ") })
        assertTrue(notes.copiesApplied.isEmpty())
        assertEquals(0, temp.listFiles()!!.size)
        assertTrue(!r.busy)
    }
}
