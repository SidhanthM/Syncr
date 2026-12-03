package dev.syncr.prototype.link

/** Where a development build's instrument ([HitchTap]) listens to the live ink writes; null until one is installed. */
object LinkTaps {
    @JvmField @Volatile var tap: LinkTap? = null
}
