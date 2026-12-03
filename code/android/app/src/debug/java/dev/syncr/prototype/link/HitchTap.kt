package dev.syncr.prototype.link

import android.annotation.SuppressLint
import android.content.ContentProvider
import android.content.ContentValues
import android.content.Context
import android.database.Cursor
import android.net.Uri
import android.net.wifi.WifiManager
import java.util.concurrent.Executors

/**
 * Development builds only (hitch-hunt-v1 H.2): the phone's half of the hitch recorder. The debug source set only, so a release
 * build has none of it. A ring of the last 10 s of live ink writes (frame number, write start and end, whether a datagram went),
 * the link thread's pauses over 8 ms, and the Wi-Fi once a second. At a stroke's End it hands the link thread the stroke's part of
 * the ring as `hitch_ring` control messages (the core does not know the type: a release Mac ignores them, a development Mac joins
 * them to its own record by frame number).
 *
 * Write stamps are taken on the stream's writer thread, around the socket write; [pass] on the link thread, after the pen ring:
 * nothing is added between the touch event and the ring. The pause entries are written before [pauses] counts them, and read
 * after it, so the writer thread sees each one whole.
 */
class HitchTap(private val radio: (() -> IntArray?)? = null) : LinkTap {
    private val cap = 4096
    private val numbers = IntArray(cap)
    private val starts = LongArray(cap)
    private val lengths = IntArray(cap)
    private val datagrams = BooleanArray(cap)
    /** Bluetooth ink v1: per entry, 0 no payload, 1 the carrier took it, 2 it did not; and the offer's length in µs. */
    private val bluetooth = ByteArray(cap)
    private val bluetoothUs = IntArray(cap)
    private var nextBluetooth: Byte = 0
    private var nextBluetoothUs = 0
    private var head = 0L // entries written so far
    private var strokeFrom = -1L

    private val pauseAt = LongArray(256)
    private val pauseLen = LongArray(256)
    @Volatile private var pauses = 0L
    private var lastPass = 0L

    private val radioAt = LongArray(16)
    private val radioVal = Array(16) { IntArray(3) }
    private var radios = 0L
    private var lastRadio = 0L

    /** H.6: one stall of [stallMs] inside a Samples frame's write, [stallAfterMs] after the next stroke's Begin was written. */
    @Volatile private var stallMs = 0
    @Volatile private var stallAfterMs = 0
    private var stallFrom = 0L

    fun armWriteStall(ms: Int, afterMs: Int) { stallAfterMs = afterMs; stallFrom = 0L; stallMs = ms }

    override fun pass(nowNs: Long, parked: Boolean) {
        if (!parked && lastPass != 0L && nowNs - lastPass > PAUSE_NS) {
            val i = (pauses % pauseAt.size).toInt()
            pauseAt[i] = lastPass; pauseLen[i] = nowNs - lastPass; pauses++
        }
        lastPass = nowNs
    }

    override fun writing(body: Int, number: Int, startNs: Long) {
        if (body == BEGIN && stallMs > 0) stallFrom = startNs
        val ms = stallMs
        if (body == SAMPLES && ms > 0 && stallFrom != 0L && startNs - stallFrom >= stallAfterMs * 1_000_000L) {
            stallMs = 0
            Thread.sleep(ms.toLong())
        }
    }

    override fun bluetooth(number: Int, sent: Boolean, startNs: Long, endNs: Long) {
        nextBluetooth = if (sent) 1 else 2
        nextBluetoothUs = ((endNs - startNs) / 1000).toInt()
    }

    override fun written(body: Int, number: Int, startNs: Long, endNs: Long, datagram: Boolean): List<ByteArray>? {
        val i = (head % cap).toInt()
        numbers[i] = number; starts[i] = startNs; lengths[i] = ((endNs - startNs) / 1000).toInt(); datagrams[i] = datagram
        bluetooth[i] = nextBluetooth; bluetoothUs[i] = nextBluetoothUs; nextBluetooth = 0; nextBluetoothUs = 0
        head++
        if (radio != null && endNs - lastRadio > 1_000_000_000L) {
            lastRadio = endNs
            radio.invoke()?.let { r -> val k = (radios % radioAt.size).toInt(); radioAt[k] = endNs; r.copyInto(radioVal[k]); radios++ }
        }
        return when (body) {
            BEGIN -> { strokeFrom = head - 1; null }
            CANCEL -> { strokeFrom = -1; null }
            END -> { val from = strokeFrom; strokeFrom = -1; if (from < 0) null else messages(from, head) }
            else -> null
        }
    }

    /** Entries [from, to) still in the ring and within 10 s of the last, as one or more messages. */
    internal fun messages(from: Long, to: Long): List<ByteArray> {
        val last = starts[((to - 1) % cap).toInt()]
        var first = maxOf(from, to - cap)
        while (first < to && last - starts[(first % cap).toInt()] > KEEP_NS) first++
        if (first >= to) return emptyList()
        val base = starts[(first % cap).toInt()] / 1000
        val parts = ((to - first + PER_PART - 1) / PER_PART).toInt()
        val out = ArrayList<ByteArray>(parts)
        for (p in 0 until parts) {
            val a = first + p * PER_PART
            val b = minOf(to, a + PER_PART)
            val sb = StringBuilder(64 + 16 * (b - a).toInt())
            sb.append("{\"t\":\"hitch_ring\",\"part\":").append(p).append(",\"parts\":").append(parts).append(",\"base\":").append(base)
            // Numbers and write starts as differences from the one before (the first from 0 and from base), write lengths in µs.
            var prevN = 0L; var prevS = base
            val n = StringBuilder(); val s = StringBuilder(); val w = StringBuilder(); val d = StringBuilder()
            val bt = StringBuilder(); val bw = StringBuilder(); var anyBluetooth = false
            for (k in a until b) {
                val i = (k % cap).toInt()
                val num = numbers[i].toLong(); val st = starts[i] / 1000
                if (k > a) { n.append(','); s.append(','); w.append(','); bw.append(',') }
                n.append(if (k == a) num else num - prevN); s.append(st - prevS); w.append(lengths[i]); d.append(if (datagrams[i]) '1' else '0')
                bt.append(('0' + bluetooth[i].toInt())); bw.append(bluetoothUs[i]); if (bluetooth[i].toInt() != 0) anyBluetooth = true
                prevN = num; prevS = st
            }
            sb.append(",\"n\":[").append(n).append("],\"s\":[").append(s).append("],\"w\":[").append(w).append("],\"d\":\"").append(d).append('"')
            // Bluetooth ink v1, only when a payload was offered: per frame 0 none, 1 taken, 2 not taken, and the offer's µs.
            if (anyBluetooth) sb.append(",\"b\":\"").append(bt).append("\",\"bw\":[").append(bw).append(']')
            if (p == 0) {
                val t0 = starts[(first % cap).toInt()]
                val ps = (maxOf(0L, pauses - pauseAt.size) until pauses).map { (it % pauseAt.size).toInt() }.filter { pauseAt[it] + pauseLen[it] >= t0 }
                sb.append(",\"p\":[").append(ps.joinToString(",") { "[${pauseAt[it] / 1000 - base},${pauseLen[it] / 1000}]" }).append(']')
                val rs = (maxOf(0L, radios - radioAt.size) until radios).map { (it % radioAt.size).toInt() }.filter { radioAt[it] >= t0 - 1_000_000_000L }
                sb.append(",\"r\":[").append(rs.joinToString(",") { "[${radioAt[it] / 1000 - base},${radioVal[it][0]},${radioVal[it][1]},${radioVal[it][2]}]" }).append(']')
            }
            sb.append('}')
            val json = sb.toString().toByteArray(Charsets.UTF_8)
            out += byteArrayOf(KIND_CONTROL) + json
        }
        return out
    }

    companion object {
        const val BEGIN = 1
        const val SAMPLES = 2
        const val END = 3
        const val CANCEL = 4
        private const val KIND_CONTROL: Byte = 0x4A
        private const val PAUSE_NS = 8_000_000L
        private const val KEEP_NS = 10_000_000_000L
        private const val PER_PART = 1500L
    }
}

/**
 * Installs [HitchTap] when the debug app starts (declared in the debug manifest only). The Wi-Fi's signal, link speed and
 * frequency are read only while live ink is being written: the tap asks at most once a second, and the read (a system call,
 * kept off the link's threads, on one made at the first ask) answers the next ask. No SSID, address or location.
 */
class HitchTapInstaller : ContentProvider() {
    private class Reading(val atNs: Long, val values: IntArray)

    @Volatile private var latest: Reading? = null
    private val reader by lazy {
        Executors.newSingleThreadExecutor { r -> Thread(r, "syncr-hitch-radio").apply { isDaemon = true; priority = Thread.MIN_PRIORITY } }
    }

    @SuppressLint("MissingPermission")
    @Suppress("DEPRECATION")
    override fun onCreate(): Boolean {
        val app = context?.applicationContext ?: return true
        val wifi = app.getSystemService(Context.WIFI_SERVICE) as? WifiManager
        LinkTaps.tap = HitchTap {
            reader.execute {
                runCatching { wifi?.connectionInfo }.getOrNull()?.let { latest = Reading(System.nanoTime(), intArrayOf(it.rssi, it.linkSpeed, it.frequency)) }
            }
            // A reading from before a pause in writing says nothing about now.
            latest?.takeIf { System.nanoTime() - it.atNs < STALE_NS }?.values
        }
        return true
    }
    override fun query(uri: Uri, p: Array<out String>?, s: String?, a: Array<out String>?, o: String?): Cursor? = null
    override fun getType(uri: Uri): String? = null
    override fun insert(uri: Uri, values: ContentValues?): Uri? = null
    override fun delete(uri: Uri, s: String?, a: Array<out String>?): Int = 0
    override fun update(uri: Uri, values: ContentValues?, s: String?, a: Array<out String>?): Int = 0

    private companion object {
        const val STALE_NS = 3_000_000_000L
    }
}
