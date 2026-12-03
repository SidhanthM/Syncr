package dev.syncr.prototype.stipple

/** Debug builds only: a dissolve stops at this point and stays (screenshots). Null runs normally. */
object StippleFreeze {
    @Volatile var value: Float? = null
}
