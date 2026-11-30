package dev.syncr.prototype.link

import org.junit.Assert.*
import org.junit.Test

/** What the phone adds to the core's reading of a pairing link: the endpoint it connects to, and whether the code has run out. */
class PairLinkTest {
    private val mac = "0123456789abcdef0123456789abcdef"

    @Test fun noTextIsNoLinkAndALinkNamesItsEndpoint() {
        assertNull(PairLink.parse(null))
        val link = PairLink.parse("syncr://pair?h=192.168.1.20&p=51234&m=$mac&n=MacBook%20Air&e=1790000000")!!
        assertEquals(Endpoint("192.168.1.20", 51234, "MacBook Air", mac), link.endpoint)
    }

    @Test fun anExpiredCodeIsKnownByItsTime() {
        val link = PairLink("10.0.0.2", 5050, mac, "Mac", expiresAt = 1_000)
        assertFalse(link.expired(999)); assertFalse(link.expired(1_000)); assertTrue(link.expired(1_001))
        assertFalse(PairLink("10.0.0.2", 5050, mac, "Mac").expired(Long.MAX_VALUE))
    }
}
