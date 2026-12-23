package dev.syncr.prototype.link.android

import android.Manifest
import android.annotation.SuppressLint
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCallback
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothGattDescriptor
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.bluetooth.BluetoothStatusCodes
import android.bluetooth.le.ScanCallback
import android.bluetooth.le.ScanFilter
import android.bluetooth.le.ScanResult
import android.bluetooth.le.ScanSettings
import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.ParcelUuid
import android.os.SystemClock
import androidx.annotation.RequiresApi
import dev.syncr.prototype.link.BLUETOOTH_INK_CHARACTERISTIC
import dev.syncr.prototype.link.BleWriteWatchdog
import dev.syncr.prototype.link.BluetoothInk
import dev.syncr.prototype.link.InkCarrier
import dev.syncr.prototype.link.InkCarrierFactory
import dev.syncr.prototype.link.INK_PAYLOAD_HEAD
import dev.syncr.prototype.link.InkSeal
import dev.syncr.prototype.link.InkSendQueue
import java.util.UUID

/**
 * Bluetooth ink v1 B.2: the phone's Bluetooth LE carrier, in the role the B.0 probe chose (the phone central, writing without
 * response to the Mac, which advertises the connection's own service). No pairing or bonding: each write is sealed ([InkSeal]).
 *
 * Each payload the core hands over is one frame in its compact layout. They wait in an [InkSendQueue]; a write goes twice each
 * connection interval from this carrier's thread, packing every consecutive frame waiting that fits (the first payload whole,
 * then each later frame's own bytes), so nothing is sent twice and the Mac can use every frame in order. Twice, because with one
 * write an interval a write that just misses its radio slot leaves the slot empty, and the Mac may then sleep through the next
 * one (the owner's trial of 2026-11-27 16:42: a fifth of the arrivals 30 ms or more apart). The pen makes about 470 frames a
 * second: gathered so, they are about 23 KB/s. Writes are also paced to a budget (28 KB/s at 2M PHY, which the Mac agrees at
 * connect; half at 1M) and a frame that waited over 40 ms is dropped, so Bluetooth stays fresh or stays out of the way.
 * The link thread only copies and queues ([offer]) and reads [payload]. Dropped or out of range: [payload] goes to 0 and the
 * carrier looks again.
 */
@RequiresApi(33)
@SuppressLint("MissingPermission") // [BleInkCarriers.factory] opens one only with the permissions granted
class BleInkCarrier(
    private val context: Context,
    private val service: UUID,
    private val seal: InkSeal,
    private val log: (String) -> Unit,
    /** What the app shows, whenever it changes (any thread). */
    private val onState: (BluetoothInk) -> Unit = {},
    /** Bluetooth only: the Mac the link runs to, so there is nothing to look for. */
    private val known: BluetoothDevice? = null,
) : InkCarrier {
    private val adapter = context.getSystemService(BluetoothManager::class.java)?.adapter
    private val thread = HandlerThread("syncr-bluetooth").apply { start() }
    private val handler = Handler(thread.looper)
    private val lock = Object()

    @Volatile private var closed = false
    @Volatile override var payload = 0
        private set
    @Volatile private var intervalUnits = 0
    @Volatile private var latency = -1
    private var priorityAsks = 0
    @Volatile private var state = "looking for the Mac"

    /** The state for the log, and the one the app shows for it. */
    private fun report(line: String, shown: BluetoothInk) {
        state = line
        if (!closed) onState(shown)
    }

    // Under [lock].
    private var gatt: BluetoothGatt? = null
    private var data: BluetoothGattCharacteristic? = null
    private var busy = false
    private val queue = InkSendQueue()
    private var writes = 0L
    private var frames = 0L
    private var refused = 0L
    private var refusedFrames = 0L
    private var bytes = 0L
    private var since = 0L
    @Volatile private var phy = 1
    private var scanning = false
    private var mtuPayload = 20
    private var watchdogTask: Runnable? = null
    private val writeWatchdog = BleWriteWatchdog(
        schedule = { delayMs, action ->
            val r = Runnable { action() }
            watchdogTask = r
            handler.postDelayed(r, delayMs)
        },
        cancel = { watchdogTask?.let { handler.removeCallbacks(it); watchdogTask = null } },
        onTimeout = {
            if (!closed) {
                log("bluetooth write callback timed out; resuming")
                next()
            }
        },
    )

    override val status: String
        get() = synchronized(lock) {
            val interval = if (intervalUnits > 0) " interval ${intervalUnits * 1.25} ms" + (if (latency >= 0) " latency $latency" else "") else ""
            val secs = if (since > 0) (SystemClock.elapsedRealtimeNanos() - since) / 1e9 else 0.0
            val rate = if (secs > 1) " ${(bytes / secs / 1000).toInt()} KB/s" else ""
            "bluetooth $state$interval ${phy}M payload $payload writes $writes frames $frames$rate stale ${queue.stale} " +
                "overflow ${queue.overflowed} refused $refusedFrames timeouts ${writeWatchdog.timeouts}"
        }

    override fun offer(bytes: ByteArray, offset: Int, length: Int): Boolean {
        if (payload == 0 || length > payload || length <= INK_PAYLOAD_HEAD) return false
        val copy = bytes.copyOfRange(offset, offset + length)
        val start = synchronized(lock) {
            queue.add(copy, SystemClock.elapsedRealtimeNanos())
            (!busy).also { if (it) busy = true }
        }
        if (start) handler.post { next() }
        return true
    }

    /** On this carrier's thread: the next write, packing the consecutive frames waiting; idle when none wait. */
    private fun next() {
        val pack = synchronized(lock) {
            when (val n = queue.next(SystemClock.elapsedRealtimeNanos(), payload, if (phy == 2) RATE_2M else RATE_1M, gatherNs())) {
                is InkSendQueue.Write -> n
                is InkSendQueue.Wait -> { handler.postDelayed({ next() }, (n.ns / 1_000_000).coerceAtLeast(1)); return }
                InkSendQueue.Empty -> { busy = false; return }
            }
        }
        if (write(pack.bytes)) {
            synchronized(lock) { writes++; frames += pack.count; bytes += pack.bytes.size + InkSeal.EXTRA; if (since == 0L) since = SystemClock.elapsedRealtimeNanos() }
        }
        // Refused (the stack's queue full, or the link going): those frames go by the other paths; try the next ones shortly.
        else { synchronized(lock) { refused++; refusedFrames += pack.count }; handler.postDelayed({ next() }, 4) }
    }

    /** On this carrier's thread: one sealed write, whose callback asks for the next. False when the stack did not take it. */
    private fun write(payload: ByteArray): Boolean {
        val (g, ch) = synchronized(lock) { gatt to data }
        val ok = g != null && ch != null &&
            g.writeCharacteristic(ch, seal.close(payload), BluetoothGattCharacteristic.WRITE_TYPE_NO_RESPONSE) == BluetoothStatusCodes.SUCCESS
        if (ok) writeWatchdog.arm(watchdogMs())
        return ok
    }

    /** Two writes a connection interval (taken as 15 ms until the stack says what it is): never under 3.75 ms apart or over 15. */
    private fun gatherNs(): Long =
        (if (intervalUnits > 0) intervalUnits * 625_000L else 7_500_000L).coerceIn(3_750_000L, 15_000_000L)

    /** Watchdog for a lost `onCharacteristicWrite` callback: ~3 connection intervals (45 to 120 ms). */
    private fun watchdogMs(): Long = (gatherNs() * 6 / 1_000_000L).coerceIn(45L, 120L)

    override fun close() {
        if (closed) return
        closed = true
        payload = 0
        handler.post {
            writeWatchdog.reset()
            stopScan()
            synchronized(lock) { gatt }?.let { runCatching { it.disconnect(); it.close() } }
            synchronized(lock) { gatt = null; data = null }
            thread.quitSafely()
        }
    }

    // ---- Finding the Mac: its service UUID is made for this connection, so the scan finds only the Mac this phone is linked to.

    private val scanCallback = object : ScanCallback() {
        override fun onScanResult(callbackType: Int, result: ScanResult) {
            handler.post { found(result.device) }
        }

        override fun onScanFailed(errorCode: Int) {
            report("scan failed ($errorCode)", BluetoothInk.NOT_FOUND)
            log("bluetooth scan failed: $errorCode")
        }
    }

    private fun scan() {
        if (closed) return
        if (known != null) return found(known)
        val scanner = adapter?.takeIf { it.isEnabled }?.bluetoothLeScanner
        if (scanner == null) { report("Bluetooth is off", BluetoothInk.RADIO_OFF); handler.postDelayed({ scan() }, 10_000); return }
        val filter = ScanFilter.Builder().setServiceUuid(ParcelUuid(service)).build()
        val settings = ScanSettings.Builder().setScanMode(ScanSettings.SCAN_MODE_LOW_LATENCY).build()
        scanner.startScan(listOf(filter), settings, scanCallback)
        scanning = true
        report("looking for the Mac", BluetoothInk.SEARCHING)
        // Not found within 20 s (the Mac's Bluetooth off, or out of range): stop, look again in 10 s.
        handler.postDelayed({ if (scanning && !closed) { stopScan(); report("Mac not found by Bluetooth", BluetoothInk.NOT_FOUND); handler.postDelayed({ scan() }, 10_000) } }, 20_000)
    }

    private fun stopScan() {
        if (!scanning) return
        scanning = false
        runCatching { adapter?.bluetoothLeScanner?.stopScan(scanCallback) }
    }

    private fun found(device: BluetoothDevice) {
        if (closed || synchronized(lock) { gatt } != null) return
        stopScan()
        handler.removeCallbacksAndMessages(null)
        report("connecting", BluetoothInk.SEARCHING)
        val g = device.connectGatt(context, false, callback, BluetoothDevice.TRANSPORT_LE, BluetoothDevice.PHY_LE_1M_MASK, handler)
        synchronized(lock) { gatt = g }
    }

    private fun lost(why: String) {
        writeWatchdog.reset()
        payload = 0
        val g = synchronized(lock) { gatt.also { gatt = null; data = null; busy = false; queue.clear() } }
        phy = 1
        latency = -1
        priorityAsks = 0
        runCatching { g?.close() }
        report(why, BluetoothInk.SEARCHING)
        log("bluetooth $why")
        if (!closed) handler.postDelayed({ scan() }, 1_000)
    }

    private val callback = object : BluetoothGattCallback() {
        override fun onConnectionStateChange(g: BluetoothGatt, status: Int, newState: Int) {
            if (closed) return
            if (newState == BluetoothProfile.STATE_CONNECTED) {
                report("connected", BluetoothInk.SEARCHING)
                g.requestConnectionPriority(BluetoothGatt.CONNECTION_PRIORITY_HIGH)
                // Twice the air rate where both ends take it (the Mac's answer comes in onPhyUpdate).
                g.setPreferredPhy(BluetoothDevice.PHY_LE_2M_MASK, BluetoothDevice.PHY_LE_2M_MASK, BluetoothDevice.PHY_OPTION_NO_PREFERRED)
                g.requestMtu(517)
            } else if (newState == BluetoothProfile.STATE_DISCONNECTED) {
                lost("dropped (status $status)")
            }
        }

        override fun onPhyUpdate(g: BluetoothGatt, txPhy: Int, rxPhy: Int, status: Int) {
            phy = if (txPhy == BluetoothDevice.PHY_LE_2M) 2 else 1
            log("bluetooth phy tx ${txPhy}M rx ${rxPhy}M")
        }

        /** Hidden in the SDK but called by the stack: the connection interval in 1.25 ms units. */
        @Suppress("unused", "UNUSED_PARAMETER")
        fun onConnectionUpdated(g: BluetoothGatt, interval: Int, latency: Int, timeout: Int, status: Int) {
            intervalUnits = interval
            this@BleInkCarrier.latency = latency
            // The Mac asks for a latency of 1 after connecting (it may then skip a slot); ask again for none, twice at most.
            if (latency > 0 && priorityAsks < 2) { priorityAsks++; g.requestConnectionPriority(BluetoothGatt.CONNECTION_PRIORITY_HIGH) }
        }

        override fun onMtuChanged(g: BluetoothGatt, mtu: Int, status: Int) {
            synchronized(lock) { mtuPayload = (mtu - 3).coerceIn(20, 512) }
            g.discoverServices()
        }

        override fun onServicesDiscovered(g: BluetoothGatt, status: Int) {
            val ch = g.getService(service)?.getCharacteristic(UUID.fromString(BLUETOOTH_INK_CHARACTERISTIC))
            if (ch == null) { lost("Mac's service missing"); return }
            synchronized(lock) { data = ch }
            // Subscribing (the Mac never sends anything) is how the Mac hears that this phone left. Ready after it:
            // the stack takes one request at a time. A Mac that offers no subscription still gets the ink.
            val subscribe = ch.getDescriptor(SUBSCRIBE)
            val asked = subscribe != null && g.setCharacteristicNotification(ch, true) &&
                g.writeDescriptor(subscribe, BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE) == BluetoothStatusCodes.SUCCESS
            if (!asked) ready()
        }

        override fun onDescriptorWrite(g: BluetoothGatt, descriptor: BluetoothGattDescriptor, status: Int) {
            if (status != BluetoothGatt.GATT_SUCCESS) log("bluetooth: the Mac took no subscription (status $status)")
            ready()
        }

        /** The Mac withdrew its service (Bluetooth turned off in its settings) or put it back: look again at what it has. */
        override fun onServiceChanged(g: BluetoothGatt) { g.discoverServices() }

        private fun ready() {
            if (closed || synchronized(lock) { gatt } == null) return
            val free = synchronized(lock) { (!busy).also { busy = true } }
            payload = synchronized(lock) { mtuPayload } - InkSeal.EXTRA
            report("ready", BluetoothInk.CONNECTED)
            log("bluetooth ready: payload $payload")
            // The Mac learns that its phone, and no one else, is here while the pen rests. Ink already on its way says the same.
            if (free && !write(ByteArray(0))) handler.postDelayed({ next() }, 4)
        }

        override fun onCharacteristicWrite(g: BluetoothGatt, ch: BluetoothGattCharacteristic, status: Int) {
            if (writeWatchdog.completed()) next()
        }
    }

    private companion object {
        /** The standard descriptor a phone writes to subscribe to a characteristic. */
        val SUBSCRIBE: UUID = UUID.fromString("00002902-0000-1000-8000-00805f9b34fb")

        /**
         * Bytes a second the carrier allows itself. Unpaced, the air carried 26 to 40 KB/s at 2M PHY on the S23 and the owner's
         * Mac (2026-11-27); 1M is taken as half. Compact frames gathered twice an interval need about 23 KB/s.
         */
        const val RATE_1M = 14_000
        const val RATE_2M = 28_000
    }

    init { handler.post { scan() } }
}

/** The factory the app hands the link: a carrier only when the setting is on, the phone can run one and "Nearby devices" is granted. */
object BleInkCarriers {
    /** The permissions the carrier needs (Android 12 and later ask for them as "Nearby devices"). */
    val permissions = arrayOf(Manifest.permission.BLUETOOTH_SCAN, Manifest.permission.BLUETOOTH_CONNECT)

    fun granted(context: Context): Boolean =
        permissions.all { context.checkSelfPermission(it) == PackageManager.PERMISSION_GRANTED }

    /** Phones before Android 13 lack the write call the carrier uses; they stay on Wi-Fi. */
    val supported: Boolean get() = Build.VERSION.SDK_INT >= 33

    fun factory(context: Context, enabled: () -> Boolean, known: () -> BluetoothDevice?, onState: (BluetoothInk) -> Unit): InkCarrierFactory = InkCarrierFactory { service, seal, log ->
        val blocked = when {
            !enabled() -> BluetoothInk.OFF
            !supported -> BluetoothInk.UNSUPPORTED
            !granted(context) -> BluetoothInk.NOT_ALLOWED
            else -> null
        }
        when {
            blocked != null -> { log("bluetooth: $blocked, Wi-Fi only"); onState(blocked); null }
            Build.VERSION.SDK_INT >= 33 -> runCatching { UUID.fromString(service) }.getOrNull()?.let { uuid ->
                BleInkCarrier(context.applicationContext, uuid, seal, log, onState, known())
            }
            else -> null
        }
    }
}
