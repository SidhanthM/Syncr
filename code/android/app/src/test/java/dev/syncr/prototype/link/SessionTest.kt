package dev.syncr.prototype.link

import dev.syncr.core.GoneHead
import dev.syncr.core.GoneNote
import dev.syncr.core.LinkMessage
import dev.syncr.core.PeerDelete
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class SessionTest {
    private val token = "ab".repeat(32)

    private val goneId = "01JGONE0000000000000000001"
    private val keptId = "01JKEPT0000000000000000001"
    private fun gone(id: String) = GoneNote(id, listOf(GoneHead("01JAUTHOR00000000000000001", "01JNEWEST00000000000000001", 2u)))

    @Test fun deletesGoToTheMacAtWelcomeAndAsTheyAreMade() {
        val h = SessionHarness()
        h.source.madeHere = listOf(gone(goneId))
        h.session.start(); h.drain(); h.welcome(); h.loop.runPosted()
        assertEquals(listOf(goneId), h.controls().filterIsInstance<LinkMessage.Gone>().single().notes.map { it.id })
        h.session.deleted(gone(keptId))
        assertEquals(listOf(keptId), h.controls().filterIsInstance<LinkMessage.Gone>().single().notes.map { it.id })
        h.cleanup()
    }

    @Test fun theMacsDeletesAreAppliedAndTheKeptOnesAnsweredOnce() {
        val h = SessionHarness()
        h.session.start(); h.drain(); h.welcome(); h.loop.runPosted(); h.drain()
        h.source.deleteOutcome = { if (it.id == keptId) PeerDelete.KEPT else PeerDelete.REMOVED }
        h.mac(LinkMessage.Gone(listOf(gone(goneId), gone(keptId)))); h.loop.runPosted()
        assertEquals(listOf(LinkMessage.Kept(listOf(keptId))), h.controls())
        h.mac(LinkMessage.Gone(listOf(gone(goneId)))); h.loop.runPosted()
        assertTrue(h.controls().isEmpty())
        h.cleanup()
    }

    @Test fun aNoteTheMacKeptIsAskedForWholeOnceItsRecordIsTakenBack() {
        val h = SessionHarness()
        h.session.start(); h.drain(); h.welcome(); h.loop.runPosted(); h.drain()
        h.source.canTakeBack += keptId
        h.mac(LinkMessage.Kept(listOf(keptId, goneId))); h.loop.runPosted()
        assertEquals(listOf(LinkMessage.Want(listOf(keptId), null)), h.controls())
        h.cleanup()
    }

    @Test fun firstConnectionSendsHelloWithNullTokenThenPairs() {
        val h = SessionHarness(MemoryStore())
        h.session.start()
        val hello = h.controls().single() as LinkMessage.Hello
        assertEquals("0123456789abcdef0123456789abcdef", hello.phoneId)
        assertNull(hello.token)
        assertEquals(Messages.limits.version, hello.v)

        h.mac(LinkMessage.PairRequest)
        assertEquals(Phase.NEEDS_CODE, h.session.phase)
        // Not four digits: nothing is sent.
        assertFalse(h.session.submitCode("12"))
        assertFalse(h.session.submitCode("12a4"))
        assertFalse(h.session.submitCode("12345"))
        assertTrue(h.controls().isEmpty())

        assertTrue(h.session.submitCode("0427"))
        assertEquals(LinkMessage.Code("0427"), h.controls().single())

        h.mac(LinkMessage.Paired(token))
        assertNull(h.store.current) // stored with the Mac's ID, which arrives with welcome
        h.welcome()
        assertEquals(Pairing(MAC_ID, "Test Mac", token), h.store.current)
        assertEquals(Phase.CONNECTED, h.session.phase)
        assertTrue(h.feed.enabled)
        assertEquals(7L, h.pump.epoch)
        h.cleanup()
    }

    @Test fun wrongCodeShowsTriesLeftAndFiveWrongClose() {
        val h = SessionHarness(MemoryStore())
        h.session.start(); h.drain(); h.mac(LinkMessage.PairRequest)
        for (left in 4 downTo 1) {
            h.session.submitCode("0000")
            h.mac(LinkMessage.Denied(left))
            assertEquals(left, h.statuses.last().triesLeft)
            assertEquals(Phase.NEEDS_CODE, h.statuses.last().phase)
        }
        assertNull(h.closed)
        h.mac(LinkMessage.Denied(0))
        assertEquals(true, h.closed?.second) // a new code is needed: no automatic retry
        assertNull(h.store.current)
        h.cleanup()
    }

    @Test fun storedTokenIsReusedAndGoesStraightToWelcome() {
        val h = SessionHarness(MemoryStore(current = Pairing(MAC_ID, "Old name", token)))
        h.session.start()
        val hello = h.controls().single() as LinkMessage.Hello
        assertEquals(token, hello.token)
        h.welcome(epoch = 9)
        assertEquals(Phase.CONNECTED, h.session.phase)
        assertEquals("Test Mac", h.store.current?.macName) // refreshed
        assertEquals(token, h.store.current?.token)
        assertEquals(9L, h.pump.epoch)
        h.cleanup()
    }

    @Test fun storedTokenIsNotSentToADifferentMac() {
        val other = Pairing("11111111111111111111111111111111", "Other", token)
        val h = SessionHarness(MemoryStore(current = other))
        h.session.start()
        assertNull((h.controls().single() as LinkMessage.Hello).token)
        // That Mac was told no token, so its asking for a code says nothing about the pairing held for the other one.
        h.mac(LinkMessage.PairRequest)
        assertEquals(other, h.store.current)
        assertEquals(0, h.store.forgets)
        h.cleanup()
    }

    @Test fun anUnknownTokenMeansTheMacForgotUsSoWeForgetToo() {
        val h = SessionHarness(MemoryStore(current = Pairing(MAC_ID, "Mac", token)))
        h.session.start(); h.drain()
        h.mac(LinkMessage.PairRequest)
        assertNull(h.store.current)
        assertEquals(Phase.NEEDS_CODE, h.session.phase)
        h.cleanup()
    }

    @Test fun byeUnpairedForgetsAndByeVersionIsFatal() {
        val h = SessionHarness(MemoryStore(current = Pairing(MAC_ID, "Mac", token)))
        h.session.start(); h.drain()
        h.mac(LinkMessage.Bye("unpaired"))
        assertNull(h.store.current)
        assertEquals(true, h.closed?.second)

        val v = SessionHarness()
        v.session.start(); v.mac(LinkMessage.Bye("version"))
        assertEquals(true, v.closed?.second)

        val off = SessionHarness()
        off.session.start(); off.mac(LinkMessage.Bye("off"))
        assertEquals(false, off.closed?.second) // link turned off on the Mac: keep trying
        h.cleanup(); v.cleanup(); off.cleanup()
    }

    /** Nothing of the notes leaves, and nothing is kept, when the other end only says it is paired (R2). */
    private fun SessionHarness.refusesTheMac() {
        welcome()
        assertEquals(true, closed?.second)
        assertTrue(phase != Phase.CONNECTED)
        assertTrue(controls().none { it is LinkMessage.Notes })
        assertNull(store.current)
        assertFalse(feed.enabled)
        cleanup()
    }

    private val SessionHarness.phase get() = session.phase

    @Test fun anUnpairedMacIsNotBelievedWhenItJustSaysWelcome() {
        val h = SessionHarness(MemoryStore())
        h.source.notes += NoteMeta("note-1", 1, "Private")
        h.session.start(); h.drain()
        h.refusesTheMac()
    }

    @Test fun anUnpairedMacCannotPairItselfWithoutATypedCode() {
        val h = SessionHarness(MemoryStore())
        h.source.notes += NoteMeta("note-1", 1, "Private")
        h.session.start(); h.drain()
        h.mac(LinkMessage.PairRequest); h.mac(LinkMessage.Paired(token))
        h.refusesTheMac()
    }

    /** A wrong code takes the permission back: the same Mac cannot use the earlier typing for a token of its own. */
    @Test fun aRefusedCodeDoesNotLetAPairedThrough() {
        val h = SessionHarness(MemoryStore())
        h.session.start(); h.drain(); h.mac(LinkMessage.PairRequest)
        h.session.submitCode("0000"); h.drain()
        h.mac(LinkMessage.Denied(4)); h.mac(LinkMessage.Paired(token))
        h.refusesTheMac()
    }

    @Test fun welcomeWithAnotherVersionIsRefused() {
        val h = SessionHarness()
        h.session.start(); h.drain()
        h.mac(LinkMessage.Welcome(Messages.limits.version + 1, "Mac", MAC_ID, 1))
        assertEquals(true, h.closed?.second)
        assertFalse(h.feed.enabled)
        h.cleanup()
    }

    @Test fun forgetDeletesThePairing() {
        val store = MemoryStore(current = Pairing(MAC_ID, "Mac", token))
        store.forget()
        assertNull(store.pairing())
        assertEquals("0123456789abcdef0123456789abcdef", store.phoneId()) // the install's identity stays
    }

    @Test fun pingsEveryTwoSecondsAndPongsFeedTheRoundTrip() {
        val h = SessionHarness()
        h.session.start(); h.drain(); h.welcome(); h.drain()
        h.watchPass()
        assertTrue(h.controls().isEmpty())
        h.clock.now += 2_000
        h.watchPass()
        val ping = h.controls().single() as LinkMessage.Ping
        assertEquals(h.clock.now, ping.at)
        h.clock.now += 6
        h.mac(LinkMessage.Pong(ping.id, ping.at, 5_000))
        assertEquals(1, h.latency.roundTrip.size())
        assertTrue(h.latency.roundTrip.summary().contains("p50=6.000ms"))
        h.watchPass()
        assertTrue(h.controls().isEmpty())
        h.clock.now += 2_000
        h.watchPass()
        assertEquals(ping.id + 1, (h.controls().single() as LinkMessage.Ping).id)
        h.cleanup()
    }

    @Test fun macPingsAreAnsweredWithTheEchoedTimeAndOurClock() {
        val h = SessionHarness()
        h.session.start(); h.drain()
        h.clock.now = 5_555
        h.mac(LinkMessage.Ping(8, 123))
        assertEquals(LinkMessage.Pong(8, 123, 5_555, gotUs = 5_555_000, nowUs = 5_555_000), h.controls().single())
        h.cleanup()
    }

    @Test fun aPongSaysWhenThePingWasReadAndWhenThePongWasWritten() {
        val h = SessionHarness()
        h.session.start(); h.drain()
        h.clock.now = 1_000
        h.session.onControl(LinkMessage.Ping(9, 77), readNs = 990_000_000) // read 10 ms before the link thread got to it
        h.clock.now = 1_004 // and 4 ms more in the queue
        assertEquals(LinkMessage.Pong(9, 77, 1_004, gotUs = 990_000, nowUs = 1_004_000), h.controls().single())
        h.cleanup()
    }

    @Test fun welcomeSendsManifestViewingAndPadState() {
        val h = SessionHarness()
        h.source.notes += NoteMeta("n1", 3, "One")
        h.wishes.viewing("n1"); h.wishes.pad(true)
        h.session.start(); h.drain()
        h.welcome()
        assertEquals(listOf(LinkMessage.Viewing("n1"), LinkMessage.Pad(true)), h.controls())
        h.loop.runPosted() // the manifest goes once the digests are read
        assertEquals(LinkMessage.Notes(listOf(NoteMeta("n1", 3, "One"))), h.controls().last())
        h.wishes.viewing(null)
        h.wishes.pad(false)
        assertEquals(listOf(LinkMessage.Viewing(null), LinkMessage.Pad(false)), h.controls())
        h.cleanup()
    }

    @Test fun targetIsForwardedOnlyAfterWelcome() {
        val h = SessionHarness()
        h.session.start(); h.drain()
        h.mac(testTarget("n", "s", true))
        assertTrue(h.targets.isEmpty())
        h.welcome()
        h.mac(testTarget("n", "s", true))
        h.mac(testTarget(null, null, false))
        assertEquals(listOf(StreamTarget("n", "s", true), StreamTarget()), h.targets)
        h.cleanup()
    }

    @Test fun theMacsPaperIsStoredOnlyOnceWelcomedAndGoesWithThePairing() {
        val h = SessionHarness()
        h.session.start(); h.drain()
        h.mac(LinkMessage.Paper(true))
        assertNull(h.store.paper())
        h.welcome()
        h.mac(LinkMessage.Paper(true))
        assertEquals(true, h.store.paper())
        h.mac(LinkMessage.Paper(false))
        assertEquals(false, h.store.paper())
        h.mac(LinkMessage.Bye("unpaired"))
        assertNull(h.store.paper())
        h.cleanup()
    }

    @Test fun messagesThatOnlyThePhoneSendsAreIgnoredFromTheMac() {
        val h = SessionHarness()
        h.session.start(); h.drain(); h.welcome(); h.drain()
        for (c in listOf(testHello("x", "y", null), LinkMessage.Code("1234"), LinkMessage.Pad(true), LinkMessage.Viewing("a"))) h.mac(c)
        assertTrue(h.controls().isEmpty())
        assertEquals(Phase.CONNECTED, h.session.phase)
        h.cleanup()
    }

    @Test fun aMessageNoMacSendsIsLoggedOncePerKind() {
        val h = SessionHarness()
        h.session.start(); h.drain(); h.welcome(); h.drain()
        val wrongWay = listOf(testHello("x", "y", null), LinkMessage.Code("1234"), LinkMessage.Viewing("a"), LinkMessage.Pad(true),
            LinkMessage.PointerMode(1, true), LinkMessage.StrokesGone(listOf("A")))
        for (c in wrongWay + wrongWay) h.mac(c)
        val lines = h.logs.filter { it.startsWith("not-expected-from-mac") }
        assertEquals(wrongWay.size, lines.size)
        assertEquals(lines.size, lines.toSet().size)
        assertTrue(lines.none { it.contains("1234") })
        assertTrue(h.controls().isEmpty())
        h.cleanup()
    }

    @Test fun syncMessagesBeforeWelcomeAreIgnored() {
        val h = SessionHarness()
        h.source.notes += NoteMeta("n1", 3, "One")
        h.session.start(); h.drain()
        h.mac(LinkMessage.Want(listOf("n1")))
        h.mac(LinkMessage.Have("n1", 3))
        assertTrue(h.controls().isEmpty())
        h.cleanup()
    }
}
