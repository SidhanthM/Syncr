package dev.syncr.prototype.link

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** hitch-hunt-v1 H.2, the phone's half: what the ring sends at a stroke's End, and H.6's write stall. Debug builds only. */
class HitchTapTest {
    private fun decode(messages: List<ByteArray>): List<Map<String, Any?>> = messages.map {
        assertEquals(0x4A.toByte(), it[0])
        plainJson(String(it, 1, it.size - 1))
    }

    @Test fun aStrokeEndsWithItsWritesInPartsTheMacCanJoinByNumber() {
        val tap = HitchTap { intArrayOf(-55, 866, 5180) }
        var t = 1_000_000_000L
        assertNull(tap.written(HitchTap.BEGIN, 0, t, t + 50_000, true))
        val frames = 3200
        for (k in 1..frames) {
            t += 4_166_000
            // Frame 2000's write blocks for 60 ms (a socket full on a bad radio).
            val length = if (k == 2000) 60_000_000L else 120_000L
            assertNull(tap.written(HitchTap.SAMPLES, k, t, t + length, k % 9 != 0))
        }
        t += 4_166_000
        val sent = tap.written(HitchTap.END, frames + 1, t, t + 30_000, true)!!
        val parts = decode(sent)
        assertEquals(2, parts.size)
        assertTrue("each part fits a link message", sent.all { it.size < 60_000 })
        // Rebuild as the Mac does: each part's numbers and starts are differences, from 0 and from `base`.
        val numbers = ArrayList<Long>(); val starts = ArrayList<Long>(); val lengths = ArrayList<Long>(); val flags = StringBuilder()
        for (p in parts) {
            assertEquals("hitch_ring", p["t"])
            var n = 0L; var s = p["base"] as Long
            @Suppress("UNCHECKED_CAST") val dn = p["n"] as List<Long>
            @Suppress("UNCHECKED_CAST") val ds = p["s"] as List<Long>
            @Suppress("UNCHECKED_CAST") val w = p["w"] as List<Long>
            for (i in dn.indices) { n = if (i == 0) dn[0] else n + dn[i]; s += ds[i]; numbers += n; starts += s; lengths += w[i] }
            flags.append(p["d"] as String)
        }
        // 10 s at 240 frames a second is 2,400 frames: the ring sends the last 10 s of the stroke, End included.
        assertEquals(frames + 1L, numbers.last())
        assertTrue("about 10 s kept: ${numbers.size}", numbers.size in 2390..2410)
        assertEquals((numbers.first()..numbers.last()).toList(), numbers)
        assertEquals(t / 1000, starts.last())
        assertEquals(60_000L, lengths[numbers.indexOf(2000L)])
        assertEquals('0', flags[numbers.indexOf(1998L)]) // 1998 = 9 * 222
        @Suppress("UNCHECKED_CAST") val radio = parts[0]["r"] as List<List<Long>>
        assertTrue("the Wi-Fi once a second: ${radio.size}", radio.size in 9..12 && radio[0].drop(1) == listOf(-55L, 866L, 5180L))
        assertNull("a cancelled stroke sends nothing", tap.written(HitchTap.BEGIN, 0, t, t, true).also { tap.written(HitchTap.CANCEL, 1, t, t, true) })
    }

    /** Bluetooth ink v1 B.2: each frame's Bluetooth offer (taken or not, and how long it took) goes with the stroke's ring. */
    @Test fun eachFramesBluetoothOfferIsSentWithTheStroke() {
        val plain = HitchTap()
        plain.written(HitchTap.BEGIN, 0, 0, 1_000, true)
        val none = decode(plain.written(HitchTap.END, 1, 10_000, 11_000, true)!!)[0]
        assertNull("no payload offered: the ring is as before", none["b"])
        val tap = HitchTap()
        var t = 1_000_000_000L
        tap.written(HitchTap.BEGIN, 0, t, t + 1_000, true)
        for (k in 1..4) {
            t += 4_166_000
            if (k != 2) tap.bluetooth(k, sent = k != 3, startNs = t, endNs = t + 150_000L * k)
            tap.written(HitchTap.SAMPLES, k, t, t + 100_000, true)
        }
        val part = decode(tap.written(HitchTap.END, 5, t + 4_166_000, t + 4_200_000, true)!!)[0]
        assertEquals("010210", part["b"])
        assertEquals(listOf(0L, 150L, 0L, 450L, 600L, 0L), part["bw"])
    }

    @Test fun linkThreadPausesOver8msAreSentWithTheStroke() {
        val tap = HitchTap()
        var t = 5_000_000_000L
        tap.pass(t, parked = false)
        tap.written(HitchTap.BEGIN, 0, t, t, false)
        t += 3_000_000; tap.pass(t, parked = false)
        t += 20_000_000; tap.pass(t, parked = false) // a 20 ms pass
        t += 40_000_000; tap.pass(t, parked = true) // a park is not a pause
        tap.written(HitchTap.SAMPLES, 1, t, t, false)
        val p = decode(tap.written(HitchTap.END, 2, t, t, false)!!)[0]
        @Suppress("UNCHECKED_CAST") val pauses = p["p"] as List<List<Long>>
        assertEquals(listOf(listOf(3_000L, 20_000L)), pauses)
    }

    @Test fun anArmedWriteStallHoldsOneSamplesWriteOnce() {
        org.junit.Assume.assumeTrue(System.getenv("CI") == null) // wall-clock bounds, not meaningful on a shared CI runner
        val tap = HitchTap()
        tap.armWriteStall(30, 10)
        tap.writing(HitchTap.BEGIN, 0, System.nanoTime())
        tap.writing(HitchTap.SAMPLES, 1, System.nanoTime()) // too early
        Thread.sleep(12)
        val a = System.nanoTime(); tap.writing(HitchTap.SAMPLES, 2, a)
        assertTrue("held about 30 ms", (System.nanoTime() - a) / 1_000_000 in 29..80)
        val b = System.nanoTime(); tap.writing(HitchTap.SAMPLES, 3, b)
        assertTrue("only once", (System.nanoTime() - b) / 1_000_000 < 10)
    }
}
