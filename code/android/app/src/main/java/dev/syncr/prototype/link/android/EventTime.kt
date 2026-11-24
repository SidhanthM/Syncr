package dev.syncr.prototype.link.android

import android.os.Build
import android.view.MotionEvent

/**
 * The pen event's own timestamp in nanoseconds on the monotonic clock, read once: sample [history] of this event, or the current
 * sample for -1. Before Android 14 the system has only milliseconds, scaled up. One native read: callers derive the millisecond
 * stamp from it (`ns / 1_000_000`) instead of reading `eventTime` as well.
 */
internal fun MotionEvent.penTimeNanos(history: Int = -1): Long =
    if (Build.VERSION.SDK_INT >= 34) { if (history >= 0) getHistoricalEventTimeNanos(history) else eventTimeNanos }
    else (if (history >= 0) getHistoricalEventTime(history) else eventTime) * 1_000_000L
