package dev.syncr.prototype.link

import dev.syncr.core.LinkMessage
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** Delta sync on the phone (sync-delta.md): the sender's choice and the receiver's fallbacks. */
class DeltaSyncTest {
    private val hex64 = "ab".repeat(32)
    private val heads = mapOf("AUTHOR1" to "01M7PEC69Z6M1T1WDDDTS8FRSZ")

    private fun connected(delta: Boolean = true, vararg notes: NoteMeta): SessionHarness {
        val h = SessionHarness()
        h.source.notes += notes
        h.session.start(); h.drain(); h.welcomeV1(delta = delta); h.loop.runPosted(); h.drain()
        return h
    }

    // ---- the sender ----

    @Test fun aWantWithWhatTheMacHasIsAnsweredWithJustADelta() {
        val h = connected(true, NoteMeta("a", 5, "A"))
        h.source.contents["a"] = ByteArray(10_000_000) { 1 }
        h.source.deltas["a"] = ByteArray(756) { 2 }
        h.mac(LinkMessage.Want(listOf("a"), mapOf("a" to heads)))
        h.loop.runPosted()
        val sent = h.collect()
        assertEquals(listOf("a" to heads), h.source.exportedDeltas)
        assertTrue(sent.file!!.delta)
        assertEquals(756L, sent.file!!.size)
        assertEquals(sha256Hex(h.source.deltas["a"]!!), sent.file!!.sha256)
        assertArrayEquals(h.source.deltas["a"], sent.bytes.toByteArray())
        h.cleanup()
    }

    @Test fun noDeltaIsOfferedToAMacThatDidNotSayItUnderstandsOne() {
        val h = connected(false, NoteMeta("a", 5, "A"))
        h.source.contents["a"] = ByteArray(1000) { 1 }
        h.source.deltas["a"] = ByteArray(10)
        h.mac(LinkMessage.Want(listOf("a"), mapOf("a" to heads)))
        h.loop.runPosted()
        val sent = h.collect()
        assertTrue(h.source.exportedDeltas.isEmpty())
        assertFalse(sent.file!!.delta)
        assertEquals(1000L, sent.file!!.size)
        h.cleanup()
    }

    @Test fun whenTheCoreWillNotMakeADeltaTheWholeNoteGoes() {
        val h = connected(true, NoteMeta("a", 5, "A"))
        h.source.contents["a"] = ByteArray(1000) { 1 }
        h.mac(LinkMessage.Want(listOf("a"), mapOf("a" to heads))) // no delta available in the fixture: unanchored or too big
        h.loop.runPosted()
        val sent = h.collect()
        assertEquals(1, h.source.exportedDeltas.size)
        assertFalse(sent.file!!.delta)
        assertEquals(1000L, sent.file!!.size)
        h.cleanup()
    }

    @Test fun aRefusedDeltaIsRetriedAsAWholeNote() {
        val h = connected(true, NoteMeta("a", 5, "A"))
        h.source.contents["a"] = ByteArray(1000) { 1 }
        h.source.deltas["a"] = ByteArray(10)
        h.mac(LinkMessage.Want(listOf("a"), mapOf("a" to heads)))
        h.loop.runPosted()
        val first = h.collect().file!!
        assertTrue(first.delta)
        h.mac(LinkMessage.FileError(first.xfer, "a", "apply: no"))
        h.loop.runPosted()
        val again = h.collect().file!!
        assertFalse(again.delta) // the base was used up: the retry is a copy
        assertEquals(1000L, again.size)
        assertEquals(1, h.source.exportedDeltas.size)
        h.cleanup()
    }

    // ---- the receiver ----

    private fun SessionHarness.announced(id: String = "a", digest: String = hex64) {
        mac(LinkMessage.Notes(listOf(NoteMeta(id, 3, "A", digest, 3))))
        loop.runPosted(); loop.runPosted()
    }

    @Test fun aNoteThePhoneHoldsIsWantedWithWhatItHas() {
        val h = connected(true)
        h.source.headsOf["a"] = heads
        h.announced()
        assertEquals(LinkMessage.Want(listOf("a"), mapOf("a" to heads)), h.controls().single())
        h.cleanup()
    }

    @Test fun aNoteThePhoneLacksIsWantedWhole() {
        val h = connected(true)
        h.announced()
        assertEquals(LinkMessage.Want(listOf("a")), h.controls().single())
        h.cleanup()
    }

    @Test fun aMacWithoutDeltasIsAskedTheOldWay() {
        val h = connected(false)
        h.source.headsOf["a"] = heads
        h.announced()
        assertEquals(LinkMessage.Want(listOf("a")), h.controls().single())
        h.cleanup()
    }

    private fun SessionHarness.deliver(xfer: Long, id: String, bytes: ByteArray, delta: Boolean) {
        sync.receiver.onFile(testOffer(xfer, id, 3, bytes.size.toLong(), sha256Hex(bytes), 1, delta))
        sync.receiver.onChunk(Wire.fileChunk(xfer, 0, bytes))
        sync.receiver.onFileEnd(xfer)
        loop.runPosted()
    }

    @Test fun aDeltaThatAppliedWholeIsAnsweredWithHave() {
        val h = connected(true)
        h.source.headsOf["a"] = heads
        h.announced(); h.drain()
        h.deliver(1, "a", ByteArray(40) { 5 }, delta = true)
        assertEquals(listOf("a" to 40L), h.source.deltasApplied)
        assertTrue(h.source.copiesApplied.isEmpty())
        val have = h.controls().single() as LinkMessage.Have
        assertEquals("a", have.id)
        h.cleanup()
    }

    @Test fun aDeltaThatFellShortIsNotTrustedTheWholeNoteIsAskedFor() {
        val h = connected(true)
        h.source.headsOf["a"] = heads
        h.source.deltaOutcome = CopyOutcome.Applied(1, NoteDigest("0".repeat(64), 1), "delta-short", 0)
        h.announced(); h.drain()
        h.deliver(1, "a", ByteArray(40) { 5 }, delta = true)
        h.loop.runPosted()
        val sent = h.controls()
        // No Have. The sender's transfer slot is freed first (or its queue would wait behind it), then the note is asked for whole.
        assertEquals(listOf(LinkMessage.FileError(1, "a", SyncEngine.DELTA_SHORT), LinkMessage.Want(listOf("a"))), sent)
        // The whole note then arrives and is applied as a copy.
        h.deliver(2, "a", ByteArray(50) { 6 }, delta = false)
        assertEquals(listOf("a"), h.source.copiesApplied)
        assertTrue(h.controls().single() is LinkMessage.Have)
        h.cleanup()
    }

    @Test fun aDeltaThePhoneCouldNotApplyIsRefusedAndTheWholeNoteIsAskedFor() {
        val h = connected(true)
        h.source.headsOf["a"] = heads
        h.source.deltaOutcome = CopyOutcome.Refused("no such note")
        h.announced(); h.drain()
        h.deliver(1, "a", ByteArray(40) { 5 }, delta = true)
        h.loop.runPosted()
        val sent = h.controls()
        assertTrue(sent.any { it is LinkMessage.Want && it.base == null && it.ids == listOf("a") })
        h.cleanup()
    }

    @Test fun aWholeCopyStillGoesThroughApplyCopyWhateverTheCapability() {
        val h = connected(true)
        h.announced(); h.drain()
        h.deliver(1, "a", ByteArray(40) { 5 }, delta = false)
        assertEquals(listOf("a"), h.source.copiesApplied)
        assertTrue(h.source.deltasApplied.isEmpty())
        h.cleanup()
    }
}
