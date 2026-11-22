package dev.syncr.prototype.stipple

import org.junit.Assert.*
import org.junit.Test

class BoundedCacheTest {
    @Test fun evictsTheLeastRecentlyUsedPastItsCap() {
        val c = BoundedCache<String, Int>(100) { it.toLong() }
        c.put("a", 40); c.put("b", 40)
        assertEquals(40, c["a"])            // a is now newer than b
        c.put("c", 40)
        assertNull(c["b"]); assertNotNull(c["a"]); assertNotNull(c["c"])
        assertTrue(c.totalBytes <= 100)
    }

    @Test fun anEntryBiggerThanTheCapStillStaysAlone() {
        val c = BoundedCache<String, Int>(10) { it.toLong() }
        c.put("a", 5); c.put("big", 50)
        assertEquals(1, c.size); assertNotNull(c["big"])
    }

    @Test fun replacingAKeyDoesNotLeakItsOldSize() {
        val c = BoundedCache<String, Int>(100) { it.toLong() }
        c.put("a", 30); c.put("a", 20)
        assertEquals(20L, c.totalBytes)
    }
}
