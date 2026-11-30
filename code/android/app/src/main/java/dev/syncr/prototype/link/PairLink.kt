package dev.syncr.prototype.link

import dev.syncr.core.parsePairLink

/**
 * The link a Mac's "Pair a phone" window shows as a QR code, as the core reads it ([parsePairLink]: only a well-formed link to an
 * address on this network; remaining-v1 P.1). It carries where the Mac listens and who it is, never a secret: the four digits the
 * Mac shows once the phone reaches it are what pairs. [expiresAt] is in unix seconds: after it the Mac no longer offers the code.
 */
data class PairLink(val host: String, val port: Int, val macId: String, val name: String, val expiresAt: Long? = null) {
    val endpoint get() = Endpoint(host, port, name, macId)

    fun expired(nowSeconds: Long) = expiresAt != null && nowSeconds > expiresAt

    companion object {
        const val SCHEME = "syncr"
        const val HOST = "pair"

        /** Null unless [text] is a pairing link. A link that names no Mac is shown as "your Mac". */
        fun parse(text: String?): PairLink? = text?.let(::parsePairLink)?.let {
            PairLink(it.host, it.port.toInt(), it.macId, it.name.ifEmpty { "your Mac" }, it.expiresAt?.toLong())
        }
    }
}
