package dev.syncr.prototype.link

import dev.syncr.core.LinkTimings
import dev.syncr.core.linkTimings

/** Every link timing, from the core: read once, never typed in again. */
val LINK_TIMINGS: LinkTimings by lazy { linkTimings() }

/**
 * When the phone's link may touch the network (plain functions, host-tested): off until turned on in Settings; while off no
 * socket is opened, no discovery runs and no Wi-Fi lock is taken.
 */
object LinkPolicy {
    const val ENABLED_BY_DEFAULT = false

    /** The link client and discovery exist only while the link is switched on and the app is in front. */
    fun shouldRun(enabled: Boolean, startedActivities: Int) = enabled && startedActivities > 0

    /**
     * The link keeps running this long after the last screen stopped, because a rotation briefly leaves no screen started.
     * Without the delay, the connection and Bluetooth would be remade.
     */
    const val STOP_GRACE_MS = 3_000L

    /** Switched off in Settings: the link stops at once. Only the app leaving the front waits [STOP_GRACE_MS]. */
    fun stopsAtOnce(enabled: Boolean) = !enabled

    /** The low-latency Wi-Fi lock is held only while a session is connected and the app is in front. */
    fun wantsWifiLock(startedActivities: Int, connected: Boolean) = startedActivities > 0 && connected
}
