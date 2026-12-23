package dev.syncr.prototype.ui

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.clickable
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.relocation.BringIntoViewRequester
import androidx.compose.foundation.relocation.bringIntoViewRequester
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import dev.syncr.core.Theme
import dev.syncr.core.ThemeColour
import dev.syncr.core.ThemeColourRow
import dev.syncr.core.cleanThemeName
import dev.syncr.core.colourHex
import dev.syncr.core.parseColourHex
import dev.syncr.core.themeColour
import dev.syncr.core.themeColourRows
import dev.syncr.core.themeFromText
import dev.syncr.core.themeToText
import dev.syncr.core.themeWarnings
import dev.syncr.prototype.notes.diagnostic
import dev.syncr.prototype.ui.theme.PaperChoice
import dev.syncr.prototype.ui.theme.Radius
import dev.syncr.prototype.ui.theme.Space
import dev.syncr.prototype.ui.theme.Syncr
import dev.syncr.prototype.ui.theme.ThemeFiles
import dev.syncr.prototype.ui.theme.ThemeStore
import dev.syncr.prototype.ui.theme.TouchTarget
import dev.syncr.prototype.ui.theme.withHex

private const val NOT_SAVED = "The theme could not be saved. Free some space and try again."
private const val FULL = "You have ${ThemeFiles.MAX_THEMES} themes. Delete one first."

/**
 * Settings > Appearance: Colour mode, a grid of dark and of light themes with one chosen in each, the editor for a theme of the
 * person's own, the paper, and how Home lists notes. Choosing changes only how this phone looks, never a note.
 */
@Composable
internal fun AppearanceSettings(appearance: Appearance, onAppearance: (Appearance) -> Unit) {
    val c = Syncr.colors
    val context = LocalContext.current
    val choices by remember(context) { ThemeStore.state(context) }.collectAsState()
    var editing by rememberSaveable { mutableStateOf<String?>(null) }
    var problem by remember { mutableStateOf<String?>(null) }
    // With Colour mode fixed on the other kind it switches too, so a choice is always seen.
    fun show(dark: Boolean) { appearance.showing(dark).let { if (it != appearance) onAppearance(it) } }
    fun choose(theme: Theme) { problem = null; ThemeStore.choose(context, theme); show(theme.dark) }
    /** Saves a new or changed theme of the person's own, chosen for its kind; false (and said) when it was not. */
    fun keep(theme: Theme): Boolean {
        val saved = ThemeStore.save(context, theme)
        problem = if (saved) null else NOT_SAVED
        return saved
    }
    fun add(theme: Theme, then: () -> Unit = {}) {
        if (choices.full) problem = FULL
        else if (keep(theme)) { show(theme.dark); then() }
    }

    val open = choices.custom.firstOrNull { it.id == editing }
    if (open != null) {
        BackHandler { editing = null }
        ThemeEditor(open, problem,
            onChange = { next -> if (keep(next) && next.dark != open.dark) show(next.dark) },
            onDelete = { ThemeStore.delete(context, open.id); editing = null },
            onDone = { problem = null; editing = null })
        return
    }

    SettingsChips("Colour mode", Appearance.entries, appearance, label = { appearanceName(it) }, onSelect = onAppearance)
    for (dark in listOf(true, false)) {
        val chosen = choices.theme(dark)
        SectionLabel(if (dark) "Dark" else "Light")
        ThemeGrid(choices.ofKind(dark), chosen.id, ::choose)
        FlowRow(Modifier.fillMaxWidth().padding(top = Space.s), horizontalArrangement = Arrangement.spacedBy(Space.s),
            verticalArrangement = Arrangement.spacedBy(Space.s)) {
            OutlinedAction("Edit ${chosen.name}") {
                if (choices.custom.any { it.id == chosen.id }) { choose(chosen); editing = chosen.id }
                else {
                    // A preset is never changed: Edit opens a copy of it.
                    val copy = chosen.copy(id = ThemeFiles.freshId(), name = cleanThemeName("${chosen.name} copy"))
                    add(copy) { editing = copy.id }
                }
            }
            OutlinedAction("Add custom ${if (dark) "dark" else "light"} theme") {
                val new = choices.newCustom(dark)
                add(new) { editing = new.id }
            }
        }
    }
    OutlinedAction("Paste a theme", Modifier.padding(top = Space.l)) {
        val text = context.getSystemService(ClipboardManager::class.java).primaryClip?.takeIf { it.itemCount > 0 }
            ?.getItemAt(0)?.text?.toString().orEmpty()
        runCatching { themeFromText(text, ThemeFiles.freshId()) }
            .onSuccess { add(it) }
            .onFailure { problem = diagnostic(it) }
    }
    problem?.let { Text(it, style = Syncr.type.caption, color = c.destructive) }
    SettingsChoices("Paper", PaperChoice.entries, choices.paper, label = {
        when (it) { PaperChoice.AUTOMATIC -> "Automatic"; PaperChoice.LIGHT -> "Light"; PaperChoice.DARK -> "Dark" }
    }, detail = { if (it == PaperChoice.AUTOMATIC) "The same as your Mac's while one is paired, else the theme's" else null }) { ThemeStore.setPaper(context, it) }
    Text("Tablet mode keeps its black pen pad; its buttons use your dark theme.", style = Syncr.type.caption, color = c.muted,
        modifier = Modifier.padding(top = Space.s))
    val app by remember(context) { AppPreferencesStore.state(context) }.collectAsState()
    SettingsChips("Home shows", listOf(false, true), app.homeList, label = { if (it) "List" else "Cards" }) { list ->
        AppPreferencesStore.update(context) { it.copy(homeList = list) }
    }
}

private const val TILES_A_ROW = 3

@Composable
private fun ThemeGrid(themes: List<Theme>, chosen: String, onChoose: (Theme) -> Unit) {
    Column(Modifier.fillMaxWidth().selectableGroup(), verticalArrangement = Arrangement.spacedBy(Space.s)) {
        themes.chunked(TILES_A_ROW).forEach { row ->
            Row(horizontalArrangement = Arrangement.spacedBy(Space.s)) {
                row.forEach { theme -> ThemeTile(theme, theme.id == chosen, Modifier.weight(1f)) { onChoose(theme) } }
                repeat(TILES_A_ROW - row.size) { Spacer(Modifier.weight(1f)) }
            }
        }
    }
}

private fun colour(argb: UInt) = Color(argb.toLong())

/** A small preview: the sidebar's ground, a line in the text colour, dots for accent, button and the three states. */
@Composable
internal fun ThemeTile(theme: Theme, selected: Boolean, modifier: Modifier = Modifier, onClick: () -> Unit) {
    val c = Syncr.colors
    val t = theme.colours
    Column(modifier.clip(Radius.m).selectable(selected, role = Role.RadioButton, onClick = onClick)) {
        Box(Modifier.fillMaxWidth().height(56.dp)
            .border(if (selected) 2.dp else 1.dp, if (selected) c.accent else c.lineStrong, Radius.m)
            .padding(3.dp).clip(Radius.s).background(colour(t.sidebar)).padding(Space.s)) {
            Column(verticalArrangement = Arrangement.spacedBy(Space.s)) {
                Box(Modifier.width(40.dp).height(4.dp).background(colour(t.text), Radius.pill))
                Row(horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                    listOf(t.accent, t.button, t.connected, t.needsYou, t.disconnected).forEach {
                        Box(Modifier.size(10.dp).background(colour(it), CircleShape))
                    }
                }
            }
        }
        Text(theme.name, style = Syncr.type.caption, color = c.ink, maxLines = 1, overflow = TextOverflow.Ellipsis,
            modifier = Modifier.padding(horizontal = 2.dp, vertical = Space.xs))
    }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
internal fun ThemeEditor(theme: Theme, problem: String?, onChange: (Theme) -> Unit, onDelete: () -> Unit, onDone: () -> Unit) {
    val c = Syncr.colors
    val context = LocalContext.current
    var name by rememberSaveable(theme.id) { mutableStateOf(theme.name) }
    var asking by remember { mutableStateOf(false) }
    // The sheet keeps its scroll, and Edit sits half way down the grids: bring the editor's top into view.
    val top = remember { BringIntoViewRequester() }
    LaunchedEffect(theme.id) { top.bringIntoView() }
    val rows = remember { themeColourRows() }
    var shown by rememberSaveable(theme.id) { mutableStateOf<ThemeColour?>(null) }
    // Counts taps on the preview, so the same colour is brought back into view each time.
    var found by remember { mutableIntStateOf(0) }
    var covered by remember { mutableIntStateOf(0) }
    val focus = LocalFocusManager.current
    Column(Modifier.fillMaxWidth().bringIntoViewRequester(top).pinnedInSheet { covered = it }
        .background(c.surface2).padding(bottom = Space.s)) {
        ThemePreview(theme, shown) { focus.clearFocus(); shown = it; found++ }
        val row = rows.firstOrNull { it.colour == shown }
        Text(row?.title ?: "Preview", style = Syncr.type.label, color = c.ink, modifier = Modifier.padding(top = Space.s))
        Text(row?.detail ?: "Tap a part to find its colour.", style = Syncr.type.caption, color = c.muted, minLines = 2, maxLines = 2)
    }
    SyncrTextField(name, { name = it; onChange(theme.copy(name = cleanThemeName(it))) },
        Modifier.fillMaxWidth(), label = "Name", singleLine = true)
    SettingsChoices("Kind", listOf(true, false), theme.dark, label = { if (it) "Dark" else "Light" }) { onChange(theme.copy(dark = it)) }
    rows.forEach { row ->
        ColourRow(theme, row, shown == row.colour, if (shown == row.colour) found else 0, covered, onChange,
            onFocus = { shown = row.colour }, onTap = { shown = row.colour.takeIf { it != shown } })
    }
    themeWarnings(theme).forEach { Text(it.message, style = Syncr.type.caption, color = c.muted, modifier = Modifier.padding(top = Space.s)) }
    problem?.let { Text(it, style = Syncr.type.caption, color = c.destructive, modifier = Modifier.padding(top = Space.s)) }
    FlowRow(Modifier.fillMaxWidth().padding(top = Space.l), horizontalArrangement = Arrangement.spacedBy(Space.s, Alignment.End),
        verticalArrangement = Arrangement.spacedBy(Space.s), itemVerticalAlignment = Alignment.CenterVertically) {
        OutlinedAction("Copy theme") {
            runCatching { themeToText(theme) }.onSuccess {
                context.getSystemService(Context.CLIPBOARD_SERVICE).let { service -> (service as ClipboardManager).setPrimaryClip(ClipData.newPlainText("Syncr theme", it)) }
            }
        }
        OutlinedAction("Delete", tone = ActionTone.DESTRUCTIVE) { asking = true }
        PrimaryAction("Done", onClick = onDone)
    }
    if (asking) SyncrDialog({ asking = false }, "Delete ${theme.name}?",
        confirm = { TextAction("Delete", tone = ActionTone.DESTRUCTIVE, onClick = { asking = false; onDelete() }) },
        dismiss = { TextAction("Cancel", onClick = { asking = false }) }) { DialogText("This theme is removed from this phone.") }
}

/**
 * One of the ten colours. A valid code applies at once; anything else marks the field and changes nothing. Focusing the field
 * or tapping the row shows the colour in the preview; [reveal] changing above 0 brings the row into view below the [covered]
 * pixels the preview takes.
 */
@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun ColourRow(theme: Theme, row: ThemeColourRow, shown: Boolean, reveal: Int, covered: Int, onChange: (Theme) -> Unit,
    onFocus: () -> Unit, onTap: () -> Unit) {
    val c = Syncr.colors
    val current = themeColour(theme, row.colour)
    var text by rememberSaveable(theme.id, row.title) { mutableStateOf(colourHex(current)) }
    val view = remember { BringIntoViewRequester() }
    var size by remember { mutableStateOf(IntSize.Zero) }
    LaunchedEffect(reveal) {
        if (reveal > 0) view.bringIntoView(Rect(0f, -covered.toFloat(), size.width.toFloat(), size.height.toFloat()))
    }
    Row(Modifier.fillMaxWidth().padding(top = Space.m).bringIntoViewRequester(view).onSizeChanged { size = it },
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Space.m)) {
        Row(Modifier.weight(1f).heightIn(min = TouchTarget).clip(Radius.s).background(if (shown) c.selectedFill else Color.Transparent)
            .clickable(onClickLabel = "Show in preview", onClick = onTap),
            verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Space.m)) {
            Box(Modifier.size(28.dp).background(colour(current), CircleShape).border(1.dp, c.lineStrong, CircleShape))
            Column(Modifier.weight(1f)) {
                Text(row.title, style = Syncr.type.body, color = c.ink)
                Text(row.detail, style = Syncr.type.caption, color = c.muted)
            }
        }
        SyncrTextField(text, { text = it; withHex(theme, row.colour, it)?.let(onChange) },
            Modifier.width(112.dp).onFocusChanged { if (it.hasFocus) onFocus() }.semantics { contentDescription = "${row.title}, hex code" }, singleLine = true,
            error = if (parseColourHex(text) == null) "Not a hex code" else null,
            keyboardOptions = KeyboardOptions(capitalization = KeyboardCapitalization.None, autoCorrectEnabled = false))
    }
}
