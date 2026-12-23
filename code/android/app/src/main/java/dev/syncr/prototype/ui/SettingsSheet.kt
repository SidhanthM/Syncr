package dev.syncr.prototype.ui

import androidx.activity.compose.BackHandler
import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.ContentTransform
import androidx.compose.animation.SizeTransform
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import dev.syncr.prototype.companion.SubscriptionClient
import dev.syncr.prototype.link.android.LinkController
import dev.syncr.prototype.notes.InkPreferences
import dev.syncr.prototype.notes.InkPreferencesStore
import dev.syncr.prototype.tablet.TabletSettingsPage
import dev.syncr.prototype.ui.theme.Motion
import dev.syncr.prototype.ui.theme.Radius
import dev.syncr.prototype.ui.theme.Space
import dev.syncr.prototype.ui.theme.Syncr
import dev.syncr.prototype.ui.theme.TouchTarget

enum class Appearance { SYSTEM, LIGHT, DARK;
    fun isDark(systemDark: Boolean) = when (this) { SYSTEM -> systemDark; LIGHT -> false; DARK -> true }
    /** The mode that shows a theme of the [dark] kind just chosen: System stays, a fixed mode follows. */
    fun showing(dark: Boolean) = if (this == SYSTEM) this else if (dark) DARK else LIGHT
    companion object { fun fromStored(value: String?) = entries.firstOrNull { it.name == value } ?: SYSTEM }
}

/** The groups of Settings: one short list, and a page for each, inside the same sheet. */
internal enum class SettingsPage(val title: String) {
    APPEARANCE("Appearance"), INK("Ink"), PEN("Pen and hand"), COMPANION("Companion"), MAC("Mac link"), TABLET("Tablet mode"),
    ABOUT("About"),
}

/**
 * Settings: a short list of groups, a value beside those that have one to show. A group opens as a page inside the
 * sheet, sliding in from the right on [Motion.shape]; Back returns. Preferences change only local presentation and
 * input; they never rewrite a note or its ink.
 */
@Composable
fun SettingsSheet(appearance: Appearance, onAppearance: (Appearance) -> Unit, onDismiss: () -> Unit) {
    var page by rememberSaveable { mutableStateOf<SettingsPage?>(null) }
    val reduced = Syncr.reducedMotion
    SyncrSheet(onDismiss) {
        BackHandler(page != null) { page = null }
        AnimatedContent(page, transitionSpec = {
            val back = targetState == null
            ContentTransform(Motion.pageIn(reduced, back), Motion.pageOut(reduced, back), sizeTransform = SizeTransform(clip = false) { _, _ -> Motion.shape() })
        }, label = "settings page") { current ->
            Column(Modifier.fillMaxWidth()) {
                if (current == null) SettingsList(appearance) { page = it }
                else SettingsPageBody(current, appearance, onAppearance) { page = null }
            }
        }
    }
}

@Composable
private fun SettingsList(appearance: Appearance, open: (SettingsPage) -> Unit) {
    val c = Syncr.colors
    val context = LocalContext.current
    val link by remember(context) { LinkController.get(context).state }.collectAsState()
    Text("Settings", style = Syncr.type.subheading, color = c.ink, modifier = Modifier.semantics { heading() }.padding(bottom = Space.s))
    SettingsEntry(SettingsPage.APPEARANCE, appearanceName(appearance), open)
    SettingsEntry(SettingsPage.INK, null, open)
    SettingsEntry(SettingsPage.PEN, null, open)
    SettingsEntry(SettingsPage.COMPANION, remember(context) { SubscriptionClient.get(context).model?.name } ?: "Not set up", open)
    SettingsEntry(SettingsPage.MAC, linkPath(link) ?: if (link.enabled) "Not connected" else "Off", open)
    SettingsEntry(SettingsPage.TABLET, null, open)
    SettingsEntry(SettingsPage.ABOUT, null, open)
}

/** One row of the list: the group's name, its value if it has one, and a chevron. */
@Composable
private fun SettingsEntry(page: SettingsPage, value: String?, open: (SettingsPage) -> Unit) {
    val c = Syncr.colors
    Row(Modifier.fillMaxWidth().heightIn(min = 56.dp).clip(Radius.s)
        .clickable(role = Role.Button) { open(page) }.padding(vertical = Space.s),
        verticalAlignment = Alignment.CenterVertically) {
        Text(page.title, style = Syncr.type.body, color = c.ink, modifier = Modifier.weight(1f))
        if (value != null) Text(value, style = Syncr.type.caption, color = c.muted, maxLines = 1, overflow = TextOverflow.Ellipsis,
            modifier = Modifier.padding(start = Space.s).widthIn(max = 190.dp))
        SyncrIcon(PenArtData.CHEVRON, c.faint, Modifier.padding(start = Space.s), size = 18.dp)
    }
}

@Composable
private fun SettingsPageBody(page: SettingsPage, appearance: Appearance, onAppearance: (Appearance) -> Unit, back: () -> Unit) {
    val c = Syncr.colors
    val context = LocalContext.current
    val ink by remember(context) { InkPreferencesStore.state(context) }.collectAsState()
    val app by remember(context) { AppPreferencesStore.state(context) }.collectAsState()
    fun app(change: (AppPreferences) -> AppPreferences) = AppPreferencesStore.update(context, change)
    fun ink(change: (InkPreferences) -> InkPreferences) = InkPreferencesStore.update(context, change)

    // Out by the button's own margin, so its arrow stands on the page's left edge.
    Row(Modifier.fillMaxWidth().heightIn(min = TouchTarget).offset(x = (-13).dp), verticalAlignment = Alignment.CenterVertically) {
        IconAction(PenArtData.BACK, "Back to Settings", back)
        Text(page.title, style = Syncr.type.subheading, color = c.ink, modifier = Modifier.semantics { heading() }.padding(start = Space.xs))
    }
    when (page) {
        SettingsPage.APPEARANCE -> AppearanceSettings(appearance, onAppearance)
        SettingsPage.INK -> {
            SettingsSlider("Pressure", ink.pressure, "Even", "Expressive") { v -> ink { it.copy(pressure = v) } }
            SettingsSlider("Smoothing", ink.smoothing, "As drawn", "Smooth") { v -> ink { it.copy(smoothing = v) } }
            SettingsSwitch("Tapered ends", null, ink.taper) { on -> ink { it.copy(taper = on) } }
            SettingsSwitch("Faster ink", "Draws a little ahead of the pen. The guess is never saved.", ink.predictPenMotion) { on ->
                ink { it.copy(predictPenMotion = on) }
            }
            SettingsSwitch("Write past the edges", "Ink may go beside the page of a note.", ink.inkInMargins) { on -> ink { it.copy(inkInMargins = on) } }
        }
        SettingsPage.PEN -> {
            SettingsChips("Pen button", SideButtonAction.entries, app.sideButton, label = {
                when (it) { SideButtonAction.FAN -> "Shows tools"; SideButtonAction.ERASE -> "Erases"; SideButtonAction.OFF -> "Nothing" }
            }, detail = {
                when (it) {
                    SideButtonAction.FAN -> "Press it near the page, then rest the pen on a tool."
                    SideButtonAction.ERASE -> "Hold it while you rub."
                    SideButtonAction.OFF -> null
                }
            }) { choice -> app { it.copy(sideButton = choice) } }
            SettingsChips("Ignore my hand after the pen lifts", PalmDelay.entries, app.palmDelay, label = {
                when (it) { PalmDelay.SHORT -> "Briefly"; PalmDelay.NORMAL -> "Normal"; PalmDelay.LONG -> "Longer" }
            }) { delay -> app { it.copy(palmDelay = delay) } }
            SettingsSwitch("Two-finger tap undoes", null, app.twoFingerUndo) { on -> app { it.copy(twoFingerUndo = on) } }
            SettingsSwitch("Double-tap fits the page", null, app.doubleTapFit) { on -> app { it.copy(doubleTapFit = on) } }
            SettingsSwitch("Left-handed", "The tools start at the bottom left.", app.leftHanded) { on -> app { it.copy(leftHanded = on) } }
            if (!app.bubbleX.isNaN() || !app.padBubbleX.isNaN()) MenuRow("Put the tools back in their corner") { AppPreferencesStore.resetBubble(context) }
            SectionLabel("Gestures")
            GestureRows(app)
        }
        SettingsPage.COMPANION -> CompanionAccount()
        SettingsPage.MAC -> MacLinkSection()
        SettingsPage.TABLET -> TabletSettingsPage()
        SettingsPage.ABOUT -> {
            Text("Syncr ${remember(context) { appVersion(context) }}", style = Syncr.type.title, color = c.ink, modifier = Modifier.padding(top = Space.s))
            Text("Your notes are saved on this phone.", style = Syncr.type.caption, color = c.muted, modifier = Modifier.padding(top = Space.s))
        }
    }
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
