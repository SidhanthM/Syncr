package dev.syncr.prototype.link

import dev.syncr.core.LinkMessage
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** Latency-v1 T.3 on the phone: a changed note goes to a Mac known to hold the rest as just its new operations, unasked. */
class PushTest {
    private val held = mapOf("AUTHOR1" to "01M7PEC69Z6M1T1WDDDTS8FRSZ")
    private val exported = mapOf("AUTHOR1" to "01M7PEC69Z6M1T1WDDDTS8FRT0")
    private val digest = NoteDigest("c".repeat(64), 4)
    /** What the note's operation set is after the phone typed once more: a change is told when its digest differs (deepen-link P.4). */
    private val typedDigest = NoteDigest("d".repeat(64), 5)

    private fun connected(): SessionHarness {
        val h = SessionHarness()
        h.source.notes += NoteMeta("a", 5, "A")
        h.source.deltas["a"] = ByteArray(756) { 2 }
        h.source.contents["a"] = ByteArray(100_000) { 1 }
        h.source.headsOf["a"] = exported
        h.source.digestsOf["a"] = digest
        h.session.start(); h.drain(); h.welcome(); h.loop.runPosted(); h.drain()
        return h
    }

    /** The Mac asks for the note with what it holds, takes the delta and says it now holds the phone's operation set. */
    private fun SessionHarness.teachHeads(equal: Boolean = true) {
        mac(LinkMessage.Want(listOf("a"), mapOf("a" to held))); loop.runPosted(); drain()
        mac(LinkMessage.Have("a", 5, if (equal) digest.digest else "f".repeat(64), 4)); loop.runPosted()
        // Then the phone types: its newest operation moves on from what the Mac now holds.
        source.headsOf["a"] = typed
    }
    private val typed = mapOf("AUTHOR1" to "01M7PEC69Z6M1T1WDDDTS8FRT1")

    @Test fun theFirstChangeIsAnnouncedBecauseTheMacsHeadsAreNotKnownYet() {
        val h = connected()
        h.source.digestsOf["a"] = typedDigest
        h.sync.update(listOf(NoteMeta("a", 6, "A")))
        h.loop.runPosted()
        assertEquals(LinkMessage.Notes(listOf(NoteMeta("a", 6, "A", typedDigest.digest, 5))), h.controls().single())
        assertTrue(h.source.exportedDeltas.isEmpty())
        h.cleanup()
    }

    @Test fun onceTheMacHoldsTheSameSetAChangeIsPushedAsADeltaWithNoWant() {
        val h = connected()
        h.teachHeads()
        h.sync.update(listOf(NoteMeta("a", 6, "A")))
        h.loop.runPosted()
        val sent = h.collect()
        assertEquals("a", sent.file!!.id)
        assertTrue(sent.file!!.delta)
        assertTrue("no announcement goes with it: ${sent.controls}", sent.controls.none { it is LinkMessage.Notes })
        // The delta is made from what the phone held when it exported last time, not from the older base the Mac gave.
        assertEquals("a" to exported, h.source.exportedDeltas.last())
        h.cleanup()
    }

    @Test fun aHaveTeachesTheHeadsWhateverItsDigestSaysBecauseTheMacAppliedTheWholeFile() {
        val h = connected()
        h.teachHeads(equal = false)
        h.sync.update(listOf(NoteMeta("a", 6, "A")))
        h.loop.runPosted()
        h.collect()
        assertEquals("a" to exported, h.source.exportedDeltas.last())
        h.cleanup()
    }

    @Test fun aChangeWhileAPushIsInFlightWaitsForItsHaveThenGoes() {
        val h = connected()
        h.teachHeads()
        h.sync.update(listOf(NoteMeta("a", 6, "A"))); h.loop.runPosted()
        val first = h.collect()
        assertTrue(first.file!!.delta)
        h.source.headsOf["a"] = mapOf("AUTHOR1" to "01M7PEC69Z6M1T1WDDDTS8FRT2")
        h.sync.update(listOf(NoteMeta("a", 7, "A"))); h.loop.runPosted()
        assertNull("one transfer at a time", h.collect().file)
        h.mac(LinkMessage.Have("a", 6, digest.digest, 5)); h.loop.runPosted()
        val second = h.collect()
        assertTrue(second.file!!.delta && second.file!!.xfer > first.file!!.xfer)
        h.cleanup()
    }

    @Test fun aPushSaysWhatThePhoneHeldWhenItMadeTheFile() {
        val h = connected()
        h.teachHeads()
        h.sync.update(listOf(NoteMeta("a", 6, "A"))); h.loop.runPosted()
        assertEquals(typed, h.collect().file!!.heads)
        h.cleanup()
    }

    @Test fun whatTheMacSentIsNotPushedBackOnceItApplied() {
        // remaining-v1 L.4: the phone merges the Mac's delta, its note changes, and it must not send the Mac its own operations.
        val h = connected()
        h.teachHeads()
        val mac = mapOf("AUTHOR1" to "01M7PEC69Z6M1T1WDDDTS8FRT0", "MACAUTHOR" to "01M7PEC69Z6M1T1WDDDTS8FRT9")
        val bytes = ByteArray(300) { 3 }
        val sha = sha256Hex(bytes)
        h.mac(testFile(9, "a", 6, 300, sha, 1, delta = true, heads = mac))
        h.session.onFileChunk(Wire.fileChunk(9, 0, bytes))
        h.mac(LinkMessage.FileEnd(9)); h.loop.runPosted()
        assertTrue(h.collect().controls.any { it is LinkMessage.Have && it.id == "a" })
        // The merge leaves the phone holding exactly what the Mac said it held: nothing to push, nothing to announce.
        h.source.headsOf["a"] = mac
        h.sync.update(listOf(NoteMeta("a", 6, "A"))); h.loop.runPosted()
        val sent = h.collect()
        assertNull("no echo", sent.file)
        assertTrue(sent.controls.none { it is LinkMessage.Notes })
        // A key typed afterwards goes as a delta from the Mac's heads.
        h.source.headsOf["a"] = mac + ("AUTHOR1" to "01M7PEC69Z6M1T1WDDDTS8FRTA")
        h.sync.update(listOf(NoteMeta("a", 7, "A"))); h.loop.runPosted()
        assertTrue(h.collect().file!!.delta)
        assertEquals("a" to mac, h.source.exportedDeltas.last())
        h.cleanup()
    }

    @Test fun aChangeWhoseIdIsOlderThanTheNewestIsStillPushed() {
        // An ask takes its ID when it is stored; ink written after it may carry one made earlier, so the newest ID does not move.
        val h = connected()
        h.teachHeads()
        h.source.headsOf["a"] = exported
        h.source.behind += "a"
        h.sync.update(listOf(NoteMeta("a", 6, "A"))); h.loop.runPosted()
        assertTrue(h.collect().file!!.delta)
        h.cleanup()
    }

    @Test fun aSmallPushGoesWhileThePenWritesButAWholeCopyWaits() {
        val h = connected()
        h.teachHeads()
        h.feed.enabled = true
        h.feed.begin("a", "s", "stroke", dev.syncr.core.Brush(dev.syncr.core.BrushFamily.PEN, dev.syncr.core.BrushSize.MEDIUM, dev.syncr.core.InkColour.INK), false, false, false)
        h.feed.sample(1f, 2f, .5f, 0f, 0f, 10); h.feed.flush()
        h.sync.update(listOf(NoteMeta("a", 6, "A"))); h.loop.runPosted()
        // Live frames first, then the delta, in the same pass.
        val sent = h.collect()
        assertTrue("the delta went while the pen was down", sent.file!!.delta && sent.bytes.size() == 756)
        h.cleanup()
    }
}
