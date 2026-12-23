package dev.syncr.prototype.link

import dev.syncr.core.LinkMessage
import java.io.ByteArrayInputStream
import java.io.EOFException
import java.io.File
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

class WireTest {
    private fun hex(s: String) = ByteArray(s.length / 2) { s.substring(it * 2, it * 2 + 2).toInt(16).toByte() }

    private fun header(n: Long) = byteArrayOf((n ushr 24).toByte(), (n ushr 16).toByte(), (n ushr 8).toByte(), n.toByte())

    private fun refused(bytes: ByteArray) {
        try {
            Wire.read(ByteArrayInputStream(bytes))
            fail("expected a protocol error")
        } catch (_: LinkProtocolException) { }
    }

    @Test fun frameAndReadRoundTrip() {
        val message = LinkMessage.Ping(1, 2).encode()
        val framed = Wire.frame(message)
        assertEquals(message.size + 4, framed.size)
        assertArrayEquals(message, Wire.read(ByteArrayInputStream(framed)))
    }

    @Test fun lengthLimitsAreEnforcedBeforeAllocating() {
        refused(header(0) + byteArrayOf(0x4A))
        refused(header(65_537))
        refused(header(0xFFFF_FFFFL))
        refused(header(Int.MAX_VALUE.toLong()))
        // The largest message is fine.
        val biggest = ByteArray(65_536).also { it[0] = Wire.KIND_FILE.toByte() }
        assertEquals(65_536, Wire.read(ByteArrayInputStream(Wire.frame(biggest))).size)
        try { Wire.frame(ByteArray(65_537)); fail() } catch (_: IllegalArgumentException) { }
        try { Wire.frame(ByteArray(0)); fail() } catch (_: IllegalArgumentException) { }
    }

    @Test fun unknownKindClosesTheConnection() {
        refused(header(2) + byteArrayOf(0x51, 0))
        refused(header(1) + byteArrayOf(0))
    }

    @Test fun truncatedInputIsEndOfStreamNotACrash() {
        for (bytes in listOf(byteArrayOf(), byteArrayOf(0, 0), header(10) + byteArrayOf(0x4A, 1))) {
            try { Wire.read(ByteArrayInputStream(bytes)); fail() } catch (_: EOFException) { }
        }
    }

    @Test fun knownKindsOtherThanControlPass() {
        for (kind in listOf(Wire.KIND_PREVIEW, Wire.KIND_STROKE, Wire.KIND_FILE)) {
            val m = byteArrayOf(kind.toByte(), 1, 2, 3)
            assertArrayEquals(m, Wire.read(ByteArrayInputStream(Wire.frame(m))))
        }
    }

    @Test fun fileChunkLayoutAndLimits() {
        val chunk = Wire.fileChunk(0xFFFF_FFFFL, 0x0102_0304L, byteArrayOf(9, 8, 7))
        assertArrayEquals(byteArrayOf(0x46, -1, -1, -1, -1, 1, 2, 3, 4, 9, 8, 7), chunk)
        val parsed = Wire.parseFileChunk(chunk)
        assertEquals(0xFFFF_FFFFL, parsed.transfer)
        assertEquals(0x0102_0304L, parsed.index)
        assertArrayEquals(byteArrayOf(9, 8, 7), parsed.data)
        val full = Wire.fileChunk(1, 0, ByteArray(Wire.FILE_CHUNK_DATA))
        assertEquals(Wire.FILE_HEADER + 65_000, full.size)
        assertTrue(full.size <= Wire.MAX_MESSAGE)
        try { Wire.fileChunk(1, 0, ByteArray(65_001)); fail() } catch (_: IllegalArgumentException) { }
        try { Wire.fileChunk(1, 0, ByteArray(0)); fail() } catch (_: IllegalArgumentException) { }
        try { Wire.parseFileChunk(full.copyOf(Wire.FILE_HEADER)); fail() } catch (_: LinkProtocolException) { }
        try { Wire.parseFileChunk(byteArrayOf(0x46, 0, 0)); fail() } catch (_: LinkProtocolException) { }
        try { Wire.parseFileChunk(ByteArray(Wire.FILE_HEADER + 65_001).also { it[0] = 0x46 }); fail() } catch (_: LinkProtocolException) { }
    }

    /** The core's own reader refuses bad input and is tested there; this door must turn its refusal into the link's own error. */
    @Test fun aMessageTheCoreRefusesIsAProtocolError() {
        for (bytes in listOf(byteArrayOf(0x4A) + "{\"t\":".toByteArray(), byteArrayOf(0x50, 1))) {
            try { Messages.parse(bytes); fail("accepted") } catch (_: LinkProtocolException) { }
        }
    }

    @Test fun limitsComeFromTheCore() {
        val l = Messages.limits
        assertEquals(l.maxMessage.toInt(), Wire.MAX_MESSAGE)
        assertEquals(l.fileChunkData.toInt(), Wire.FILE_CHUNK_DATA)
        assertEquals(l.fileHeader.toInt(), Wire.FILE_HEADER)
        assertEquals(l.maxFileBytes.toLong(), Wire.MAX_FILE_BYTES)
        assertEquals(2, l.version) // both apps speak the version the core publishes
        assertEquals(4800.0, l.referenceWidth, 0.0)
        assertEquals(l.pointerBound, POINTER_BOUND, 0.0)
        // The contract's datagram size, which the core's tests only bound.
        assertEquals(1400, l.maxDatagram.toInt())
    }

    @Test fun randomBytesNeverCrashTheParser() {
        val random = java.util.Random(7)
        repeat(2000) {
            val bytes = ByteArray(random.nextInt(200) + 1).also { random.nextBytes(it) }
            bytes[0] = Wire.KIND_CONTROL.toByte()
            try { Messages.parse(bytes) } catch (_: LinkProtocolException) { }
            try { Wire.read(ByteArrayInputStream(bytes)) } catch (_: LinkProtocolException) { } catch (_: EOFException) { }
        }
    }

    // ---- the shared vectors ----

    private fun sharedVectors(name: String): List<Map<*, *>> =
        (plainJson(File("../../shared/link-v0/$name").readText())["vectors"] as List<*>).map { it as Map<*, *> }

    private val vectors by lazy { sharedVectors("vectors.json") }

    /** That the generated binding reads and writes the shared bytes unchanged. What each field means is the core's tests' to check. */
    @Test fun theSharedVectorsReadAndWriteBackByteForByte() {
        val v1 = sharedVectors("vectors-v1.json")
        assertTrue(vectors.size >= 20)
        assertTrue(v1.size >= 45)
        for (v in vectors + v1) {
            val name = v["name"] as String
            val framed = hex(v["framed_hex"] as String)
            val message = Wire.read(ByteArrayInputStream(framed))
            // The frame is exactly one message.
            assertEquals(name, framed.size, message.size + 4)
            if (v.containsKey("json")) {
                val parsed = Messages.parse(message) ?: throw AssertionError("$name did not parse")
                // Byte for byte what the phone's writer made.
                assertArrayEquals(name, framed, Wire.frame(parsed.encode()))
            } else {
                val chunk = Wire.parseFileChunk(message)
                assertEquals((v["transfer"] as Long), chunk.transfer)
                assertEquals((v["index"] as Long), chunk.index)
                assertArrayEquals(hex(v["data_hex"] as String), chunk.data)
                assertArrayEquals(message, Wire.fileChunk(chunk.transfer, chunk.index, chunk.data))
            }
        }
    }

    // ---- the phone's own writer for `pointer` (PointerWire) ----

    private fun assertPointerSame(seq: Long, dx: Double, dy: Double, sx: Double, sy: Double, buttons: Int, click: Int, se: Boolean, ts: Long?,
        ax: Double? = null, ay: Double? = null) {
        val core = LinkMessage.Pointer(seq, dx, dy, sx, sy, buttons, click, se, ts, ax, ay)
        val mine = PointerWire.encode(core)
        assertArrayEquals("$core", core.encode(), mine)
        // The decoder refuses a packet outside the bound (the Mac does too); the bytes still have to match the encoder's.
        if (listOf(dx, dy, sx, sy).all { Math.abs(it) <= 2048.0 }) assertEquals(core, Messages.parse(mine) as LinkMessage.Pointer)
    }

    @Test fun pointerWriterMatchesTheCore() {
        val values = listOf(0.0, -0.0, 1.0, -1.0, 0.5, -1.25, 9.0, 2048.0, -2048.0, 2047.999, 0.1, 0.3, 1.0 / 3, 123.456789, 1e-3, 1e-5, 1.5e-5, 1e-6, 1.5e-7, 1e-10,
            0.30000001192092896, 0.1f.toDouble(), -7.5f.toDouble(), 100.0, 1234567.0, 1e15, 1e16, 1.5e16, 123456789012345678.0)
        var seq = 0L
        for (v in values) for (w in listOf(0.0, v, -v)) {
            assertPointerSame(++seq, v, w, w, v, 0, 0, false, null)
        }
        for (buttons in 0..1) for (click in 0..3) for (se in listOf(false, true)) for (ts in listOf(null, 0L, 123456L, 1_700_000_000_123L)) {
            assertPointerSame(7, -1.25, 9.0, 0.0, 2.5, buttons, click, se, ts)
        }
        // The pen: a place across and down the screen, five decimals at most, with no motion.
        for (a in listOf(0.0, 1.0, 0.25, 0.98765, 0.00001, 1.0 / 3, 0.5)) for (b in listOf(0.0, 1.0, 0.98765, 0.1)) for (buttons in 0..1) {
            assertPointerSame(5, 0.0, 0.0, 0.0, 0.0, buttons, 0, false, 123457L, a, b)
        }
        for (seq2 in listOf(1L, 9L, 10L, 4294967295L, 4294967296L, Long.MAX_VALUE)) assertPointerSame(seq2, 1.0, 2.0, 3.0, 4.0, 1, 3, true, 99L)
        val rng = java.util.Random(11)
        repeat(3000) {
            val scale = Math.pow(10.0, rng.nextInt(14) - 9.0)
            fun r() = (rng.nextDouble() * 2 - 1) * scale * 2048
            assertPointerSame((rng.nextLong() ushr 20) + 1, r(), r(), r(), r(), rng.nextInt(2), rng.nextInt(4), rng.nextBoolean(), if (rng.nextBoolean()) rng.nextLong() ushr 20 else null)
        }
    }

    @Test fun pointerWriterMatchesTheSharedVectors() {
        val pointers = (vectors + sharedVectors("vectors-v1.json")).filter { (it["json"] as? Map<*, *>)?.get("t") == "pointer" }
        assertTrue(pointers.size >= 5)
        assertTrue("the pen's packet is among them", pointers.any { (it["json"] as Map<*, *>).containsKey("ax") })
        for (v in pointers) {
            val json = v["json"] as Map<*, *>
            fun d(k: String) = (json[k] as Number).toDouble()
            val mine = PointerWire.encode((json["seq"] as Number).toLong(), d("dx"), d("dy"), d("sx"), d("sy"), (json["buttons"] as Number).toLong(),
                (json["click"] as Number).toLong(), json["se"] == true, (json["ts"] as? Number)?.toLong(), (json["ax"] as? Number)?.toDouble(), (json["ay"] as? Number)?.toDouble())
            val framed = hex(v["framed_hex"] as String)
            assertArrayEquals(v["name"] as String, framed.copyOfRange(4, framed.size), mine)
        }
    }

    @Test fun pointerWriterRefusesANumberThatIsNotFinite() {
        try { PointerWire.encode(1, Double.NaN, 0.0, 0.0, 0.0, 0, 0, false, null); fail() } catch (_: IllegalArgumentException) { }
        try { PointerWire.encode(1, 0.0, Double.POSITIVE_INFINITY, 0.0, 0.0, 0, 0, false, null); fail() } catch (_: IllegalArgumentException) { }
    }

    // ---- the parts that stay native (vectors-binary.json) ----

    private fun binaryVectors() = plainJson(File("../../shared/link-v0/vectors-binary.json").readText())

    private fun list(key: String) = (binaryVectors()[key] as List<*>).map { it as Map<*, *> }

    @Test fun fileChunksMatchTheBinaryVectors() {
        for (v in list("file_chunks")) {
            val name = v["name"] as String
            val message = hex(v["message_hex"] as String)
            val data = hex(v["data_hex"] as String)
            // Neither side takes a chunk with no data, as the core judges it.
            if (data.isEmpty()) { try { Wire.parseFileChunk(message); fail(name) } catch (_: LinkProtocolException) { }; continue }
            assertArrayEquals(name, message, Wire.fileChunk(v["transfer"] as Long, v["index"] as Long, data))
            val parsed = Wire.parseFileChunk(message)
            assertEquals(name, v["transfer"] as Long, parsed.transfer)
            assertEquals(name, v["index"] as Long, parsed.index)
            assertArrayEquals(name, data, parsed.data)
        }
        for (v in list("bad_chunks")) {
            val message = hex(v["message_hex"] as String) + ByteArray(((v["extra_data_bytes"] as? Long) ?: 0L).toInt())
            try { Wire.parseFileChunk(message); fail(v["name"] as String) } catch (_: LinkProtocolException) { }
        }
    }
}
