package dev.syncr.prototype.notes

import org.junit.Assert.*
import org.junit.Test

class TextCommandsTest {
    @Test fun spliceUsesUtf8AndDoesNotSplitSurrogates() {
        for ((before, after) in listOf("café 😀 end" to "café 😃 end", "a😀" to "a😀!", "中间" to "中", "" to "hello", "abc" to "")) {
            val s = TextCommands.splice(before, after)
            val bytes = before.toByteArray()
            val rebuilt = bytes.copyOfRange(0, s.first) + s.third.toByteArray() + bytes.copyOfRange(s.first + s.second, bytes.size)
            assertEquals(after, String(rebuilt))
        }
        assertEquals(Triple(6, 4, "😃"), TextCommands.splice("café 😀 end", "café 😃 end"))
    }
    @Test fun pastedLineEndingsAndNulBecomeWhatTheCoreTakes() {
        assertEquals("a\nb\nc\nd", TextCommands.plain("a\r\nb\rc\u0000\nd"))
        assertEquals("plain\ntext", TextCommands.plain("plain\ntext"))
    }
    @Test fun onlyAChangedHeadIsAConflict() {
        assertTrue(TextCommands.isConflict("This text changed on another device. Copy your draft and reopen the editor."))
        assertTrue(TextCommands.isConflict("Text arrived from another device. Reopen the editor before saving."))
        assertFalse(TextCommands.isConflict("Text is too large (1 MB maximum).")); assertFalse(TextCommands.isConflict(null))
    }
    @Test fun aLongAnswerIsCutIntoPiecesThatFitAThreadMessage() {
        assertEquals(listOf("short"), TextCommands.pieces(" short "))
        val hindi = (1..900).joinToString("\n") { "नमस्ते दुनिया 😀 $it" }
        val parts = TextCommands.pieces(hindi)
        assertTrue(parts.size > 1)
        assertTrue(parts.all { it.toByteArray().size <= 8192 && !it.contains('\uFFFD') })
        assertEquals(hindi.replace("\n", ""), parts.joinToString("").replace("\n", ""))
    }
    @Test fun hitsAreBoundedAndDistinguishResponses() {
        val hit = ContentHit(ContentTarget("block", false), 100f, 260f, 1400f, 64f)
        assertTrue(hit.contains(120f, 270f)); assertFalse(hit.contains(99f, 270f))
        assertFalse(hit.contains(120f, 325f)); assertFalse(hit.target.response)
    }
}
