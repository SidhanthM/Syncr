package dev.syncr.prototype.link.android

import android.os.Build
import android.view.MotionEvent

/**
 * The pen event's own time in nanoseconds on the monotonic clock, for sample [history], or for the current sample when it is
 * -1. Callers must derive milliseconds from it instead of also reading `eventTime`.
 */
internal fun MotionEvent.penTimeNanos(history: Int = -1): Long =
    if (Build.VERSION.SDK_INT >= 34) { if (history >= 0) getHistoricalEventTimeNanos(history) else eventTimeNanos }
    else (if (history >= 0) getHistoricalEventTime(history) else eventTime) * 1_000_000L
