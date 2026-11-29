package dev.syncr.prototype.link

import dev.syncr.core.LinkMessage
import dev.syncr.core.Brush
import dev.syncr.core.BrushFamily
import dev.syncr.core.BrushSize
import dev.syncr.core.CoordinateSpace
import dev.syncr.core.CoreException
import dev.syncr.core.InkColour
import dev.syncr.core.PreviewBody
import dev.syncr.core.InkStroke
import dev.syncr.core.StrokeCommit
import dev.syncr.core.StrokeOutbox
import dev.syncr.core.decodeSamples
import dev.syncr.core.newId
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.nio.file.Files

/**
 * Deepen-link S.2 without a socket: finished strokes live in the core's outbox (on disk) until the Mac's verdict, are sent again on
 * every new connection and when the Mac says "later", and a full pen ring, a refused preview or a bad sample never costs the stroke.
 */
class StrokeKeepTest {
    private val h = SessionHarness()
    private val brush = Brush(BrushFamily.PEN, BrushSize.SMALL, InkColour.INK)
    private val logs = ArrayList<String>()
    private val dir: File = Files.createTempDirectory("syncr-outbox-test-").toFile()
    private val note = newId()
    private val sheet = newId()

    private fun deliveryOn(d: File = dir) = StrokeDelivery({ StrokeOutbox.open(d.path) })

    private class Rig(val pump: FeedPump, val scheduler: SendScheduler, val delivery: StrokeDelivery)

    private fun rig(out: PreviewOut = h.out, delivery: StrokeDelivery = deliveryOn()): Rig {
        val pump = FeedPump(h.feed, out, h.clock, { logs += it }, delivery)
        val scheduler = SendScheduler(out, pump)
        pump.control = scheduler::sendControl
        return Rig(pump, scheduler, delivery)
    }

    private val r = rig()
    private val pump get() = r.pump
    private val delivery get() = r.delivery

    @After fun tearDown() { h.cleanup(); dir.deleteRecursively() }

    private fun drain(from: Rig = r) {
        while (from.scheduler.next() != null) { }
    }

    private fun controls(from: Rig = r): List<LinkMessage> {
        val list = ArrayList<LinkMessage>()
        while (true) {
            val m = from.scheduler.next() ?: break
            if (Wire.kind(m) == Wire.KIND_CONTROL) list += Messages.parse(m)!!
        }
        return list
    }

    /** Draws one stream stroke through the pen ring and the pump. */
    private fun draw(
        id: String, space: CoordinateSpace = CoordinateSpace.VIEW_RELATIVE, rev: Long = 9, samples: Int = 3, end: Boolean = true, to: Rig = r,
    ) {
        assertTrue(h.feed.begin(note, sheet, id, brush, space, rev, commit = true, hasTilt = false, hasOrientation = false))
        for (i in 0 until samples) h.feed.sample(10f + i, 20f, .5f, 0f, 0f, 100L + i * 4)
        h.feed.flush()
        if (end) h.feed.end()
        to.pump.pump()
    }

    private fun online(keep: Boolean = true, on: Rig = r) {
        on.pump.goOnline(keep)
        h.feed.enabled = true
    }

    private fun xs(c: StrokeCommit): List<Float> = decodeSamples(c.samples).x

    @Test fun aStrokeIsKeptUntilConfirmedAndSentAgainOnEveryNewConnection() {
        online()
        val s1 = newId()
        pump.notePlacement(9, listOf(100.0, 200.0, 1.5, 0.0))
        draw(s1, rev = 9)
        assertEquals(1, pump.commitsQueued)
        assertEquals(1, delivery.waiting)
        assertTrue("on disk within one persist of pen-up", File(dir, "$s1.stroke").exists())
        // The connection drops with the stroke unconfirmed, and comes back: it goes again, with its revision and placement first.
        drain()
        pump.reset()
        pump.goOnline(keep = true)
        val resent = controls()
        assertTrue("stroke_rev before the commit: $resent", resent.contains(LinkMessage.StrokeRev(s1, 9, listOf(100.0, 200.0, 1.5, 0.0))))
        assertEquals(2, pump.commitsQueued)
        // Confirmed: a third connection sends nothing, and the file is gone.
        pump.onAck(s1, true)
        assertEquals(0, delivery.waiting)
        assertFalse(File(dir, "$s1.stroke").exists())
        pump.reset(); pump.goOnline(keep = true)
        assertEquals(2, pump.commitsQueued)
        // Within one connection a stroke is queued once however often the pump runs.
        pump.pump(); pump.pump()
        assertEquals(2, pump.commitsQueued)
    }

    /** Remaining-v1 merge: a resent kept stroke (K.4) beats a note transfer already queued on the new connection (L.5). */
    @Test fun aKeptStrokeResentAfterAReconnectGoesAheadOfAQueuedNoteTransferAndOnce() {
        online()
        val s1 = newId()
        draw(s1, rev = 9)
        drain()
        pump.reset()
        pump.goOnline(keep = true)
        val f = Files.createTempFile("syncr-resend", ".bin").toFile().also { it.deleteOnExit(); it.writeBytes(ByteArray(Wire.FILE_CHUNK_DATA * 4)) }
        r.scheduler.file = FileStream(f, 1, 4)
        val kinds = ArrayList<Int>()
        val messages = ArrayList<ByteArray>()
        fun drainAll() { while (true) { val m = r.scheduler.next() ?: break; messages += m; kinds += Wire.kind(m) } }
        drainAll()
        h.clock.now += 1_000 // past the pen's grace: the chunks may go now
        drainAll()
        val firstFile = kinds.indexOf(Wire.KIND_FILE)
        val firstStroke = kinds.indexOf(Wire.KIND_STROKE)
        assertTrue("the note's chunks did go: $kinds", firstFile >= 0)
        assertTrue("the stroke goes ahead of every chunk: $kinds", firstStroke in 0 until firstFile)
        val rev = messages.indexOfFirst { Wire.kind(it) == Wire.KIND_CONTROL && (Messages.parse(it) as? LinkMessage.StrokeRev)?.id == s1 }
        assertTrue("its revision goes before the stroke: $kinds", rev in 0 until firstStroke)
        assertEquals("the stroke is sent once however long the transfer takes", 1, kinds.count { it == Wire.KIND_STROKE })
        assertEquals(4, kinds.count { it == Wire.KIND_FILE })
    }

    @Test fun aCanvasStrokeNeedsNoRevision() {
        online()
        draw(newId(), space = CoordinateSpace.CANVAS)
        drain(); pump.reset(); pump.goOnline(keep = true)
        assertTrue(controls().none { it is LinkMessage.StrokeRev })
        assertEquals(2, pump.commitsQueued)
    }

    @Test fun aStrokeDrawnWithNoConnectionIsKeptAndNeverPreviewed() {
        online()
        pump.reset() // the link is down; the pen is still accepted
        val frames = h.out.frames.size
        val d1 = newId()
        draw(d1, rev = 4)
        assertEquals("no preview with no connection", frames, h.out.frames.size)
        assertEquals(0, pump.commitsQueued)
        assertEquals(1, delivery.waiting)
        pump.goOnline(keep = true)
        assertTrue(controls().any { it is LinkMessage.StrokeRev && it.id == d1 && it.rev == 4L })
        assertEquals(1, pump.commitsQueued)
    }

    @Test fun aStrokeStillBeingDrawnWhenTheLinkDropsKeepsDrawingAndIsSentWhenItEnds() {
        online()
        val m1 = newId()
        draw(m1, rev = 7, samples = 2, end = false)
        assertTrue("its Begin and samples went out", h.out.frames.any { it.body is PreviewBody.Begin })
        val before = h.out.frames.size
        drain()
        pump.reset() // the drop, mid-stroke
        for (i in 0 until 3) h.feed.sample(40f + i, 20f, .5f, 0f, 0f, 200L + i * 4)
        h.feed.flush(); h.feed.end()
        pump.pump()
        assertEquals("nothing more is previewed on a connection it did not begin on", before, h.out.frames.size)
        assertEquals(1, delivery.waiting)
        pump.goOnline(keep = true)
        assertTrue(controls().any { it is LinkMessage.StrokeRev && it.id == m1 && it.rev == 7L })
        assertEquals(1, pump.commitsQueued)
        // All five samples are in the kept stroke.
        assertEquals(listOf(10f, 11f, 40f, 41f, 42f).size, xs(h.out.commits.single()).size)
    }

    /** Deepen-link I.4: the core collects the stroke from the same batches, across a reconnect, with no copy kept on the phone. */
    @Test fun aStrokeDrawnAcrossAReconnectIsCollectedWhole() {
        online()
        assertEquals("the queue numbers frames from this welcome", 1, h.out.welcomes)
        val id = newId()
        draw(id, rev = 5, samples = 3, end = false)
        val previewed = h.out.frames.filter { it.strokeId == id && it.body is PreviewBody.Samples }
        assertEquals(listOf(10f, 11f, 12f), previewed.flatMap { (it.body as PreviewBody.Samples).channels.x })
        drain()
        pump.reset()
        pump.goOnline(keep = true) // back before the pen lifts: a new connection
        assertEquals(2, h.out.welcomes)
        for (i in 0 until 4) h.feed.sample(30f + i, 21f, .25f, 0f, 0f, 300L + i * 4)
        h.feed.flush()
        pump.pump()
        h.feed.end()
        pump.pump()
        assertEquals("no frame of it on a connection it did not begin on", previewed.size, h.out.frames.count { it.strokeId == id && it.body is PreviewBody.Samples })
        val whole = decodeSamples(h.out.commits.single { it.strokeId == id }.samples)
        assertEquals(listOf(10f, 11f, 12f, 30f, 31f, 32f, 33f), whole.x)
        assertEquals(listOf(0u, 4u, 8u, 200u, 204u, 208u, 212u), whole.elapsedMs)
        assertEquals(listOf(.5f, .5f, .5f, .25f, .25f, .25f, .25f), whole.pressure)
    }

    @Test fun aPeerThatDoesNotConfirmGetsTodaysBehaviour() {
        online(keep = false)
        draw(newId())
        assertEquals(1, pump.commitsQueued)
        assertEquals("nothing is kept for a Mac that never confirms", 0, delivery.waiting)
        drain(); pump.reset(); pump.goOnline(keep = false)
        assertEquals("and nothing is sent again", 1, pump.commitsQueued)
        // A stroke in flight at a reset is cancelled, as before.
        draw(newId(), end = false)
        pump.reset()
        h.feed.end(); pump.pump()
        assertEquals("a stroke cut off by the drop was not committed", 1, h.out.commits.size)
    }

    @Test fun aMirrorStrokeIsNeverKept() {
        online()
        assertTrue(h.feed.begin(note, sheet, newId(), brush, CoordinateSpace.CANVAS, 0, commit = false, hasTilt = false, hasOrientation = false))
        h.feed.sample(1f, 1f, .5f, 0f, 0f, 1); h.feed.flush(); h.feed.end(); pump.pump()
        assertEquals(0, delivery.waiting)
        assertEquals(0, pump.commitsQueued)
    }

    // ---- S.2.2: a full ring never costs a finished stroke

    /** Every slot taken: hovers fill the ordinary ones, strokes that only begin the reserved ones. The link thread has not run. */
    private fun fillRing() {
        for (i in 0 until PenFeed.CAPACITY) h.feed.hover(note, sheet, 1f, 1f, i.toLong())
        repeat(PenFeed.RESERVED) { assertTrue(h.feed.begin(note, sheet, newId(), brush, CoordinateSpace.CANVAS, 0, commit = false, hasTilt = false, hasOrientation = false)) }
    }

    @Test fun aRingOverflowMidStrokeCommitsEverySampleInOrder() {
        online()
        val id = newId()
        assertTrue(h.feed.begin(note, sheet, id, brush, CoordinateSpace.CANVAS, 0, commit = true, hasTilt = false, hasOrientation = false))
        val n = 600 // one batch per sample: the ring (128 slots) is full long before the pen lifts, and the link thread has not run
        for (i in 0 until n) { h.feed.sample(i.toFloat(), 5f, .5f, 0f, 0f, 1_000L + i); h.feed.flush() }
        assertTrue("the ring did overflow", n > PenFeed.CAPACITY)
        h.feed.end()
        pump.pump()
        val commit = h.out.commits.single()
        assertEquals(id, commit.strokeId)
        assertEquals("every sample, in the order drawn", (0 until n).map { it.toFloat() }, xs(commit))
        assertEquals(1, delivery.waiting)
        assertTrue(logs.any { it.startsWith("stream stroke end") && "spilled=" in it })
    }

    @Test fun aStrokeEndWithNoFreeSlotStillCommits() {
        online()
        // Fill the ring: a stroke of 126 batches, a cancel, then seven strokes that only begin; the next stroke's Begin takes the last slot.
        val first = newId()
        assertTrue(h.feed.begin(note, sheet, first, brush, CoordinateSpace.CANVAS, 0, commit = false, hasTilt = false, hasOrientation = false))
        for (i in 0 until PenFeed.CAPACITY - 2) { h.feed.sample(i.toFloat(), 0f, .5f, 0f, 0f, i.toLong()); h.feed.flush() }
        h.feed.cancel()
        repeat(7) { assertTrue(h.feed.begin(note, sheet, newId(), brush, CoordinateSpace.CANVAS, 0, commit = false, hasTilt = false, hasOrientation = false)) }
        val id = newId()
        assertTrue("the last slot is Begin's", h.feed.begin(note, sheet, id, brush, CoordinateSpace.CANVAS, 0, commit = true, hasTilt = false, hasOrientation = false))
        for (i in 0 until 5) h.feed.sample(100f + i, 1f, .5f, 0f, 0f, 5_000L + i)
        h.feed.flush()
        h.feed.end() // no slot for End: the stroke ends from the spill
        pump.pump()
        assertEquals(listOf(100f, 101f, 102f, 103f, 104f), xs(h.out.commits.single { it.strokeId == id }))
        assertEquals(1, delivery.waiting)
    }

    @Test fun aStrokeWhoseBeginFoundNoSlotIsStillCommitted() {
        online()
        fillRing()
        val id = newId()
        assertTrue("a stroke to be committed is accepted even now", h.feed.begin(note, sheet, id, brush, CoordinateSpace.VIEW_RELATIVE, 3, commit = true, hasTilt = false, hasOrientation = false))
        for (i in 0 until 4) h.feed.sample(i.toFloat(), 2f, .5f, 0f, 0f, 10L + i)
        h.feed.flush(); h.feed.end()
        pump.pump()
        assertEquals(listOf(0f, 1f, 2f, 3f), xs(h.out.commits.single { it.strokeId == id }))
        assertTrue(controls().any { it is LinkMessage.StrokeRev && it.id == id && it.rev == 3L })
    }

    @Test fun aMirrorStrokeStillDropsWhenTheRingIsFull() {
        online()
        fillRing()
        assertFalse(h.feed.begin(note, sheet, newId(), brush, CoordinateSpace.CANVAS, 0, commit = false, hasTilt = false, hasOrientation = false))
    }

    // ---- S.2.3 and S.2.4: preview trouble and bad values do not cost the stroke

    @Test fun aRefusedPreviewFrameStillCommits() {
        // The core takes the batch for the commit and refuses its preview frame (a value out of range).
        val refusing = object : PreviewOut by h.out {
            override fun samples(stroke: InkStroke, batch: ByteArray, sequence: Long, sentMs: Long, preview: Boolean, collect: Boolean): Boolean {
                if (collect) stroke.collect(batch)
                return false
            }
        }
        val local = rig(refusing)
        online(on = local)
        val id = newId()
        draw(id, samples = 4, to = local)
        assertEquals("the stroke was committed whole", listOf(10f, 11f, 12f, 13f), xs(h.out.commits.single { it.strokeId == id }))
        assertEquals(1, local.delivery.waiting)
        assertTrue(logs.any { "preview stopped" in it })
        assertEquals("the Mac's preview was cancelled", PreviewBody.Cancel, h.out.frames.last { it.strokeId == id }.body)
    }

    @Test fun aStrokeWithANaNSampleCommitsWithoutIt() {
        online()
        val id = newId()
        assertTrue(h.feed.begin(note, sheet, id, brush, CoordinateSpace.CANVAS, 0, commit = true, hasTilt = false, hasOrientation = false))
        h.feed.sample(1f, 1f, .5f, 0f, 0f, 1)
        h.feed.sample(Float.NaN, 2f, .5f, 0f, 0f, 2)
        h.feed.sample(3f, 3f, 1.7f, 0f, 0f, 3) // pressure out of range: clamped, kept
        h.feed.sample(4f, Float.POSITIVE_INFINITY, .5f, 0f, 0f, 4)
        h.feed.sample(5f, 5f, .5f, 0f, 0f, 5)
        h.feed.flush(); h.feed.end(); pump.pump()
        val s = decodeSamples(h.out.commits.single { it.strokeId == id }.samples)
        assertEquals(listOf(1f, 3f, 5f), s.x)
        assertEquals(listOf(.5f, 1f, .5f), s.pressure)
        assertEquals(1, delivery.waiting)
    }

    @Test fun aStrokeWithNoUsableSampleIsLoggedNotKept() {
        online()
        val id = newId()
        assertTrue(h.feed.begin(note, sheet, id, brush, CoordinateSpace.CANVAS, 0, commit = true, hasTilt = false, hasOrientation = false))
        h.feed.sample(Float.NaN, 1f, .5f, 0f, 0f, 1)
        h.feed.flush(); h.feed.end(); pump.pump()
        assertEquals(0, h.out.commits.size)
        assertEquals(0, delivery.waiting)
        assertTrue(logs.any { "no usable sample left" in it })
    }

    // ---- S.2.5: verdicts

    @Test fun laterIsSentAgainOnTheSameConnection() {
        online()
        val id = newId()
        draw(id)
        assertEquals(1, pump.commitsQueued)
        drain()
        val told = ArrayList<String>()
        delivery.onRefused = { told += it }
        pump.onAck(id, false, "later")
        assertEquals("still kept", 1, delivery.waiting)
        h.clock.now += 1_000
        pump.pump()
        assertEquals("not before its time", 1, pump.commitsQueued)
        h.clock.now += 1_100
        pump.pump()
        assertEquals("sent again, same connection", 2, pump.commitsQueued)
        assertTrue(controls().any { it is LinkMessage.StrokeRev && it.id == id })
        pump.onAck(id, true)
        assertEquals(0, delivery.waiting)
        assertTrue("later and saved are not refusals", told.isEmpty())
    }

    @Test fun aRefusedStrokeIsParkedNotDeleted() {
        online()
        val gone = newId()
        val old = newId()
        draw(gone); draw(old)
        val told = ArrayList<String>()
        delivery.onRefused = { told += it }
        pump.onAck(gone, false, "gone")
        pump.onAck(old, false, null) // an older Mac's bare refusal
        pump.onAck(gone, false, "gone") // said twice: the pad is told once
        assertEquals("the pad is told of each refused stroke", listOf(gone, old), told)
        assertEquals(0, delivery.waiting)
        assertEquals(2u, delivery.counts().refused)
        for (id in listOf(gone, old)) {
            assertFalse(File(dir, "$id.stroke").exists())
            assertTrue("parked: $id", File(dir, "refused/$id.stroke").exists())
        }
        assertTrue(logs.any { "refused by the Mac" in it && "reason=gone" in it })
        assertTrue(logs.any { "reason=unknown" in it })
        // Never sent again.
        pump.reset(); pump.goOnline(keep = true)
        assertEquals(2, pump.commitsQueued)
    }

    @Test fun aCommitTheCoreWillNeverEncodeIsParkedNotLooped() {
        val rejecting = object : PreviewOut by h.out {
            override fun commit(commit: StrokeCommit) { throw CoreException.InvalidInput("never", false) }
        }
        val local = rig(rejecting)
        online(on = local)
        val id = newId()
        draw(id, to = local)
        assertEquals(0, local.delivery.waiting)
        assertTrue(File(dir, "refused/$id.stroke").exists())
    }

    // ---- S.1 and S.2.1: the outbox outlives the app

    @Test fun anOutboxReopenedOnTheSameFolderSendsItsStrokesAtTheNextWelcome() {
        online()
        pump.reset() // no connection: kept and persisted only
        val a = newId(); val b = newId()
        draw(a, rev = 2); draw(b, rev = 3, samples = 5)
        assertEquals(2, delivery.waiting)
        // The app is killed and started again: a new delivery over the same folder, a new pump.
        val reborn = rig(delivery = deliveryOn())
        val before = h.out.commits.size
        online(on = reborn)
        assertEquals(listOf(a, b), h.out.commits.drop(before).map { it.strokeId })
        assertEquals(listOf(10f, 11f, 12f, 13f, 14f), xs(h.out.commits.last()))
        assertTrue(controls(reborn).filterIsInstance<LinkMessage.StrokeRev>().map { it.rev } == listOf(2L, 3L))
        reborn.pump.onAck(a, true); reborn.pump.onAck(b, true)
        assertEquals(0, reborn.delivery.waiting)
    }

    @Test fun diagnosticsCountWaitingAndRefused() {
        online()
        val a = newId(); val b = newId()
        draw(a); draw(b)
        pump.onAck(b, false, "invalid")
        val c = delivery.counts()
        assertEquals(1u, c.waiting)
        assertEquals(1u, c.refused)
    }
}
