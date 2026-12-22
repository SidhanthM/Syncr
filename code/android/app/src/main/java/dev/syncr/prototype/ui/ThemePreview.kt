package dev.syncr.prototype.ui

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.drawText
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.rememberTextMeasurer
import androidx.compose.ui.unit.dp
import dev.syncr.core.Theme
import dev.syncr.core.ThemeColour
import dev.syncr.core.themePalette
import dev.syncr.prototype.ui.theme.PaperColours
import dev.syncr.prototype.ui.theme.Syncr
import dev.syncr.prototype.ui.theme.syncrColors

/** The preview's size in its own units; [themePreview] places everything in these. */
internal const val PREVIEW_WIDTH = 300f
internal const val PREVIEW_HEIGHT = 188f
/** How much of itself a part keeps while another colour is being shown. */
private const val DIMMED = 0.22f

/**
 * One thing drawn in the preview: a filled (and maybe edged) rounded rectangle, or [word] in [ink] inside it. [colour] is the
 * theme colour it shows, null for the paper, which no theme changes.
 */
internal data class PreviewPart(
    val colour: ThemeColour?, val rect: Rect, val ink: Color, val corner: Float = 0f, val word: String? = null,
    val centred: Boolean = false, val edge: Color? = null,
)

/**
 * Two small phone screens in [theme], as the app would draw them: the home page, and a sheet over it. Back to front. On a
 * light theme the app's floating surfaces are blended from the panel colour, not the raised one, so they count as panel.
 */
internal fun themePreview(theme: Theme): List<PreviewPart> {
    val palette = themePalette(theme)
    val c = syncrColors(palette, theme.dark)
    val raised = Color(palette.raised.toLong())
    val floating = if (theme.dark) ThemeColour.RAISED else ThemeColour.PANEL
    val paperInk = Color(PaperColours.ink(theme.dark))
    return buildList {
        fun box(colour: ThemeColour?, l: Float, t: Float, r: Float, b: Float, fill: Color, corner: Float = 0f, edge: Color? = null) =
            add(PreviewPart(colour, Rect(l, t, r, b), fill, corner, edge = edge))
        fun word(colour: ThemeColour, l: Float, t: Float, r: Float, b: Float, text: String, ink: Color, centred: Boolean = false) =
            add(PreviewPart(colour, Rect(l, t, r, b), ink, word = text, centred = centred))

        // Home.
        box(ThemeColour.SIDEBAR, 0f, 0f, 146f, 188f, c.desk, 14f, c.lineStrong)
        word(ThemeColour.TEXT, 12f, 10f, 62f, 26f, "Notes", c.ink)
        box(ThemeColour.CONNECTED, 122f, 13f, 134f, 25f, c.linked, 6f)
        word(ThemeColour.QUIET, 12f, 31f, 52f, 43f, "Today", c.muted)
        box(ThemeColour.PANEL, 12f, 47f, 134f, 142f, c.surface1, 9f, c.dots)
        box(null, 18f, 53f, 128f, 120f, c.paper, 5f)
        box(null, 26f, 64f, 98f, 68f, paperInk, 2f)
        box(null, 26f, 76f, 114f, 80f, paperInk, 2f)
        box(null, 26f, 88f, 80f, 92f, paperInk, 2f)
        word(ThemeColour.TEXT, 20f, 125f, 90f, 138f, "Groceries", c.ink)
        box(floating, 26f, 150f, 120f, 178f, c.surface2, 14f, c.lineStrong)
        box(ThemeColour.ACCENT, 31f, 153f, 53f, 175f, c.accentSoft, 11f, c.accent)
        box(ThemeColour.TEXT, 38f, 160f, 46f, 168f, c.ink, 4f)
        box(ThemeColour.TEXT, 68f, 160f, 76f, 168f, c.ink, 4f)
        box(ThemeColour.TEXT, 96f, 160f, 104f, 168f, c.ink, 4f)

        // A sheet over home.
        box(ThemeColour.SIDEBAR, 154f, 0f, 300f, 188f, c.desk, 14f, c.lineStrong)
        box(ThemeColour.NEEDS_YOU, 162f, 9f, 292f, 29f, c.attentionSoft, 7f, c.attention)
        word(ThemeColour.NEEDS_YOU, 168f, 12f, 286f, 26f, "Your Mac needs you", c.attention)
        box(floating, 154f, 37f, 300f, 188f, c.surface2, 14f, c.lineStrong)
        word(ThemeColour.TEXT, 166f, 46f, 226f, 62f, "Settings", c.ink)
        box(ThemeColour.RAISED, 262f, 47f, 288f, 61f, raised, 4f, c.lineStrong)
        word(ThemeColour.TEXT, 262f, 47f, 288f, 61f, "Aa", c.ink, centred = true)
        word(ThemeColour.TEXT, 166f, 70f, 242f, 83f, "Tapered ends", c.ink)
        box(ThemeColour.BUTTON, 260f, 69f, 288f, 85f, c.button, 8f)
        box(ThemeColour.BUTTON, 274f, 71f, 286f, 83f, c.buttonText, 6f)
        box(ThemeColour.ACCENT, 162f, 92f, 292f, 112f, c.selectedFill, 6f)
        word(ThemeColour.TEXT, 168f, 96f, 232f, 108f, "Chosen row", c.ink)
        word(ThemeColour.QUIET, 166f, 120f, 262f, 133f, "Labels and hints", c.muted)
        box(null, 166f, 154f, 220f, 176f, c.surface1, 11f, c.lineStrong)
        word(ThemeColour.DISCONNECTED, 166f, 154f, 220f, 176f, "Delete", c.destructive, centred = true)
        box(ThemeColour.BUTTON, 232f, 154f, 288f, 176f, c.button, 11f)
        word(ThemeColour.BUTTON, 232f, 154f, 288f, 176f, "Done", c.buttonText, centred = true)
    }
}

/** The smallest part under a point in preview units; of two the same size, the one in front. */
internal fun previewPartAt(parts: List<PreviewPart>, at: Offset): PreviewPart? =
    parts.asReversed().filter { it.rect.contains(at) }.minByOrNull { it.rect.width * it.rect.height }

/**
 * A small Syncr drawn in the theme being edited, never the current one. The parts of [shown] stand out: the rest is dimmed
 * and they are ringed. A tap hands [onPick] the colour of the smallest part there. One element for TalkBack; the colour rows
 * are the way to edit.
 */
@Composable
internal fun ThemePreview(theme: Theme, shown: ThemeColour?, onPick: (ThemeColour) -> Unit) {
    val c = Syncr.colors
    val parts = remember(theme) { themePreview(theme) }
    val latest by rememberUpdatedState(parts)
    val pick by rememberUpdatedState(onPick)
    val measurer = rememberTextMeasurer()
    val type = Syncr.type.label
    Canvas(Modifier.fillMaxWidth().padding(2.dp).aspectRatio(PREVIEW_WIDTH / PREVIEW_HEIGHT)
        .semantics { contentDescription = "Preview of ${theme.name}: Syncr's home page and a sheet in its colours" }
        .pointerInput(Unit) {
            detectTapGestures { at -> previewPartAt(latest, at * (PREVIEW_WIDTH / size.width))?.colour?.let { pick(it) } }
        }) {
        val unit = size.width / PREVIEW_WIDTH
        fun scaled(r: Rect) = Rect(r.left * unit, r.top * unit, r.right * unit, r.bottom * unit)
        parts.forEach { part ->
            val rect = scaled(part.rect)
            val alpha = if (shown == null || part.colour == shown) 1f else DIMMED
            val ink = part.ink.copy(alpha = part.ink.alpha * alpha)
            if (part.word != null) {
                // Sized in pixels of the drawing, so the phone's font size does not push words out of the picture.
                val text = measurer.measure(part.word, TextStyle(fontFamily = type.fontFamily, fontWeight = FontWeight.SemiBold,
                    fontSize = (9f * unit).toSp(), color = ink), maxLines = 1)
                val x = if (part.centred) rect.center.x - text.size.width / 2f else rect.left
                drawText(text, topLeft = Offset(x, rect.center.y - text.size.height / 2f))
            } else {
                val corner = CornerRadius(part.corner * unit)
                drawRoundRect(ink, rect.topLeft, rect.size, corner)
                part.edge?.let { drawRoundRect(it.copy(alpha = it.alpha * alpha), rect.topLeft, rect.size, corner, style = Stroke(1.dp.toPx())) }
            }
        }
        // Rings in the current theme's ink with its surface inside, so one of the two shows on any colour.
        parts.filter { shown != null && it.colour == shown }.forEach { part ->
            val rect = scaled(part.rect).inflate(1.5.dp.toPx())
            val corner = CornerRadius(maxOf(part.corner, 3f) * unit)
            drawRoundRect(c.ink, rect.topLeft, rect.size, corner, style = Stroke(2.5.dp.toPx()))
            drawRoundRect(c.surface2, rect.topLeft, rect.size, corner, style = Stroke(1.dp.toPx()))
        }
    }
}
