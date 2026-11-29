package dev.syncr.prototype.link

import dev.syncr.core.LinkTimings
import dev.syncr.core.linkTimings

/** Every link timing, from the core: read once, never typed in again (deepen-link P.1). */
val LINK_TIMINGS: LinkTimings by lazy { linkTimings() }

/**
 * When the phone's link may touch the network. Plain functions so the rule is tested on the host: the link is off until the
 * user turns it on in Settings, and with it off no socket is opened, no discovery runs and no Wi-Fi lock is taken.
 */
object LinkPolicy {
    const val ENABLED_BY_DEFAULT = false

    /** The link client and discovery exist only while the link is switched on and the app is in front. */
    fun shouldRun(enabled: Boolean, startedActivities: Int) = enabled && startedActivities > 0

    /**
     * How long the link keeps running after the app's last screen stopped. A screen Android makes again (the phone turned, the pad
     * setting its orientation) stops before its new copy starts, so the count of started screens touches zero for a moment; without
     * this the connection and Bluetooth were remade each time, and Bluetooth took 1.2 to 1.8 s to carry ink again.
     */
    const val STOP_GRACE_MS = 3_000L

    /** Switched off in Settings: the link stops at once. Only the app leaving the front waits [STOP_GRACE_MS]. */
    fun stopsAtOnce(enabled: Boolean) = !enabled

    /** The low-latency Wi-Fi lock is held only while a session is connected and the app is in front. */
    fun wantsWifiLock(startedActivities: Int, connected: Boolean) = startedActivities > 0 && connected
}
