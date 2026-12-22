package dev.syncr.prototype.ui.theme

import androidx.compose.runtime.Immutable
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.compositeOver
import androidx.compose.ui.graphics.luminance
import dev.syncr.core.ThemePalette

/**
 * The page and what is drawn straight on it, as ARGB ints for the [dev.syncr.prototype.notes.NoteCanvasView]. It comes from the
 * generated [PaperColours], the same on the Mac: dark or light, never a theme's.
 */
object PaperPalette {
    fun desk(dark: Boolean): Int = PaperColours.desk(dark)
    fun paper(dark: Boolean): Int = PaperColours.page(dark)
    /** Hairline page edge; dotted lines are reserved for lasso and selection. */
    fun hairline(dark: Boolean): Int = PaperColours.hairline(dark)
    fun quiet(dark: Boolean): Int = PaperColours.muted(dark)
    fun accent(dark: Boolean): Int = PaperColours.accent(dark)
}

/**
 * What the app draws with: the chrome's colours, from the chosen theme ([syncrColors]), and the paper's ([paper], [paperDesk]),
 * which may be dark inside light chrome and the other way round. A thing with its own surface takes chrome for its ground and
 * words; a thing drawn on the page takes [PaperColours].
 *
 * Surfaces rise in four steps ([desk], [surface1], [surface2], [surface3]); a dark theme's raised ones draw a faint top edge, a
 * light theme's cast a shadow ([raised]). [faint], [accent] and [attention] are for marks and decoration, not for reading.
 */
@Immutable
data class SyncrColors(
    /** The ground behind the library (the theme's sidebar colour). */
    val desk: Color,
    /** The note's page; also the card thumbnails' ground. */
    val paper: Color,
    /** The ground round the page on the note screen. */
    val paperDesk: Color,
    /** Note cards, the editing field's backing, inline panels. */
    val surface1: Color,
    /** Sheets, the tool bubble and its bar, the editor toolbar, the ask sheet. */
    val surface2: Color,
    /** Menus, popovers, dialogs and toasts: the highest level. */
    val surface3: Color,
    /** The hover fill; also quiet placeholders. */
    val tint: Color,
    /** The selected fill: a light tint of the accent. */
    val selectedFill: Color,
    /** Primary text and glyphs. */
    val ink: Color,
    /** Secondary text. */
    val muted: Color,
    /** Disabled glyphs, decoration and the "not connected" ring. Not for reading text. */
    val faint: Color,
    /** Hairline dividers and card edges. */
    val dots: Color,
    /** Chip outlines, the dashed "New note" edge, the floating chrome's edge. */
    val lineStrong: Color,
    val accent: Color,
    /** The selected tool's fill. */
    val accentSoft: Color,
    /** The button that goes ahead, and switches that are on. */
    val button: Color,
    /** The words on [button]. */
    val buttonText: Color,
    /** Needs-attention marks. */
    val attention: Color,
    /** The attention banner's ground. */
    val attentionSoft: Color,
    /** Text and glyphs for permanent or destructive actions; also the Tablet mark while the Mac link is down. */
    val destructive: Color,
    /** The Tablet mark while the Mac link is up. */
    val linked: Color,
    /** Behind sheets and dialogs. */
    val scrim: Color,
    /** The theme's mark: the chrome is dark. */
    val dark: Boolean,
    /** The page is dark; ink on it takes its dark colours. */
    val paperDark: Boolean,
) {
    /**
     * A pen's colour ([argb] for dark or light paper) as a mark on a themed surface: as the page has it, unless it would be lost
     * there (black ink's dot on a dark bar), then the theme's kind of it.
     */
    fun onChrome(argb: (dark: Boolean) -> Int): Color {
        val asWritten = Color(argb(paperDark))
        val a = asWritten.compositeOver(surface2).luminance(); val b = surface2.luminance()
        return if ((maxOf(a, b) + 0.05f) / (minOf(a, b) + 0.05f) >= MARK_CONTRAST) asWritten else Color(argb(dark))
    }

    private companion object { const val MARK_CONTRAST = 1.6f }
}

private fun colour(argb: UInt) = Color(argb.toLong())

/** [palette] (the core's blend of a theme's ten colours) and the page, dark or light. */
fun syncrColors(palette: ThemePalette, paperDark: Boolean) = SyncrColors(
    desk = colour(palette.sidebar),
    paper = Color(PaperColours.page(paperDark)),
    paperDesk = Color(PaperColours.desk(paperDark)),
    surface1 = colour(palette.panel),
    surface2 = colour(palette.lifted),
    surface3 = colour(palette.highest),
    tint = colour(palette.hover),
    selectedFill = colour(palette.selected),
    ink = colour(palette.text),
    muted = colour(palette.quiet),
    faint = colour(palette.faint),
    dots = colour(palette.hairline),
    lineStrong = colour(palette.hairlineStrong),
    accent = colour(palette.accent),
    accentSoft = colour(palette.accentSoft),
    button = colour(palette.button),
    buttonText = colour(palette.buttonText),
    attention = colour(palette.needsYou),
    attentionSoft = colour(palette.needsYouSoft),
    destructive = colour(palette.disconnected),
    linked = colour(palette.connected),
    scrim = colour(palette.scrim),
    dark = palette.dark,
    paperDark = paperDark,
)
