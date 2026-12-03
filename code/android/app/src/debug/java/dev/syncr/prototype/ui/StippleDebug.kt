package dev.syncr.prototype.ui

import android.content.Context
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import dev.syncr.prototype.stipple.StippleFreeze
import kotlinx.coroutines.delay

/** Debug builds only: freeze a dissolve for screenshots, and answer asks from a recorded stream instead of the network. */
internal object StippleDebug {
    /** 0..1 stops every dissolve there; null runs normally. */
    var freeze by mutableStateOf<Float?>(null)
        private set
    private var stream by mutableStateOf(false)

    /** `adb shell am broadcast -a dev.syncr.prototype.DEBUG_STIPPLE --ef freeze 0.5 --ez stream true` (`--ef freeze -1` clears). */
    @Composable
    fun Listen() {
        DebugReceiver("dev.syncr.prototype.DEBUG_STIPPLE") { i ->
            if (i.hasExtra("freeze")) i.getFloatExtra("freeze", -1f).let { v -> freeze = v.takeIf { it >= 0f }?.coerceAtMost(1f); StippleFreeze.value = freeze }
            if (i.hasExtra("stream")) stream = i.getBooleanExtra("stream", false)
        }
    }

    /** Asks are answered from the recording: no sign-in and no network. */
    fun answersFromRecording(context: Context): Boolean = stream && debugHooksAllowed(context)

    /** The recorded answer, played to [show] as a stream of small pieces; returns the whole of it. */
    suspend fun playRecording(show: (String) -> Unit): String {
        delay(2500) // the waiting band, as before a model's first words
        var shown = 0
        while (shown < RECORDED.length) { shown = minOf(RECORDED.length, shown + 6); show(RECORDED.substring(0, shown)); delay(35) }
        return RECORDED
    }

    private const val RECORDED = "Voltage is a difference in electric potential between two points.\n\n" +
        "It is negative when the first point sits at a lower potential than the second, so a positive charge would move toward it on its own."
}
