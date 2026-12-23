package dev.syncr.prototype.link

import java.io.DataInputStream
import java.io.EOFException
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.nio.ByteBuffer
import java.security.GeneralSecurityException
import java.security.KeyFactory
import java.security.KeyPair
import java.security.KeyPairGenerator
import java.security.MessageDigest
import java.security.spec.ECGenParameterSpec
import java.security.spec.X509EncodedKeySpec
import javax.crypto.Cipher
import javax.crypto.KeyAgreement
import javax.crypto.Mac
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

/** The Mac at the other end does not hold this phone's pairing: another Mac, or one that has forgotten this phone. */
class NotPairedException(message: String = "The Mac nearby is not the one this phone is paired with.") : IOException(message)

/** The tag AES-GCM ends with. */
private const val TAG = 16

private fun hmac(key: ByteArray, vararg parts: ByteArray): ByteArray = Mac.getInstance("HmacSHA256").run {
    init(SecretKeySpec(key, algorithm))
    parts.forEach(::update)
    doFinal()
}

/**
 * The phone's end of a link that goes by Bluetooth (Bluetooth only): sealed with the pairing. Bluetooth LE without bonding can be read by
 * anyone near, so nothing of the link goes in the clear: each end proves it holds the pairing token without sending it, and every byte after
 * that is encrypted under keys made for this connection from the token and a key pair each end makes for it, so that a token overheard on
 * Wi-Fi does not open what Bluetooth carried. The bytes are described, and pinned, in `code/shared/link-v1/sealed-vectors.json`.
 */
class SealedStream private constructor(input: DataInputStream, output: OutputStream, private val sending: End, private val receiving: End) {
    /** One direction's key and its count of records. */
    private class End(key: ByteArray) {
        private val key = SecretKeySpec(key, "AES")
        private var count = 0L
        fun cipher(mode: Int, length: ByteArray): Cipher = Cipher.getInstance("AES/GCM/NoPadding").apply {
            val nonce = ByteArray(12)
            for (i in 0 until 8) nonce[11 - i] = (count ushr (8 * i)).toByte()
            count++
            init(mode, key, GCMParameterSpec(TAG * 8, nonce))
            updateAAD(length)
        }
    }

    /** What the Mac sends, opened. */
    val input: InputStream = object : InputStream() {
        private var open = ByteArray(0)
        private var at = 0

        /** False at the end of the stream. A record that does not open ends the connection. */
        private fun fill(): Boolean {
            while (at == open.size) {
                val head = ByteArray(2)
                val first = input.read()
                if (first < 0) return false
                head[0] = first.toByte(); head[1] = input.readByte()
                val length = (first shl 8) or (head[1].toInt() and 255)
                if (length !in 1..MAX_RECORD) throw IOException("sealed record of $length bytes")
                val record = ByteArray(length + TAG).also(input::readFully)
                open = try { receiving.cipher(Cipher.DECRYPT_MODE, head).doFinal(record) } catch (_: GeneralSecurityException) { throw IOException("sealed record does not open") }
                at = 0
            }
            return true
        }

        override fun read(): Int = if (fill()) open[at++].toInt() and 255 else -1

        override fun read(b: ByteArray, off: Int, len: Int): Int {
            if (len == 0) return 0
            if (!fill()) return -1
            val n = minOf(len, open.size - at)
            open.copyInto(b, off, at, at + n)
            at += n
            return n
        }

        override fun available(): Int = open.size - at
    }

    /** What the phone sends, sealed: each write goes as whole records in one write below. */
    val output: OutputStream = object : OutputStream() {
        override fun write(b: Int) = write(byteArrayOf(b.toByte()), 0, 1)

        override fun write(b: ByteArray, off: Int, len: Int) {
            var from = off
            while (from < off + len) {
                val n = minOf(MAX_RECORD, off + len - from)
                val record = ByteArray(2 + n + TAG)
                record[0] = (n ushr 8).toByte(); record[1] = n.toByte()
                sending.cipher(Cipher.ENCRYPT_MODE, record.copyOf(2)).doFinal(b, from, n, record, 2)
                output.write(record)
                from += n
            }
        }

        override fun flush() = output.flush()
    }

    companion object {
        const val MAX_RECORD = 16_384
        private val MAGIC = "SYB1".toByteArray()

        /**
         * Opens the phone's end over [input] and [output]: says hello, and checks the Mac's answer. Blocking.
         * Throws [NotPairedException] when the Mac closes instead of answering, or answers without the pairing. [own]: this connection's key pair,
         * given only by tests.
         */
        fun open(
            input: InputStream, output: OutputStream, token: String,
            own: KeyPair = KeyPairGenerator.getInstance("EC").run { initialize(ECGenParameterSpec("secp256r1")); generateKeyPair() },
        ): SealedStream {
            val mine = own.public.encoded
            output.write(MAGIC + mine + hmac(token.toByteArray(), "syncr bluetooth phone".toByteArray(), mine))
            output.flush()
            val from = DataInputStream(input)
            val theirs = ByteArray(mine.size)
            val proof = ByteArray(32)
            try { from.readFully(theirs); from.readFully(proof) } catch (_: EOFException) {
                throw NotPairedException("The Mac nearby closed the connection. It may not be paired with this phone.")
            }
            if (!MessageDigest.isEqual(proof, hmac(token.toByteArray(), "syncr bluetooth mac".toByteArray(), mine, theirs))) throw NotPairedException()
            val shared = KeyAgreement.getInstance("ECDH").run {
                init(own.private)
                doPhase(KeyFactory.getInstance("EC").generatePublic(X509EncodedKeySpec(theirs)), true)
                generateSecret()
            }
            val secret = hmac(mine + theirs, shared, token.toByteArray()) // HKDF-SHA256: extract, then one block of expand for each key
            fun key(who: String) = hmac(secret, who.toByteArray(), byteArrayOf(1))
            return SealedStream(from, output, sending = End(key("phone")), receiving = End(key("mac")))
        }
    }
}

/**
 * Seals the live ink this phone sends by Bluetooth, beside Wi-Fi or alone, so that no one near can read it and the Mac takes it from no one else.
 * Each write is sealed on its own, because the radio may drop one. A connection's [key] gets one of these, however often its carrier is opened
 * again: with the count started over, two writes under one count would give each other away.
 */
class InkSeal(token: String, key: Long) {
    private val secret = SecretKeySpec(
        hmac(hmac(ByteBuffer.allocate(KEY).putLong(key).array(), token.toByteArray()), "ink".toByteArray(), byteArrayOf(1)), "AES",
    )
    private var count = 0

    /** The write that carries [payload]; with nothing in it, it says that this phone is there. */
    @Synchronized fun close(payload: ByteArray): ByteArray {
        val head = ByteBuffer.allocate(4).putInt(++count).array()
        val from = minOf(KEY, payload.size)
        return Cipher.getInstance("AES/GCM/NoPadding").run {
            init(Cipher.ENCRYPT_MODE, secret, GCMParameterSpec(TAG * 8, ByteArray(8) + head))
            head + doFinal(payload, from, payload.size - from)
        }
    }

    companion object {
        /** The connection's key in front of every payload, which a write leaves out: the Mac knows it. */
        private const val KEY = 8

        /** How much longer a write is than its payload. */
        const val EXTRA = 4 + TAG - KEY
    }
}
