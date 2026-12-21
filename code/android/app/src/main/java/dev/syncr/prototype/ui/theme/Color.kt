package dev.syncr.prototype.ui.theme

import androidx.compose.runtime.Immutable
import androidx.compose.ui.graphics.Color

/** The one accent (design `--accent`): active tool, selection and the ring. A mark, never text on light paper. */
val DustyRose = Color(PhoneColours.accent(false))

/**
 * Paper and chrome colours as ARGB ints, shared with the Android [dev.syncr.prototype.notes.NoteCanvasView].
 * The paper itself comes from the generated [NotePalette] so the phone and the Mac agree; ink colours stay
 * in `inkColour()` and the paper never competes with them.
 */
object PaperPalette {
    fun desk(dark: Boolean): Int = NotePalette.desk(dark)
    fun paper(dark: Boolean): Int = NotePalette.paper(dark)
    /** Hairline page edge; dotted lines are reserved for lasso and selection. */
    fun hairline(dark: Boolean): Int = PhoneColours.hairline(dark)
    fun quiet(dark: Boolean): Int = PhoneColours.faint(dark) // --faint
}

/**
 * Colour tokens. Light values are the design's `:root`; dark values follow its dark sheet
 * (`#sheet-dark`: #161616 ground, #f0efea text, #8f8e88 quiet, #3a3a38 rules). Names predating the
 * design are kept where code uses them ([desk], [dots]).
 *
 * Surfaces rise in four steps ([desk], [surface1], [surface2], [surface3]); in dark mode each is lighter than the
 * last and the raised ones draw a faint top edge, in light mode they stay near white and cast a shadow
 * ([raised]). Pressed and selected fills are the ink colour at 6% and 10%, so they work on every level.
 *
 * Text contrast (WCAG AA, 4.5:1) holds for [ink], [muted] and [destructive] on all four surfaces (`ColorContrastTest`).
 * [faint], [accent] and [attention] are for marks and decoration only.
 */
@Immutable
data class SyncrColors(
    /** `--page`: the ground behind the library and settings. */
    val desk: Color,
    /** The note's paper ([NotePalette]); also the card thumbnails' ground. */
    val paper: Color,
    /** Note cards, the editing field's backing, inline panels. */
    val surface1: Color,
    /** Sheets, the tool bubble and its bar, the editor toolbar, the ask sheet. */
    val surface2: Color,
    /** Menus, popovers, dialogs and toasts: the highest level. */
    val surface3: Color,
    /** `--tint`: the pressed fill, the ink colour at 6%; also quiet placeholders. */
    val tint: Color,
    /** The selected fill, the ink colour at 10%. */
    val selectedFill: Color,
    /** `--ink`: primary text and glyphs. */
    val ink: Color,
    /** `--muted`: secondary text. */
    val muted: Color,
    /** `--faint`: disabled glyphs, decoration and the "not connected" ring. Not for reading text. */
    val faint: Color,
    /** `--line`: hairline dividers and card edges. */
    val dots: Color,
    /** `--line-strong`: chip outlines, dashed "New note" edge, floating chrome edge. */
    val lineStrong: Color,
    /** `--accent`. */
    val accent: Color,
    /** `--accent-soft`: the selected tool's fill. */
    val accentSoft: Color,
    /** `--amber`: needs-attention marks. */
    val attention: Color,
    /** `--amber-soft`: the attention banner's ground. */
    val attentionSoft: Color,
    /** Text and glyphs for permanent or destructive actions; also the Tablet mark while the Mac link is down. */
    val destructive: Color,
    /** The Tablet mark while the Mac link is up. */
    val linked: Color,
    /** Behind sheets and dialogs. */
    val scrim: Color,
    val dark: Boolean,
)

internal val LightColors = SyncrColors(
    desk = Color(PhoneColours.desk(false)),
    paper = Color(NotePalette.paper(false)),
    surface1 = Color(PhoneColours.surface1(false)),
    surface2 = Color(PhoneColours.surface2(false)),
    surface3 = Color(PhoneColours.surface3(false)),
    tint = Color(PhoneColours.tint(false)),
    selectedFill = Color(PhoneColours.selectedFill(false)),
    ink = Color(PhoneColours.ink(false)),
    muted = Color(PhoneColours.muted(false)),
    faint = Color(PhoneColours.faint(false)),
    dots = Color(PhoneColours.dots(false)),
    lineStrong = Color(PhoneColours.lineStrong(false)),
    accent = DustyRose,
    accentSoft = Color(PhoneColours.accentSoft(false)),
    attention = Color(PhoneColours.attention(false)),
    attentionSoft = Color(PhoneColours.attentionSoft(false)),
    destructive = Color(PhoneColours.destructive(false)),
    linked = Color(PhoneColours.linked(false)),
    scrim = Color(PhoneColours.scrim(false)),
    dark = false,
)

internal val DarkColors = SyncrColors(
    desk = Color(PhoneColours.desk(true)),
    paper = Color(NotePalette.paper(true)),
    surface1 = Color(PhoneColours.surface1(true)),
    surface2 = Color(PhoneColours.surface2(true)),
    surface3 = Color(PhoneColours.surface3(true)),
    tint = Color(PhoneColours.tint(true)),
    selectedFill = Color(PhoneColours.selectedFill(true)),
    ink = Color(PhoneColours.ink(true)),
    muted = Color(PhoneColours.muted(true)),
    faint = Color(PhoneColours.faint(true)),
    dots = Color(PhoneColours.dots(true)),
    lineStrong = Color(PhoneColours.lineStrong(true)),
    accent = DustyRose,
    accentSoft = Color(PhoneColours.accentSoft(true)),
    attention = Color(PhoneColours.attention(true)),
    attentionSoft = Color(PhoneColours.attentionSoft(true)),
    destructive = Color(PhoneColours.destructive(true)),
    linked = Color(PhoneColours.linked(true)),
    scrim = Color(PhoneColours.scrim(true)),
    dark = true,
)
