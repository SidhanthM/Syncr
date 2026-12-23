package dev.syncr.prototype.link

import dev.syncr.core.LinkMessage

/**
 * Writes one message, `pointer`, without calling the core: trackpad packets are a live path and a JNA crossing per packet
 * adds work there. The bytes are what the core's encoder writes (`link/wire.rs`, `M::Pointer`): key order `t v seq dx dy sx sy buttons
 * click`, then `se` only when true, then `ts`, `ax` and `ay` only when present; numbers as serde_json writes them (`9.0`, `-1.25`, `1e-7`, `1e+16`).
 * WireTest compares the two on a spread of packets. Every other message goes through the core.
 */
object PointerWire {
    private const val PREFIX = "J{\"t\":\"pointer\",\"v\":1,\"seq\":"
    private val head = PREFIX.toByteArray(Charsets.US_ASCII).also { it[0] = Wire.KIND_CONTROL.toByte() }
    private val dxKey = ",\"dx\":".toByteArray(Charsets.US_ASCII)
    private val dyKey = ",\"dy\":".toByteArray(Charsets.US_ASCII)
    private val sxKey = ",\"sx\":".toByteArray(Charsets.US_ASCII)
    private val syKey = ",\"sy\":".toByteArray(Charsets.US_ASCII)
    private val buttonsKey = ",\"buttons\":".toByteArray(Charsets.US_ASCII)
    private val clickKey = ",\"click\":".toByteArray(Charsets.US_ASCII)
    private val seKey = ",\"se\":true".toByteArray(Charsets.US_ASCII)
    private val tsKey = ",\"ts\":".toByteArray(Charsets.US_ASCII)
    private val axKey = ",\"ax\":".toByteArray(Charsets.US_ASCII)
    private val ayKey = ",\"ay\":".toByteArray(Charsets.US_ASCII)

    fun encode(m: LinkMessage.Pointer): ByteArray = encode(m.seq.toLong(), m.dx, m.dy, m.sx, m.sy, m.buttons.toLong(), m.click.toLong(), m.scrollEnd, m.ts?.toLong(), m.ax, m.ay)

    /** Throws [IllegalArgumentException] for a number that is not finite, as the core's encoder refuses it. */
    fun encode(seq: Long, dx: Double, dy: Double, sx: Double, sy: Double, buttons: Long, click: Long, scrollEnd: Boolean, ts: Long?,
        ax: Double? = null, ay: Double? = null): ByteArray {
        require(dx.isFinite() && dy.isFinite() && sx.isFinite() && sy.isFinite() && ax?.isFinite() != false && ay?.isFinite() != false) { "cannot encode Pointer: a number is not finite" }
        val b = ByteArray(512) // a packet is under 300 bytes
        System.arraycopy(head, 0, b, 0, head.size)
        var n = long(b, head.size, seq)
        n = number(b, n, dxKey, dx)
        n = number(b, n, dyKey, dy)
        n = number(b, n, sxKey, sx)
        n = number(b, n, syKey, sy)
        n = put(b, n, buttonsKey); n = long(b, n, buttons)
        n = put(b, n, clickKey); n = long(b, n, click)
        if (scrollEnd) n = put(b, n, seKey)
        if (ts != null) { n = put(b, n, tsKey); n = long(b, n, ts) }
        if (ax != null) n = number(b, n, axKey, ax)
        if (ay != null) n = number(b, n, ayKey, ay)
        b[n++] = '}'.code.toByte()
        return b.copyOf(n)
    }

    private fun put(b: ByteArray, at: Int, bytes: ByteArray): Int { System.arraycopy(bytes, 0, b, at, bytes.size); return at + bytes.size }

    private fun number(b: ByteArray, at: Int, key: ByteArray, v: Double) = double(b, put(b, at, key), v)

    private fun long(buf: ByteArray, at: Int, v: Long): Int {
        if (v == Long.MIN_VALUE) return ascii(buf, at, v.toString())
        var n = at
        var x = v
        if (x < 0) { buf[n++] = '-'.code.toByte(); x = -x }
        var digits = 1
        var t = x
        while (t >= 10) { t /= 10; digits++ }
        var i = n + digits - 1
        do { buf[i--] = ('0'.code + (x % 10).toInt()).toByte(); x /= 10 } while (x > 0)
        return n + digits
    }

    private fun ascii(buf: ByteArray, at: Int, s: String): Int {
        for (i in s.indices) buf[at + i] = s[i].code.toByte()
        return at + s.length
    }

    /** serde_json's (ryu's) text for a finite double: shortest digits, plain between 1e-5 and 1e16, else `1.5e-7` or `1e+16`. */
    private fun double(buf: ByteArray, at: Int, v: Double): Int {
        if (v == 0.0) return ascii(buf, at, if (1.0 / v < 0) "-0.0" else "0.0")
        // Whole values the pad commonly sends need no formatting round trip.
        if (v == Math.rint(v) && Math.abs(v) < 1e15) {
            val n = long(buf, at, v.toLong())
            buf[n] = '.'.code.toByte(); buf[n + 1] = '0'.code.toByte()
            return n + 2
        }
        val s = java.lang.Double.toString(Math.abs(v))
        val e = s.indexOf('E')
        val mantissa = if (e < 0) s else s.substring(0, e)
        val exp = if (e < 0) 0 else s.substring(e + 1).toInt()
        val dot = mantissa.indexOf('.')
        val all = mantissa.substring(0, dot) + mantissa.substring(dot + 1)
        // value = 0.<digits> x 10^kk once leading and trailing zeros are gone.
        var lead = 0
        while (lead < all.length - 1 && all[lead] == '0') lead++
        var end = all.length
        while (end > lead + 1 && all[end - 1] == '0') end--
        val digits = all.substring(lead, end)
        val kk = dot + exp - lead
        val sb = StringBuilder(32)
        if (v < 0) sb.append('-')
        val len = digits.length
        when {
            kk in len..16 -> { sb.append(digits); repeat(kk - len) { sb.append('0') }; sb.append(".0") }
            kk in 1..16 -> sb.append(digits, 0, kk).append('.').append(digits, kk, len)
            kk in -4..0 -> { sb.append("0."); repeat(-kk) { sb.append('0') }; sb.append(digits) }
            else -> { sb.append(digits[0]); if (len > 1) sb.append('.').append(digits, 1, len); sb.append('e').append(if (kk > 1) "+" else "").append(kk - 1) }
        }
        return ascii(buf, at, sb.toString())
    }
}
