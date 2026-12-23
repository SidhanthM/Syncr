package dev.syncr.prototype.tablet

import dev.syncr.prototype.link.Phase
import dev.syncr.prototype.link.PointerStatus
import dev.syncr.prototype.link.StreamTarget

/**
 * Local mode: two fingers move and resize the pen frame. Never with the pen on the glass or just after it lifts (a
 * resting hand), and only once the Mac has said where the frame is.
 */
fun tabletFrameGestureAllowed(penDown: Boolean, eventTime: Long, lastPenUp: Long, fingers: Int): Boolean =
    !penDown && fingers == 2 && eventTime - lastPenUp >= 300

enum class StreamAction(val label: String) {
    ENABLE("Turn on the Mac link"), PAIR("Open Mac link settings"), BLUETOOTH("Use Bluetooth"), RETRY_POINTER("Ask again"),
}

data class StreamPadState(val message: String, val problem: String?, val action: StreamAction? = null)

/** One message and at most one useful action for the pad; [problem] is also the sheet's row. [radio]: null where this phone has no Bluetooth to offer. */
fun streamPadState(enabled: Boolean, paired: Boolean, phase: Phase, mac: String?, target: StreamTarget, radio: LinkRadio? = null): StreamPadState = when {
    !enabled -> StreamPadState("Mac link is off", "Mac link is off", StreamAction.ENABLE)
    phase == Phase.NEEDS_CODE || (!paired && phase != Phase.CONNECTED) ->
        StreamPadState("Pair your Mac in Mac link settings", "Mac is not paired", StreamAction.PAIR)
    phase != Phase.CONNECTED && radio == LinkRadio.BLUETOOTH ->
        StreamPadState("Looking for ${mac ?: "your Mac"} by Bluetooth. Keep the phone near it, with Syncr open there.", "Mac is not connected", StreamAction.PAIR)
    phase != Phase.CONNECTED ->
        StreamPadState("Looking for ${mac ?: "your Mac"} on this Wi-Fi. Is Syncr open there?", "Mac is not connected", if (radio == null) StreamAction.PAIR else StreamAction.BLUETOOTH)
    !target.usable -> StreamPadState("Open a note on your Mac to write in", "No note to write in yet")
    else -> StreamPadState("", null)
}

/** The Trackpad's state while connected, in the Mac's words: they say what to do there (click Allow, the macOS permission). */
fun trackpadState(pointer: PointerStatus): StreamPadState = when {
    pointer.ready -> StreamPadState("", null)
    pointer.version == 0 -> StreamPadState("Asking the Mac…", "Asking the Mac…")
    else -> StreamPadState(pointer.message, pointer.message, StreamAction.RETRY_POINTER)
}
