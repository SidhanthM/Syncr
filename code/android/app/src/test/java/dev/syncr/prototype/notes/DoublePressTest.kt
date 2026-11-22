package dev.syncr.prototype.notes

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** Flow I.2: two short presses, close together, tip off the screen. */
class DoublePressTest {
    private val d = DoublePressDetector()
    private fun press(at: Long, forMs: Long, tip: Boolean = false): Boolean {
        d.update(at, true, tip)
        return d.update(at + forMs, false, tip)
    }

    @Test fun twoQuickPressesFire() {
        assertFalse(press(0, 100)); assertTrue(press(250, 100))
    }
    @Test fun aPressOf300OrMoreIsNotShort() {
        assertFalse(press(0, 300)); assertFalse(press(350, 100))
    }
    @Test fun aPressJustUnder300IsShort() {
        assertFalse(press(0, 299)); assertTrue(press(350, 100))
    }
    @Test fun theSecondMustStartWithin400OfTheFirst() {
        assertFalse(press(0, 100)); assertFalse(press(401, 100))
        // That late press is itself a first press.
        assertTrue(press(600, 100))
    }
    @Test fun exactly400ApartStillCounts() {
        assertFalse(press(0, 100)); assertTrue(press(400, 100))
    }
    @Test fun aTipOnTheScreenDuringEitherPressVoidsIt() {
        assertFalse(press(0, 100, tip = true)); assertFalse(press(200, 100))
        assertFalse(press(1000, 100)); assertFalse(press(1200, 100, tip = true))
    }
    @Test fun aTipTouchBetweenThePressesVoidsTheFirst() {
        assertFalse(press(0, 100))
        d.update(150, false, true); d.update(200, false, false)
        assertFalse(press(250, 100))
    }
    @Test fun theSamePressReportedByTwoSourcesIsOnePress() {
        d.update(0, true, false); d.update(5, true, false); d.update(100, false, false); d.update(102, false, false)
        d.update(250, true, false); d.update(255, true, false)
        assertTrue(d.update(350, false, false))
    }
    @Test fun threeQuickPressesFireOnceThenStartOver() {
        assertFalse(press(0, 50)); assertTrue(press(150, 50)); assertFalse(press(300, 50)); assertTrue(press(450, 50))
    }
    @Test fun resetForgetsTheFirstPress() {
        press(0, 50); d.reset(); assertFalse(press(150, 50))
    }
}
