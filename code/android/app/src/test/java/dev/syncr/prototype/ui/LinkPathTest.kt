package dev.syncr.prototype.ui

import dev.syncr.prototype.link.BluetoothInk
import dev.syncr.prototype.link.Phase
import dev.syncr.prototype.link.SessionStatus
import dev.syncr.prototype.link.android.LinkUi
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class LinkPathTest {
    private val connected = LinkUi(enabled = true, status = SessionStatus(phase = Phase.CONNECTED))

    @Test fun onlyAReadyCarrierCountsAsBluetooth() {
        assertNull(linkPath(LinkUi(enabled = true)))
        assertEquals("Wi-Fi only", linkPath(connected))
        for (state in BluetoothInk.entries) {
            assertEquals(if (state == BluetoothInk.CONNECTED) "Wi-Fi + Bluetooth" else "Wi-Fi only", linkPath(connected.copy(bluetooth = state)))
        }
    }

    @Test fun aSwitchThatIsOnSaysWhyInkIsOnWifiAlone() {
        val texts = (BluetoothInk.entries - BluetoothInk.OFF + null).map { bluetoothText(connected.copy(bluetooth = it), on = true) }
        assertEquals("each state reads differently", texts.size, texts.toSet().size)
        assertTrue(bluetoothText(connected.copy(bluetooth = BluetoothInk.CONNECTED), on = false).startsWith("Off"))
    }
}
