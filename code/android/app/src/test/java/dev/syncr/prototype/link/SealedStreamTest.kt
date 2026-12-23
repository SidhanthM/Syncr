package dev.syncr.prototype.link

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Test
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.IOException

/** The sealed Bluetooth stream against the vectors both apps share (`code/shared/link-v1/sealed-vectors.json`). */
class SealedStreamTest {
    @Suppress("UNCHECKED_CAST")
    private val vectors = plainJson(java.io.File("../../shared/link-v1/sealed-vectors.json").readText()) as Map<String, Any?>
    private fun bytes(hex: Any?) = (hex as String).chunked(2).map { it.toInt(16).toByte() }.toByteArray()
    private val token = vectors["token"] as String
    private val random = bytes(vectors["phone_random"])
    @Suppress("UNCHECKED_CAST")
    private fun records(who: String) = (vectors[who] as List<Map<String, Any?>>).map { bytes(it["plain"]) to bytes(it["sealed"]) }

    @Test fun theBytesAreTheVectors() {
        val sent = ByteArrayOutputStream()
        val fromMac = records("mac_sends").fold(bytes(vectors["answer"])) { all, (_, sealed) -> all + sealed }
        val stream = SealedStream.open(ByteArrayInputStream(fromMac), sent, token, random)
        assertArrayEquals(bytes(vectors["hello"]), sent.toByteArray())
        for ((plain, sealed) in records("phone_sends")) {
            sent.reset()
            stream.output.write(plain)
            assertArrayEquals(sealed, sent.toByteArray())
        }
        val expected = records("mac_sends").fold(ByteArray(0)) { all, (plain, _) -> all + plain }
        assertArrayEquals(expected, stream.input.readBytes())
    }

    @Test fun aLongWriteGoesAsSeveralRecords() {
        val sent = ByteArrayOutputStream()
        val stream = SealedStream.open(ByteArrayInputStream(bytes(vectors["answer"])), sent, token, random)
        sent.reset()
        stream.output.write(ByteArray(SealedStream.MAX_RECORD + 1))
        assertEquals(SealedStream.MAX_RECORD + 1 + 2 * 18, sent.size())
    }

    @Test fun aMacWithoutThePairingIsRefusedAndAChangedRecordEndsIt() {
        val answer = bytes(vectors["answer"])
        val wrong = answer.copyOf().also { it[20] = (it[20] + 1).toByte() }
        assertThrows(NotPairedException::class.java) { SealedStream.open(ByteArrayInputStream(wrong), ByteArrayOutputStream(), token, random) }
        // The Mac hangs up on a phone it does not know.
        assertThrows(NotPairedException::class.java) { SealedStream.open(ByteArrayInputStream(ByteArray(0)), ByteArrayOutputStream(), token, random) }
        val (_, sealed) = records("mac_sends").first()
        for (at in sealed.indices) {
            val bad = sealed.copyOf().also { it[at] = (it[at].toInt() xor 1).toByte() }
            val stream = SealedStream.open(ByteArrayInputStream(answer + bad), ByteArrayOutputStream(), token, random)
            assertThrows("byte $at", IOException::class.java) { stream.input.read() }
        }
    }
}
