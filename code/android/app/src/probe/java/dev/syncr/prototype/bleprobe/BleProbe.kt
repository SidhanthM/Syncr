package dev.syncr.prototype.bleprobe

import android.annotation.SuppressLint
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCallback
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothGattDescriptor
import android.bluetooth.BluetoothGattServer
import android.bluetooth.BluetoothGattServerCallback
import android.bluetooth.BluetoothGattService
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.bluetooth.BluetoothServerSocket
import android.bluetooth.BluetoothSocket
import android.bluetooth.BluetoothStatusCodes
import android.bluetooth.le.AdvertiseCallback
import android.bluetooth.le.AdvertiseData
import android.bluetooth.le.AdvertiseSettings
import android.bluetooth.le.ScanCallback
import android.bluetooth.le.ScanFilter
import android.bluetooth.le.ScanResult
import android.bluetooth.le.ScanSettings
import android.content.Context
import android.net.wifi.WifiManager
import android.os.ParcelUuid
import android.os.SystemClock
import androidx.annotation.RequiresApi
import java.io.OutputStream
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetSocketAddress
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.UUID
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.locks.LockSupport

/**
 * Bluetooth ink v1, B.0 spike (development builds only, throwaway). The phone sends 60-byte stamped packets at
 * 240 a second for 60 s by Bluetooth LE in one of four modes, and the same packets by UDP over Wi-Fi to the Mac
 * probe (code/shared/ble-probe), which measures the arrival gaps of both. Not product code: nothing here is used by
 * the app, and release builds do not contain it.
 */
object Probe {
    val SERVICE: UUID = UUID.fromString("5c1d0000-7e4f-4b8a-9c1e-53796e637201")
    val DATA: UUID = UUID.fromString("5c1d0001-7e4f-4b8a-9c1e-53796e637201")
    val PSM: UUID = UUID.fromString("5c1d0002-7e4f-4b8a-9c1e-53796e637201")
    val ADDR: UUID = UUID.fromString("5c1d0003-7e4f-4b8a-9c1e-53796e637201")
    val CCCD: UUID = UUID.fromString("00002902-0000-1000-8000-00805f9b34fb")
    const val SIZE = 60
    const val RATE_HZ = 240
    const val SECONDS = 60
    const val QUEUE = 64
}

/** The phone's role and transport; the Mac probe is started with the same name. */
enum class Mode(val id: Int, val label: String, val peripheral: Boolean, val l2cap: Boolean) {
    P_NOTIFY(1, "p-notify", true, false),
    P_L2CAP(2, "p-l2cap", true, true),
    C_WRITE(3, "c-write", false, false),
    C_L2CAP(4, "c-l2cap", false, true),
}

/** Packet layout, little endian (the Mac probe reads the same): see code/shared/ble-probe/README.md. */
private class Packets(private val mode: Mode, private val wifiMhz: Int) {
    @Volatile var intervalUnits = 0
    @Volatile var payload = 0
    val dropped = AtomicInteger()

    fun make(kind: Int, path: Int, seq: Int, genUs: Long, total: Int): ByteArray {
        val b = ByteBuffer.allocate(Probe.SIZE).order(ByteOrder.LITTLE_ENDIAN)
        b.putShort(0x5359).put(kind.toByte()).put(path.toByte()).put(mode.id.toByte()).put(0)
        b.putShort(intervalUnits.toShort()).putInt(seq).putLong(genUs).putLong(0L)
        b.putInt(dropped.get()).putShort(wifiMhz.toShort()).putShort(payload.toShort()).putInt(total)
        return b.array()
    }

    companion object {
        fun stampSend(p: ByteArray) {
            ByteBuffer.wrap(p).order(ByteOrder.LITTLE_ENDIAN).putLong(20, nowUs())
        }
        fun nowUs() = SystemClock.elapsedRealtimeNanos() / 1000
    }
}

/** One Bluetooth way to send a packet. [offer] never blocks the tick thread; a full queue drops and counts. */
private interface Carrier {
    fun offer(p: ByteArray)
    fun close()
}

/**
 * GATT notification or write-without-response: one outstanding operation at a time, the next on its callback. Each
 * operation carries every waiting packet that fits the link's payload (the product would pack frames the same way).
 */
private class GattCarrier(private val packets: Packets, private val send: (ByteArray) -> Int) : Carrier {
    private val lock = Object()
    private val queue = ArrayDeque<ByteArray>()
    private var busy = false

    override fun offer(p: ByteArray) {
        val batch = synchronized(lock) {
            if (queue.size >= Probe.QUEUE) packets.dropped.incrementAndGet() else queue.addLast(p)
            if (busy) return
            busy = true
            take()
        }
        go(batch)
    }

    /** Called from the stack's callback when the last operation is done. */
    fun sent() {
        val batch = synchronized(lock) { take().also { if (it == null) busy = false } } ?: return
        go(batch)
    }

    private fun take(): List<ByteArray>? {
        if (queue.isEmpty()) return null
        val fit = (packets.payload / Probe.SIZE).coerceIn(1, queue.size)
        return List(fit) { queue.removeFirst() }
    }

    private fun go(batch: List<ByteArray>?) {
        batch ?: return
        batch.forEach(Packets::stampSend)
        val bytes = ByteArray(batch.size * Probe.SIZE)
        batch.forEachIndexed { i, p -> p.copyInto(bytes, i * Probe.SIZE) }
        if (send(bytes) != BluetoothStatusCodes.SUCCESS) {
            packets.dropped.addAndGet(batch.size)
            sent()
        }
    }

    override fun close() = synchronized(lock) { queue.clear() }
}

/** An L2CAP channel: its own writer thread, since a socket write blocks. */
private class SocketCarrier(private val packets: Packets, private val out: OutputStream) : Carrier {
    private val queue = ArrayBlockingQueue<ByteArray>(Probe.QUEUE)
    @Volatile private var open = true
    private val writer = Thread({
        try {
            while (open) {
                val p = queue.take()
                Packets.stampSend(p)
                out.write(p)
                out.flush()
            }
        } catch (_: Exception) {
        }
    }, "ble-probe-l2cap").apply { priority = Thread.MAX_PRIORITY; start() }

    override fun offer(p: ByteArray) {
        if (!queue.offer(p)) packets.dropped.incrementAndGet()
    }

    override fun close() {
        open = false
        writer.interrupt()
    }
}

@RequiresApi(33)
@SuppressLint("MissingPermission")
class BleProbe(private val context: Context, private val mode: Mode, private val log: (String) -> Unit) {
    private val manager = context.getSystemService(BluetoothManager::class.java)
    private val adapter: BluetoothAdapter? = manager?.adapter
    private val wifiMhz = runCatching {
        @Suppress("DEPRECATION")
        (context.applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager).connectionInfo.frequency
    }.getOrDefault(0)
    private val packets = Packets(mode, wifiMhz)

    @Volatile private var stopped = false
    @Volatile private var running = false
    @Volatile private var udpTarget: InetSocketAddress? = null
    private var udp: DatagramSocket? = null
    private var carrier: Carrier? = null
    private var tick: Thread? = null

    // Peripheral role.
    private var server: BluetoothGattServer? = null
    private var central: BluetoothDevice? = null
    private var dataChar: BluetoothGattCharacteristic? = null
    private var l2capServer: BluetoothServerSocket? = null
    private var psm = 0

    // Central role.
    private var gatt: BluetoothGatt? = null
    private var macData: BluetoothGattCharacteristic? = null
    private var socket: BluetoothSocket? = null

    val status: String
        get() = "interval ${packets.intervalUnits * 1.25} ms · payload ${packets.payload} · dropped ${packets.dropped.get()}" +
            " · phone Wi-Fi $wifiMhz MHz"

    fun start() {
        val a = adapter
        if (a == null || !a.isEnabled) return log("Bluetooth is off")
        log("${mode.label}: phone ${if (mode.peripheral) "peripheral" else "central"}, phone Wi-Fi $wifiMhz MHz")
        if (mode.peripheral) startPeripheral(a) else startCentral(a)
    }

    fun stop() {
        if (stopped) return
        stopped = true
        running = false
        tick?.interrupt()
        carrier?.close()
        runCatching { adapter?.bluetoothLeAdvertiser?.stopAdvertising(advertiseCallback) }
        runCatching { adapter?.bluetoothLeScanner?.stopScan(scanCallback) }
        runCatching { l2capServer?.close() }
        runCatching { socket?.close() }
        runCatching { server?.close() }
        runCatching { gatt?.disconnect(); gatt?.close() }
        runCatching { udp?.close() }
        log("stopped")
    }

    // ---- The run: 240 packets a second for 60 s on both carriers, then an end marker. ----

    private fun run(c: Carrier) {
        if (running || stopped) return
        running = true
        carrier = c
        udp = runCatching { DatagramSocket() }.getOrNull()
        log("sending: ${Probe.RATE_HZ}/s for ${Probe.SECONDS} s; UDP to ${udpTarget ?: "nowhere (no address from the Mac)"}")
        tick = Thread({
            val total = Probe.RATE_HZ * Probe.SECONDS
            val periodNs = 1_000_000_000L / Probe.RATE_HZ
            val start = SystemClock.elapsedRealtimeNanos()
            var seq = 0
            while (seq < total && running) {
                val wait = start + seq * periodNs - SystemClock.elapsedRealtimeNanos()
                if (wait > 0) LockSupport.parkNanos(wait)
                if (!running) break
                val gen = Packets.nowUs()
                c.offer(packets.make(0, 0, seq, gen, total))
                sendUdp(packets.make(0, 1, seq, gen, total))
                seq++
            }
            repeat(3) {
                c.offer(packets.make(1, 0, -1, Packets.nowUs(), seq))
                sendUdp(packets.make(1, 1, -1, Packets.nowUs(), seq))
                Thread.sleep(50)
            }
            log("done: $seq sent, ${packets.dropped.get()} dropped on the phone")
            running = false
        }, "ble-probe-tick").apply { priority = Thread.MAX_PRIORITY; start() }
    }

    private fun sendUdp(p: ByteArray) {
        val to = udpTarget ?: return
        val s = udp ?: return
        Packets.stampSend(p)
        runCatching { s.send(DatagramPacket(p, p.size, to)) }
    }

    private fun takeAddress(bytes: ByteArray?) {
        val whole = bytes?.toString(Charsets.UTF_8) ?: return
        val text = whole.substringBefore('|')
        whole.substringAfter('|', "").toIntOrNull()?.let { if (!mode.l2cap) packets.payload = it }
        val host = text.substringBeforeLast(':')
        val port = text.substringAfterLast(':').toIntOrNull() ?: return
        udpTarget = InetSocketAddress(host, port)
        log("Mac UDP at $text")
    }

    // ---- Phone as peripheral: GATT server, advertising, notifications or an L2CAP server socket. ----

    private fun startPeripheral(a: BluetoothAdapter) {
        if (mode.l2cap) {
            val s = a.listenUsingInsecureL2capChannel()
            l2capServer = s
            psm = s.psm
            log("L2CAP listening, PSM $psm")
            Thread({
                try {
                    val sock = s.accept()
                    socket = sock
                    log("L2CAP connected (max transmit ${sock.maxTransmitPacketSize})")
                    packets.payload = sock.maxTransmitPacketSize
                    run(SocketCarrier(packets, sock.outputStream))
                } catch (e: Exception) {
                    if (!stopped) log("L2CAP accept failed: ${e.message}")
                }
            }, "ble-probe-accept").start()
        }
        val srv = manager.openGattServer(context, serverCallback) ?: return log("no GATT server")
        server = srv
        val service = BluetoothGattService(Probe.SERVICE, BluetoothGattService.SERVICE_TYPE_PRIMARY)
        val data = BluetoothGattCharacteristic(
            Probe.DATA, BluetoothGattCharacteristic.PROPERTY_NOTIFY, BluetoothGattCharacteristic.PERMISSION_READ,
        )
        data.addDescriptor(
            BluetoothGattDescriptor(
                Probe.CCCD, BluetoothGattDescriptor.PERMISSION_READ or BluetoothGattDescriptor.PERMISSION_WRITE,
            ),
        )
        dataChar = data
        service.addCharacteristic(data)
        service.addCharacteristic(
            BluetoothGattCharacteristic(
                Probe.PSM, BluetoothGattCharacteristic.PROPERTY_READ, BluetoothGattCharacteristic.PERMISSION_READ,
            ),
        )
        service.addCharacteristic(
            BluetoothGattCharacteristic(
                Probe.ADDR, BluetoothGattCharacteristic.PROPERTY_WRITE, BluetoothGattCharacteristic.PERMISSION_WRITE,
            ),
        )
        srv.addService(service)
    }

    private val advertiseCallback = object : AdvertiseCallback() {
        override fun onStartSuccess(settingsInEffect: AdvertiseSettings?) = log("advertising; start the Mac probe")
        override fun onStartFailure(errorCode: Int) = log("advertising failed: $errorCode")
    }

    private fun advertise() {
        val adv = adapter?.bluetoothLeAdvertiser ?: return log("no advertiser")
        val settings = AdvertiseSettings.Builder()
            .setAdvertiseMode(AdvertiseSettings.ADVERTISE_MODE_LOW_LATENCY)
            .setTxPowerLevel(AdvertiseSettings.ADVERTISE_TX_POWER_HIGH)
            .setConnectable(true).build()
        val data = AdvertiseData.Builder().addServiceUuid(ParcelUuid(Probe.SERVICE)).build()
        adv.startAdvertising(settings, data, advertiseCallback)
    }

    private val serverCallback = object : BluetoothGattServerCallback() {
        override fun onServiceAdded(status: Int, service: BluetoothGattService?) = advertise()

        override fun onConnectionStateChange(device: BluetoothDevice, status: Int, newState: Int) {
            if (newState == BluetoothProfile.STATE_CONNECTED) {
                central = device
                log("Mac connected")
                runCatching { adapter?.bluetoothLeAdvertiser?.stopAdvertising(advertiseCallback) }
            } else if (newState == BluetoothProfile.STATE_DISCONNECTED && device == central) {
                log("Mac disconnected")
                running = false
            }
        }

        override fun onMtuChanged(device: BluetoothDevice?, mtu: Int) {
            if (!mode.l2cap) packets.payload = mtu - 3
            log("MTU $mtu")
        }

        /** Hidden in the SDK (@hide) but called by the stack; the connection interval is in 1.25 ms units. */
        @Suppress("unused", "UNUSED_PARAMETER")
        fun onConnectionUpdated(device: BluetoothDevice, interval: Int, latency: Int, timeout: Int, status: Int) {
            packets.intervalUnits = interval
            log("connection interval ${interval * 1.25} ms, latency $latency, timeout ${timeout * 10} ms")
        }

        override fun onCharacteristicReadRequest(
            device: BluetoothDevice, requestId: Int, offset: Int, characteristic: BluetoothGattCharacteristic,
        ) {
            val value = if (characteristic.uuid == Probe.PSM) {
                ByteBuffer.allocate(2).order(ByteOrder.LITTLE_ENDIAN).putShort(psm.toShort()).array()
            } else ByteArray(0)
            server?.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, 0, value)
        }

        override fun onCharacteristicWriteRequest(
            device: BluetoothDevice, requestId: Int, characteristic: BluetoothGattCharacteristic,
            preparedWrite: Boolean, responseNeeded: Boolean, offset: Int, value: ByteArray?,
        ) {
            if (characteristic.uuid == Probe.ADDR) takeAddress(value)
            if (responseNeeded) server?.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, 0, null)
        }

        override fun onDescriptorWriteRequest(
            device: BluetoothDevice, requestId: Int, descriptor: BluetoothGattDescriptor,
            preparedWrite: Boolean, responseNeeded: Boolean, offset: Int, value: ByteArray?,
        ) {
            if (responseNeeded) server?.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, 0, null)
            val on = value != null && value.isNotEmpty() && (value[0].toInt() and 1) == 1
            if (descriptor.uuid == Probe.CCCD && on && !mode.l2cap) {
                val srv = server ?: return
                val ch = dataChar ?: return
                val gc = GattCarrier(packets) { p -> srv.notifyCharacteristicChanged(device, ch, false, p) }
                notifyCarrier = gc
                run(gc)
            }
        }

        override fun onNotificationSent(device: BluetoothDevice?, status: Int) {
            notifyCarrier?.sent()
        }
    }

    @Volatile private var notifyCarrier: GattCarrier? = null
    @Volatile private var writeCarrier: GattCarrier? = null

    // ---- Phone as central: scan for the Mac, read its address (and PSM), then writes or an L2CAP channel. ----

    private val scanCallback = object : ScanCallback() {
        override fun onScanResult(callbackType: Int, result: ScanResult) {
            if (gatt != null || stopped) return
            runCatching { adapter?.bluetoothLeScanner?.stopScan(this) }
            log("found the Mac probe (rssi ${result.rssi}); connecting")
            gatt = result.device.connectGatt(context, false, gattCallback, BluetoothDevice.TRANSPORT_LE)
        }

        override fun onScanFailed(errorCode: Int) = log("scan failed: $errorCode")
    }

    private fun startCentral(a: BluetoothAdapter) {
        val scanner = a.bluetoothLeScanner ?: return log("no scanner")
        val filter = ScanFilter.Builder().setServiceUuid(ParcelUuid(Probe.SERVICE)).build()
        val settings = ScanSettings.Builder().setScanMode(ScanSettings.SCAN_MODE_LOW_LATENCY).build()
        scanner.startScan(listOf(filter), settings, scanCallback)
        log("scanning for the Mac probe (start it now)")
    }

    private val gattCallback = object : BluetoothGattCallback() {
        override fun onConnectionStateChange(g: BluetoothGatt, status: Int, newState: Int) {
            if (newState == BluetoothProfile.STATE_CONNECTED) {
                log("connected; asking for high priority and MTU 247")
                g.requestConnectionPriority(BluetoothGatt.CONNECTION_PRIORITY_HIGH)
                g.requestMtu(247)
            } else if (newState == BluetoothProfile.STATE_DISCONNECTED) {
                log("disconnected (status $status)")
                running = false
            }
        }

        @Suppress("unused", "UNUSED_PARAMETER")
        fun onConnectionUpdated(g: BluetoothGatt, interval: Int, latency: Int, timeout: Int, status: Int) {
            packets.intervalUnits = interval
            log("connection interval ${interval * 1.25} ms, latency $latency, timeout ${timeout * 10} ms")
        }

        override fun onMtuChanged(g: BluetoothGatt, mtu: Int, status: Int) {
            if (!mode.l2cap) packets.payload = mtu - 3
            log("MTU $mtu")
            g.discoverServices()
        }

        override fun onServicesDiscovered(g: BluetoothGatt, status: Int) {
            val service = g.getService(Probe.SERVICE) ?: return log("Mac probe service missing")
            macData = service.getCharacteristic(Probe.DATA)
            val addr = service.getCharacteristic(Probe.ADDR) ?: return log("no address characteristic")
            g.readCharacteristic(addr)
        }

        override fun onCharacteristicRead(g: BluetoothGatt, ch: BluetoothGattCharacteristic, value: ByteArray, status: Int) {
            when (ch.uuid) {
                Probe.ADDR -> {
                    takeAddress(value)
                    if (mode.l2cap) {
                        g.getService(Probe.SERVICE)?.getCharacteristic(Probe.PSM)?.let { g.readCharacteristic(it) }
                    } else {
                        val data = macData ?: return log("no data characteristic")
                        val gc = GattCarrier(packets) { p ->
                            g.writeCharacteristic(data, p, BluetoothGattCharacteristic.WRITE_TYPE_NO_RESPONSE)
                        }
                        writeCarrier = gc
                        run(gc)
                    }
                }
                Probe.PSM -> {
                    val p = ByteBuffer.wrap(value).order(ByteOrder.LITTLE_ENDIAN).short.toInt() and 0xffff
                    log("Mac L2CAP PSM $p; opening")
                    Thread({
                        try {
                            val sock = g.device.createInsecureL2capChannel(p)
                            sock.connect()
                            socket = sock
                            packets.payload = sock.maxTransmitPacketSize
                            log("L2CAP connected (max transmit ${sock.maxTransmitPacketSize})")
                            run(SocketCarrier(packets, sock.outputStream))
                        } catch (e: Exception) {
                            log("L2CAP connect failed: ${e.message}")
                        }
                    }, "ble-probe-connect").start()
                }
            }
        }

        override fun onCharacteristicWrite(g: BluetoothGatt, ch: BluetoothGattCharacteristic, status: Int) {
            writeCarrier?.sent()
        }
    }
}
