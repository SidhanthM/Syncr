package dev.syncr.prototype.ui

import dev.syncr.prototype.link.BluetoothInk
import dev.syncr.prototype.link.Phase
import dev.syncr.prototype.link.SessionStatus
import dev.syncr.prototype.link.android.LinkUi
import dev.syncr.prototype.tablet.LinkRadio
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class LinkPathTest {
    private val connected = LinkUi(enabled = true, status = SessionStatus(phase = Phase.CONNECTED))

    @Test fun onlyAReadyCarrierCountsAsBluetooth() {
        assertNull(linkPath(LinkUi(enabled = true)))
        assertEquals("Wi-Fi", linkPath(connected))
        for (state in BluetoothInk.entries) {
            assertEquals(if (state == BluetoothInk.CONNECTED) "Wi-Fi and Bluetooth" else "Wi-Fi", linkPath(connected.copy(bluetooth = state)))
            assertEquals("Bluetooth only", linkPath(connected.copy(bluetooth = state, overBluetooth = true)))
        }
    }

    @Test fun theChosenWaySaysWhyBluetoothIsNotCarryingInk() {
        val texts = (BluetoothInk.entries - BluetoothInk.OFF + null).map { radioText(connected.copy(bluetooth = it), LinkRadio.BOTH) }
        assertEquals("each state reads differently", texts.size, texts.toSet().size)
        val troubled = connected.copy(bluetooth = BluetoothInk.RADIO_OFF)
        assertTrue(radioText(troubled, LinkRadio.BOTH).contains("Bluetooth is off on this phone"))
        assertFalse("not the way chosen", radioText(troubled, LinkRadio.BLUETOOTH).contains("Bluetooth is off on this phone"))
    }
}
