package dev.syncr.prototype.link

/** Release builds have no instruments: nothing can be installed, and every call site is a null check on a constant. */
object LinkTaps {
    var tap: LinkTap?
        get() = null
        set(value) {}
}
