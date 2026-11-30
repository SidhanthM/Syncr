package dev.syncr.prototype.link

import dev.syncr.core.LinkMessage
import java.io.File
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * What a connection carries from both sides' versions and flags (`code/shared/link-v1/negotiate-v1.json`), seen through what this
 * phone's session then does: the Mac check runs the same table.
 */
class NegotiationTest {
    private val table = JSONObject(File("../../shared/link-v1/negotiate-v1.json").canonicalFile.readText())
    private fun rows(name: String) = table.getJSONArray(name).let { a -> (0 until a.length()).map { a.getJSONObject(it) } }
    private fun on(side: JSONObject) = side.getJSONArray("on").let { a: JSONArray -> (0 until a.length()).map { a.getString(it) }.toSet() }

    private data class Seen(val version: Int, val on: Set<String>)

    private val held = mapOf("AUTHOR1" to "01M7PEC69Z6M1T1WDDDTS8FRSZ")
    private val exported = mapOf("AUTHOR1" to "01M7PEC69Z6M1T1WDDDTS8FRT0")

    /** Welcomes a phone of [phone] with a Mac saying [v] and [flags]; null when the phone refuses the version. */
    private fun observe(phone: Int, v: Int, flags: Set<String>): Seen? {
        val h = SessionHarness(version = phone)
        try {
            h.source.notes += NoteMeta("a", 5, "A")
            h.source.deltas["a"] = ByteArray(756) { 2 }
            h.source.contents["a"] = ByteArray(10_000) { 1 }
            h.source.headsOf["a"] = exported
            h.source.digestsOf["a"] = NoteDigest("c".repeat(64), 4)
            h.session.start(); h.drain()
            h.mac(LinkMessage.Welcome(v, "Mac", MAC_ID, 1, "delta" in flags, "push" in flags, "keep" in flags, "ptime" in flags, "tools" in flags))
            if (h.closed != null) {
                assertEquals(true, h.closed!!.second)
                assertFalse(h.session.phase == Phase.CONNECTED)
                return null
            }
            h.loop.runPosted(); h.drain()
            val got = HashSet<String>()
            if (h.pump.keeping) got += "keep"
            if (h.toolsOn == true) got += "tools"
            if (h.session.pointerStamped) got += "ptime"
            // The pointer extension is only heard from a Mac the phone holds to be at link v1.
            h.mac(LinkMessage.PointerState(1, true, ""))
            val version = if (h.pointerStatuses.isEmpty()) 0 else 1
            // Delta: a wanted note the Mac says it partly holds is sent as just the rest.
            h.mac(LinkMessage.Want(listOf("a"), mapOf("a" to held))); h.loop.runPosted()
            if (h.collect().file!!.delta) got += "delta"
            // Push: once the Mac has that, the next change goes unasked.
            h.mac(LinkMessage.Have("a", 5, "c".repeat(64), 4)); h.loop.runPosted(); h.drain()
            h.source.headsOf["a"] = mapOf("AUTHOR1" to "01M7PEC69Z6M1T1WDDDTS8FRT1")
            h.source.digestsOf["a"] = NoteDigest("d".repeat(64), 5)
            h.sync.update(listOf(NoteMeta("a", 6, "A"))); h.loop.runPosted()
            if (h.collect().file != null) got += "push"
            return Seen(version, got)
        } finally {
            h.cleanup()
        }
    }

    @Test fun everyWelcomeGivesTheFeaturesTheTableSays() {
        val failures = ArrayList<String>()
        val all = rows("phone")
        assertEquals(256, all.size)
        for (row in all) {
            val welcome = row.getJSONObject("welcome")
            val got = observe(row.getInt("phone"), welcome.getInt("v"), on(welcome))
            val want = if (row.optBoolean("refused")) null else row.getJSONObject("features").let { Seen(it.getInt("v"), on(it)) }
            if (got != want) failures += "$row: got $got"
        }
        assertEquals(emptyList<String>(), failures.take(8))
    }

    /** The bytes of `hello` for each version this phone can speak: an older Mac reads these. */
    @Test fun helloIsWrittenAsBefore() {
        for (row in rows("hello")) {
            val version = row.getInt("phone")
            val h = SessionHarness(version = version)
            h.session.start()
            val bytes = h.scheduler.next()!!
            val flags = if (version >= 1) ""","delta":true,"push":true,"keep":true,"ptime":true,"tools":true""" else ""","delta":true,"push":true"""
            assertEquals("""{"t":"hello","v":$version,"device":"Test phone","phone_id":"0123456789abcdef0123456789abcdef","token":null$flags}""", String(bytes, 1, bytes.size - 1))
            val hello = Messages.parse(bytes) as LinkMessage.Hello
            val offer = row.getJSONObject("offer")
            assertEquals(offer.getInt("v"), hello.v)
            assertEquals(on(offer), buildSet {
                if (hello.delta) add("delta"); if (hello.push) add("push"); if (hello.keep) add("keep"); if (hello.ptime) add("ptime"); if (hello.tools) add("tools")
            })
            h.cleanup()
        }
    }

    /**
     * Five messages are gated on the version this phone speaks, not on the one agreed, so a Mac at link v0 is still told how the pad
     * maps (it ignores what it does not know), and its datagram offer would be taken.
     */
    @Test fun padMessagesAndSecondPathsFollowThePhonesOwnVersion() {
        for (own in listOf(0, 1)) {
            val h = SessionHarness(version = own)
            h.wishes.pad(true); h.wishes.padWish(PadWish(true, 1.5)); h.wishes.macFrame(CanvasRect(1.0, 2.0, 300.0, 200.0))
            h.session.start(); h.drain()
            h.welcome()
            val sent = h.controls()
            assertEquals(own == 1, sent.any { it is LinkMessage.PadMode })
            assertEquals(own == 1, sent.any { it is LinkMessage.Frame })
            h.session.requestScroll(1.0, 2.0, 1.0) // not in Read mode: never sent
            h.session.requestFrame(CanvasRect(0.0, 0.0, 10.0, 10.0))
            assertEquals(own == 1, h.controls().any { it is LinkMessage.Frame })
            h.mac(LinkMessage.Udp(4000, "00000000000000ff"))
            if (own == 1) assertNotNull(h.datagramOffers.singleOrNull()) else assertNull(h.datagramOffers.singleOrNull())
            assertTrue(h.session.phase == Phase.CONNECTED)
            h.cleanup()
        }
    }
}
