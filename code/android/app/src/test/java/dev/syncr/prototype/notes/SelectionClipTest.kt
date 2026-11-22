package dev.syncr.prototype.notes

import dev.syncr.core.Affine
import dev.syncr.core.Base
import dev.syncr.core.Brush
import dev.syncr.core.BrushFamily
import dev.syncr.core.BrushSize
import dev.syncr.core.CommandBody
import dev.syncr.core.InkColour
import dev.syncr.core.MarkMutation
import dev.syncr.core.Oklch
import dev.syncr.core.PenLook
import dev.syncr.core.TextStyle
import dev.syncr.prototype.notes.CanvasFixtures.line
import dev.syncr.prototype.notes.CanvasFixtures.pen
import dev.syncr.prototype.notes.CanvasFixtures.state
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** Flow S.3: each restyle rule, and the clipboard's round trip into commands with fresh ids. */
class SelectionClipTest {
    // ---- restyle rules ----
    @Test fun colourChangesOnlyTheInk() {
        val b = Brush(BrushFamily.PEN, BrushSize.LARGE, InkColour.INK, look = PenLook.BALLPOINT)
        val red = StyleRules.brush(b, StyleChange.Ink(Ink.Named(InkColour.RED)))
        assertEquals(b.copy(colour = InkColour.RED), red)
        val custom = StyleRules.brush(b, StyleChange.Ink(Ink.Custom(Oklch(0.6f, 0.1f, 200f))))
        assertEquals(Oklch(0.6f, 0.1f, 200f), custom.customInk)
        assertEquals(BrushSize.LARGE, custom.size); assertEquals(PenLook.BALLPOINT, custom.look)
        assertEquals(InkColour.GREEN, StyleRules.brush(custom, StyleChange.Ink(Ink.Named(InkColour.GREEN))).colour)
        assertEquals(null, StyleRules.brush(custom, StyleChange.Ink(Ink.Named(InkColour.GREEN))).customInk)
    }
    @Test fun thicknessStepsOnceEachWayWithinTheBrushLimits() {
        assertEquals(BrushSize.MEDIUM, StyleRules.brush(pen.copy(size = BrushSize.SMALL), StyleChange.Thicker).size)
        assertEquals(BrushSize.LARGE, StyleRules.brush(pen, StyleChange.Thicker).size)
        assertEquals(BrushSize.LARGE, StyleRules.brush(pen.copy(size = BrushSize.LARGE), StyleChange.Thicker).size)
        assertEquals(BrushSize.SMALL, StyleRules.brush(pen, StyleChange.Thinner).size)
        val small = pen.copy(size = BrushSize.SMALL)
        assertEquals(small, StyleRules.brush(small, StyleChange.Thinner)) // nothing to change: nothing staged
    }
    @Test fun penChangesOnlyTheFamilyAndLook() {
        val blue = pen.copy(size = BrushSize.LARGE, colour = InkColour.BLUE)
        val highlighter = StyleRules.brush(blue, StyleChange.Pen(InkTool.HIGHLIGHTER))
        assertEquals(BrushFamily.HIGHLIGHTER, highlighter.family); assertEquals(null, highlighter.look)
        assertEquals(InkColour.BLUE, highlighter.colour); assertEquals(BrushSize.LARGE, highlighter.size)
        assertEquals(PenLook.FINELINER, StyleRules.brush(highlighter, StyleChange.Pen(InkTool.FINELINER)).look)
        assertEquals(BrushFamily.PEN, StyleRules.brush(highlighter, StyleChange.Pen(InkTool.FINELINER)).family)
        assertEquals(null, StyleRules.brush(pen.copy(look = PenLook.BALLPOINT), StyleChange.Pen(InkTool.FOUNTAIN)).look) // fountain is the absence of a look
    }
    @Test fun textTakesColourOnly() {
        val style = TextStyle(BrushSize.MEDIUM, InkColour.INK)
        assertEquals(style.copy(colour = InkColour.RED), StyleRules.text(style, StyleChange.Ink(Ink.Named(InkColour.RED))))
        assertEquals(style, StyleRules.text(style, StyleChange.Thicker))
        assertEquals(style, StyleRules.text(style, StyleChange.Thinner))
        assertEquals(style, StyleRules.text(style, StyleChange.Pen(InkTool.HIGHLIGHTER)))
        assertEquals(style, StyleRules.text(style, StyleChange.Ink(Ink.Custom(Oklch(0.6f, 0.1f, 200f)))))
    }

    // ---- clipboard to commands ----
    private val note = state(emptyList(), emptyMap()).snapshot!!
    private val encode = { c: dev.syncr.core.SampleChannels -> ByteArray(c.x.size) { it.toByte() } }
    private fun ops(): () -> String { var n = 0; return { "op${n++}" } }
    private val stroke = ClipStroke("sheet", line(0f to 0f, 10f to 10f), pen, IDENTITY, Bounds(0f, 0f, 10f, 10f))
    private val moved = ClipStroke("sheet", line(0f to 0f, 10f to 10f), pen, translation(5.0, 0.0), Bounds(5f, 0f, 15f, 10f))
    private val words = ClipText("sheet", "hi", 300f, TextStyle(BrushSize.MEDIUM, InkColour.RED), 100f, 200f, Bounds(100f, 200f, 400f, 260f))

    @Test fun pastedMarksGetFreshIdsInOneCommandAndAPlainStrokeNeedsNoSecond() {
        val plan = SelectionCommands.add(note, Clip(listOf(stroke, words)), 0f to 0f, { it.sheetId }, { 0f to 0f }, listOf("n1", "n2"), ops(), encode)
        assertEquals(0, plan.skipped)
        val command = plan.commands.single()
        assertEquals(listOf("creation"), command.dependencies)
        val marks = (command.body as CommandBody.Marks).mutations
        val add = marks[0] as MarkMutation.AddStroke
        assertEquals("n1", add.markId); assertEquals(pen, add.brush); assertArrayEquals(byteArrayOf(0, 1), add.samples)
        val text = marks[1] as MarkMutation.AddText
        assertEquals("n2", text.markId); assertEquals("hi", text.text); assertEquals(100f, text.originX); assertEquals(200f, text.originY)
        assertEquals(InkColour.RED, text.style.colour)
    }
    @Test fun aMovedStrokeGetsItsTransformInASecondCommandThatDependsOnTheFirst() {
        val plan = SelectionCommands.add(note, Clip(listOf(moved)), 24f to 24f, { it.sheetId }, { 0f to 0f }, listOf("n1"), ops(), encode)
        assertEquals(2, plan.commands.size)
        val (first, second) = plan.commands
        assertEquals(listOf(first.operationId), second.dependencies)
        val t = (second.body as CommandBody.Marks).mutations.single() as MarkMutation.TransformStroke
        assertEquals("n1", t.markId); assertEquals(Base.Operation(first.operationId), t.base)
        assertEquals(Affine(1.0, 0.0, 0.0, 1.0, 29.0, 24.0), t.transform) // its own move, then the offset
    }
    @Test fun theTransformIsConjugatedIntoThePageItLandsOn() {
        // The page sits at (1000, 500) on the paper; the clip's canvas transform and shift are in paper units.
        val plan = SelectionCommands.add(note, Clip(listOf(stroke, words)), 1000f to 500f, { it.sheetId }, { 1000f to 500f }, listOf("n1", "n2"), ops(), encode)
        assertEquals(1, plan.commands.size) // shifted by exactly the page's place: local identity
        val text = (plan.commands.single().body as CommandBody.Marks).mutations[1] as MarkMutation.AddText
        assertEquals(100f, text.originX); assertEquals(200f, text.originY)
    }
    @Test fun marksForASheetTheNoteDoesNotHaveAreSkippedAndCounted() {
        val plan = SelectionCommands.add(note, Clip(listOf(stroke, words.copy(sheetId = "elsewhere"))), 0f to 0f, { it.sheetId }, { 0f to 0f }, listOf("n1", "n2"), ops(), encode)
        assertEquals(1, plan.skipped)
        assertEquals(1, ((plan.commands.single().body as CommandBody.Marks).mutations).size)
        val none = SelectionCommands.add(note, Clip(listOf(words.copy(sheetId = "elsewhere"))), 0f to 0f, { it.sheetId }, { 0f to 0f }, listOf("n1"), ops(), encode)
        assertTrue(none.commands.isEmpty()); assertEquals(1, none.skipped)
    }
    @Test fun clipBoundsSpanEveryItem() {
        assertEquals(Bounds(5f, 0f, 400f, 260f), Clip(listOf(moved, words)).bounds)
        assertTrue(Clip(emptyList()).isEmpty)
    }
    @Test fun theClipboardHoldsWhatWasCopiedAcrossDocuments() {
        SelectionClipboard.clip = Clip(listOf(stroke))
        assertTrue(SelectionClipboard.hasContent)
        SelectionClipboard.clip = Clip(emptyList())
        assertFalse(SelectionClipboard.hasContent)
        SelectionClipboard.clip = null
    }
}
