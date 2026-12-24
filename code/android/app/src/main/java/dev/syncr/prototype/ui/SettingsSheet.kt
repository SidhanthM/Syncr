package dev.syncr.prototype.ui

import androidx.activity.compose.BackHandler
import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.ContentTransform
import androidx.compose.animation.SizeTransform
import androidx.compose.foundation.ScrollState
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.TextFieldValue
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import dev.syncr.prototype.companion.SubscriptionClient
import dev.syncr.prototype.link.Phase
import dev.syncr.prototype.link.android.BleInkCarriers
import dev.syncr.prototype.link.android.LinkController
import dev.syncr.prototype.notes.InkPreferences
import dev.syncr.prototype.notes.InkPreferencesStore
import dev.syncr.prototype.tablet.TabletSettingsPage
import dev.syncr.prototype.companion.MeterStore
import dev.syncr.prototype.ui.theme.Motion
import dev.syncr.prototype.ui.theme.PaperChoice
import dev.syncr.prototype.ui.theme.Radius
import dev.syncr.prototype.ui.theme.Space
import dev.syncr.prototype.ui.theme.Syncr
import dev.syncr.prototype.ui.theme.ThemeStore
import dev.syncr.prototype.ui.theme.TouchTarget
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch

enum class Appearance { SYSTEM, LIGHT, DARK;
    fun isDark(systemDark: Boolean) = when (this) { SYSTEM -> systemDark; LIGHT -> false; DARK -> true }
    /** The mode that shows a theme of the [dark] kind just chosen: System stays, a fixed mode follows. */
    fun showing(dark: Boolean) = if (this == SYSTEM) this else if (dark) DARK else LIGHT
    companion object { fun fromStored(value: String?) = entries.firstOrNull { it.name == value } ?: SYSTEM }
}

/** What a row of Settings opens, inside the same sheet. */
internal enum class SettingsPage(val title: String) {
    ACCOUNT("Who answers"), MODEL("Model"), MAC("Mac link"), LIGHT_THEME("Light theme"), DARK_THEME("Dark theme"),
    TABLET("Tablet mode"), GESTURES("Gestures"), LIMIT("Daily limit"),
}

/** A row of the one page, and the words Find reads on it. */
internal class SettingsRow(val name: String, val words: String, val content: @Composable () -> Unit)

/** The groups and rows [query] leaves: a row is found by its group's name or its own words; a group with none goes. */
internal fun <T> found(groups: List<Pair<String, List<T>>>, query: String, words: (T) -> String): List<Pair<String, List<T>>> =
    groups.mapNotNull { (group, rows) ->
        rows.filter { "$group ${words(it)}".contains(query.trim(), ignoreCase = true) }.takeIf { it.isNotEmpty() }?.let { group to it }
    }

/**
 * Settings: one page of rows under a title that stays. A row with an arrow opens a page inside the sheet, sliding in
 * from the right on [Motion.shape]; Back returns. Preferences change only local presentation and input; they never
 * rewrite a note or its ink.
 */
@Composable
fun SettingsSheet(appearance: Appearance, onAppearance: (Appearance) -> Unit, onDismiss: () -> Unit) {
    var page by rememberSaveable { mutableStateOf<SettingsPage?>(null) }
    var find by rememberSaveable { mutableStateOf<String?>(null) }
    val reduced = Syncr.reducedMotion
    // The one page keeps its place while another is open, and each of those starts at its top.
    val listScroll = rememberScrollState()
    val pageScroll = remember(page) { ScrollState(0) }
    val scope = rememberCoroutineScope()
    // What is found starts at the top, wherever the page had been scrolled to.
    fun search(words: String) {
        if (words == find) return
        find = words
        scope.launch { listScroll.scrollTo(0) }
    }
    SyncrSheet(onDismiss, scroll = if (page == null) listScroll else pageScroll, margin = Space.page) {
        BackHandler(page != null || find != null) { if (page != null) page = null else find = null }
        // Buttons in Settings, and on its pages, are a bit smaller.
        CompositionLocalProvider(LocalEdgeSize provides SettingsButton) {
            AnimatedContent(page, transitionSpec = {
                val back = targetState == null
                ContentTransform(Motion.pageIn(reduced, back), Motion.pageOut(reduced, back), sizeTransform = SizeTransform(clip = false) { _, _ -> Motion.shape() })
            }, label = "settings page") { current ->
                Column(Modifier.fillMaxWidth()) {
                    if (current == null) {
                        SettingsHeader(find, ::search, onDismiss)
                        SettingsList(appearance, onAppearance, find) { page = it }
                    } else SettingsPageBody(current, appearance, onAppearance) { page = null }
                }
            }
        }
    }
}

/** "Settings" with Find and Close, held at the top while the rows scroll. */
@Composable
private fun SettingsHeader(find: String?, onFind: (String) -> Unit, onClose: () -> Unit) {
    val c = Syncr.colors
    val focus = remember { FocusRequester() }
    Column(Modifier.fillMaxWidth().pinnedInSheet { }.background(c.surface2)) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Text("Settings", style = Syncr.type.subheading.copy(fontSize = 18.sp), color = c.ink,
                modifier = Modifier.semantics { heading() }.padding(end = Space.m))
            if (find == null) Spacer(Modifier.weight(1f))
            else {
                FindField(find, onFind, Modifier.weight(1f).focusRequester(focus))
                LaunchedEffect(Unit) { focus.requestFocus() }
            }
            if (find == null) TextAction("Find", { onFind("") }, description = "Find a setting")
            TextAction("Close", onClose, description = "Close Settings")
        }
        Hairline()
    }
}

/** A line to write on, as high as the buttons beside it and, like them, 48dp to touch. */
@Composable
private fun FindField(find: String, onFind: (String) -> Unit, modifier: Modifier) {
    val c = Syncr.colors
    var held by remember { mutableStateOf(TextFieldValue(find, TextRange(find.length))) }
    val height = LocalEdgeSize.current.height
    BasicTextField(held, { held = it; onFind(it.text) }, modifier.semantics { contentDescription = "Find a setting" },
        singleLine = true, textStyle = RowName.copy(color = c.ink), cursorBrush = SolidColor(c.accent),
        decorationBox = { inner ->
            Box(Modifier.padding(vertical = (TouchTarget - height) / 2).heightIn(min = height).drawBehind {
                drawLine(c.muted, Offset(0f, size.height), Offset(size.width, size.height), 1.dp.toPx())
            }, contentAlignment = Alignment.CenterStart) {
                if (held.text.isEmpty()) Text("Find a setting", style = RowName, color = c.muted)
                inner()
            }
        })
}

/** The one page: every setting of the phone, or a way to it, in groups. */
@Composable
private fun SettingsList(appearance: Appearance, onAppearance: (Appearance) -> Unit, find: String?, open: (SettingsPage) -> Unit) {
    val c = Syncr.colors
    val context = LocalContext.current
    val ink by remember(context) { InkPreferencesStore.state(context) }.collectAsState()
    val app by remember(context) { AppPreferencesStore.state(context) }.collectAsState()
    val themes by remember(context) { ThemeStore.state(context) }.collectAsState()
    val linker = remember(context) { LinkController.get(context) }
    val link by remember(linker) { linker.state }.collectAsState()
    val client = remember(context) { SubscriptionClient.get(context) }
    // Until the saved sign-in is read, a remembered model stands for one.
    val signedIn by produceState(client.model != null) {
        value = runCatching { client.active().let { active -> client.accounts().any { it.client == active && it.signedIn } } }
            .getOrDefault(false)
    }
    val meter by remember(context) { MeterStore.state(context) }.collectAsState()
    fun app(change: (AppPreferences) -> AppPreferences) = AppPreferencesStore.update(context, change)
    fun ink(change: (InkPreferences) -> InkPreferences) = InkPreferencesStore.update(context, change)

    fun row(name: String, vararg words: String?, content: @Composable () -> Unit) =
        SettingsRow(name, listOfNotNull(name, *words).joinToString(" "), content)
    fun opens(name: String, value: String?, page: SettingsPage, help: String? = null, mark: Color? = null) =
        row(name, value, help) { SettingsOpen(name, value, help, mark) { open(page) } }
    fun <T> pick(name: String, options: List<T>, selected: T, label: (T) -> String, detail: (T) -> String? = { null }, onSelect: (T) -> Unit) =
        row(name, detail(selected), *options.map(label).toTypedArray()) { SettingsChips(name, options, selected, label, detail, onSelect) }
    fun switch(name: String, help: String?, checked: Boolean, onChange: (Boolean) -> Unit) =
        row(name, help) { SettingsSwitch(name, help, checked, onChange) }
    fun slider(name: String, value: Float, low: String, high: String, onChange: (Float) -> Unit) =
        row(name, low, high) { SettingsSlider(name, value, low, high, onChange = onChange) }

    val companion = buildList {
        if (!signedIn) "Syncr needs a sign-in before it can answer".let { name ->
            add(row(name, "Sign in") { SettingLine(name, null) { PrimaryAction("Sign in") { open(SettingsPage.ACCOUNT) } } })
        } else {
            add(opens("Who answers", "ChatGPT plan", SettingsPage.ACCOUNT))
            add(opens("Model", client.model?.name, SettingsPage.MODEL, "Answers and draws"))
        }
        val (limit, used) = meter.answers()
        add(if (meter.unlimited) "$used used today".let { help ->
            row("Daily limit", "No limit", help) { SettingLine("Daily limit", help) { Text("No limit", style = RowValue, color = c.muted) } }
        } else opens("Daily limit", "About $limit ${if (limit == 1) "answer" else "answers"}", SettingsPage.LIMIT,
            "$used used today. After $limit it asks first."))
        add(switch("Unlimited", "Never stops to ask. Every answer uses your own account.", meter.unlimited) { on ->
            MeterStore.update(context) { it.copy(unlimited = on) }
        })
    }
    val mac = buildList {
        val state = when {
            link.connected -> "Connected"
            !link.enabled -> "Off"
            link.status.phase == Phase.NEEDS_CODE -> "Needs the code"
            else -> "Not connected"
        }
        add(opens(link.pairedMac ?: "Your Mac", state, SettingsPage.MAC,
            help = if (link.enabled && !link.connected) linkSummary(link) else null, mark = c.linked.takeIf { link.connected }))
        add(switch("Mac link", "Wi-Fi isn't encrypted here, so use a network you trust.", link.enabled) { linker.setEnabled(it) })
        if (link.enabled && BleInkCarriers.supported) add(opens("Connect by", radioName(link.radio), SettingsPage.MAC))
    }
    val look = listOf(
        pick("Colour mode", Appearance.entries, appearance, { appearanceName(it) }, onSelect = onAppearance),
        opens("Light theme", themes.theme(false).name, SettingsPage.LIGHT_THEME),
        opens("Dark theme", themes.theme(true).name, SettingsPage.DARK_THEME),
        pick("Paper", PaperChoice.entries, themes.paper, {
            when (it) { PaperChoice.AUTOMATIC -> "Automatic"; PaperChoice.LIGHT -> "Light"; PaperChoice.DARK -> "Dark" }
        }, { if (it == PaperChoice.AUTOMATIC) "The same as your Mac's while one is paired, else the theme's" else null }) {
            ThemeStore.setPaper(context, it)
        },
        pick("Home shows", listOf(false, true), app.homeList, { if (it) "List" else "Cards" }) { list -> app { it.copy(homeList = list) } },
    )
    val pen = listOf(
        slider("Pressure", ink.pressure, "Even", "Expressive") { v -> ink { it.copy(pressure = v) } },
        slider("Smoothing", ink.smoothing, "As drawn", "Smooth") { v -> ink { it.copy(smoothing = v) } },
        switch("Tapered ends", null, ink.taper) { on -> ink { it.copy(taper = on) } },
        switch("Faster ink", "Draws a little ahead of the pen", ink.predictPenMotion) { on ->
            ink { it.copy(predictPenMotion = on) }
        },
        switch("Write past the edges", null, ink.inkInMargins) { on -> ink { it.copy(inkInMargins = on) } },
    )
    val hand = buildList {
        add(pick("Pen button", SideButtonAction.entries, app.sideButton, {
            when (it) { SideButtonAction.FAN -> "Shows tools"; SideButtonAction.ERASE -> "Erases"; SideButtonAction.OFF -> "Nothing" }
        }) { choice -> app { it.copy(sideButton = choice) } })
        add(pick("Ignore my hand after the pen lifts", PalmDelay.entries, app.palmDelay, {
            when (it) { PalmDelay.SHORT -> "Briefly"; PalmDelay.NORMAL -> "Normal"; PalmDelay.LONG -> "Longer" }
        }) { delay -> app { it.copy(palmDelay = delay) } })
        add(switch("Two-finger tap undoes", null, app.twoFingerUndo) { on -> app { it.copy(twoFingerUndo = on) } })
        add(switch("Double-tap fits the page", null, app.doubleTapFit) { on -> app { it.copy(doubleTapFit = on) } })
        add(switch("Left-handed", null, app.leftHanded) { on -> app { it.copy(leftHanded = on) } })
        if (!app.bubbleX.isNaN() || !app.padBubbleX.isNaN()) "Put the tools back in their corner".let { name ->
            add(row(name) {
                SettingLine(name, null, Modifier.clip(Radius.s).clickable(role = Role.Button) { AppPreferencesStore.resetBubble(context) })
            })
        }
    }
    val version = remember(context) { "Syncr ${appVersion(context)}" }
    val more = listOf(
        opens("Tablet mode", null, SettingsPage.TABLET),
        opens("Gestures", null, SettingsPage.GESTURES),
        row(version) { SettingLine(version, null) },
    )

    val shown = found(listOf("Companion" to companion, "Mac link" to mac, "Appearance" to look, "Ink" to pen,
        "Pen and hand" to hand, "More" to more), find.orEmpty()) { it.words }
    // While finding, the sheet keeps its height, so the field doesn't move under the typing finger.
    val least = if (find != null) (LocalConfiguration.current.screenHeightDp * 0.8f).dp else 0.dp
    Column(Modifier.fillMaxWidth().heightIn(min = least)) {
        shown.forEachIndexed { i, (group, rows) ->
            if (i > 0) Hairline(Modifier.padding(top = Space.xs))
            Text(group, style = RowValue.copy(fontWeight = FontWeight.SemiBold), color = c.ink,
                modifier = Modifier.padding(top = Space.s).semantics { heading() })
            rows.forEach { key(group, it.name) { it.content() } }
        }
        if (shown.isEmpty()) Text("No setting matches.", style = RowName, color = c.muted, modifier = Modifier.padding(top = Space.l))
    }
}

@Composable
private fun SettingsPageBody(page: SettingsPage, appearance: Appearance, onAppearance: (Appearance) -> Unit, back: () -> Unit) {
    val c = Syncr.colors
    val context = LocalContext.current
    // Out by the button's own margin, so its arrow stands on the page's left edge.
    Row(Modifier.fillMaxWidth().heightIn(min = TouchTarget).offset(x = (-13).dp), verticalAlignment = Alignment.CenterVertically) {
        IconAction(PenArtData.BACK, "Back to Settings", back)
        Text(page.title, style = Syncr.type.subheading, color = c.ink, modifier = Modifier.semantics { heading() }.padding(start = Space.xs))
    }
    when (page) {
        SettingsPage.ACCOUNT -> CompanionAccount()
        SettingsPage.MODEL -> CompanionModels()
        SettingsPage.MAC -> MacLinkSection()
        SettingsPage.LIGHT_THEME -> ThemeSettings(false, appearance, onAppearance)
        SettingsPage.DARK_THEME -> ThemeSettings(true, appearance, onAppearance)
        SettingsPage.TABLET -> TabletSettingsPage()
        SettingsPage.LIMIT -> DailyLimitPage()
        SettingsPage.GESTURES -> GestureRows(remember(context) { AppPreferencesStore.state(context) }.collectAsState().value)
    }
}

/** The models the sign-in offers, one ticked. Syncr picked one at sign-in; this changes it, for answers and drawings. */
@Composable
private fun CompanionModels() {
    val c = Syncr.colors
    val context = LocalContext.current
    val client = remember(context) { SubscriptionClient.get(context) }
    var chosen by remember { mutableStateOf(client.model?.id) }
    var models by remember { mutableStateOf<List<SubscriptionClient.Model>?>(null) }
    var problem by remember { mutableStateOf<String?>(null) }
    LaunchedEffect(Unit) {
        try { models = client.models() }
        catch (e: CancellationException) { throw e }
        catch (e: Exception) { problem = e.message ?: "The models could not be listed. Try again." }
    }
    models?.forEach { m -> SettingsOption(m.name, selected = m.id == chosen) { client.model = m; chosen = m.id } }
    val words = problem ?: if (models == null) "Loading models…"
        else if (models?.isEmpty() == true) "This account has no models Syncr can use. Sign in with another one." else null
    words?.let { Text(it, style = Syncr.type.caption, color = if (problem == null) c.muted else c.attention) }
}

/** What the hand and pen do on a page: the action on the left, what happens on the right. A gesture switched off is left out. */
@Composable
private fun GestureRows(app: AppPreferences) {
    val c = Syncr.colors
    listOfNotNull(
        "Drag one finger" to "Scrolls",
        "Pinch" to "Zooms",
        ("Double-tap empty paper" to "Fits the page").takeIf { app.doubleTapFit },
        ("Tap with two fingers" to "Undoes").takeIf { app.twoFingerUndo },
        "Tap with three fingers" to "Redoes",
        "Long-press a stroke, or use Lasso" to "Selects",
        "Drag a selection" to "Moves it",
        "Pull its corner" to "Resizes it",
        "Tap empty paper" to "Deselects",
    ).forEach { (does, happens) ->
        Row(Modifier.fillMaxWidth().padding(vertical = Space.xs).semantics(mergeDescendants = true) { },
            horizontalArrangement = Arrangement.spacedBy(Space.m)) {
            Text(does, style = Syncr.type.caption, color = c.ink, modifier = Modifier.weight(1f))
            Text(happens, style = Syncr.type.caption, color = c.muted)
        }
    }
}

internal fun appearanceName(a: Appearance) = when (a) { Appearance.SYSTEM -> "System"; Appearance.LIGHT -> "Light"; Appearance.DARK -> "Dark" }

private fun appVersion(context: android.content.Context): String =
    runCatching { context.packageManager.getPackageInfo(context.packageName, 0).versionName }.getOrNull() ?: "unknown"
