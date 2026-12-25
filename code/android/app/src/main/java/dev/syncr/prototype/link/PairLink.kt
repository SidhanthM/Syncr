package dev.syncr.prototype.link

import dev.syncr.core.parsePairLink

/**
 * The link in the Mac's "Pair a phone" QR code, as [parsePairLink] reads it (only a well-formed link to a local-network
 * address). It says where the Mac listens and who it is, never a secret: the four digits pair. [expiresAt] is unix seconds;
 * after it the code is no longer offered.
 */
data class PairLink(val host: String, val port: Int, val macId: String, val name: String, val expiresAt: Long? = null) {
    val endpoint get() = Endpoint(host, port, name, macId)

    fun expired(nowSeconds: Long) = expiresAt != null && nowSeconds > expiresAt

    companion object {
        /** Null unless [text] is a pairing link. A link that names no Mac is shown as "your Mac". */
        fun parse(text: String?): PairLink? = text?.let(::parsePairLink)?.let {
            PairLink(it.host, it.port.toInt(), it.macId, it.name.ifEmpty { "your Mac" }, it.expiresAt?.toLong())
        }
    }
}
