package dev.syncr.prototype.link

import java.io.DataInputStream
import java.io.EOFException
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.security.GeneralSecurityException
import java.security.MessageDigest
import java.security.SecureRandom
import javax.crypto.Cipher
import javax.crypto.Mac
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

/** The Mac at the other end does not hold this phone's pairing: another Mac, or one that has forgotten this phone. */
class NotPairedException : IOException("The Mac nearby is not the one this phone is paired with.")

/**
 * The phone's end of a link that goes by Bluetooth (Bluetooth only): sealed with the pairing. Bluetooth LE without bonding can be read by
 * anyone near, so nothing of the link goes in the clear: each end proves it holds the pairing token without sending it, and every byte after
 * that is encrypted under keys made for this connection. The bytes are described, and pinned, in `code/shared/link-v1/sealed-vectors.json`.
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
        private const val TAG = 16
        private val MAGIC = "SYB1".toByteArray()

        /**
         * Opens the phone's end over [input] and [output]: says hello, and checks the Mac's answer. Blocking.
         * Throws [NotPairedException] when the Mac closes instead of answering, or answers without the pairing. [random] is replaced only by tests.
         */
        fun open(input: InputStream, output: OutputStream, token: String, random: ByteArray = ByteArray(16).also(SecureRandom()::nextBytes)): SealedStream {
            output.write(MAGIC + random + hmac(token.toByteArray(), "syncr bluetooth phone".toByteArray(), random))
            output.flush()
            val from = DataInputStream(input)
            val theirs = ByteArray(16)
            val proof = ByteArray(32)
            try { from.readFully(theirs); from.readFully(proof) } catch (_: EOFException) { throw NotPairedException() }
            if (!MessageDigest.isEqual(proof, hmac(token.toByteArray(), "syncr bluetooth mac".toByteArray(), random, theirs))) throw NotPairedException()
            val secret = hmac(random + theirs, token.toByteArray()) // HKDF-SHA256: extract, then one block of expand for each key
            fun key(who: String) = hmac(secret, who.toByteArray(), byteArrayOf(1))
            return SealedStream(from, output, sending = End(key("phone")), receiving = End(key("mac")))
        }

        private fun hmac(key: ByteArray, vararg parts: ByteArray): ByteArray = Mac.getInstance("HmacSHA256").run {
            init(SecretKeySpec(key, algorithm))
            parts.forEach(::update)
            doFinal()
        }
    }
}
