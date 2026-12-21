package dev.syncr.prototype.link

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class BleWriteWatchdogTest {
    private class FakeTimer {
        var pending: (() -> Unit)? = null
        var lastDelay = 0L
        var cancels = 0
        fun schedule(delayMs: Long, action: () -> Unit) {
            lastDelay = delayMs
            pending = action
        }
        fun cancel() {
            cancels++
            pending = null
        }
        fun fire() {
            val r = pending
            pending = null
            r?.invoke()
        }
    }

    @Test
    fun normalCompletionCancelsWatchdogWithoutTimeout() {
        val timer = FakeTimer()
        var resumed = 0
        val dog = BleWriteWatchdog(timer::schedule, timer::cancel) { resumed++ }

        dog.arm(45)
        assertEquals(45L, timer.lastDelay)
        assertTrue(dog.completed())
        timer.fire()

        assertEquals(0, resumed)
        assertEquals(0L, dog.timeouts)
        assertFalse(dog.completed())
    }

    @Test
    fun lostCallbackTriggersTimeoutAndResumesOnce() {
        val timer = FakeTimer()
        var resumed = 0
        val dog = BleWriteWatchdog(timer::schedule, timer::cancel) { resumed++ }

        dog.arm(45)
        timer.fire()

        assertEquals(1, resumed)
        assertEquals(1L, dog.timeouts)
        // A late callback arriving after the watchdog already resumed and drained is ignored.
        assertFalse(dog.completed())
    }

    @Test
    fun staleScheduledActionCannotFireAfterReArmOrReset() {
        val scheduled = mutableListOf<() -> Unit>()
        var resumed = 0
        val dog = BleWriteWatchdog(
            schedule = { _, action -> scheduled += action },
            cancel = {},
            onTimeout = { resumed++ },
        )

        dog.arm(45)
        val first = scheduled.last()
        dog.arm(60)
        val second = scheduled.last()

        // Even if the platform delivers the superseded runnable, token check ignores it.
        first()
        assertEquals(0, resumed)

        dog.reset()
        second()
        assertEquals(0, resumed)
        assertEquals(0L, dog.timeouts)
    }
}
