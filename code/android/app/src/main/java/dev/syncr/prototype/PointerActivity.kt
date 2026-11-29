package dev.syncr.prototype

import android.content.pm.ActivityInfo
import android.graphics.Color
import android.os.Build
import android.os.Bundle
import android.os.SystemClock
import android.view.KeyEvent
import android.view.MotionEvent
import android.view.ViewConfiguration
import android.view.WindowManager
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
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
import dev.syncr.prototype.link.android.LinkController
import dev.syncr.prototype.link.android.LinkUi
import dev.syncr.prototype.notes.brushWidth
import dev.syncr.prototype.notes.InkPreferencesStore
import dev.syncr.prototype.notes.PenButtons
import dev.syncr.prototype.notes.inkColour
import dev.syncr.prototype.tablet.LinkStatus
import dev.syncr.prototype.tablet.PadNoteFeed
import dev.syncr.prototype.ui.Appearance
import dev.syncr.prototype.tablet.StreamAction
import dev.syncr.prototype.tablet.StreamPadStatus
import dev.syncr.prototype.tablet.PadToolActions
import dev.syncr.prototype.tablet.PadToolBubble
import dev.syncr.prototype.tablet.TabletBubble
import dev.syncr.prototype.tablet.TabletBubbleActions
import dev.syncr.prototype.tablet.TabletMacLinkSettings
import dev.syncr.prototype.tablet.TabletPadView
import dev.syncr.prototype.tablet.TabletSettings
import dev.syncr.prototype.tablet.TabletOrientation
import dev.syncr.prototype.tablet.TrackpadView
import dev.syncr.prototype.tablet.TabletSetupActions
import dev.syncr.prototype.tablet.TabletSetupPanel
import dev.syncr.prototype.tablet.TabletUiState
import dev.syncr.prototype.tablet.streamPadState
import dev.syncr.prototype.ui.SharedTools
import dev.syncr.prototype.ui.doublePressed
import dev.syncr.prototype.ui.linkSummary
import dev.syncr.prototype.ui.theme.SyncrTheme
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
    private var bubbleOpen by mutableStateOf(false)
    /** The editor's tool bar is on the pad (the connection carries `tools`); its More card is open. */
    private var moreOpen by mutableStateOf(false)
    private val toolsOn get() = linkUi.tools && !ui.trackpad
    private var toolBarOpen = false
    private lateinit var link: LinkController
    private var linkUi by mutableStateOf(LinkUi())
    private var macLinkOpen by mutableStateOf(false)
    private var padAspect = 0.0
    /** Local: the frame width of last time is asked for once per connection, when the Mac first says where the frame is. */
    private var frameRestored = false
    private val streamState get() = if (settings.trackpad && linkUi.connected) {
        dev.syncr.prototype.tablet.StreamPadState(linkUi.pointer.message,
            if (linkUi.pointer.ready) null else linkUi.pointer.message,
            if (!linkUi.pointer.ready && linkUi.pointer.version == 1) StreamAction.RETRY_POINTER else null)
    } else streamPadState(linkUi.enabled, linkUi.pairedMac != null,
        linkUi.status.phase, linkUi.status.macName ?: linkUi.pairedMac, linkUi.target)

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
        pad.setTrailMs(settings.trailMs)
        pad.setStream(link.streamPen)
        pad.setLocal(settings.streamLocal)
        pad.onScroll = { dx, dy, zoom -> link.requestScroll(dx, dy, zoom) }
        pad.setPictureLarge(settings.pictureLarge)
        pad.setInk(inkColour(link.penBrush, dark = true), brushWidth(link.penBrush), inkColour(link.penBrush, dark = false))
        pad.setTarget(linkUi.target)
        pad.onPictureLarge = { settings.pictureLarge = it }
        pad.onFrameRequest = { frame -> link.requestFrame(frame); settings.frameWidth = frame.w.toFloat() }
        pad.onPadShape = { aspect -> if (aspect != padAspect) { padAspect = aspect; pushPadWish() } }
        refreshCaption()
        lifecycleScope.launch {
            repeatOnLifecycle(Lifecycle.State.STARTED) { link.pictures.collect { pad.setPicture(it) } }
        }
        // The note under the pen is the phone's own copy of the Mac's note, drawn natively (native pad v1 N.2).
        lifecycleScope.launch {
            repeatOnLifecycle(Lifecycle.State.STARTED) {
                PadNoteFeed(link.notes).follow(link.state.map { it.target.noteId }).collect { pad.setCopy(it, noteNight()) }
            }
        }
        lifecycleScope.launch {
            repeatOnLifecycle(Lifecycle.State.STARTED) {
                link.state.collect { next ->
                    if (next.connected && !linkUi.connected) { pad.linkReset(); frameRestored = false }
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
                    pad.setPenTool(when {
                        tools.typing -> TabletPadView.PenTool.TYPE
                        tools.lasso -> TabletPadView.PenTool.SELECT
                        tools.eraser -> TabletPadView.PenTool.ERASE
                        else -> TabletPadView.PenTool.INK
                    })
                    val brush = prefs.drawn(tools.brush)
                    pad.setInk(inkColour(brush, dark = true), brushWidth(brush), inkColour(brush, dark = false))
                    toolBarOpen = tools.barOpen || tools.optionsOpen
                    syncPadInput()
                }
            }
        }

        setContent {
            SyncrTheme(dark = true) {
                Box(Modifier.fillMaxSize()) {
                    androidx.compose.runtime.key(ui.trackpad) {
                        AndroidView(factory = { if (ui.trackpad) trackpad else pad }, modifier = Modifier.fillMaxSize())
                    }
                    if (toolsOn) PadToolBubble(ui, moreOpen, padToolActions) else TabletBubble(ui, bubbleOpen, bubbleActions)
                    if (!panelOpen && !bubbleOpen && !macLinkOpen && !moreOpen) {
                        StreamPadStatus(streamState, Modifier.align(Alignment.TopCenter).padding(top = 8.dp), ::streamAction)
                    }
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
            pad.setTrailMs(settings.trailMs)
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

    /** Read on the pad: the Mac's view is scrolled and zoomed from here, nothing is written. Not remembered: the pad opens in Edit. */
    private fun setRead(on: Boolean) {
        if (on == ui.streamRead) return
        ui = ui.copy(streamRead = on)
        pad.setRead(on)
        pad.setLocal(settings.streamLocal && !on)
        frameRestored = false
        pushPadWish()
    }

    private fun setLocal(local: Boolean) {
        if (local == settings.streamLocal) return
        settings.streamLocal = local
        ui = ui.copy(streamLocal = local)
        frameRestored = false
        pad.setLocal(local && !ui.streamRead)
        pushPadWish()
    }

    /** The theme the pad shows the note in: the phone's own appearance setting, as the notes screen reads it. */
    private fun noteNight(): Boolean {
        val stored = getSharedPreferences("syncr-settings", MODE_PRIVATE).getString("appearance", null)
        val system = (resources.configuration.uiMode and android.content.res.Configuration.UI_MODE_NIGHT_MASK) == android.content.res.Configuration.UI_MODE_NIGHT_YES
        return Appearance.fromStored(stored).isDark(system)
    }

    /** What the pad asks of the Mac: its shape, and no pictures (the pad draws the note itself). Nothing before the shape is known. */
    private fun pushPadWish() {
        link.setPadWish(if (!settings.trackpad && padAspect > 0) PadWish(settings.streamLocal && !ui.streamRead, pics = false, aspect = padAspect, read = ui.streamRead) else null)
    }

    /** The Mac starts a new frame at half its view; ask once for the width used last time, around the same centre. */
    private fun restoreFrameWidth(frame: CanvasRect?) {
        if (settings.trackpad || frame == null || frameRestored || !settings.streamLocal || ui.streamRead) return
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
            StreamAction.RETRY_POINTER -> { link.pointerOpened(false); link.pointerOpened(true) }
        }
    }

    /** Bubble taps are finger input on Compose, never pad input; opening it also drops a stroke in progress. */
    private val bubbleActions = TabletBubbleActions(
        open = { bubbleOpen = true; syncPadInput() },
        close = { bubbleOpen = false; syncPadInput() },
        toggleLocal = { setLocal(!settings.streamLocal) },
        toggleRead = { setRead(!ui.streamRead) },
        toggleTrackpad = { setTrackpad(!settings.trackpad); bubbleOpen = false; syncPadInput() },
        settings = { bubbleOpen = false; openPanel() },
        leave = { finish() },
    )

    private val padToolActions by lazy {
        PadToolActions(
            undo = { link.sendHistory(false) }, redo = { link.sendHistory(true) },
            more = { moreOpen = true; syncPadInput() }, closeMore = { moreOpen = false; syncPadInput() },
            bubble = TabletBubbleActions(
                open = {}, close = {},
                toggleLocal = { setLocal(!settings.streamLocal) },
                toggleRead = { setRead(!ui.streamRead) },
                toggleTrackpad = { setTrackpad(!settings.trackpad); moreOpen = false; syncPadInput() },
                settings = { moreOpen = false; openPanel() },
                leave = { finish() },
            ),
        )
    }

    /** The pad's paths exist while the connection carries `tools`; without them the pad is pen-only, as it was. */
    private fun syncTools() {
        pad.paths = if (toolsOn) paths else null
        if (!toolsOn) { moreOpen = false; if (SharedTools.state.value.barOpen || SharedTools.state.value.optionsOpen) SharedTools.update { it.folded() } }
    }

    private val paths by lazy { PadPaths(link::sendPath, SystemClock::uptimeMillis, ViewConfiguration.get(this).scaledTouchSlop.toFloat()) }

    /** Pen taps and a double press of the S Pen's button: Typing on and off on the pad, as in a note (flow-v1 I.2). */
    override fun dispatchTouchEvent(ev: MotionEvent): Boolean { PenButtons.motion(ev); return super.dispatchTouchEvent(ev) }
    override fun dispatchGenericMotionEvent(ev: MotionEvent): Boolean { PenButtons.motion(ev); return super.dispatchGenericMotionEvent(ev) }
    override fun dispatchKeyEvent(event: KeyEvent): Boolean { PenButtons.key(event); return super.dispatchKeyEvent(event) }

    private fun syncPadInput() {
        val available = !bubbleOpen && !panelOpen && !macLinkOpen && !moreOpen && !(toolsOn && toolBarOpen) && hasWindowFocus()
        pad.inputEnabled = available && !settings.trackpad // Disabling drops a stroke in progress first.
        trackpad.enabledForInput = available && settings.trackpad && linkUi.connected && linkUi.pointer.ready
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
        ui = ui.copy(host = mac, problem = problem, streamEnabled = linkUi.enabled, streamSummary = streamState.message)
        pad.setCaption(ui.caption, ui.link, LinkStatus.caption(mac, problem))
    }

    override fun onResume() {
        super.onResume()
        PenButtons.onDouble = { if (toolsOn) SharedTools.update { it.doublePressed() } }
        syncTools()
        hideSystemBars()
        refreshCaption()
        ui = ui.copy(tuning = settings.trackpadTuning)
        trackpad.tuning = ui.tuning
        pad.setInk(inkColour(link.penBrush, dark = true), brushWidth(link.penBrush), inkColour(link.penBrush, dark = false))
        pad.setNight(noteNight())
        pushPadWish()
        link.padOpened(!settings.trackpad) // Only Pen mode may create a note.
        link.pointerOpened(settings.trackpad)
        syncPadInput()
    }

    override fun onPause() {
        if (PenButtons.onDouble != null) PenButtons.onDouble = null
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
