package dev.syncr.prototype.companion

import org.junit.Assert.assertEquals
import org.junit.Test

class AskTimerTest {
    @Test fun timesFromSendingToTheFirstTextAndTheEnd() {
        var at = 5_000_000_000L
        val timer = AskTimer("m", 42) { at }
        assertEquals("model=m requestBytes=42 firstTextMs=none endMs=0 completed=false", timer.line(false))
        at += 300_000_000; timer.text()
        at += 200_000_000; timer.text() // only the first counts
        assertEquals("model=m requestBytes=42 firstTextMs=300 endMs=500 completed=true", timer.line(true))
    }
}
