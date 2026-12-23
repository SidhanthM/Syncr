package dev.syncr.prototype.tablet

import dev.syncr.prototype.link.Phase
import dev.syncr.prototype.link.PointerStatus
import dev.syncr.prototype.link.StreamTarget
import dev.syncr.prototype.link.SessionStatus
import dev.syncr.prototype.link.android.LinkUi
import dev.syncr.prototype.ui.linkSummary
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class TabletPolicyTest {
    @Test fun offAndUnpairedEachHaveOneDirectRecoveryAction() {
        assertEquals(StreamPadState("Mac link is off", "Mac link is off", StreamAction.ENABLE),
            streamPadState(false, true, Phase.CONNECTED, "Mac", ready))
        for (phase in listOf(Phase.IDLE, Phase.CONNECTING, Phase.NEEDS_CODE)) {
            val state = streamPadState(true, false, phase, null, StreamTarget())
            assertEquals("Pair your Mac in Mac link settings", state.message)
            assertEquals(StreamAction.PAIR, state.action)
        }
        assertEquals(StreamAction.PAIR, streamPadState(true, true, Phase.NEEDS_CODE, "Mac", ready).action)
    }

    @Test fun disconnectedPairedPadOffersBluetoothThenTheMacLinkSettings() {
        for (phase in listOf(Phase.IDLE, Phase.CONNECTING)) {
            fun action(radio: LinkRadio?) = streamPadState(true, true, phase, "M2mac", ready, radio).also { assertEquals("Mac is not connected", it.problem) }.action
            assertEquals(StreamAction.BLUETOOTH, action(LinkRadio.BOTH))
            assertEquals(StreamAction.BLUETOOTH, action(LinkRadio.WIFI))
            assertEquals("already by Bluetooth", StreamAction.PAIR, action(LinkRadio.BLUETOOTH))
            assertEquals("a phone without it", StreamAction.PAIR, action(null))
        }
    }

    @Test fun connectedWithoutWritableTargetWaitsRatherThanPromisingSavedInk() {
        for (target in listOf(StreamTarget(), ready.copy(writable = false), ready.copy(sheetId = null))) {
            assertEquals(StreamPadState("Open a note on your Mac to write in", "No note to write in yet"),
                streamPadState(true, true, Phase.CONNECTED, "Mac", target))
        }
    }

    @Test fun readyHasNothingToSayOrDo() {
        val state = streamPadState(true, true, Phase.CONNECTED, "M2mac", ready)
        assertNull(state.problem)
        assertNull(state.action)
        assertEquals("M2mac · Wi-Fi", LinkStatus.padCaption("M2mac", state.problem, "Wi-Fi"))
    }

    private val ready = StreamTarget("note", "sheet", true)

    @Test fun trackpadSaysWhatTheMacIsWaitingFor() {
        assertEquals(StreamPadState("", null), trackpadState(PointerStatus(1, true, "Trackpad connected")))
        assertEquals("Asking the Mac…", trackpadState(PointerStatus()).problem)
        assertEquals(StreamPadState("Click Allow on your Mac.", "Click Allow on your Mac.", StreamAction.RETRY_POINTER), trackpadState(PointerStatus(1, false, "Click Allow on your Mac.")))
    }

    @Test fun bluetoothOnlyThatCannotWorkSaysWhy() {
        assertNull(radioBlock(LinkRadio.BOTH, allowed = false, on = false))
        assertNull(radioBlock(LinkRadio.BLUETOOTH, allowed = true, on = true))
        assertEquals(RadioBlock.NOT_ALLOWED, radioBlock(LinkRadio.BLUETOOTH, allowed = false, on = false))
        val off = radioBlock(LinkRadio.BLUETOOTH, allowed = true, on = false)!!
        for (phase in listOf(Phase.IDLE, Phase.CONNECTING)) {
            val pad = streamPadState(true, true, phase, "Mac", StreamTarget(), LinkRadio.BLUETOOTH, off)
            assertEquals("Bluetooth is off on this phone.", pad.message)
            assertEquals(StreamAction.BLUETOOTH_ON, pad.action)
            val ui = LinkUi(enabled = true, pairedMac = "Mac", radio = LinkRadio.BLUETOOTH, blocked = off,
                status = SessionStatus(phase, message = "Reconnecting to Mac…"))
            assertEquals("Bluetooth is off on this phone.", linkSummary(ui))
        }
        val refused = streamPadState(true, true, Phase.CONNECTING, "Mac", StreamTarget(), LinkRadio.BLUETOOTH, RadioBlock.NOT_ALLOWED)
        assertEquals("Syncr isn't allowed to use Bluetooth on this phone.", refused.message)
        assertEquals(StreamAction.ALLOW_BLUETOOTH, refused.action)
    }
}
