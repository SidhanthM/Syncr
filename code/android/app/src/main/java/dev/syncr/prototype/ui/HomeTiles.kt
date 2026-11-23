package dev.syncr.prototype.ui

import android.graphics.Bitmap
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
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
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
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
import dev.syncr.prototype.stipple.Front
import dev.syncr.prototype.stipple.Stipple
import dev.syncr.prototype.stipple.Strands
import dev.syncr.prototype.ui.theme.Radius
import dev.syncr.prototype.ui.theme.Space
import dev.syncr.prototype.ui.theme.Syncr
import dev.syncr.prototype.ui.theme.cardSurface
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/* The documents on the home page (flow-v1 H.5): a note is a sheet, a canvas has no edge. */

/** What a document's menu can do; the file rows are null until the phone can share and save files. */
internal class TileActions(
    val onOpen: (id: String, from: Offset) -> Unit,
    val onMove: (NoteSummary) -> Unit,
    val onRename: (NoteSummary) -> Unit,
    val onArchive: (NoteSummary) -> Unit,
    val onDelete: (NoteSummary) -> Unit,
    val onShare: ((NoteSummary) -> Unit)? = null,
    val onSaveCopy: ((NoteSummary) -> Unit)? = null,
)

/** Where each document's tile was last laid out (window pixels), so closing an editor can send it back toward its card. */
internal class TileCentres { private val map = HashMap<String, LayoutCoordinates>()
    fun put(id: String, c: LayoutCoordinates) { map[id] = c }
    fun forget(id: String) { map.remove(id) }
    fun centre(id: String): Offset? = map[id]?.takeIf { it.isAttached }?.let { it.localToWindow(Offset(it.size.width / 2f, it.size.height / 2f)) }
}

/** An item of the first entrance: its progress (1 once played or when there is none) and whether it is still running. */
internal class TileEntrance(val progress: () -> Float, val playing: Boolean)

@Composable
internal fun tileEntrance(index: Int): TileEntrance {
    val play = remember { HomeEntrance.active() }
    val anim = rememberEntrance(play, index)
    val playing by remember(anim) { derivedStateOf { anim.value < 1f } }
    return TileEntrance({ anim.value }, playing)
}

private val SheetRadius = 12.dp

/**
 * The picture of a document: a sheet (a note: its own paper, a written outline) or a plane with no edge (a canvas: ink on the
 * page, breaking into grain over its outer 14 %). [aspect] 4:5 in a grid, 16:10 for the Continue card.
 */
@Composable
internal fun DocPicture(note: NoteSummary, thumbnail: Thumbnail?, entrance: TileEntrance, modifier: Modifier = Modifier, aspect: Float = CARD_ASPECT,
    pressable: Boolean = false) {
    val c = Syncr.colors
    val canvas = note.kind == NoteKind.CANVAS
    val image = rememberThumbnail(note.id, thumbnail, c.dark, canvas)
    val seed = remember(note.id) { Strands.seedOf(note.id) }
    val outline = c.ink.copy(alpha = if (c.dark) 0.55f else 0.7f)
    val frame = modifier.fillMaxWidth().aspectRatio(aspect)
        .pressGrain(if (canvas) androidx.compose.ui.graphics.RectangleShape else androidx.compose.foundation.shape.RoundedCornerShape(SheetRadius), enabled = pressable)
    if (canvas) {
        val framed = if (entrance.playing) frame.dissolve(Front.Writing) { entrance.progress() } else frame
        Box(framed) {
            Box(Modifier.fillMaxSize().grainsInWhenReady(image != null)) {
                if (image != null) Image(image, null, Modifier.fillMaxSize(), contentScale = ContentScale.Crop, alignment = Alignment.TopCenter)
                else rememberCanvasGrain(c.dark)?.let { Image(it, null, Modifier.fillMaxSize(), contentScale = ContentScale.Crop) }
            }
        }
    } else {
        val shape = androidx.compose.foundation.shape.RoundedCornerShape(SheetRadius)
        val framed = if (entrance.playing) frame.writtenIn({ entrance.progress() }, seed, SheetRadius, outline)
            else frame.writtenOutline(seed, SheetRadius, outline)
        Box(framed.sheetShadow(shape).background(c.paper, shape).clip(shape)) {
            Box(Modifier.fillMaxSize().grainsInWhenReady(image != null)) {
                if (image != null) Image(image, null, Modifier.fillMaxSize(), contentScale = ContentScale.Crop, alignment = Alignment.TopCenter)
            }
            if (image == null && (thumbnail == null || thumbnail.strokes.isEmpty())) Box(Modifier.fillMaxSize().stippledPaper())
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
internal fun DocTile(note: NoteSummary, thumbnail: Thumbnail?, showNotebook: Boolean, now: Long, enabled: Boolean, index: Int,
    actions: TileActions, centres: TileCentres, modifier: Modifier = Modifier) {
    val c = Syncr.colors
    val entrance = tileEntrance(index)
    var menu by remember { mutableStateOf(false) }
    val shown = rememberDisplayTitle(note.title)
    val is24 = android.text.format.DateFormat.is24HourFormat(LocalContext.current)
    val stamp = HomeTime.stamp(note.modifiedAtMs, now, is24Hour = is24)
    val notebook = note.notebook ?: "Inbox"
    val archiveLabel = if (note.archived) "Unarchive" else "Archive"
    val kind = if (note.kind == NoteKind.CANVAS) "canvas" else "note"
    val press = remember { MutableInteractionSource() }
    Box(modifier) {
        Column(Modifier
            .onGloballyPositioned { centres.put(note.id, it) }
            .combinedClickable(press, indication = null, enabled = enabled, role = Role.Button, onLongClickLabel = "Options",
                onLongClick = { menu = true }, onClick = { actions.onOpen(note.id, centres.centre(note.id) ?: Offset.Zero) })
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
            DocPicture(note, thumbnail, entrance, pressable = enabled)
            Text(shown, style = Syncr.type.noteTitle, color = c.ink, maxLines = 2, overflow = TextOverflow.Ellipsis,
                modifier = Modifier.padding(top = Space.m, start = Space.xs, end = Space.xs))
            Text((if (showNotebook) "$stamp · $notebook" else stamp).uppercase(), style = Syncr.type.meta, color = c.muted,
                maxLines = 1, overflow = TextOverflow.Ellipsis, modifier = Modifier.padding(start = Space.xs, end = Space.xs, top = 2.dp, bottom = Space.xs))
        }
        DocMenu(menu, { menu = false }, note, enabled, actions)
    }
}

/** The long-press menu of a document: Rename, Move, Share…, Save a copy…, Archive, Delete. */
@Composable
internal fun DocMenu(open: Boolean, onDismiss: () -> Unit, note: NoteSummary, enabled: Boolean, actions: TileActions) {
    SyncrMenu(open, onDismiss) {
        GlyphMenuItem("Rename…", PenArtData.RENAME, { onDismiss(); actions.onRename(note) }, enabled)
        GlyphMenuItem("Move to notebook…", PenArtData.MOVE, { onDismiss(); actions.onMove(note) }, enabled)
        actions.onShare?.let { f -> GlyphMenuItem("Share…", PenArtData.SHARE, { onDismiss(); f(note) }, enabled) }
        actions.onSaveCopy?.let { f -> GlyphMenuItem("Save a copy…", PenArtData.IMPORT, { onDismiss(); f(note) }, enabled) }
        GlyphMenuItem(if (note.archived) "Unarchive" else "Archive", PenArtData.ARCHIVE, { onDismiss(); actions.onArchive(note) }, enabled)
        GlyphMenuItem("Delete", PenArtData.BIN, { onDismiss(); actions.onDelete(note) }, enabled, ActionTone.DESTRUCTIVE)
    }
}

/** The wide card of the Continue shelf: the top of the most recently changed document, its title and "Edited 2 h ago · Notebook". */
@OptIn(ExperimentalFoundationApi::class)
@Composable
internal fun ContinueCard(note: NoteSummary, thumbnail: Thumbnail?, now: Long, enabled: Boolean, actions: TileActions,
    centres: TileCentres, modifier: Modifier = Modifier) {
    val c = Syncr.colors
    val entrance = tileEntrance(0)
    var menu by remember { mutableStateOf(false) }
    val shown = rememberDisplayTitle(note.title)
    val notebook = note.notebook ?: "Inbox"
    val press = remember { MutableInteractionSource() }
    val kind = if (note.kind == NoteKind.CANVAS) "canvas" else "note"
    Box(modifier) {
        Column(Modifier
            .onGloballyPositioned { centres.put(note.id, it) }
            .combinedClickable(press, indication = null, enabled = enabled, role = Role.Button, onLongClickLabel = "Options",
                onLongClick = { menu = true }, onClick = { actions.onOpen(note.id, centres.centre(note.id) ?: Offset.Zero) })
            .semantics(mergeDescendants = true) {
                contentDescription = "Continue: $shown, $kind. Edited ${HomeTime.ago(note.modifiedAtMs, now)}, in $notebook"
                if (enabled) customActions = listOf(CustomAccessibilityAction("Rename") { actions.onRename(note); true },
                    CustomAccessibilityAction("Delete") { actions.onDelete(note); true })
            }) {
            DocPicture(note, thumbnail, entrance, aspect = 1.6f, pressable = enabled)
            Text(shown, style = Syncr.type.noteTitle, color = c.ink, maxLines = 1, overflow = TextOverflow.Ellipsis,
                modifier = Modifier.padding(top = Space.m, start = Space.xs, end = Space.xs))
            Text("Edited ${HomeTime.ago(note.modifiedAtMs, now)} · $notebook", style = Syncr.type.caption, color = c.muted,
                maxLines = 1, overflow = TextOverflow.Ellipsis, modifier = Modifier.padding(start = Space.xs, end = Space.xs, top = 2.dp, bottom = Space.xs))
        }
        DocMenu(menu, { menu = false }, note, enabled, actions)
    }
}

/** A row of a flat list (find results, the List density): a 48 dp picture, the title, and when. */
@OptIn(ExperimentalFoundationApi::class)
@Composable
internal fun DocRow(note: NoteSummary, thumbnail: Thumbnail?, showNotebook: Boolean, now: Long, enabled: Boolean,
    actions: TileActions, centres: TileCentres, modifier: Modifier = Modifier) {
    val c = Syncr.colors
    var menu by remember { mutableStateOf(false) }
    val shown = rememberDisplayTitle(note.title)
    val is24 = android.text.format.DateFormat.is24HourFormat(LocalContext.current)
    val stamp = HomeTime.stamp(note.modifiedAtMs, now, is24Hour = is24)
    val notebook = note.notebook ?: "Inbox"
    val kind = if (note.kind == NoteKind.CANVAS) "canvas" else "note"
    val press = remember { MutableInteractionSource() }
    val still = remember { TileEntrance({ 1f }, false) }
    Box(modifier) {
        Row(Modifier.fillMaxWidth().heightIn(min = 64.dp)
            .onGloballyPositioned { centres.put(note.id, it) }
            .combinedClickable(press, indication = null, enabled = enabled, role = Role.Button, onLongClickLabel = "Options",
                onLongClick = { menu = true }, onClick = { actions.onOpen(note.id, centres.centre(note.id) ?: Offset.Zero) })
            .semantics(mergeDescendants = true) {
                contentDescription = "$shown, $kind. Edited ${relativeDate(note.modifiedAtMs, now).lowercase()}, in $notebook${if (note.archived) ", archived" else ""}"
                if (enabled) customActions = listOf(CustomAccessibilityAction("Move to notebook") { actions.onMove(note); true },
                    CustomAccessibilityAction("Rename") { actions.onRename(note); true },
                    CustomAccessibilityAction(if (note.archived) "Unarchive" else "Archive") { actions.onArchive(note); true },
                    CustomAccessibilityAction("Delete") { actions.onDelete(note); true })
            }.padding(vertical = Space.xs), verticalAlignment = Alignment.CenterVertically) {
            DocPicture(note, thumbnail, still, Modifier.width(38.dp), pressable = enabled)
            Column(Modifier.weight(1f).padding(start = Space.m)) {
                Text(shown, style = Syncr.type.noteTitle, color = c.ink, maxLines = 2, overflow = TextOverflow.Ellipsis)
                Text((if (showNotebook) "$stamp · $notebook" else stamp).uppercase(), style = Syncr.type.meta, color = c.muted, maxLines = 1,
                    overflow = TextOverflow.Ellipsis, modifier = Modifier.padding(top = 2.dp))
            }
        }
        DocMenu(menu, { menu = false }, note, enabled, actions)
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

/** The stipple an empty canvas card shows: the paper's grain, thinning to nothing at the edges. */
@Composable
internal fun rememberCanvasGrain(dark: Boolean): ImageBitmap? {
    val c = Syncr.colors
    val ink = c.lineStrong.copy(alpha = c.lineStrong.alpha * 0.55f)
    return produceState<ImageBitmap?>(null, dark, ink) { value = withContext(Dispatchers.Default) { renderCanvasGrain(ink.toArgb()).asImageBitmap() } }.value
}

internal fun renderThumbnail(t: Thumbnail, dark: Boolean, grainEdges: Boolean = false): Bitmap {
    val bitmap = createBitmap(THUMB_W, THUMB_H)
    val canvas = android.graphics.Canvas(bitmap)
    // Width-fit with a small margin, top-aligned: the top-left of the canvas.
    val margin = THUMB_W * 0.04f
    val scale = (THUMB_W - 2 * margin) / t.width
    canvas.translate(margin, margin)
    canvas.scale(scale, scale)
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

private fun renderCanvasGrain(argb: Int): Bitmap {
    val bitmap = createBitmap(THUMB_W, THUMB_H)
    val cell = 8
    val columns = (THUMB_W + cell - 1) / cell; val rows = (THUMB_H + cell - 1) / cell
    val canvas = android.graphics.Canvas(bitmap)
    val paint = android.graphics.Paint().apply { color = argb; isAntiAlias = false }
    for (y in 0 until rows) {
        val density = 0.04 + 0.16 * (y.toDouble() / rows)
        for (x in 0 until columns) if (Stipple.threshold(x, y) < density) canvas.drawRect(x * cell + 2f, y * cell + 2f, x * cell + cell - 2f, y * cell + cell - 2f, paint)
    }
    breakEdges(bitmap)
    return bitmap
}
