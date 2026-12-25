package dev.syncr.prototype.notes

import android.os.Trace

/** A systrace slice round [block]; a no-op unless tracing. Names are fixed strings: no allocation on input. */
internal inline fun <T> trace(name: String, block: () -> T): T {
    Trace.beginSection(name)
    try {
        return block()
    } finally {
        Trace.endSection()
    }
}

/** Slice names, so the README's "what to look for" list and the code agree. */
internal object TraceNames {
    const val TOUCH_INPUT = "syncr.input.touch"
    const val WET_START = "syncr.wet.start"
    const val WET_ADD = "syncr.wet.add"
    const val WET_FINISH = "syncr.wet.finish"
    const val WET_HANDOFF = "syncr.wet.handoff"
    const val DRY_DRAW = "syncr.dry.draw"
}
