package dev.syncr.prototype.stipple

/** Release builds never freeze a dissolve (the hook is in `src/debug`). */
object StippleFreeze {
    val value: Float? get() = null
}
