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
    BLUETOOTH_ON("Turn on Bluetooth"), ALLOW_BLUETOOTH("Allow Bluetooth"),
}

/** Why Bluetooth only cannot work on this phone now, in words, and what the pad offers to do about it. */
enum class RadioBlock(val words: String, val action: StreamAction) {
    OFF("Bluetooth is off on this phone.", StreamAction.BLUETOOTH_ON),
    NOT_ALLOWED("Syncr isn't allowed to use Bluetooth on this phone.", StreamAction.ALLOW_BLUETOOTH),
}

/** Null when the chosen way can work. Only Bluetooth only depends on it; not allowed comes first, as Android needs that to turn it on. */
fun radioBlock(radio: LinkRadio, allowed: Boolean, on: Boolean): RadioBlock? = when {
    radio != LinkRadio.BLUETOOTH -> null
    !allowed -> RadioBlock.NOT_ALLOWED
    !on -> RadioBlock.OFF
    else -> null
}

data class StreamPadState(val message: String, val problem: String?, val action: StreamAction? = null)

/** One message and at most one useful action for the pad; [problem] is also the sheet's row. [radio]: null where this phone has no Bluetooth to offer. */
fun streamPadState(enabled: Boolean, paired: Boolean, phase: Phase, mac: String?, target: StreamTarget, radio: LinkRadio? = null,
    blocked: RadioBlock? = null): StreamPadState = when {
    !enabled -> StreamPadState("Mac link is off", "Mac link is off", StreamAction.ENABLE)
    phase == Phase.NEEDS_CODE || (!paired && phase != Phase.CONNECTED) ->
        StreamPadState("Pair your Mac in Mac link settings", "Mac is not paired", StreamAction.PAIR)
    phase != Phase.CONNECTED && blocked != null -> StreamPadState(blocked.words, "Mac is not connected", blocked.action)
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
