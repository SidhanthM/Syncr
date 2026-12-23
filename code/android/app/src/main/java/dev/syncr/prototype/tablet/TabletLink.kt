package dev.syncr.prototype.tablet

/** The caption dot and bubble ring (design §1, ring states). */
enum class LinkState { CONNECTED, NOT_CONNECTED, ATTENTION }

/** Connection state for the pad's corner caption: Tablet mode writes into the Mac's note. */
object LinkStatus {
    /** The pad's one-line caption: "<Mac> · Wi-Fi", or the problem in place of both. [path] is what the link runs over. */
    fun padCaption(mac: String?, problem: String?, path: String?): String = problem ?: listOfNotNull(mac ?: "Not connected", path).joinToString(" · ")

    /** The pad's spoken description. */
    fun caption(mac: String?, problem: String?, path: String?): String =
        "Tablet mode pad. ${problem ?: if (mac != null) "Writing into the note open on $mac${path?.let { ", over $it" } ?: ""}" else "Not connected"}."

    /** Connected and writable is connected; a reason it cannot write is attention; otherwise not connected. */
    fun state(connected: Boolean, problem: String?): LinkState = when {
        !connected -> LinkState.NOT_CONNECTED
        problem != null -> LinkState.ATTENTION
        else -> LinkState.CONNECTED
    }
}
