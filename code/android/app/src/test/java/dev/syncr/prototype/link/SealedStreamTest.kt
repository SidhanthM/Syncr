package dev.syncr.prototype.link

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.math.BigInteger
import java.security.AlgorithmParameters
import java.security.KeyFactory
import java.security.KeyPair
import java.security.spec.ECGenParameterSpec
import java.security.spec.ECParameterSpec
import java.security.spec.ECPrivateKeySpec
import java.security.spec.X509EncodedKeySpec

/** What goes by Bluetooth against the vectors both apps share (`code/shared/link-v1/sealed-vectors.json`). */
class SealedStreamTest {
    @Suppress("UNCHECKED_CAST")
    private val vectors = plainJson(java.io.File("../../shared/link-v1/sealed-vectors.json").readText()) as Map<String, Any?>
    private fun bytes(hex: Any?) = (hex as String).chunked(2).map { it.toInt(16).toByte() }.toByteArray()
    private val token = vectors["token"] as String
    private val own = KeyFactory.getInstance("EC").run {
        val curve = AlgorithmParameters.getInstance("EC").apply { init(ECGenParameterSpec("secp256r1")) }.getParameterSpec(ECParameterSpec::class.java)
        KeyPair(generatePublic(X509EncodedKeySpec(bytes(vectors["phone_public"]))), generatePrivate(ECPrivateKeySpec(BigInteger(1, bytes(vectors["phone_private"])), curve)))
    }
    @Suppress("UNCHECKED_CAST")
    private fun records(who: String) = (vectors[who] as List<Map<String, Any?>>).map { bytes(it["plain"]) to bytes(it["sealed"]) }

    @Test fun theBytesAreTheVectors() {
        val sent = ByteArrayOutputStream()
        val fromMac = records("mac_sends").fold(bytes(vectors["answer"])) { all, (_, sealed) -> all + sealed }
        val stream = SealedStream.open(ByteArrayInputStream(fromMac), sent, token, own)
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
        val stream = SealedStream.open(ByteArrayInputStream(bytes(vectors["answer"])), sent, token, own)
        sent.reset()
        stream.output.write(ByteArray(SealedStream.MAX_RECORD + 1))
        assertEquals(SealedStream.MAX_RECORD + 1 + 2 * 18, sent.size())
    }

    @Test fun aMacWithoutThePairingIsRefusedAndAChangedRecordEndsIt() {
        val answer = bytes(vectors["answer"])
        val wrong = answer.copyOf().also { it[20] = (it[20] + 1).toByte() }
        val wrongErr = assertThrows(NotPairedException::class.java) { SealedStream.open(ByteArrayInputStream(wrong), ByteArrayOutputStream(), token, own) }
        assertTrue(wrongErr.message?.contains("is not the one this phone is paired with") == true)
        // The Mac hangs up on a phone it does not know (or the radio drops mid-hello): softer wording on EOF.
        val eofErr = assertThrows(NotPairedException::class.java) { SealedStream.open(ByteArrayInputStream(ByteArray(0)), ByteArrayOutputStream(), token, own) }
        assertTrue(eofErr.message?.contains("closed the connection") == true)
        val (_, sealed) = records("mac_sends").first()
        for (at in sealed.indices) {
            val bad = sealed.copyOf().also { it[at] = (it[at].toInt() xor 1).toByte() }
            val stream = SealedStream.open(ByteArrayInputStream(answer + bad), ByteArrayOutputStream(), token, own)
            assertThrows("byte $at", IOException::class.java) { stream.input.read() }
        }
    }

    @Test fun everyConnectionHasKeysOfItsOwn() {
        fun hello() = ByteArrayOutputStream().also { out -> assertThrows(NotPairedException::class.java) { SealedStream.open(ByteArrayInputStream(ByteArray(0)), out, token) } }.toByteArray()
        assertEquals(bytes(vectors["hello"]).size, hello().size)
        assertFalse(hello().contentEquals(hello()))
    }

    @Test fun liveInkIsSealedWriteByWrite() {
        val seal = InkSeal(token, java.lang.Long.parseUnsignedLong(vectors["ink_key"] as String, 16))
        @Suppress("UNCHECKED_CAST")
        for (write in vectors["ink"] as List<Map<String, Any?>>) {
            val payload = bytes(write["payload"])
            val sealed = seal.close(payload)
            assertArrayEquals(bytes(write["write"]), sealed)
            if (payload.isNotEmpty()) assertEquals(payload.size + InkSeal.EXTRA, sealed.size)
        }
    }
}
