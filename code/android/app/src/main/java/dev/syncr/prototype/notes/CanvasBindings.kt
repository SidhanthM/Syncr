package dev.syncr.prototype.notes

import dev.syncr.core.Brush
import dev.syncr.core.BrushFamily
import dev.syncr.core.BrushSize
import dev.syncr.core.InkColour
import dev.syncr.core.SampleChannels
import dev.syncr.prototype.link.InkMirror

/** How the screen sets [NoteCanvasView]: the tool and the settings, handed over whole as [NoteCanvasView.props]. */
data class CanvasProps(
    /**
     * Read mode: the pen pans and zooms like a finger and nothing is written, erased, selected, or typed. Set by the screen
     * from the note's per-device choice; turning it on abandons whatever gesture, selection or open field there was.
     */
    val reading: Boolean = false,
    val brush: Brush = Brush(BrushFamily.PEN, BrushSize.MEDIUM, InkColour.INK),
    val eraser: Boolean = false,
    val lasso: Boolean = false,
    /** With [lasso]: the loop chooses what is inside it for the companion instead of selecting it. */
    val aiLasso: Boolean = false,
    /** The Type tool is active: finger taps type whatever the last pen tool was, and the pen still draws with it. */
    val typing: Boolean = false,
    /** The tool bar, its options or a menu is open; a tap that lands while it is only dismisses it. */
    val chromeOpen: Boolean = false,
    // Settings → Pen & gestures (ui/AppPreferences.kt).
    val sideButtonErases: Boolean = true,
    /** The side button opens the tool fan instead of erasing while held. */
    val sideButtonFan: Boolean = false,
    val doubleTapFit: Boolean = true,
    val palmMs: Long = NoteCanvasView.PALM_MS,
    /** The Lasso tool selects by dragging a rectangle instead of drawing a path (remembered by the tool's options). */
    val lassoBox: Boolean = false,
    /**
     * The live mirror to the Mac (wifi-link-v0 §3.4), or null. The pen thread only hands it samples; it never waits
     * (see [dev.syncr.prototype.link.PenFeed]).
     */
    val mirror: InkMirror? = null,
)

/** What [NoteCanvasView] reports to the screen and asks of it. Each does nothing unless the screen says otherwise. */
data class CanvasCallbacks(
    /** A finished stroke; returns the staged preview, or null when it was not staged. */
    val onStroke: (sheetId: String, SampleChannels, Brush) -> InkPreview? = { _, _, _ -> null },
    /** An eraser or selection edit; returns whether it was staged. */
    val onMarks: (MarkEdit) -> Boolean = { false },
    val onError: (String) -> Unit = {},
    /** Finger-tap commands (undo/redo). FIT is handled by the view and also reported. */
    val onTap: (TapCommand) -> Unit = {},
    val onContent: (ContentTarget) -> Unit = {},
    /** A tap on a glyph control of a thread, margin card or sketch. Folding is the view's own and is not reported. */
    val onControl: (CardControl) -> Unit = {},
    /** A finger held on an answer or a drawing without moving, at this point of the view. */
    val onAnswerHeld: (String, Float, Float) -> Unit = { _, _, _ -> },
    /** A finger held on an answer while the words are being typed: typing is over. */
    val onEndTyping: () -> Unit = {},
    /** An answer dragged or moved to where it now stands. */
    val onStand: (String, dev.syncr.core.StandTo) -> Unit = { _, _ -> },
    /** The pen has played the whole of the sketch with this key. */
    val onSketchPlayed: (String) -> Unit = {},
    /** A tap on a rendered task box: the text block and the line to flip. */
    val onTask: (String, Int) -> Unit = { _, _ -> },
    /** Hears whether the page's own title is on screen (the title chip hides while it is). */
    val onTitleVisible: (Boolean) -> Unit = {},
    /** Where the line under the page's title is on screen; not on a canvas. */
    /** Where the title's row is, in screen px: the column's right end, the row's middle and where the title's words end. NaN when
     * there is no room for a control there: no title, the row off screen or too small to part it from the text. */
    val onTitleRow: (right: Float, middle: Float, wordsEnd: Float) -> Unit = { _, _, _ -> },
    /** The page was laid out: what ink's homes are read from. */
    val onInkShown: (noteId: String, gaps: Map<Int, Float>, feet: Map<Int, Float>, shifts: Map<String, Pt>) -> Unit = { _, _, _, _ -> },
    /** Hears whether the page is scrolled, so that content sits under the status bar. */
    val onContentUnderTop: (Boolean) -> Unit = {},
    /** Hears the page scroll: positive pixels when it moves toward the end of the note (reading down), negative back up. */
    val onScrolled: (Float) -> Unit = {},
    /** Hears the pen touch down or lift, so the sticky title can step aside. */
    val onPenContact: (down: Boolean) -> Unit = {},
    /** Transient hardware override only; never changes the owner's selected tool. */
    val onTemporaryEraser: (Boolean) -> Unit = {},
    /** The tool fan's moves, for the overlay that draws it; [FanEvent.Closed] carries the tool chosen. */
    val onFan: (FanEvent) -> Unit = {},
    /** Hears the zoom of a canvas as a percentage whenever it changes, for the toolbar. */
    val onZoomPercent: (Int) -> Unit = {},
    /** Any new touch on the paper, e.g. to collapse floating tool chrome. */
    val onTouchStart: () -> Unit = {},
    /** The transient viewport, for the screen to keep across Activity recreation. */
    val onViewportChanged: (String, SheetMapping) -> Unit = { _, _ -> },
    /** Number of selected strokes; 0 when nothing is selected. */
    val onSelection: (Int) -> Unit = {},
    /** Hears the selection box's place on screen (null when nothing is selected) and whether a gesture is moving it. */
    val onSelectionBox: (android.graphics.RectF?, Boolean, Brush?) -> Unit = { _, _, _ -> },
    /** Hears what is chosen on the page and where it is on screen, for the Ask pill; nulls when there is nothing. */
    val onPill: (PillSubject?, android.graphics.RectF?) -> Unit = { _, _ -> },
    /** The companion's author in this note, for the crop made ahead of a mark. */
    val companionAuthor: suspend () -> String = { "" },
    /** Hears where the Paste pill should appear (screen pixels), or null when it should go. */
    val onPasteOffer: (Pair<Float, Float>?) -> Unit = {},
)
