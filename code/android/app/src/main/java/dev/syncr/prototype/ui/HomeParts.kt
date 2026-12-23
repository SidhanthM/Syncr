package dev.syncr.prototype.ui

import androidx.compose.animation.core.Animatable
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.IntrinsicSize
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.verticalScroll
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.sizeIn
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.RectangleShape
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import dev.syncr.core.NotebookSummary
import dev.syncr.prototype.notes.LibraryFilter
import androidx.compose.ui.graphics.graphicsLayer
import dev.syncr.prototype.stipple.Strands
import dev.syncr.prototype.ui.theme.Motion
import dev.syncr.prototype.ui.theme.Radius
import dev.syncr.prototype.ui.theme.Space
import dev.syncr.prototype.ui.theme.Syncr
import dev.syncr.prototype.ui.theme.TouchTarget

/* Pieces of the home page (flow-v1 H): feathered glyph buttons, the find line, the filter words, shelf labels. */

/** A 48 dp button with a feathered glyph, the sonar under the finger, and a spoken [label]. */
@Composable
internal fun GlyphButton(art: PenArt, label: String, onClick: () -> Unit, modifier: Modifier = Modifier, enabled: Boolean = true,
    tint: Color = Syncr.colors.ink, glyphSize: androidx.compose.ui.unit.Dp = 26.dp) {
    val press = remember { MutableInteractionSource() }
    Box(modifier.size(TouchTarget).pressSonar(Radius.pill, enabled = enabled)
        .clickable(press, indication = null, enabled = enabled, role = Role.Button, onClick = onClick)
        .semantics { contentDescription = label }, contentAlignment = Alignment.Center) {
        PenAction(art, if (enabled) tint else Syncr.colors.faint, size = glyphSize)
    }
}

/** A menu row with a feathered glyph: the same row as [MenuItem], with the glyph at 22 dp. */
@Composable
internal fun GlyphMenuItem(title: String, art: PenArt, onClick: () -> Unit, enabled: Boolean = true, tone: ActionTone = ActionTone.DEFAULT) {
    val c = Syncr.colors
    val colour = when { !enabled -> c.faint; tone == ActionTone.DESTRUCTIVE -> c.destructive; else -> c.ink }
    Row(Modifier.fillMaxWidth().heightIn(min = TouchTarget).clip(Radius.s).pressSonar(Radius.s, enabled = enabled).clickable(enabled = enabled, role = Role.Button, onClick = onClick)
        .padding(horizontal = Space.l), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Space.m)) {
        PenAction(art, colour, size = 22.dp)
        Text(title, style = Syncr.type.body, color = colour, maxLines = 1, overflow = TextOverflow.Ellipsis)
    }
}

/** The pinned top band: the wordmark, the link dot, Tablet and Settings. */
@Composable
internal fun HomeTopBand(tabletEnabled: Boolean, onPointer: () -> Unit, onSettings: () -> Unit) {
    Row(Modifier.fillMaxWidth().padding(start = Space.page, end = Space.s, top = Space.s), verticalAlignment = Alignment.CenterVertically) {
        Box(Modifier.weight(1f)) { Wordmark() }
        // The Tablet mark is the link's state too: green while the Mac is connected, red while it is not.
        GlyphButton(PenArtData.TABLET, "Tablet mode: write on the phone, into the note open on your Mac. ${linkSpoken()}", onPointer,
            enabled = tabletEnabled, tint = linkTint())
        GlyphButton(PenArtData.SETTINGS, "Settings", onSettings)
    }
}

/**
 * The find line: one line of text over a written rule, no box, the Search glyph leading. Typing filters at once; the keyboard's
 * action opens the first result or makes a note. The rule is the quiet line colour at rest and ink while the line has focus.
 */
@Composable
internal fun FindLine(query: String, onQuery: (String) -> Unit, onGo: () -> Unit, focus: FocusRequester, entrance: () -> Float,
    onFocus: (Boolean) -> Unit, sidebarOpen: Boolean, onSidebar: () -> Unit) {
    val c = Syncr.colors
    var focused by remember { mutableStateOf(false) }
    Column(Modifier.fillMaxWidth().padding(start = Space.s, end = Space.page)) {
        Row(Modifier.fillMaxWidth().heightIn(min = TouchTarget), verticalAlignment = Alignment.CenterVertically) {
            GlyphButton(PenArtData.SIDEBAR, if (sidebarOpen) "Hide folders" else "Show folders", onSidebar, glyphSize = 24.dp,
                tint = if (sidebarOpen) c.ink else c.muted)
            InkGlyph(PenArtData.SEARCH, if (focused) c.ink else c.muted, size = 24.dp)
            Box(Modifier.weight(1f).padding(start = Space.s), contentAlignment = Alignment.CenterStart) {
                if (query.isEmpty()) Text("Find or start a note", style = Syncr.type.body, color = c.muted, maxLines = 1)
                BasicTextField(query, onQuery, Modifier.fillMaxWidth().focusRequester(focus)
                    .onFocusChanged { focused = it.isFocused; onFocus(it.isFocused) }
                    .semantics { contentDescription = "Find or start a note" },
                    singleLine = true, textStyle = Syncr.type.body.copy(color = c.ink), cursorBrush = SolidColor(c.accent),
                    keyboardOptions = KeyboardOptions(imeAction = ImeAction.Search), keyboardActions = KeyboardActions(onSearch = { onGo() }))
            }
            if (query.isNotEmpty()) GlyphButton(PenArtData.CLOSE, "Clear", { onQuery("") }, glyphSize = 20.dp)
        }
        Box(Modifier.fillMaxWidth().height(4.dp).writtenRule(Strands.seedOf("find"), if (focused) c.ink else c.lineStrong, entrance))
    }
}

/**
 * The row under the find line (flow-v1 R1.3): the kind filter as words with the written underline, and at the right end the
 * sort word, which opens a small menu. The folder's name shows small above the row when it is not All.
 */
@Composable
internal fun KindRow(kind: HomeKind, sort: HomeSort, folder: String?, enabled: Boolean,
    onKind: (HomeKind) -> Unit, onSort: (HomeSort) -> Unit) {
    val c = Syncr.colors
    Column(Modifier.fillMaxWidth()) {
        if (folder != null) Text("In $folder", style = Syncr.type.meta, color = c.muted, maxLines = 1, overflow = TextOverflow.Ellipsis,
            modifier = Modifier.padding(horizontal = Space.xs))
        Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
            HomeKind.entries.forEach { k -> FilterWord(k.label, kind == k) { onKind(k) } }
            Box(Modifier.weight(1f))
            var menu by remember { mutableStateOf(false) }
            Box {
                FilterWord(sort.label, false, quiet = true, description = "Sort: ${sort.label}. Opens a menu", enabled = enabled,
                    opens = true) { menu = true }
                SyncrMenu(menu, { menu = false }) {
                    HomeSort.entries.forEach { s ->
                        Row(Modifier.fillMaxWidth().heightIn(min = TouchTarget).clip(Radius.s).pressSonar(Radius.s).clickable(role = Role.Button) { menu = false; onSort(s) }
                            .padding(horizontal = Space.l), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Space.m)) {
                            Box(Modifier.size(22.dp)) { if (s == sort) PenAction(PenArtData.CHECK, c.ink, size = 22.dp) }
                            Text(s.label, style = Syncr.type.body, color = c.ink)
                        }
                    }
                }
            }
        }
    }
}

/** The glyphs a notebook can wear, in the order the chooser shows them; the names are the core's own (`NOTEBOOK_GLYPHS`). */
internal object NotebookGlyphs {
    val all: List<Pair<String, PenArt>> = listOf("folder" to PenArtData.FOLDER, "book" to PenArtData.BOOK, "star" to PenArtData.STAR,
        "heart" to PenArtData.HEART, "flask" to PenArtData.FLASK, "code" to PenArtData.CODE, "house" to PenArtData.HOUSE,
        "briefcase" to PenArtData.BRIEFCASE, "flag" to PenArtData.FLAG, "bolt" to PenArtData.BOLT, "cap" to PenArtData.CAP, "music" to PenArtData.MUSIC)
    /** The art for a name the core returned; the folder for any other. */
    fun of(name: String): PenArt = all.firstOrNull { it.first == name }?.second ?: PenArtData.FOLDER
}

/**
 * One row of the folders panel: its feathered [glyph] (none for "+ New notebook", which keeps its plus), the name, a quiet fill
 * when it is the current place and the sonar under a finger; long-press for [onLongClick].
 */
@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun SideRow(text: String, glyph: PenArt?, selected: Boolean, quiet: Boolean = false, enabled: Boolean = true, description: String? = null,
    onLongClick: (() -> Unit)? = null, onClick: () -> Unit) {
    val c = Syncr.colors
    val colour = when { !enabled -> c.faint; selected -> c.ink; quiet -> c.muted; else -> c.ink.copy(alpha = 0.85f) }
    val press = remember { MutableInteractionSource() }
    Row(Modifier.fillMaxWidth().heightIn(min = TouchTarget).clip(Radius.s).background(if (selected) c.selectedFill else Color.Transparent, Radius.s)
        .pressSonar(Radius.s, enabled = enabled)
        .combinedClickable(press, indication = null, enabled = enabled, role = Role.Tab, onLongClickLabel = if (onLongClick != null) "Rename, change glyph or delete" else null,
            onLongClick = onLongClick, onClick = onClick)
        .semantics(mergeDescendants = true) { if (description != null) contentDescription = description; this.selected = selected }
        .padding(horizontal = Space.m), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Space.s)) {
        if (glyph != null) PenAction(glyph, colour, size = 22.dp)
        Text(text, style = Syncr.type.label, color = colour, maxLines = 1, overflow = TextOverflow.Ellipsis)
    }
}

/**
 * The folders panel (flow-v1 R1.2, decision 62): it lies over the notes, which stay where they are. No scrim, nothing modal. All,
 * Inbox, each notebook (long-press: Rename, Change glyph, Delete), New notebook, then, set apart and quiet, Archived and Deleted; each
 * row has a glyph. The caller slides it and closes it from a tap on the notes beside it.
 */
@Composable
internal fun HomeSidebar(notebooks: List<NotebookSummary>, filter: LibraryFilter, enabled: Boolean, onFilter: (LibraryFilter) -> Unit,
    onNewNotebook: () -> Unit, onRenameNotebook: (String) -> Unit, onChangeGlyph: (String) -> Unit, onDeleteNotebook: (String) -> Unit,
    modifier: Modifier = Modifier) {
    val c = Syncr.colors
    Column(modifier.fillMaxHeight().verticalScroll(rememberScrollState()).padding(start = Space.s, end = Space.s, top = Space.xs, bottom = Space.xl)) {
        SideRow("All", PenArtData.FOLDER, filter == LibraryFilter.All) { onFilter(LibraryFilter.All) }
        SideRow("Inbox", PenArtData.INBOX, filter == LibraryFilter.Inbox) { onFilter(LibraryFilter.Inbox) }
        notebooks.forEach { notebook ->
            var menu by remember { mutableStateOf(false) }
            Box {
                SideRow(notebook.name, NotebookGlyphs.of(notebook.glyph), filter == LibraryFilter.Notebook(notebook.name), onLongClick = { menu = true }) { onFilter(LibraryFilter.Notebook(notebook.name)) }
                SyncrMenu(menu, { menu = false }) {
                    GlyphMenuItem("Rename…", PenArtData.RENAME, { menu = false; onRenameNotebook(notebook.name) }, enabled)
                    GlyphMenuItem("Change glyph…", NotebookGlyphs.of(notebook.glyph), { menu = false; onChangeGlyph(notebook.name) }, enabled)
                    GlyphMenuItem("Delete…", PenArtData.BIN, { menu = false; onDeleteNotebook(notebook.name) }, enabled, ActionTone.DESTRUCTIVE)
                }
            }
        }
        SideRow("+ New notebook", null, false, quiet = true, enabled = enabled, description = "New notebook", onClick = onNewNotebook)
        Box(Modifier.fillMaxWidth().padding(vertical = Space.s).height(4.dp).writtenRule(Strands.seedOf("side-set-apart"), c.lineStrong))
        SideRow("Archived", PenArtData.ROW_ARCHIVE, filter == LibraryFilter.Archived, quiet = true) { onFilter(LibraryFilter.Archived) }
        SideRow("Deleted", PenArtData.ROW_BIN, filter == LibraryFilter.Deleted, quiet = true) { onFilter(LibraryFilter.Deleted) }
    }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun FilterWord(text: String, selected: Boolean, quiet: Boolean = false, description: String? = null, enabled: Boolean = true,
    opens: Boolean = false, onClick: () -> Unit) {
    val c = Syncr.colors
    val colour = when { !enabled -> c.faint; selected -> c.ink; quiet -> c.muted; else -> c.ink.copy(alpha = 0.82f) }
    val press = remember { MutableInteractionSource() }
    Box(Modifier.heightIn(min = TouchTarget).widthIn(min = TouchTarget).pressSonar(Radius.s, enabled = enabled)
        .combinedClickable(press, indication = null, enabled = enabled, role = Role.Tab, onClick = onClick)
        .semantics(mergeDescendants = true) { if (description != null) contentDescription = description; this.selected = selected },
        contentAlignment = Alignment.Center) {
        Column(Modifier.width(IntrinsicSize.Max).padding(horizontal = Space.s), horizontalAlignment = Alignment.CenterHorizontally) {
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Space.xs)) {
                Text(text, style = Syncr.type.label, color = colour, maxLines = 1, overflow = TextOverflow.Ellipsis, modifier = Modifier.sizeIn(maxWidth = 200.dp))
                if (opens) SyncrIcon(PenArtData.PAGE_OPEN, colour, size = 14.dp)
            }
            InkUnderline(selected, Strands.seedOf("filter-$text"), Modifier.fillMaxWidth().height(5.dp))
        }
    }
}

/** A written underline: it is written in when [shown] turns true and leaves by fading when it turns false. Never played at first composition. */
@Composable
internal fun InkUnderline(shown: Boolean, seed: Long, modifier: Modifier = Modifier, color: Color = Syncr.colors.ink) {
    val reduced = Syncr.reducedMotion
    val write = remember { Animatable(if (shown) 1f else 0f) }
    val keep = remember { Animatable(if (shown) 1f else 0f) }
    LaunchedEffect(shown, reduced) {
        if (shown) {
            if (write.value >= 1f && keep.value >= 1f) return@LaunchedEffect
            keep.snapTo(1f)
            if (reduced) write.snapTo(1f) else { write.snapTo(0f); write.animateTo(1f, Motion.written()) }
        } else {
            if (reduced) keep.snapTo(0f) else keep.animateTo(0f, Motion.fade())
            write.snapTo(0f)
        }
    }
    Box(modifier.graphicsLayer { alpha = keep.value }.writtenRule(seed, color, { write.value }))
}

/** A shelf's small label. No rule under it: the find line's is the only one the page draws across its width. */
@Composable
internal fun ShelfLabel(text: String, modifier: Modifier = Modifier) {
    Text(text, style = Syncr.type.meta, color = Syncr.colors.muted, maxLines = 1,
        modifier = modifier.fillMaxWidth().semantics { heading() }.padding(top = Space.m, start = Space.xs, bottom = Space.xs))
}
