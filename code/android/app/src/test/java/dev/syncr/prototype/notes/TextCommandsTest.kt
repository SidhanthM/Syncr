package dev.syncr.prototype.notes

import org.junit.Assert.*
import org.junit.Test
import dev.syncr.prototype.editor.TextSel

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
    @Test fun whatIsTypedRightAfterATurnGoesOntoTheWordsSavedLast() {
        fun on(base: String, typed: String, stored: String) = TextCommands.rebased(base, TextSel(typed, typed.length), stored)
        // The new field still showed "hello" when the last save had made it "hello wor".
        assertEquals(TextSel("hello worl", 10), on("hello", "hellol", "hello wor"))
        assertEquals(TextSel("Oh hello wor", 3), on("hello", "Oh hello", "hello wor")) // clear of it, before
        assertEquals(TextSel("oh, hello 😀!", 13), on("hello 😀", "hello 😀!", "oh, hello 😀")) // and after
        assertEquals(TextSel("hell wor", 4), on("hello", "hell", "hello wor")) // a deletion right before it
        assertEquals(TextSel("hello big world", 10), on("hello world", "hello", "hello big world")) // one round it takes no words that were saved
        assertEquals(TextSel("hellol", 6), on("hello", "hellol", "hello")) // nothing was saved meanwhile
        assertEquals(TextSel("aXc", 2), TextCommands.rebased("abc", TextSel("aXc", 2), "aXc")) // already stored does not duplicate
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
