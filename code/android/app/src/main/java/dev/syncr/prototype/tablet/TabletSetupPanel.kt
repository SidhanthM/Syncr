package dev.syncr.prototype.tablet

import androidx.compose.runtime.getValue
import androidx.compose.runtime.setValue
import androidx.compose.foundation.layout.padding
import androidx.compose.runtime.Composable
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import dev.syncr.prototype.ui.Hairline
import dev.syncr.prototype.ui.MenuRow
import dev.syncr.prototype.ui.PenArtData
import dev.syncr.prototype.ui.SectionLabel
import dev.syncr.prototype.ui.SettingsChips
import dev.syncr.prototype.ui.SyncrSheet
import dev.syncr.prototype.ui.theme.Space

/** Everything the buttons, caption and setup sheet show; owned by the activity. */
data class TabletUiState(
    /** The connected Mac's name, and what the link runs over ("Wi-Fi"); null when not connected. */
    val host: String? = null,
    val path: String? = null,
    /** The active area in the pad's pixels. */
    val area: PadRect? = null,
    val trailMs: Long = TabletSettings.TRAIL_DEFAULT_MS,
    /** Something the user must fix before the pad can write (shown amber); null when there is none. */
    val problem: String? = null,
    /** Whether the Mac link is switched on. */
    val streamEnabled: Boolean = false,
    /** The pad writes inside a pen frame on the Mac's page (Local) rather than over the whole view. */
    val streamLocal: Boolean = true,
    /** The pad reads the Mac's view (scroll, zoom) instead of writing into it. */
    val trackpad: Boolean = false,
    val orientation: TabletOrientation = TabletOrientation.LANDSCAPE,
    val tuning: TrackpadTuning = TrackpadTuning(),
) {
    val link: LinkState get() = LinkStatus.state(host != null, problem)
    val caption: String get() = LinkStatus.padCaption(host, problem, path)
}

class TabletSetupActions(
    val close: () -> Unit,
    val setTrail: (Long) -> Unit,
    val setLocal: (Boolean) -> Unit,
    val setTrackpad: (Boolean) -> Unit,
    val setOrientation: (TabletOrientation) -> Unit,
    val setTuning: (TrackpadTuning) -> Unit,
    val leave: () -> Unit,
    val enableMacLink: () -> Unit,
    val macLinkSettings: () -> Unit,
)

/** The pad's "…": what it is connected to, what the phone is used as, its controls and Leave. */
@Composable
fun TabletSetupPanel(state: TabletUiState, actions: TabletSetupActions) {
    SyncrSheet(actions.close, title = "Tablet mode") {
        if (!state.streamEnabled) MenuRow("Turn on the Mac link", onClick = actions.enableMacLink)
        else MenuRow(state.caption, icon = PenArtData.ATTENTION.takeIf { state.problem != null }, onClick = actions.macLinkSettings)
        SettingsChips("Use the phone as", listOf(false, true), state.trackpad, label = { if (it) "Trackpad" else "Pen" },
            detail = { if (it) "The pen points and clicks anywhere on your Mac. One finger moves the cursor, two scroll, a tap clicks."
                else "Write into the note open on your Mac." },
            onSelect = actions.setTrackpad)
        TabletControls(state.trackpad, state.streamLocal, actions.setLocal, state.tuning, actions.setTuning,
            state.trailMs, actions.setTrail, state.orientation, actions.setOrientation)
        Hairline(Modifier.padding(vertical = Space.l))
        MenuRow("Leave Tablet mode", onClick = actions.leave)
    }
}

/** Settings, "Tablet mode": the same controls as the pad's sheet, for the pen and the Trackpad both. */
@Composable
fun TabletSettingsPage() {
    val context = LocalContext.current
    val tablet = remember(context) { TabletSettings(context) }
    var local by remember { mutableStateOf(tablet.streamLocal) }
    var tuning by remember { mutableStateOf(tablet.trackpadTuning) }
    var trail by remember { mutableLongStateOf(tablet.trailMs) }
    var orientation by remember { mutableStateOf(tablet.orientation) }
    TabletControls(null, local, { tablet.streamLocal = it; local = it }, tuning, { tablet.trackpadTuning = it; tuning = tablet.trackpadTuning },
        trail, { tablet.trailMs = it; trail = tablet.trailMs }, orientation, { tablet.orientation = it; orientation = it })
}

/** [trackpad]: whose part to show; null shows both, the Trackpad's under its own title. */
@Composable
private fun TabletControls(trackpad: Boolean?, local: Boolean, setLocal: (Boolean) -> Unit, tuning: TrackpadTuning,
    setTuning: (TrackpadTuning) -> Unit, trailMs: Long, setTrail: (Long) -> Unit, orientation: TabletOrientation,
    setOrientation: (TabletOrientation) -> Unit) {
    if (trackpad != true) SettingsChips("The pad shows", listOf(true, false), local,
        label = { if (it) "Part of the page" else "Whole window" },
        detail = { if (it) "Two fingers move it. Pinch to make it bigger." else "Everything the Mac's window shows." },
        onSelect = setLocal)
    SettingsChips("Hold the phone", TabletOrientation.entries, orientation,
        label = { when (it) { TabletOrientation.LANDSCAPE -> "Sideways"; TabletOrientation.PORTRAIT -> "Upright"; TabletOrientation.AUTO -> "Auto" } },
        onSelect = setOrientation)
    if (trackpad == null) SectionLabel("Trackpad")
    if (trackpad != false) TrackpadControls(tuning, setTuning, trailMs, setTrail)
}
