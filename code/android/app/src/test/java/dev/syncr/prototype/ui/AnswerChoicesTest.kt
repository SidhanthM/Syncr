package dev.syncr.prototype.ui

import dev.syncr.core.CompanionMode
import org.junit.Assert.assertEquals
import org.junit.Test

class AnswerChoicesTest {
    @Test fun everyModeHasItsWordsSoOffCanBeLeftAgain() {
        assertEquals(CompanionMode.entries.toSet(), ANSWER_CHOICES.map { it.first }.toSet())
        assertEquals("Off", ANSWER_CHOICES.single { it.first == CompanionMode.OFF }.second)
    }
}
