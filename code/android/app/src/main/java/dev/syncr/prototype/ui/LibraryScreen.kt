package dev.syncr.prototype.ui

import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.runtime.setValue
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.WindowInsetsSides
import androidx.compose.foundation.layout.asPaddingValues
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.only
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.width
import androidx.compose.material3.Text
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalAccessibilityManager
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import dev.syncr.core.DeletedNoteSummary
import dev.syncr.core.NoteSummary
import dev.syncr.prototype.notes.LibraryFilter
import dev.syncr.prototype.notes.nextUntitled
import dev.syncr.prototype.notes.NotesState
import dev.syncr.prototype.ui.theme.Motion
import dev.syncr.prototype.ui.theme.Radius
import dev.syncr.prototype.ui.theme.Space
import dev.syncr.prototype.ui.theme.Syncr
import dev.syncr.prototype.ui.theme.floatingSurface
import kotlinx.coroutines.delay

/** Library actions; all storage happens in the repository's worker. */
class LibraryActions(
    val onFilter: (LibraryFilter) -> Unit,
    /** Creates an open-page note, or a canvas; each opens what it made. */
    val onCreateNote: (title: String) -> Unit,
    val onCreateCanvas: (title: String) -> Unit,
    val onOpen: (String) -> Unit,
    val onPointer: () -> Unit,
    val onSettings: () -> Unit,
    /** Name and glyph. */
    val onCreateNotebook: (String, String) -> Unit,
    val onSetNotebookGlyph: (String, String) -> Unit,
    val onRenameNotebook: (String, String) -> Unit,
    val onDeleteNotebook: (String) -> Unit,
    val onMoveNote: (String, String?) -> Unit,
    val onRenameNote: (String, String) -> Unit,
    val onArchiveNote: (String, Boolean) -> Unit,
    /** Moves to Recently deleted at once (no dialog); the library then offers Undo. */
    val onDeleteNote: (String) -> Unit,
    val onRestoreNote: (String) -> Unit,
    /** Delete forever; the screen confirms first. */
    val onPurgeNote: (String) -> Unit,
    val onUndoDelete: () -> Unit,
    val onDismissDeleted: () -> Unit,
    /** File types: the system share sheet with a copy named `<Title>.snote` or `.scanvas`. */
    val onShare: (String) -> Unit = {},
    /** File types: the system file picker, same name. */
    val onSaveCopy: (String) -> Unit = {},
    /** File types: pick a note or canvas file to bring in; it opens when it arrives. */
    val onImport: () -> Unit = {},
    /** Every note with fixed pages, read from the library; deletes nothing. */
    val onFindFixedPages: suspend () -> List<NoteSummary> = { emptyList() },
    /** Moves these notes to Recently deleted, after the owner's yes. */
    val onDeleteNotes: (List<String>) -> Unit = {},
)

/** Which library dialog is open; one at a time. */
private sealed interface LibraryDialog {
    data object NewNotebook : LibraryDialog
    data class RenameNotebook(val name: String) : LibraryDialog
    data class ChangeGlyph(val name: String) : LibraryDialog
    data class DeleteNotebook(val name: String) : LibraryDialog
    data class MoveNote(val note: NoteSummary) : LibraryDialog
    data class RenameNote(val note: NoteSummary) : LibraryDialog
    data class Purge(val note: DeletedNoteSummary) : LibraryDialog
    data object FixedPages : LibraryDialog
}

/**
 * The home page (flow-v1 H): you find, continue or start, in that order of the thumb's travel. The top band is pinned; the find
 * line, the filter words, Continue and the shelves by time scroll under it; New is a bubble at the bottom right. Problems and
 * Undo float at the bottom, above the gesture bar, so they never push the page around. Content scrolls behind the navigation
 * bar; the band keeps clear of the status bar and cutout.
 *
 * [ready] is false until the library has loaded once, so the empty state never flashes at launch. [home] keeps the scroll
 * position and what was typed while an editor is open over the page; [onOpenFrom] says where an opening grows from.
 */
@Composable
internal fun LibraryScreen(state: NotesState, filter: LibraryFilter, ready: Boolean, actions: LibraryActions,
    banner: @Composable () -> Unit, home: HomeState, centres: TileCentres, onOpenFrom: (id: String?, from: Offset) -> Unit) {
    val c = Syncr.colors
    val context = androidx.compose.ui.platform.LocalContext.current
    val focusManager = androidx.compose.ui.platform.LocalFocusManager.current
    val app by remember(context) { AppPreferencesStore.state(context) }.collectAsState()
    val list = app.homeList
    val query by home.query
    val results = remember(state.notes, query) { HomeFind.filter(state.notes, query, { it.title }, { it.modifiedAtMs }) }
    // Closed at every launch (decision 62): open, the panel would hide the first column of notes, so the choice is not kept.
    var sidebarOpen by rememberSaveable { mutableStateOf(false) }
    var sidebarPresent by remember { mutableStateOf(sidebarOpen) }
    val sidebar = remember { androidx.compose.animation.core.Animatable(if (sidebarOpen) 1f else 0f) }
    val reduced = Syncr.reducedMotion
    androidx.compose.runtime.LaunchedEffect(sidebarOpen, reduced) {
        if (sidebarOpen) sidebarPresent = true
        val target = if (sidebarOpen) 1f else 0f
        if (reduced) sidebar.snapTo(target) else sidebar.animateTo(target, Motion.sidebar())
        if (!sidebarOpen) sidebarPresent = false
    }
    val setSidebar = { open: Boolean -> sidebarOpen = open }
    val first = tileEntrance()
    val enabled = !state.busy && !state.unsaved && state.libraryTask == null
    var dialog by remember { mutableStateOf<LibraryDialog?>(null) }
    var overlayHeight by remember { mutableIntStateOf(0) }
    var bubbleOpen by remember { mutableStateOf(false) }
    var findFocused by remember { mutableStateOf(false) }
    val density = LocalDensity.current
    val now = remember(state.notes, state.deleted) { System.currentTimeMillis() }
    val navigation = WindowInsets.safeDrawing.only(WindowInsetsSides.Bottom).asPaddingValues()
    val lift = navigation.calculateBottomPadding() + with(density) { overlayHeight.toDp() }
    val content = PaddingValues(start = Space.page, end = Space.page, top = Space.xs, bottom = lift + NewDisc + Space.xxl + Space.l)

    fun createNote(title: String, from: Offset) {
        home.query.value = ""; focusManager.clearFocus()
        onOpenFrom(null, from)
        actions.onCreateNote(title)
    }
    fun createCanvas(title: String, from: Offset) {
        home.query.value = ""; focusManager.clearFocus()
        onOpenFrom(null, from)
        actions.onCreateCanvas(title)
    }
    val tile = remember(actions, enabled) {
        TileActions(onOpen = { id, from -> onOpenFrom(id, from); actions.onOpen(id) },
            onMove = { dialog = LibraryDialog.MoveNote(it) }, onRename = { dialog = LibraryDialog.RenameNote(it) },
            onArchive = { actions.onArchiveNote(it.id, !it.archived) }, onDelete = { actions.onDeleteNote(it.id) },
            onShare = { actions.onShare(it.id) }, onSaveCopy = { actions.onSaveCopy(it.id) })
    }
    val calls = remember(actions) {
        HomeCallbacks(onCreateNote = { title -> createNote(title, Offset.Zero) }, onCreateCanvas = { title -> createCanvas(title, Offset.Zero) },
            onRestore = actions.onRestoreNote, onPurge = { dialog = LibraryDialog.Purge(it) })
    }
    // Back, in order: the New menu, then the typed text, then the line itself.
    BackHandler(enabled = bubbleOpen || sidebarOpen || home.query.value.isNotEmpty() || findFocused) {
        when {
            bubbleOpen -> bubbleOpen = false
            sidebarOpen -> setSidebar(false)
            home.query.value.isNotEmpty() -> home.query.value = ""
            else -> focusManager.clearFocus()
        }
    }

    Box(Modifier.fillMaxSize().background(c.desk)) {
        Column(Modifier.fillMaxSize().windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Top + WindowInsetsSides.Horizontal))) {
            HomeTopBand(tabletEnabled = !state.busy, onPointer = actions.onPointer, onSettings = actions.onSettings)
            FindLine(query, { home.query.value = it }, onGo = {
                when (val go = HomeFind.go(results.size, query)) {
                    is HomeFind.Go.Open -> tile.onOpen(results[go.index].id, Offset.Zero)
                    is HomeFind.Go.CreateNote -> calls.onCreateNote(go.title)
                    HomeFind.Go.Nothing -> focusManager.clearFocus()
                }
            }, home.focus, first.progress, { findFocused = it }, sidebarOpen) { setSidebar(!sidebarOpen) }
            Box(Modifier.weight(1f).fillMaxWidth()) {
                Box(Modifier.fillMaxSize().pinchToSwitch { toList -> AppPreferencesStore.update(context) { it.copy(homeList = toList) } }) {
                    HomeContent(state, filter, now, enabled, ready, content, home, tile, centres, calls, results,
                        app.homeKind, app.homeSort, { k -> AppPreferencesStore.update(context) { it.copy(homeKind = k) } },
                        { s -> AppPreferencesStore.update(context) { it.copy(homeSort = s) } }, list)
                }
                // The folders lie over the notes, which do not move. A tap on the notes beside the panel only closes it.
                if (sidebarOpen) Box(Modifier.fillMaxSize().pointerInput(Unit) { detectTapGestures { setSidebar(false) } })
                if (sidebarPresent) Box(Modifier.align(Alignment.CenterStart).width(SidebarWidth + SidebarShadow).fillMaxHeight()
                    .graphicsLayer { translationX = (sidebar.value - 1f) * (SidebarWidth + SidebarShadow).toPx() }) {
                    Box(Modifier.width(SidebarWidth).fillMaxHeight().background(c.desk)) {
                        // The rows come in as the panel lands.
                        Box(Modifier.graphicsLayer { alpha = ((sidebar.value - 0.4f) / 0.6f).coerceIn(0f, 1f) }) {
                            HomeSidebar(state.notebooks, filter, enabled, actions.onFilter, { dialog = LibraryDialog.NewNotebook },
                                { dialog = LibraryDialog.RenameNotebook(it) }, { dialog = LibraryDialog.ChangeGlyph(it) },
                                { dialog = LibraryDialog.DeleteNotebook(it) })
                        }
                    }
                    Box(Modifier.align(Alignment.CenterEnd).width(SidebarShadow).fillMaxHeight()
                        .background(Brush.horizontalGradient(listOf(Color.Black.copy(alpha = 0.16f), Color.Transparent))))
                }
            }
        }
        if (bubbleOpen) Box(Modifier.fillMaxSize().pointerInput(Unit) { detectTapGestures { bubbleOpen = false } })
        NewBubble(bubbleOpen, { bubbleOpen = it }, enabled,
            onNote = { from -> createNote(defaultNoteTitle(System.currentTimeMillis()), from) },
            onCanvas = { from -> createCanvas(nextUntitled(state.notes.map { it.title }), from) },
            more = { dismiss ->
                SyncrMenu(true, dismiss) {
                    GlyphMenuItem("Delete Notes with Fixed Pages\u2026", PenArtData.NOTE, { dismiss(); dialog = LibraryDialog.FixedPages }, enabled)
                    GlyphMenuItem("Import a file\u2026", PenArtData.IMPORT, { dismiss(); actions.onImport() }, enabled)
                }
            },
            modifier = Modifier.align(Alignment.BottomEnd).windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.End))
                .padding(end = Space.page, bottom = lift + Space.l))
        Column(Modifier.align(Alignment.BottomCenter).fillMaxWidth()
            .windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Bottom + WindowInsetsSides.Horizontal))
            .padding(horizontal = Space.page).padding(bottom = Space.l)
            .onSizeChanged { overlayHeight = it.height },
            verticalArrangement = Arrangement.spacedBy(Space.s)) {
            banner()
            UndoDeleteBar(state.recentlyDeleted, enabled = !state.busy && state.libraryTask == null,
                onUndo = actions.onUndoDelete, onTimeout = actions.onDismissDeleted)
        }
    }
    LibraryDialogs(dialog, state, filter, onClose = { dialog = null }, actions)
}

@Composable
private fun LibraryDialogs(dialog: LibraryDialog?, state: NotesState, filter: LibraryFilter, onClose: () -> Unit, actions: LibraryActions) {
    val names = state.notebooks.map { it.name }
    when (dialog) {
        null -> Unit
        LibraryDialog.FixedPages -> {
            var found by remember { mutableStateOf<List<NoteSummary>?>(null) }
            LaunchedEffect(Unit) { found = actions.onFindFixedPages() }
            DeleteFixedPagesDialog(found?.map { it.title }, onClose = onClose, onDelete = { val ids = found.orEmpty().map { it.id }; onClose(); actions.onDeleteNotes(ids) })
        }
        LibraryDialog.NewNotebook -> NewNotebookDialog(names, onDismiss = onClose, onSave = { name, glyph -> onClose(); actions.onCreateNotebook(name, glyph) })
        is LibraryDialog.ChangeGlyph -> {
            val notebook = state.notebooks.find { it.name == dialog.name }
            // Renamed or deleted meanwhile (by the Mac): close rather than dress a name that is gone.
            if (notebook == null) LaunchedEffect(Unit) { onClose() }
            else NotebookGlyphDialog(dialog.name, notebook.glyph, onDismiss = onClose,
                onPick = { glyph -> onClose(); actions.onSetNotebookGlyph(dialog.name, glyph) })
        }
        is LibraryDialog.RenameNotebook -> NotebookNameDialog("Rename notebook", dialog.name, names, dialog.name,
            onDismiss = onClose, onSave = { onClose(); actions.onRenameNotebook(dialog.name, it) })
        is LibraryDialog.DeleteNotebook -> {
            val count = state.notebooks.find { it.name == dialog.name }?.noteCount?.toLong() ?: 0L
            DeleteNotebookDialog(dialog.name, count, onDismiss = onClose, onDelete = { onClose(); actions.onDeleteNotebook(dialog.name) })
        }
        is LibraryDialog.MoveNote -> MoveNoteDialog(dialog.note.title, dialog.note.notebook, names, onDismiss = onClose,
            onPick = { target -> onClose(); if (target != dialog.note.notebook) actions.onMoveNote(dialog.note.id, target) })
        is LibraryDialog.RenameNote -> RenameDialog(dialog.note.title, onDismiss = onClose,
            onSave = { title -> onClose(); if (title != dialog.note.title) actions.onRenameNote(dialog.note.id, title) })
        is LibraryDialog.Purge -> PurgeDialog(dialog.note.title, onCancel = onClose,
            onDelete = { onClose(); actions.onPurgeNote(dialog.note.id) })
    }
}

/**
 * "Moved to Recently deleted · Undo", floating above the content. It stays for 8 seconds, or longer when the
 * system asks for more time (TalkBack, accessibility timeout settings).
 */
@Composable
private fun UndoDeleteBar(noteId: String?, enabled: Boolean, onUndo: () -> Unit, onTimeout: () -> Unit) {
    val c = Syncr.colors
    val reduced = Syncr.reducedMotion
    val accessibility = LocalAccessibilityManager.current
    noteId?.let { id ->
        LaunchedEffect(id) {
            delay(accessibility?.calculateRecommendedTimeoutMillis(8_000, containsIcons = false, containsText = true,
                containsControls = true) ?: 8_000)
            onTimeout()
        }
    }
    AnimatedVisibility(noteId != null, enter = Motion.appear(reduced), exit = Motion.disappear(reduced)) {
        androidx.compose.foundation.layout.Row(Modifier.fillMaxWidth().floatingSurface(Radius.m)
            .semantics { liveRegion = LiveRegionMode.Polite }
            .padding(start = Space.l, end = Space.xs), verticalAlignment = Alignment.CenterVertically) {
            Text("Moved to Recently deleted", style = Syncr.type.body, color = c.ink, maxLines = 2,
                overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f).padding(vertical = Space.m))
            TextAction("Undo", onUndo, enabled = enabled, description = "Undo, put the note back")
        }
    }
}

private val SidebarWidth = 168.dp
/** The soft shadow on the panel's right edge, outside its width. */
private val SidebarShadow = 10.dp

/**
 * A pinch on the page switches between Cards and List (flow-v1 H.11): pinching in goes to List, pinching out to Cards. It only
 * watches the touches and takes none of them, so scrolling and taps go on as they were.
 */
private fun Modifier.pinchToSwitch(onSwitch: (list: Boolean) -> Unit): Modifier = pointerInput(Unit) {
    awaitEachGesture {
        awaitFirstDown(requireUnconsumed = false, pass = PointerEventPass.Initial)
        var start = 0f
        var done = false
        do {
            val event = awaitPointerEvent(PointerEventPass.Initial)
            val down = event.changes.filter { it.pressed }
            if (down.size >= 2 && !done) {
                val d = (down[0].position - down[1].position).getDistance()
                if (start == 0f) start = d
                else if (d < start * 0.75f) { done = true; onSwitch(true) }
                else if (d > start * 1.33f) { done = true; onSwitch(false) }
            }
        } while (event.changes.any { it.pressed })
    }
}
