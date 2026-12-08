package dev.syncr.prototype.companion

/** Times one ask. [line] is the whole log line: numbers and the model id, never prompt, answer or header text. */
internal class AskTimer(private val model: String, private val requestBytes: Int, private val now: () -> Long = System::nanoTime) {
    private val sent = now()
    @Volatile private var first: Long? = null
    fun text() { if (first == null) first = now() }
    fun line(completed: Boolean): String =
        "model=$model requestBytes=$requestBytes firstTextMs=${first?.let(::ms) ?: "none"} endMs=${ms(now())} completed=$completed"
    private fun ms(at: Long) = (at - sent) / 1_000_000
}
