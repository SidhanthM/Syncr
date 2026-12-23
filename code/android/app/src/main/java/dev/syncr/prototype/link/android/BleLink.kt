package dev.syncr.prototype.link.android

import android.annotation.SuppressLint
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCallback
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.bluetooth.BluetoothSocket
import android.bluetooth.le.ScanCallback
import android.bluetooth.le.ScanFilter
import android.bluetooth.le.ScanResult
import android.bluetooth.le.ScanSettings
import android.content.Context
import android.os.Handler
import android.os.HandlerThread
import android.os.ParcelUuid
import android.os.SystemClock
import androidx.annotation.RequiresApi
import dev.syncr.core.bluetoothInkLayout
import dev.syncr.prototype.link.NotPairedException
import dev.syncr.prototype.link.SealedStream
import java.io.IOException
import java.net.Socket
import java.util.UUID
import java.util.concurrent.CompletableFuture
import java.util.concurrent.ExecutionException
import java.util.concurrent.TimeUnit
import java.util.concurrent.TimeoutException

/**
 * Bluetooth only: the link's byte stream with no Wi-Fi at all. The Mac advertises one service whose characteristic says which channel carries
 * the link; the phone opens that channel (Bluetooth LE L2CAP, a stream the radio delivers whole and in order), and the link runs over it,
 * sealed with the pairing ([SealedStream]), exactly as it runs over TCP. Nothing is bonded in Android's settings.
 *
 * [connect] blocks, as a TCP connect does; the link thread calls it. One connection at a time.
 */
@RequiresApi(33)
@SuppressLint("MissingPermission") // [LinkController] asks for one only with "Nearby devices" granted
internal class BleLink(private val context: Context, private val log: (String) -> Unit) {
    /** The Mac this link is connected to, which the live ink carrier then writes to without looking for it again. */
    @Volatile var device: BluetoothDevice? = null
        private set
    /** What offered the link and then failed, by address: another Mac, one that is busy, or something posing as one. Another goes before it. */
    private val failed = HashSet<String>()

    /** Why there is no connection, in words for the owner. Anything else that goes wrong is only logged. */
    private class Reason(words: String) : IOException(words)

    /** Throws [IOException] with words for the owner when no paired Mac answers within [timeoutMs]. */
    fun connect(token: String, timeoutMs: Int): Socket {
        val adapter = context.getSystemService(BluetoothManager::class.java)?.adapter?.takeIf { it.isEnabled } ?: throw Reason("Bluetooth is off on this phone.")
        val until = SystemClock.elapsedRealtime() + timeoutMs
        fun left() = (until - SystemClock.elapsedRealtime()).coerceAtLeast(1)
        val thread = HandlerThread("syncr-bluetooth-link").apply { start() }
        var gatt: Gatt? = null
        var channel: BluetoothSocket? = null
        var found: BluetoothDevice? = null
        try {
            val mac = find(adapter.bluetoothLeScanner ?: throw Reason("Bluetooth is off on this phone."), Handler(thread.looper), left()).also { found = it }
            val g = Gatt(mac, Handler(thread.looper)).also { gatt = it }
            val number = g.channel.await(left(), "The Mac did not answer by Bluetooth.")
            val c = mac.createInsecureL2capChannel(number).also { channel = it }
            // `connect` takes no time limit of its own: closing the channel ends it.
            Handler(thread.looper).postDelayed({ if (!c.isConnected) runCatching { c.close() } }, left())
            c.connect()
            val opening = Handler(thread.looper)
            val slow = Runnable { runCatching { c.close() } }
            opening.postDelayed(slow, left())
            val sealed = try { SealedStream.open(c.inputStream, c.outputStream, token) } finally { opening.removeCallbacks(slow) }
            log("bluetooth link: channel $number open")
            device = mac
            failed.clear()
            return BleSocket(c, sealed) { if (device === mac) device = null; g.close(); thread.quitSafely() }
        } catch (e: Exception) {
            found?.let { failed += it.address }
            runCatching { channel?.close() }
            gatt?.close()
            thread.quitSafely()
            log("bluetooth link: ${e.javaClass.simpleName} ${e.message}")
            throw if (e is Reason || e is NotPairedException) e else Reason("Couldn't connect to the Mac by Bluetooth. Trying again.")
        }
    }

    /** The first Mac near that offers the link; one that [failed] only when no other has answered in two seconds. */
    private fun find(scanner: android.bluetooth.le.BluetoothLeScanner, handler: Handler, timeoutMs: Long): BluetoothDevice {
        val found = CompletableFuture<BluetoothDevice>()
        val callback = object : ScanCallback() {
            override fun onScanResult(type: Int, result: ScanResult) {
                if (result.device.address !in failed) found.complete(result.device) else handler.postDelayed({ found.complete(result.device) }, 2_000)
            }
            override fun onScanFailed(code: Int) { found.completeExceptionally(IOException("Bluetooth could not look for the Mac ($code).")) }
        }
        val filter = ScanFilter.Builder().setServiceUuid(ParcelUuid(SERVICE)).build()
        scanner.startScan(listOf(filter), ScanSettings.Builder().setScanMode(ScanSettings.SCAN_MODE_LOW_LATENCY).build(), callback)
        try { return found.await(timeoutMs, "No Mac found by Bluetooth.") } finally { runCatching { scanner.stopScan(callback) } }
    }

    /**
     * The connection under the channel. It asks for the fast interval and the double rate, reads the channel's number, and stays open while the link
     * does, because closing it would let Android slow the radio down.
     */
    private inner class Gatt(mac: BluetoothDevice, handler: Handler) : BluetoothGattCallback() {
        val channel = CompletableFuture<Int>()
        private val gatt: BluetoothGatt? = mac.connectGatt(context, false, this, BluetoothDevice.TRANSPORT_LE, BluetoothDevice.PHY_LE_1M_MASK, handler)

        init { if (gatt == null) channel.completeExceptionally(IOException("Bluetooth could not connect.")) }

        fun close() { runCatching { gatt?.disconnect(); gatt?.close() } }

        override fun onConnectionStateChange(g: BluetoothGatt, status: Int, state: Int) {
            if (state == BluetoothProfile.STATE_CONNECTED) {
                g.requestConnectionPriority(BluetoothGatt.CONNECTION_PRIORITY_HIGH)
                g.setPreferredPhy(BluetoothDevice.PHY_LE_2M_MASK, BluetoothDevice.PHY_LE_2M_MASK, BluetoothDevice.PHY_OPTION_NO_PREFERRED)
                g.discoverServices()
            } else if (state == BluetoothProfile.STATE_DISCONNECTED) {
                channel.completeExceptionally(IOException("Bluetooth dropped (status $status)."))
            }
        }

        override fun onServicesDiscovered(g: BluetoothGatt, status: Int) {
            val number = g.getService(SERVICE)?.getCharacteristic(CHANNEL)
            if (number == null || !g.readCharacteristic(number)) channel.completeExceptionally(Reason("The Mac offers no link by Bluetooth."))
        }

        override fun onCharacteristicRead(g: BluetoothGatt, c: BluetoothGattCharacteristic, value: ByteArray, status: Int) {
            if (status == BluetoothGatt.GATT_SUCCESS && value.size == 2) channel.complete((value[0].toInt() and 255) or ((value[1].toInt() and 255) shl 8))
            else channel.completeExceptionally(IOException("The Mac's channel could not be read (status $status)."))
        }
    }

    companion object {
        private val LAYOUT = bluetoothInkLayout()
        val SERVICE: UUID = UUID.fromString(LAYOUT.linkService)
        private val CHANNEL: UUID = UUID.fromString(LAYOUT.linkChannel)
    }

    private fun <T> CompletableFuture<T>.await(timeoutMs: Long, orElse: String): T =
        try { get(timeoutMs, TimeUnit.MILLISECONDS) } catch (_: TimeoutException) { throw Reason(orElse) } catch (e: ExecutionException) { throw e.cause ?: e }
}

/** The channel as the [Socket] the link client runs on. */
private class BleSocket(private val channel: BluetoothSocket, private val sealed: SealedStream, private val closed: () -> Unit) : Socket() {
    @Volatile private var done = false
    override fun getInputStream() = sealed.input
    override fun getOutputStream() = sealed.output
    override fun setTcpNoDelay(on: Boolean) = Unit
    override fun isConnected() = !done
    override fun isClosed() = done
    override fun close() {
        synchronized(this) { if (done) return; done = true }
        runCatching { channel.close() }
        closed()
    }
}
