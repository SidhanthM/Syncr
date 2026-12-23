package dev.syncr.prototype.tablet

import dev.syncr.prototype.link.Phase
import dev.syncr.prototype.link.StreamTarget

/**
 * Local mode: two fingers move and resize the pen frame. Never with the pen on the glass or just after it lifts (a
 * resting hand), and only once the Mac has said where the frame is.
 */
fun tabletFrameGestureAllowed(penDown: Boolean, eventTime: Long, lastPenUp: Long, fingers: Int): Boolean =
    !penDown && fingers == 2 && eventTime - lastPenUp >= 300

enum class StreamAction(val label: String) {
    ENABLE("Turn on Mac link"), PAIR("Open Mac link settings"), BLUETOOTH("Use Bluetooth"), RETRY_POINTER("Retry Trackpad"),
}

data class StreamPadState(val message: String, val problem: String?, val action: StreamAction? = null)

/** One message and at most one useful action, shared by the pad and the setup sheet. [radio]: null where this phone has no Bluetooth to offer. */
fun streamPadState(enabled: Boolean, paired: Boolean, phase: Phase, mac: String?, target: StreamTarget, radio: LinkRadio? = null): StreamPadState = when {
    !enabled -> StreamPadState("Mac link is off", "Mac link is off", StreamAction.ENABLE)
    phase == Phase.NEEDS_CODE || (!paired && phase != Phase.CONNECTED) ->
        StreamPadState("Pair your Mac in Mac link settings", "Mac is not paired", StreamAction.PAIR)
    phase != Phase.CONNECTED && radio == LinkRadio.BLUETOOTH ->
        StreamPadState("Looking for ${mac ?: "your Mac"} by Bluetooth. Keep the phone near it, with Syncr open there.", "Mac is not connected", StreamAction.PAIR)
    phase != Phase.CONNECTED ->
        StreamPadState("Looking for ${mac ?: "your Mac"} on this Wi-Fi. Is Syncr open there?", "Mac is not connected", if (radio == null) StreamAction.PAIR else StreamAction.BLUETOOTH)
    !target.usable -> StreamPadState("Waiting for a writable note on the Mac", "No writable target yet")
    else -> StreamPadState("${mac ?: "Mac"} · Ink is saved in the Mac's note", null)
}
