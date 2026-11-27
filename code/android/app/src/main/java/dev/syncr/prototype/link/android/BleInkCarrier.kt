package dev.syncr.prototype.link.android

import android.Manifest
import android.annotation.SuppressLint
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCallback
import android.bluetooth.BluetoothGattCharacteristic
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
import androidx.annotation.RequiresApi
import dev.syncr.prototype.link.BLUETOOTH_INK_CHARACTERISTIC
import dev.syncr.prototype.link.InkCarrier
import dev.syncr.prototype.link.InkCarrierFactory
import dev.syncr.prototype.link.INK_PAYLOAD_HEADER
import dev.syncr.prototype.link.packInkPayloads
import java.util.UUID

/**
 * Bluetooth ink v1 B.2: the phone's Bluetooth LE carrier, in the role the B.0 probe chose (the phone central, writing without
 * response to the Mac, which advertises the connection's own service). No pairing or bonding.
 *
 * Each payload the core hands over is one frame in the datagram layout. They wait in a queue; one write at a time goes from this
 * carrier's thread, and each write packs every consecutive frame waiting that fits (the first payload's header, then each frame
 * with its length), so nothing is sent twice and the Mac can use every frame in order. A queue that overflows drops the oldest
 * (the Mac then waits for the other paths past that frame). The link thread only copies and queues ([offer]) and reads
 * [payload]. Dropped or out of range: [payload] goes to 0 and the carrier looks again.
 */
@RequiresApi(33)
@SuppressLint("MissingPermission") // [BleInkCarriers.factory] opens one only with the permissions granted
class BleInkCarrier(
    private val context: Context,
    private val service: UUID,
    private val log: (String) -> Unit,
    /** The link status line whenever the state changes (any thread). */
    private val onStatus: (String) -> Unit = {},
) : InkCarrier {
    private val adapter = context.getSystemService(BluetoothManager::class.java)?.adapter
    private val thread = HandlerThread("syncr-bluetooth").apply { start() }
    private val handler = Handler(thread.looper)
    private val lock = Object()

    @Volatile private var closed = false
    @Volatile override var payload = 0
        private set
    @Volatile private var intervalUnits = 0
    @Volatile private var state = "looking for the Mac"
        set(value) { field = value; onStatus(status) }

    // Under [lock].
    private var gatt: BluetoothGatt? = null
    private var data: BluetoothGattCharacteristic? = null
    private var busy = false
    private val queue = ArrayDeque<ByteArray>()
    private var writes = 0L
    private var frames = 0L
    private var dropped = 0L
    private var refused = 0L
    private var scanning = false
    private var mtuPayload = 20

    override val status: String
        get() = synchronized(lock) {
            val interval = if (intervalUnits > 0) " interval ${intervalUnits * 1.25} ms" else ""
            "bluetooth $state$interval payload $payload writes $writes frames $frames dropped $dropped refused $refused"
        }

    override fun offer(bytes: ByteArray, offset: Int, length: Int): Boolean {
        if (payload == 0 || length > payload || length <= INK_PAYLOAD_HEADER) return false
        val copy = bytes.copyOfRange(offset, offset + length)
        val start = synchronized(lock) {
            if (queue.size >= QUEUE) { queue.removeFirst(); dropped++ }
            queue.addLast(copy)
            (!busy).also { if (it) busy = true }
        }
        if (start) handler.post { next() }
        return true
    }

    /** On this carrier's thread: the next write, packing the consecutive frames waiting; idle when none wait. */
    private fun next() {
        val (value, count, g, ch) = synchronized(lock) {
            val (bytes, n) = packInkPayloads(queue, payload) ?: run { busy = false; return }
            Pack(bytes, n, gatt, data)
        }
        val ok = g != null && ch != null &&
            g.writeCharacteristic(ch, value, BluetoothGattCharacteristic.WRITE_TYPE_NO_RESPONSE) == BluetoothStatusCodes.SUCCESS
        if (ok) synchronized(lock) { writes++; frames += count }
        // Refused (the stack's queue full, or the link going): those frames go by the other paths; try the next ones shortly.
        else { synchronized(lock) { refused++; dropped += count }; handler.postDelayed({ next() }, 4) }
    }

    private data class Pack(val value: ByteArray, val count: Int, val gatt: BluetoothGatt?, val data: BluetoothGattCharacteristic?)

    override fun close() {
        if (closed) return
        closed = true
        payload = 0
        handler.post {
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
            state = "scan failed ($errorCode)"
            log("bluetooth scan failed: $errorCode")
        }
    }

    private fun scan() {
        if (closed) return
        val scanner = adapter?.takeIf { it.isEnabled }?.bluetoothLeScanner ?: run { state = "Bluetooth is off"; return }
        val filter = ScanFilter.Builder().setServiceUuid(ParcelUuid(service)).build()
        val settings = ScanSettings.Builder().setScanMode(ScanSettings.SCAN_MODE_LOW_LATENCY).build()
        scanner.startScan(listOf(filter), settings, scanCallback)
        scanning = true
        state = "looking for the Mac"
        // Not found within 20 s (the Mac's Bluetooth off, or out of range): stop, look again in 10 s.
        handler.postDelayed({ if (scanning && !closed) { stopScan(); state = "Mac not found by Bluetooth"; handler.postDelayed({ scan() }, 10_000) } }, 20_000)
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
        state = "connecting"
        val g = device.connectGatt(context, false, callback, BluetoothDevice.TRANSPORT_LE, BluetoothDevice.PHY_LE_1M_MASK, handler)
        synchronized(lock) { gatt = g }
    }

    private fun lost(why: String) {
        payload = 0
        val g = synchronized(lock) { gatt.also { gatt = null; data = null; busy = false; queue.clear() } }
        runCatching { g?.close() }
        state = why
        log("bluetooth $why")
        if (!closed) handler.postDelayed({ scan() }, 1_000)
    }

    private val callback = object : BluetoothGattCallback() {
        override fun onConnectionStateChange(g: BluetoothGatt, status: Int, newState: Int) {
            if (closed) return
            if (newState == BluetoothProfile.STATE_CONNECTED) {
                state = "connected"
                g.requestConnectionPriority(BluetoothGatt.CONNECTION_PRIORITY_HIGH)
                g.requestMtu(517)
            } else if (newState == BluetoothProfile.STATE_DISCONNECTED) {
                lost("dropped (status $status)")
            }
        }

        /** Hidden in the SDK but called by the stack: the connection interval in 1.25 ms units. */
        @Suppress("unused", "UNUSED_PARAMETER")
        fun onConnectionUpdated(g: BluetoothGatt, interval: Int, latency: Int, timeout: Int, status: Int) {
            intervalUnits = interval
            onStatus(this@BleInkCarrier.status)
        }

        override fun onMtuChanged(g: BluetoothGatt, mtu: Int, status: Int) {
            synchronized(lock) { mtuPayload = (mtu - 3).coerceIn(20, 512) }
            g.discoverServices()
        }

        override fun onServicesDiscovered(g: BluetoothGatt, status: Int) {
            val ch = g.getService(service)?.getCharacteristic(UUID.fromString(BLUETOOTH_INK_CHARACTERISTIC))
            if (ch == null) { lost("Mac's service missing"); return }
            synchronized(lock) { data = ch }
            state = "ready"
            payload = synchronized(lock) { mtuPayload }
            log("bluetooth ready: payload $payload")
        }

        override fun onCharacteristicWrite(g: BluetoothGatt, ch: BluetoothGattCharacteristic, status: Int) = next()
    }

    private companion object {
        /** Frames waiting for the radio, at most: about 270 ms of pen at 240 frames a second. */
        const val QUEUE = 64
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

    fun factory(context: Context, enabled: () -> Boolean, onStatus: (String?) -> Unit): InkCarrierFactory = InkCarrierFactory { service, log ->
        val why = when {
            !enabled() -> null.also { onStatus(null) }
            !supported -> "Bluetooth needs Android 13"
            !granted(context) -> "Bluetooth not allowed (Nearby devices): Wi-Fi only"
            context.getSystemService(BluetoothManager::class.java)?.adapter?.isEnabled != true -> "Bluetooth is off: Wi-Fi only"
            else -> ""
        }
        when {
            why == null -> null
            why.isNotEmpty() -> { log(why); onStatus(why); null }
            Build.VERSION.SDK_INT >= 33 -> runCatching { UUID.fromString(service) }.getOrNull()?.let { uuid ->
                BleInkCarrier(context.applicationContext, uuid, log) { onStatus(it) }
            }
            else -> null
        }
    }
}
