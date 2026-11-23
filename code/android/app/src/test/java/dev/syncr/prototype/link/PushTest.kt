package dev.syncr.prototype.link

import dev.syncr.core.LinkMessage
import dev.syncr.core.FileOffer
import java.io.ByteArrayOutputStream
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** Latency-v1 T.3 on the phone: a changed note goes to a Mac that takes pushes as just its new operations, unasked. */
class PushTest {
    private val held = mapOf("AUTHOR1" to "01M7PEC69Z6M1T1WDDDTS8FRSZ")
    private val exported = mapOf("AUTHOR1" to "01M7PEC69Z6M1T1WDDDTS8FRT0")
    private val digest = NoteDigest("c".repeat(64), 4)
    /** What the note's operation set is after the phone typed once more: a change is told when its digest differs (deepen-link P.4). */
    private val typedDigest = NoteDigest("d".repeat(64), 5)

    private fun connected(push: Boolean = true): SessionHarness {
        val h = SessionHarness()
        h.source.notes += NoteMeta("a", 5, "A")
        h.source.deltas["a"] = ByteArray(756) { 2 }
        h.source.contents["a"] = ByteArray(100_000) { 1 }
        h.source.headsOf["a"] = exported
        h.source.digestsOf["a"] = digest
        h.session.adopt(null, false, "a")
        h.session.start(); h.drain(); h.welcomeV1(push = push); h.loop.runPosted(); h.drain()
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

    private class Sent { var file: FileOffer? = null; val bytes = ByteArrayOutputStream(); val controls = ArrayList<LinkMessage>() }
    private fun SessionHarness.collect(): Sent {
        val s = Sent()
        while (true) {
            val m = scheduler.next() ?: break
            when (Wire.kind(m)) {
                Wire.KIND_CONTROL -> Messages.parse(m)!!.also { c -> s.controls += c; if (c is LinkMessage.File) s.file = c.offer }
                Wire.KIND_FILE -> s.bytes.write(Wire.parseFileChunk(m).data)
            }
        }
        return s
    }

    @Test fun theMacIsToldAboutPushInHelloAndWelcomeOnlyWhenItIsUsed() {
        assertFalse(testHello("x", "p".repeat(32), null, 1, delta = true).json().containsKey("push"))
        assertFalse(LinkMessage.Welcome(1, "Mac", MAC_ID, 1, delta = true).json().containsKey("push"))
        for (c in listOf(testHello("x", "0123456789abcdef0123456789abcdef", null, 1, delta = true, push = true), LinkMessage.Welcome(1, "Mac", MAC_ID, 1, delta = true, push = true))) {
            assertEquals(c, Messages.parse(c.encode()))
        }
        assertTrue((Messages.parse(LinkMessage.Welcome(1, "Mac", MAC_ID, 1, true, true).encode()) as LinkMessage.Welcome).push)
    }

    @Test fun theFirstChangeIsAnnouncedBecauseTheMacsHeadsAreNotKnownYet() {
        val h = connected()
        h.source.digestsOf["a"] = typedDigest
        h.sync.update(listOf(NoteMeta("a", 6, "A")), "a")
        h.loop.runPosted()
        assertEquals(LinkMessage.Notes(listOf(NoteMeta("a", 6, "A", typedDigest.digest, 5))), h.controls().single())
        assertTrue(h.source.exportedDeltas.isEmpty())
        h.cleanup()
    }

    @Test fun onceTheMacHoldsTheSameSetAChangeIsPushedAsADeltaWithNoWant() {
        val h = connected()
        h.teachHeads()
        h.sync.update(listOf(NoteMeta("a", 6, "A")), "a")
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
        h.sync.update(listOf(NoteMeta("a", 6, "A")), "a")
        h.loop.runPosted()
        h.collect()
        assertEquals("a" to exported, h.source.exportedDeltas.last())
        h.cleanup()
    }

    @Test fun aMacThatDidNotSayPushIsOnlyAnnouncedTo() {
        val h = connected(push = false)
        h.teachHeads()
        h.source.digestsOf["a"] = typedDigest
        h.sync.update(listOf(NoteMeta("a", 6, "A")), "a")
        h.loop.runPosted()
        val sent = h.collect()
        assertNull(sent.file)
        assertTrue(sent.controls.any { it is LinkMessage.Notes })
        h.cleanup()
    }

    @Test fun aChangeWhileAPushIsInFlightWaitsForItsHaveThenGoes() {
        val h = connected()
        h.teachHeads()
        h.sync.update(listOf(NoteMeta("a", 6, "A")), "a"); h.loop.runPosted()
        val first = h.collect()
        assertTrue(first.file!!.delta)
        h.source.headsOf["a"] = mapOf("AUTHOR1" to "01M7PEC69Z6M1T1WDDDTS8FRT2")
        h.sync.update(listOf(NoteMeta("a", 7, "A")), "a"); h.loop.runPosted()
        assertNull("one transfer at a time", h.collect().file)
        h.mac(LinkMessage.Have("a", 6, digest.digest, 5)); h.loop.runPosted()
        val second = h.collect()
        assertTrue(second.file!!.delta && second.file!!.xfer > first.file!!.xfer)
        h.cleanup()
    }

    @Test fun aRefusedPushIsAnnouncedAndTheHeadsAreForgotten() {
        val h = connected()
        h.teachHeads()
        h.sync.update(listOf(NoteMeta("a", 6, "A")), "a"); h.loop.runPosted()
        val sent = h.collect()
        h.mac(LinkMessage.FileError(sent.file!!.xfer, "a", "busy")); h.loop.runPosted()
        assertTrue("the note is announced instead", h.collect().controls.any { it is LinkMessage.Notes })
        h.source.digestsOf["a"] = typedDigest
        h.sync.update(listOf(NoteMeta("a", 7, "A")), "a"); h.loop.runPosted()
        val next = h.collect()
        assertNull("no heads, so no push", next.file)
        assertTrue(next.controls.any { it is LinkMessage.Notes })
        h.cleanup()
    }

    @Test fun aPushSaysWhatThePhoneHeldWhenItMadeTheFile() {
        val h = connected()
        h.teachHeads()
        h.sync.update(listOf(NoteMeta("a", 6, "A")), "a"); h.loop.runPosted()
        assertEquals(typed, h.collect().file!!.heads)
        val c = testFile(4, "a", 6, 756, "0".repeat(64), 1, true, exported)
        assertEquals(c, Messages.parse(c.encode()))
        h.cleanup()
    }

    @Test fun whatTheMacSentIsNotPushedBackOnceItApplied() {
        // remaining-v1 L.4: the phone merges the Mac's delta, its note changes, and it must not send the Mac its own operations.
        val h = connected()
        h.teachHeads()
        val mac = mapOf("AUTHOR1" to "01M7PEC69Z6M1T1WDDDTS8FRT0", "MACAUTHOR" to "01M7PEC69Z6M1T1WDDDTS8FRT9")
        val bytes = ByteArray(300) { 3 }
        val sha = java.security.MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }
        h.mac(testFile(9, "a", 6, 300, sha, 1, delta = true, heads = mac))
        h.session.onFileChunk(Wire.fileChunk(9, 0, bytes))
        h.mac(LinkMessage.FileEnd(9)); h.loop.runPosted()
        assertTrue(h.collect().controls.any { it is LinkMessage.Have && it.id == "a" })
        // The merge leaves the phone holding exactly what the Mac said it held: nothing to push, nothing to announce.
        h.source.headsOf["a"] = mac
        h.sync.update(listOf(NoteMeta("a", 6, "A")), "a"); h.loop.runPosted()
        val sent = h.collect()
        assertNull("no echo", sent.file)
        assertTrue(sent.controls.none { it is LinkMessage.Notes })
        assertTrue(h.source.exportedDeltas.none { it.second == mac })
        // A key typed afterwards goes as a delta from the Mac's heads.
        h.source.headsOf["a"] = mac + ("AUTHOR1" to "01M7PEC69Z6M1T1WDDDTS8FRTA")
        h.sync.update(listOf(NoteMeta("a", 7, "A")), "a"); h.loop.runPosted()
        assertTrue(h.collect().file!!.delta)
        assertEquals("a" to mac, h.source.exportedDeltas.last())
        h.cleanup()
    }

    @Test fun aHaveForAFileThePhoneTypedOnFromAsksForNothing() {
        // remaining-v1 L.4, found on the emulator: the Mac's digest differs only because the phone holds more by now. Asking for
        // the note then made the Mac send it, the phone refuse it mid-typing and ask for the whole note, again and again.
        val h = connected()
        h.teachHeads()
        h.source.notes[0] = NoteMeta("a", 6, "A")
        h.sync.update(listOf(NoteMeta("a", 6, "A")), "a"); h.loop.runPosted()
        assertTrue(h.collect().file!!.delta)
        h.source.headsOf["a"] = mapOf("AUTHOR1" to "01M7PEC69Z6M1T1WDDDTS8FRT3")
        h.source.notes[0] = NoteMeta("a", 7, "A")
        h.sync.update(listOf(NoteMeta("a", 7, "A")), "a"); h.loop.runPosted()
        h.mac(LinkMessage.Have("a", 6, "d".repeat(64), 5)); h.loop.runPosted()
        val sent = h.collect()
        assertTrue("no want for a note the phone moved on from: ${sent.controls}", sent.controls.none { it is LinkMessage.Want })
        assertTrue("the newer text is pushed instead", sent.file!!.delta)
        // Once the phone stands still, a different digest still means the Mac holds something the phone lacks.
        h.mac(LinkMessage.Have("a", 7, "e".repeat(64), 6)); h.loop.runPosted()
        assertTrue(h.collect().controls.any { it is LinkMessage.Want })
        h.cleanup()
    }

    @Test fun aSmallPushGoesWhileThePenWritesButAWholeCopyWaits() {
        val h = connected()
        h.teachHeads()
        h.feed.enabled = true
        h.feed.begin("a", "s", "stroke", dev.syncr.core.Brush(dev.syncr.core.BrushFamily.PEN, dev.syncr.core.BrushSize.MEDIUM, dev.syncr.core.InkColour.INK), dev.syncr.core.CoordinateSpace.CANVAS, 0, false, false, false)
        h.feed.sample(1f, 2f, .5f, 0f, 0f, 10); h.feed.flush()
        h.sync.update(listOf(NoteMeta("a", 6, "A")), "a"); h.loop.runPosted()
        // Live frames first, then the delta, in the same pass.
        val sent = h.collect()
        assertTrue("the delta went while the pen was down", sent.file!!.delta && sent.bytes.size() == 756)
        h.cleanup()
    }
}
