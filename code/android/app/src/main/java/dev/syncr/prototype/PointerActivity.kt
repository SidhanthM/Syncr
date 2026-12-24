package dev.syncr.prototype

import androidx.compose.runtime.remember
import androidx.compose.runtime.collectAsState
import kotlinx.coroutines.flow.distinctUntilChanged
import android.bluetooth.BluetoothAdapter
import android.content.Intent
import android.content.pm.ActivityInfo
import android.graphics.Color
import android.os.Build
import android.os.Bundle
import android.os.SystemClock
import android.view.ViewConfiguration
import android.view.WindowManager
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.WindowInsetsSides
import androidx.compose.foundation.layout.displayCutout
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.only
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.core.graphics.drawable.toDrawable
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.lifecycleScope
import androidx.lifecycle.repeatOnLifecycle
import dev.syncr.prototype.link.CanvasRect
import dev.syncr.prototype.link.PadPaths
import dev.syncr.prototype.link.PadWish
import dev.syncr.prototype.link.android.BleInkCarriers
import dev.syncr.prototype.link.android.LinkController
import dev.syncr.prototype.link.android.LinkUi
import dev.syncr.prototype.notes.InkPreferencesStore
import dev.syncr.prototype.tablet.LinkRadio
import dev.syncr.prototype.tablet.LinkStatus
import dev.syncr.prototype.notes.MacLayout
import dev.syncr.prototype.tablet.PadNoteFeed
import dev.syncr.prototype.ui.AppPreferencesStore
import dev.syncr.prototype.tablet.StreamAction
import dev.syncr.prototype.tablet.StreamPadStatus
import dev.syncr.prototype.tablet.PadCurrentTool
import dev.syncr.prototype.tablet.PadRail
import dev.syncr.prototype.tablet.PadRailActions
import dev.syncr.prototype.tablet.TabletMacLinkSettings
import dev.syncr.prototype.tablet.TabletPadView
import dev.syncr.prototype.tablet.TabletSettings
import dev.syncr.prototype.tablet.TabletOrientation
import dev.syncr.prototype.tablet.TrackpadView
import dev.syncr.prototype.tablet.TabletSetupActions
import dev.syncr.prototype.tablet.TabletSetupPanel
import dev.syncr.prototype.tablet.TabletUiState
import dev.syncr.prototype.tablet.streamPadState
import dev.syncr.prototype.tablet.trackpadState
import dev.syncr.prototype.ui.NearbyRefusedDialog
import dev.syncr.prototype.ui.SharedTools
import dev.syncr.prototype.ui.nearbyRationale
import dev.syncr.prototype.ui.linkPath
import dev.syncr.prototype.ui.theme.Syncr
import dev.syncr.prototype.ui.theme.SyncrTheme
import dev.syncr.prototype.ui.theme.ThemeStore
import dev.syncr.prototype.ui.theme.paperIsDark
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.launch

/**
 * Tablet mode (design §8.2, §8.7): the pad writes into the note open in the Syncr Mac app over the Wi-Fi link
 * (wifi-link-v0 §3.5); the stroke is saved there, never on the phone.
 * The class keeps its old name so existing entry points and the manifest entry keep working.
 */
class PointerActivity : ComponentActivity() {
    private lateinit var settings: TabletSettings
    private lateinit var pad: TabletPadView
    private lateinit var trackpad: TrackpadView
    private var ui by mutableStateOf(TabletUiState())
    private var panelOpen by mutableStateOf(false)
    private val toolsOn get() = linkUi.connected && !ui.trackpad
    private var toolBarOpen = false
    private lateinit var link: LinkController
    private var linkUi by mutableStateOf(LinkUi())
    private var macLinkOpen by mutableStateOf(false)
    private var padAspect = 0.0
    /** Local: the frame width of last time is asked for once per connection, when the Mac first says where the frame is. */
    private var frameRestored = false
    private val streamState get() = if (settings.trackpad && linkUi.connected) trackpadState(linkUi.pointer) else streamPadState(linkUi.enabled, linkUi.pairedMac != null,
        linkUi.status.phase, linkUi.status.macName ?: linkUi.pairedMac, linkUi.target, linkUi.radio.takeIf { BleInkCarriers.supported }, linkUi.blocked)

    /** What to connect by once "Nearby devices" is allowed; null for the pad's own first ask, which says nothing when refused. */
    private var wantedRadio: LinkRadio? = null
    /** Android could still ask when the question went out (see [NearbyRefusedDialog]). */
    private var couldAsk = false
    private var nearbyRefused by mutableStateOf(false)
    private val askNearby = registerForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) { result ->
        if (result.values.all { it }) link.setRadio(wantedRadio ?: linkUi.radio) // the open connection takes it up
        else if (wantedRadio != null && !couldAsk && !nearbyRationale()) nearbyRefused = true
        wantedRadio = null
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        settings = TabletSettings(this)
        applyOrientation()
        link = LinkController.get(this)
        linkUi = link.state.value
        link.bind(this)
        window.setBackgroundDrawable(Color.BLACK.toDrawable())
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        if (Build.VERSION.SDK_INT >= 28) {
            window.attributes = window.attributes.apply {
                layoutInDisplayCutoutMode = WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
            }
        }
        WindowCompat.setDecorFitsSystemWindows(window, false)
        hideSystemBars()

        ui = ui.copy(trailMs = settings.trailMs, streamLocal = settings.streamLocal,
            trackpad = settings.trackpad, orientation = settings.orientation, tuning = settings.trackpadTuning)
        trackpad = TrackpadView(this).also {
            it.onInput = link::pointerInput
            it.trailMs = settings.trailMs
            it.tuning = ui.tuning
            it.onArea = { area -> if (settings.trackpad) ui = ui.copy(area = area) }
        }

        pad = TabletPadView(this, onMapperChanged = { m -> if (!settings.trackpad) ui = ui.copy(area = m.activeArea) })
        pad.setStream(link.streamPen)
        pad.setLocal(settings.streamLocal)
        pad.penBrush = { link.penBrush } // the pen the stroke is sent with
        pad.setTarget(linkUi.target)
        pad.onFrameRequest = { frame -> link.requestFrame(frame); settings.frameWidth = frame.w.toFloat() }
        pad.onPadShape = { aspect -> if (aspect != padAspect) { padAspect = aspect; pushPadWish() } }
        // Two fingers tapped undo on the Mac, three redo, as in a note (the connection must carry the tool bar's messages).
        pad.onHistory = { redo -> if (toolsOn && (redo || AppPreferencesStore.state(this).value.twoFingerUndo)) link.sendHistory(redo) }
        refreshCaption()
        // Bluetooth ink is on by default but needs "Nearby devices": the first time the pad opens is when it is wanted.
        if (linkUi.radio != LinkRadio.WIFI && !settings.askedNearby && BleInkCarriers.supported && !BleInkCarriers.granted(this)) {
            settings.askedNearby = true
            askNearby.launch(BleInkCarriers.permissions)
        }
        // The note under the pen is the phone's own copy of the Mac's note, drawn natively (native pad v1 N.2).
        lifecycleScope.launch {
            repeatOnLifecycle(Lifecycle.State.STARTED) {
                PadNoteFeed(link.notes).follow(link.state.map { it.target.noteId }).collect { pad.setCopy(it, noteNight()) }
            }
        }
        // The Mac's paper or the person's choice of it changed: the note on the pad is drawn again.
        lifecycleScope.launch {
            repeatOnLifecycle(Lifecycle.State.STARTED) {
                combine(ThemeStore.state(this@PointerActivity), link.state) { _, _ -> noteNight() }.distinctUntilChanged().collect(pad::setNight)
            }
        }
        // Where the Mac put its text lines and cards: the pad sets the note's text by it (native pad v1 N.3). The pad only; the notes screen never hears.
        lifecycleScope.launch {
            repeatOnLifecycle(Lifecycle.State.STARTED) { link.macLayout.collect { pad.setMacLayout(it?.let(::MacLayout)) } }
        }
        // What the Mac has selected is boxed on the pad, and leaves it when the Mac lets go.
        lifecycleScope.launch {
            repeatOnLifecycle(Lifecycle.State.STARTED) { link.macSelection.collect { pad.setSelection(it?.note, it?.ids.orEmpty().toSet()) } }
        }
        // A stroke the Mac refuses leaves the pad (the last few are replayed, so one refused while the pad was stopped goes too).
        lifecycleScope.launch {
            repeatOnLifecycle(Lifecycle.State.STARTED) { link.refusedStrokes.collect { pad.strokeRefused(it) } }
        }
        lifecycleScope.launch {
            repeatOnLifecycle(Lifecycle.State.STARTED) {
                link.state.collect { next ->
                    if (next.connected && !linkUi.connected) { pad.linkReset(); frameRestored = false }
                    pad.setLink(next.connected, next.overBluetooth, next.gone)
                    linkUi = next
                    syncTools()
                    pad.setTarget(next.target)
                    restoreFrameWidth(next.target.frame)
                    refreshCaption()
                    syncPadInput()
                }
            }
        }

        // The tool choice is the note editor's: the pad's pen follows it, and its bar opening keeps the pad's input off.
        SharedTools.set(SharedTools.state.value.folded())
        lifecycleScope.launch {
            repeatOnLifecycle(Lifecycle.State.STARTED) {
                combine(SharedTools.state, InkPreferencesStore.state(this@PointerActivity)) { tools, prefs -> tools to prefs }.collect { (tools, prefs) ->
                    pad.boxLasso = prefs.lassoBox
                    pad.setPenTool(when {
                        tools.typing -> TabletPadView.PenTool.TYPE
                        tools.lasso -> TabletPadView.PenTool.SELECT
                        tools.eraser -> TabletPadView.PenTool.ERASE
                        else -> TabletPadView.PenTool.INK
                    })
                    toolBarOpen = tools.barOpen || tools.optionsOpen
                    syncPadInput()
                }
            }
        }

        setContent {
            val choices by remember { ThemeStore.state(this) }.collectAsState()
            // Tablet mode's chrome is the chosen dark theme over its black ground; the note on it is paper, by the paper rule.
            SyncrTheme(choices.theme(dark = true), paperDark = true) {
                val line = Syncr.colors.lineStrong.toArgb()
                val accent = Syncr.colors.accent.toArgb()
                SideEffect { trackpad.outlineColour = line; pad.accent = accent }
                Box(Modifier.fillMaxSize()) {
                    // The pad (or trackpad) takes the whole screen; the buttons float over its right edge, clear of the camera cutout.
                    androidx.compose.runtime.key(ui.trackpad) {
                        AndroidView(factory = { if (ui.trackpad) trackpad else pad }, modifier = Modifier.fillMaxSize())
                    }
                    PadRail(ui, railActions, Modifier.align(Alignment.CenterEnd)
                        .windowInsetsPadding(WindowInsets.displayCutout.only(WindowInsetsSides.End)).padding(end = 8.dp))
                    PadCurrentTool(dimmed = ui.trackpad, Modifier.align(Alignment.TopEnd)
                        .windowInsetsPadding(WindowInsets.displayCutout.only(WindowInsetsSides.End + WindowInsetsSides.Top)).padding(top = 14.dp, end = 14.dp))
                    if (!panelOpen && !macLinkOpen) {
                        StreamPadStatus(streamState, Modifier.align(Alignment.TopCenter)
                            .windowInsetsPadding(WindowInsets.displayCutout.only(WindowInsetsSides.Horizontal + WindowInsetsSides.Top))
                            .padding(top = 8.dp), ::streamAction)
                    }
                    if (nearbyRefused) NearbyRefusedDialog { nearbyRefused = false; hideSystemBars() }
                    if (panelOpen) TabletSetupPanel(ui, setupActions)
                    if (macLinkOpen) TabletMacLinkSettings { macLinkOpen = false; syncPadInput(); hideSystemBars() }
                }
            }
        }
    }

    private val setupActions = TabletSetupActions(
        close = { closePanel() },
        setTrail = { ms ->
            settings.trailMs = ms
            ui = ui.copy(trailMs = settings.trailMs)
                trackpad.trailMs = settings.trailMs
        },
        setTrackpad = { on -> setTrackpad(on); syncTools() },
        setOrientation = { orientation ->
            pad.releaseAll(); trackpad.releaseAll()
            settings.orientation = orientation
            ui = ui.copy(orientation = orientation)
            applyOrientation()
        },
        setTuning = { tuning ->
            settings.trackpadTuning = tuning
            ui = ui.copy(tuning = settings.trackpadTuning)
            trackpad.tuning = ui.tuning
        },
        setLocal = { local -> setLocal(local) },
        leave = { finish() },
        enableMacLink = { link.setEnabled(true) },
        macLinkSettings = { panelOpen = false; macLinkOpen = true; syncPadInput() },
    )

    private fun applyOrientation() {
        requestedOrientation = when (settings.orientation) {
            TabletOrientation.LANDSCAPE -> ActivityInfo.SCREEN_ORIENTATION_SENSOR_LANDSCAPE
            TabletOrientation.PORTRAIT -> ActivityInfo.SCREEN_ORIENTATION_SENSOR_PORTRAIT
            TabletOrientation.AUTO -> ActivityInfo.SCREEN_ORIENTATION_FULL_SENSOR
        }
    }

    private fun setTrackpad(on: Boolean) {
        if (on == settings.trackpad) return
        pad.releaseAll(); trackpad.releaseAll()
        link.pointerOpened(false); link.padOpened(false)
        settings.trackpad = on
        ui = ui.copy(trackpad = on, area = if (on && trackpad.width > 0)
            dev.syncr.prototype.tablet.PadRect(0.0, 0.0, trackpad.width.toDouble(), trackpad.height.toDouble()) else pad.activeArea)
        syncPadInput(); pushPadWish(); refreshCaption()
        if (lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED)) {
            link.pointerOpened(on); link.padOpened(!on)
        }
    }

    private fun setLocal(local: Boolean) {
        if (local == settings.streamLocal) return
        settings.streamLocal = local
        ui = ui.copy(streamLocal = local)
        frameRestored = false
        pad.setLocal(local)
        pushPadWish()
    }

    /** Whether the pad shows the note's page dark: the paper rule, as the notes screen reads it. */
    private fun noteNight(): Boolean {
        val system = (resources.configuration.uiMode and android.content.res.Configuration.UI_MODE_NIGHT_MASK) == android.content.res.Configuration.UI_MODE_NIGHT_YES
        val mac = link.state.value
        return paperIsDark(ThemeStore.state(this).value.paper, mac.pairedMac != null, mac.macPaperDark,
            AppPreferencesStore.appearance(this).isDark(system))
    }

    /** What the pad asks of the Mac: its shape (the pad draws the note itself). Nothing before the shape is known. */
    private fun pushPadWish() {
        link.setPadWish(if (!settings.trackpad && padAspect > 0) PadWish(settings.streamLocal, aspect = padAspect) else null)
    }

    /** The Mac starts a new frame at half its view; ask once for the width used last time, around the same centre. */
    private fun restoreFrameWidth(frame: CanvasRect?) {
        if (settings.trackpad || frame == null || frameRestored || !settings.streamLocal) return
        frameRestored = true
        val w = settings.frameWidth.toDouble()
        if (w < 1 || kotlin.math.abs(w - frame.w) < 1) return
        val h = w * frame.h / frame.w
        link.requestFrame(CanvasRect(frame.x + (frame.w - w) / 2, frame.y + (frame.h - h) / 2, w, h))
    }

    private fun streamAction(action: StreamAction) {
        when (action) {
            StreamAction.ENABLE -> link.setEnabled(true)
            StreamAction.PAIR -> { macLinkOpen = true; syncPadInput() }
            StreamAction.BLUETOOTH, StreamAction.ALLOW_BLUETOOTH -> if (BleInkCarriers.granted(this)) link.setRadio(LinkRadio.BLUETOOTH)
                else { wantedRadio = LinkRadio.BLUETOOTH; couldAsk = nearbyRationale(); askNearby.launch(BleInkCarriers.permissions) }
            // Offered only once "Nearby devices" is allowed, which the request needs.
            StreamAction.BLUETOOTH_ON -> runCatching { startActivity(Intent(BluetoothAdapter.ACTION_REQUEST_ENABLE)) }
            StreamAction.RETRY_POINTER -> link.pointerAgain()
        }
    }

    /** The rail's buttons are finger input on Compose, never pad input; opening the sheet also drops a stroke in progress. */
    private val railActions = PadRailActions(
        toggleTrackpad = { setTrackpad(!settings.trackpad); syncTools() },
        more = { openPanel() },
    )

    /** The pad's paths exist while connected (the Mac's tool bar chooses them); without them the pad is pen-only. */
    private fun syncTools() {
        pad.paths = if (toolsOn) paths else null
        if (!toolsOn && (SharedTools.state.value.barOpen || SharedTools.state.value.optionsOpen)) SharedTools.update { it.folded() }
    }

    private val paths by lazy { PadPaths(link::sendPath, SystemClock::uptimeMillis, ViewConfiguration.get(this).scaledTouchSlop.toFloat()) }

    private fun syncPadInput() {
        val available = !panelOpen && !macLinkOpen && !(toolsOn && toolBarOpen) && hasWindowFocus()
        pad.inputEnabled = available && !settings.trackpad // Disabling drops a stroke in progress first.
        trackpad.enabledForInput = available && settings.trackpad && linkUi.connected && linkUi.pointer.ready
        trackpad.aspect = linkUi.pointer.aspect.takeIf { linkUi.pointer.ready }
    }

    private fun openPanel() {
        panelOpen = true
        syncPadInput()
    }

    private fun closePanel() {
        panelOpen = false
        syncPadInput()
        hideSystemBars()
    }

    /** The Mac link's state and whether the Mac has a note this pad can write into. */
    private fun refreshCaption() {
        val mac = linkUi.status.macName.takeIf { linkUi.connected }
        val problem = streamState.problem
        val path = linkPath(linkUi)
        ui = ui.copy(host = mac, path = path, problem = problem, streamEnabled = linkUi.enabled)
        pad.setCaption(ui.caption, ui.link, LinkStatus.caption(mac, problem, path))
    }

    override fun onResume() {
        super.onResume()
        syncTools()
        hideSystemBars()
        refreshCaption()
        ui = ui.copy(tuning = settings.trackpadTuning)
        trackpad.tuning = ui.tuning
        pad.setNight(noteNight())
        pushPadWish()
        link.padOpened(!settings.trackpad) // Only Pen mode may create a note.
        link.pointerOpened(settings.trackpad)
        syncPadInput()
    }

    override fun onPause() {
        pad.releaseAll() // Never leave a stream stroke or remote drag open.
        trackpad.releaseAll()
        link.pointerOpened(false)
        link.padOpened(false)
        super.onPause()
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) { if (!panelOpen) hideSystemBars() }
        else { pad.releaseAll(); trackpad.releaseAll() }
        syncPadInput()
    }

    private fun hideSystemBars() {
        WindowInsetsControllerCompat(window, window.decorView).apply {
            systemBarsBehavior = WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
            hide(WindowInsetsCompat.Type.systemBars())
        }
    }

    override fun onDestroy() {
        SharedTools.update { it.folded() }
        if (::pad.isInitialized) pad.releaseAll()
        if (::trackpad.isInitialized) trackpad.releaseAll()
        super.onDestroy()
    }
}
