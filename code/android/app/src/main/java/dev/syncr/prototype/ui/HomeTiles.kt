package dev.syncr.prototype.ui

import android.graphics.Bitmap
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.Image
import androidx.compose.animation.core.Animatable
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.dropShadow
import androidx.compose.ui.graphics.shadow.Shadow
import androidx.compose.ui.unit.DpOffset
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.layout.LayoutCoordinates
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.CustomAccessibilityAction
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.customActions
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.core.graphics.createBitmap
import dev.syncr.core.NoteKind
import dev.syncr.core.NoteSummary
import dev.syncr.prototype.notes.Thumbnail
import dev.syncr.prototype.notes.drawThumbnail
import dev.syncr.prototype.stipple.Stipple
import dev.syncr.prototype.ui.theme.Motion
import dev.syncr.prototype.ui.theme.PaperColours
import dev.syncr.prototype.ui.theme.Radius
import dev.syncr.prototype.ui.theme.Space
import dev.syncr.prototype.ui.theme.Syncr
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/* The documents on the home page (flow-v1 H.5): a note is a sheet, a canvas has no edge. */

/** What a document's menu can do; Share and Save a copy are offered only where they are given. */
internal class TileActions(
    val onOpen: (id: String, from: Offset) -> Unit,
    val onMove: (NoteSummary) -> Unit,
    val onRename: (NoteSummary) -> Unit,
    val onArchive: (NoteSummary) -> Unit,
    val onDelete: (NoteSummary) -> Unit,
    val onShare: ((NoteSummary) -> Unit)? = null,
    val onSaveCopy: ((NoteSummary) -> Unit)? = null,
    /** Notes back because the Mac had newer writing; their cards say so. */
    val kept: Set<String> = emptySet(),
    val onPutAway: (String) -> Unit = {},
)

/** On a note that stayed although it was deleted here, until it is opened or put away. */
@Composable
private fun KeptLine(note: NoteSummary, actions: TileActions, title: String, modifier: Modifier = Modifier) {
    if (note.id !in actions.kept) return
    Column(modifier.fillMaxWidth()) {
        Text("Kept: written on your Mac after you deleted it here.", style = Syncr.type.caption, color = Syncr.colors.ink)
        TextAction("Put away", { actions.onPutAway(note.id) }, description = "Put away the Kept line of $title")
    }
}

/** Where each document's tile was last laid out (window pixels), so closing an editor can send it back toward its card. */
internal class TileCentres { private val map = HashMap<String, LayoutCoordinates>()
    fun put(id: String, c: LayoutCoordinates) { map[id] = c }
    fun forget(id: String) { map.remove(id) }
    fun centre(id: String): Offset? = map[id]?.takeIf { it.isAttached }?.let { it.localToWindow(Offset(it.size.width / 2f, it.size.height / 2f)) }
}

/** One item of the first entrance: its progress (1 once played or when there is none). The find line's rule is written on with it. */
internal class TileEntrance(val progress: () -> Float)

@Composable
internal fun tileEntrance(): TileEntrance {
    val anim = rememberEntrance(remember { HomeEntrance.active() })
    return TileEntrance { anim.value }
}

private val SheetRadius = 8.dp

/**
 * The picture of a document: a sheet (a note: its own paper inside one even hairline) or a plane with no edge (a canvas: ink on
 * the page, breaking into grain over its outer 14 %), 4:5. It stands still: at launch the pictures of a first entrance fade in
 * together, and that is all.
 */
@Composable
internal fun DocPicture(note: NoteSummary, thumbnail: Thumbnail?, modifier: Modifier = Modifier, aspect: Float = CARD_ASPECT,
    pressable: Boolean = false) {
    val c = Syncr.colors
    val canvas = note.kind == NoteKind.CANVAS
    val image = rememberThumbnail(note.id, thumbnail, c.paperDark, canvas)
    val reduced = Syncr.reducedMotion
    val fade = remember { Animatable(if (HomeEntrance.active() && !reduced) 0f else 1f) }
    val fading by remember(fade) { derivedStateOf { fade.value < 1f } }
    LaunchedEffect(Unit) { if (fade.value < 1f) fade.animateTo(1f, Motion.fade()) }
    val frame = modifier.fillMaxWidth().aspectRatio(aspect)
        .pressSonar(if (canvas) androidx.compose.ui.graphics.RectangleShape else androidx.compose.foundation.shape.RoundedCornerShape(SheetRadius), enabled = pressable,
            // The ripple ends as the fan finishes growing, so the two overlap with no still frame between them.
            crossMs = (Motion.FAN_HOLD_MS - Motion.PRESS_HOLD_MS).toInt() + Motion.FAN_MS, toFarthest = true)
        .then(if (fading) Modifier.graphicsLayer { alpha = fade.value } else Modifier)
    if (canvas) {
        Box(frame) {
            Box(Modifier.fillMaxSize().revealsWhenReady(image != null)) {
                if (image != null) Image(image, null, Modifier.fillMaxSize(), contentScale = ContentScale.Crop, alignment = Alignment.TopCenter)
            }
            // Nothing drawn yet: a quiet plate with the canvas mark, so the card is not a hole in the row. Still no edge.
            if (image == null && (thumbnail == null || thumbnail.strokes.isEmpty())) {
                Box(Modifier.fillMaxSize().background(c.tint, androidx.compose.foundation.shape.RoundedCornerShape(SheetRadius)), contentAlignment = Alignment.Center) {
                    PenAction(PenArtData.CANVAS, c.faint, size = 28.dp)
                }
            }
        }
    } else {
        val shape = androidx.compose.foundation.shape.RoundedCornerShape(SheetRadius)
        Box(frame.sheetShadow(shape).background(c.paper, shape).clip(shape)) {
            Box(Modifier.fillMaxSize().revealsWhenReady(image != null)) {
                if (image != null) Image(image, null, Modifier.fillMaxSize(), contentScale = ContentScale.Crop, alignment = Alignment.TopCenter)
            }
            if (image == null && (thumbnail == null || thumbnail.strokes.isEmpty())) Box(Modifier.fillMaxSize().stippledPaper(androidx.compose.ui.graphics.Color(PaperColours.hairlineStrong(c.paperDark))))
            // Over the picture, so the hairline is whole all the way round.
            Box(Modifier.fillMaxSize().border(1.dp, androidx.compose.ui.graphics.Color(PaperColours.hairlineStrong(c.paperDark)), shape))
        }
    }
}

/** The soft shadow a sheet of paper casts in the light theme (the card surface's two layers, without its background and border). */
@Composable
@androidx.compose.runtime.ReadOnlyComposable
private fun Modifier.sheetShadow(shape: androidx.compose.ui.graphics.Shape): Modifier =
    if (Syncr.colors.dark) this else this
        .dropShadow(shape, Shadow(radius = 2.dp, color = androidx.compose.ui.graphics.Color.Black, offset = DpOffset(0.dp, 1.dp), alpha = 0.03f))
        .dropShadow(shape, Shadow(radius = 30.dp, color = androidx.compose.ui.graphics.Color.Black, offset = DpOffset(0.dp, 10.dp), alpha = 0.04f))

/** One document in a shelf of the grid. */
@OptIn(ExperimentalFoundationApi::class)
@Composable
internal fun DocTile(note: NoteSummary, thumbnail: Thumbnail?, now: Long, enabled: Boolean,
    actions: TileActions, centres: TileCentres, modifier: Modifier = Modifier) {
    val c = Syncr.colors
    val fanItems = docFan(note, actions, enabled)
    val fan = rememberFanHold(fanItems.size)
    val shown = rememberDisplayTitle(note.title)
    val is24 = android.text.format.DateFormat.is24HourFormat(LocalContext.current)
    val stamp = HomeTime.stamp(note.modifiedAtMs, now, is24Hour = is24)
    val notebook = note.notebook ?: "Inbox"
    val archiveLabel = if (note.archived) "Unarchive" else "Archive"
    val kind = if (note.kind == NoteKind.CANVAS) "canvas" else "note"
    val press = remember { MutableInteractionSource() }
    Box(modifier) {
      Column {
        Column(Modifier
            .onGloballyPositioned { centres.put(note.id, it) }
            .fanHold(fan, enabled) { fanItems[it].second() }
            .combinedClickable(press, indication = null, enabled = enabled, role = Role.Button, onLongClickLabel = "Options",
                onLongClick = { if (!fan.open) centres.centre(note.id)?.let(fan::show) }, onClick = { actions.onOpen(note.id, centres.centre(note.id) ?: Offset.Zero) })
            .semantics(mergeDescendants = true) {
                contentDescription = "$shown, $kind. Edited ${relativeDate(note.modifiedAtMs, now).lowercase()}, in $notebook${if (note.archived) ", archived" else ""}"
                if (enabled) customActions = buildList {
                    add(CustomAccessibilityAction("Move to notebook") { actions.onMove(note); true })
                    add(CustomAccessibilityAction("Rename") { actions.onRename(note); true })
                    actions.onShare?.let { f -> add(CustomAccessibilityAction("Share") { f(note); true }) }
                    actions.onSaveCopy?.let { f -> add(CustomAccessibilityAction("Save a copy") { f(note); true }) }
                    add(CustomAccessibilityAction(archiveLabel) { actions.onArchive(note); true })
                    add(CustomAccessibilityAction("Delete") { actions.onDelete(note); true })
                }
            }) {
            DocPicture(note, thumbnail, pressable = enabled)
            // Three to a row: the title and when, nothing else. The notebook is in the spoken description and the list rows.
            Text(shown, style = Syncr.type.label, color = c.ink, maxLines = 2, overflow = TextOverflow.Ellipsis,
                modifier = Modifier.padding(top = Space.s, start = 2.dp, end = 2.dp))
            Text(stamp, style = Syncr.type.caption, color = c.muted,
                maxLines = 1, overflow = TextOverflow.Ellipsis, modifier = Modifier.padding(start = 2.dp, end = 2.dp, bottom = Space.s))
        }
        KeptLine(note, actions, shown, Modifier.padding(start = 2.dp, end = 2.dp))
      }
        FanPopup(fan, fanItems.map { it.first }) { fanItems[it].second() }
    }
}

/**
 * What a document's fan offers, in order: Rename, Move, Share, Copy, Archive (or Unarchive), Delete. Share and Copy only where
 * they are given. While the library is not [enabled] (busy, unsaved) an option does nothing, as the list menu's rows were greyed.
 */
private fun docFan(note: NoteSummary, actions: TileActions, enabled: Boolean): List<Pair<FanItem, () -> Unit>> = buildList {
    fun add(label: String, art: PenArt, tone: ActionTone = ActionTone.DEFAULT, run: () -> Unit) =
        add(FanItem(label, tone) { PenAction(art, it, size = 24.dp) } to { if (enabled) run() })
    add("Rename", PenArtData.RENAME) { actions.onRename(note) }
    add("Move", PenArtData.MOVE) { actions.onMove(note) }
    actions.onShare?.let { f -> add("Share", PenArtData.SHARE) { f(note) } }
    actions.onSaveCopy?.let { f -> add("Copy", PenArtData.IMPORT) { f(note) } }
    add(if (note.archived) "Unarchive" else "Archive", PenArtData.ARCHIVE) { actions.onArchive(note) }
    add("Delete", PenArtData.BIN, ActionTone.DESTRUCTIVE) { actions.onDelete(note) }
}

/** The Continue row at the top of the page: the most recently changed document, small, with its title and "Continue · edited 2 h ago". */
@OptIn(ExperimentalFoundationApi::class)
@Composable
internal fun ContinueCard(note: NoteSummary, thumbnail: Thumbnail?, now: Long, enabled: Boolean, actions: TileActions,
    centres: TileCentres, modifier: Modifier = Modifier) {
    val c = Syncr.colors
    val fanItems = docFan(note, actions, enabled)
    val fan = rememberFanHold(fanItems.size)
    val shown = rememberDisplayTitle(note.title)
    val notebook = note.notebook ?: "Inbox"
    val press = remember { MutableInteractionSource() }
    val kind = if (note.kind == NoteKind.CANVAS) "canvas" else "note"
    Box(modifier) {
      Column {
        Row(Modifier.fillMaxWidth().padding(top = Space.xs)
            .onGloballyPositioned { centres.put(note.id, it) }
            .clip(Radius.m).background(c.tint, Radius.m)
            .fanHold(fan, enabled) { fanItems[it].second() }
            .combinedClickable(press, indication = null, enabled = enabled, role = Role.Button, onLongClickLabel = "Options",
                onLongClick = { if (!fan.open) centres.centre(note.id)?.let(fan::show) }, onClick = { actions.onOpen(note.id, centres.centre(note.id) ?: Offset.Zero) })
            .semantics(mergeDescendants = true) {
                contentDescription = "Continue: $shown, $kind. Edited ${HomeTime.ago(note.modifiedAtMs, now)}, in $notebook"
                if (enabled) customActions = listOf(CustomAccessibilityAction("Rename") { actions.onRename(note); true },
                    CustomAccessibilityAction("Delete") { actions.onDelete(note); true })
            }.padding(Space.s), verticalAlignment = Alignment.CenterVertically) {
            DocPicture(note, thumbnail, Modifier.width(44.dp), pressable = enabled)
            Column(Modifier.weight(1f).padding(start = Space.m)) {
                Text(shown, style = Syncr.type.noteTitle, color = c.ink, maxLines = 1, overflow = TextOverflow.Ellipsis)
                Text("Continue · edited ${HomeTime.ago(note.modifiedAtMs, now)}", style = Syncr.type.caption, color = c.muted,
                    maxLines = 1, overflow = TextOverflow.Ellipsis, modifier = Modifier.padding(top = 2.dp))
            }
        }
        KeptLine(note, actions, shown, Modifier.padding(top = Space.xs))
      }
        FanPopup(fan, fanItems.map { it.first }) { fanItems[it].second() }
    }
}

/** A row of a flat list (find results, the List density): a 48 dp picture, the title, and when. */
@OptIn(ExperimentalFoundationApi::class)
@Composable
internal fun DocRow(note: NoteSummary, thumbnail: Thumbnail?, showNotebook: Boolean, now: Long, enabled: Boolean,
    actions: TileActions, centres: TileCentres, modifier: Modifier = Modifier) {
    val c = Syncr.colors
    val fanItems = docFan(note, actions, enabled)
    val fan = rememberFanHold(fanItems.size)
    val shown = rememberDisplayTitle(note.title)
    val is24 = android.text.format.DateFormat.is24HourFormat(LocalContext.current)
    val stamp = HomeTime.stamp(note.modifiedAtMs, now, is24Hour = is24)
    val notebook = note.notebook ?: "Inbox"
    val kind = if (note.kind == NoteKind.CANVAS) "canvas" else "note"
    val press = remember { MutableInteractionSource() }
    Box(modifier) {
      Column {
        Row(Modifier.fillMaxWidth().heightIn(min = 64.dp)
            .onGloballyPositioned { centres.put(note.id, it) }
            .fanHold(fan, enabled) { fanItems[it].second() }
            .combinedClickable(press, indication = null, enabled = enabled, role = Role.Button, onLongClickLabel = "Options",
                onLongClick = { if (!fan.open) centres.centre(note.id)?.let(fan::show) }, onClick = { actions.onOpen(note.id, centres.centre(note.id) ?: Offset.Zero) })
            .semantics(mergeDescendants = true) {
                contentDescription = "$shown, $kind. Edited ${relativeDate(note.modifiedAtMs, now).lowercase()}, in $notebook${if (note.archived) ", archived" else ""}"
                if (enabled) customActions = listOf(CustomAccessibilityAction("Move to notebook") { actions.onMove(note); true },
                    CustomAccessibilityAction("Rename") { actions.onRename(note); true },
                    CustomAccessibilityAction(if (note.archived) "Unarchive" else "Archive") { actions.onArchive(note); true },
                    CustomAccessibilityAction("Delete") { actions.onDelete(note); true })
            }.padding(vertical = Space.xs), verticalAlignment = Alignment.CenterVertically) {
            DocPicture(note, thumbnail, Modifier.width(38.dp), pressable = enabled)
            Column(Modifier.weight(1f).padding(start = Space.m)) {
                Text(shown, style = Syncr.type.noteTitle, color = c.ink, maxLines = 2, overflow = TextOverflow.Ellipsis)
                Text(if (showNotebook) "$stamp · $notebook" else stamp, style = Syncr.type.caption, color = c.muted, maxLines = 1,
                    overflow = TextOverflow.Ellipsis, modifier = Modifier.padding(top = 2.dp))
            }
        }
        KeptLine(note, actions, shown)
      }
        FanPopup(fan, fanItems.map { it.first }) { fanItems[it].second() }
    }
}

/** A still, stippled card while the library loads (no motion). */
@Composable
internal fun PlaceholderTile(modifier: Modifier = Modifier) {
    val c = Syncr.colors
    Column(modifier.semantics(mergeDescendants = true) { contentDescription = "Loading notes" }) {
        Box(Modifier.fillMaxWidth().aspectRatio(CARD_ASPECT).clip(androidx.compose.foundation.shape.RoundedCornerShape(SheetRadius))
            .background(c.tint).stippledPaper())
        Box(Modifier.padding(top = Space.s, start = Space.xs).width(96.dp).heightIn(min = 12.dp).background(c.tint, Radius.pill))
        Box(Modifier.padding(top = Space.s, start = Space.xs).width(56.dp).heightIn(min = 10.dp).background(c.tint, Radius.pill))
    }
}

private const val THUMB_W = 400
private const val THUMB_H = 500

private val pictures = dev.syncr.prototype.stipple.BoundedCache<String, ImageBitmap>(16L shl 20) { it.width.toLong() * it.height * 4 }

/**
 * The card picture of [thumbnail] for document [id], rendered off the main thread (no FFI here) and kept, so coming back to the
 * page shows it at once instead of blanking and grain-ing in again. A canvas's ink breaks into grain at its outer 14 %.
 */
@Composable
internal fun rememberThumbnail(id: String, thumbnail: Thumbnail?, dark: Boolean, canvas: Boolean): ImageBitmap? {
    val key = thumbnail?.takeIf { it.strokes.isNotEmpty() }?.let { "$id|${it.localSequence}|${it.strokes.size}|$dark|$canvas" }
    return produceState(key?.let { pictures[it] }, key) {
        value = if (key == null) null else pictures[key] ?: withContext(Dispatchers.Default) {
            renderThumbnail(thumbnail!!, dark, grainEdges = canvas).asImageBitmap()
        }.also { pictures.put(key, it) }
    }.value
}

internal fun renderThumbnail(t: Thumbnail, dark: Boolean, grainEdges: Boolean = false): Bitmap {
    val bitmap = createBitmap(THUMB_W, THUMB_H)
    val canvas = android.graphics.Canvas(bitmap)
    // Width-fit with a small margin, top-aligned: the top-left of the canvas.
    val margin = THUMB_W * 0.04f
    val scale = (THUMB_W - 2 * margin) / t.width
    canvas.translate(margin, margin)
    canvas.scale(scale, scale)
    // A canvas card has no sheet under it, so the picture brings its own page: ink is coloured for that, not for the home page.
    if (grainEdges) canvas.drawColor(PaperColours.page(dark))
    // CanvasStrokeRenderer expects the Canvas already transformed; its matrix is for screen-space rendering quality.
    drawThumbnail(canvas, t, dark, scale)
    if (grainEdges) breakEdges(bitmap)
    return bitmap
}

/** Clears the cells of [bitmap] that [Stipple.edgeShown] hides (8 px cells), so its outer 14 % is grain. Runs once per picture, off the main thread. */
internal fun breakEdges(bitmap: Bitmap) {
    val w = bitmap.width; val h = bitmap.height
    val cell = 8
    val columns = (w + cell - 1) / cell; val rows = (h + cell - 1) / cell
    val pixels = IntArray(w * h)
    bitmap.getPixels(pixels, 0, w, 0, 0, w, h)
    for (cy in 0 until rows) for (cx in 0 until columns) {
        if (Stipple.edgeShown(cx, cy, columns, rows)) continue
        for (y in cy * cell until minOf(h, cy * cell + cell)) for (x in cx * cell until minOf(w, cx * cell + cell)) pixels[y * w + x] = 0
    }
    bitmap.setPixels(pixels, 0, w, 0, 0, w, h)
}
