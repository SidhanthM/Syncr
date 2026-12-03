package dev.syncr.prototype.link

/** Release builds record nothing: the typed-text trace is in `src/debug`. Same names, empty bodies. */
object TextTrace {
    var enabled: Boolean
        get() = false
        set(value) {}
    fun store(settleUs: Long, saveUs: Long, totalUs: Long) {}
    fun key() {}
    fun commit() {}
    fun sending(noteId: String) {}
    fun sent(noteId: String) {}
    fun received(noteId: String) {}
    fun merging(noteId: String) {}
    fun applied(noteId: String) {}
    fun published(noteId: String?, requested: Long) {}
    fun reset() {}
    fun report() = ""
}
