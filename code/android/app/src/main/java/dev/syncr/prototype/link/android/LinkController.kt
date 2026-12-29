package dev.syncr.prototype.link.android

import android.app.Application
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothManager
import android.content.BroadcastReceiver
import android.content.Intent
import android.content.IntentFilter
import androidx.core.content.ContextCompat
import android.annotation.SuppressLint
import android.os.PowerManager
import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.net.nsd.NsdManager
import android.net.wifi.WifiManager
import android.os.Build
import android.provider.Settings
import android.util.Log
import androidx.core.content.edit
import androidx.lifecycle.DefaultLifecycleObserver
import androidx.lifecycle.LifecycleOwner
import dev.syncr.core.Brush
import dev.syncr.core.BrushFamily
import dev.syncr.core.BrushSize
import dev.syncr.core.CoreException
import dev.syncr.core.InkColour
import dev.syncr.core.LinkMessage
import dev.syncr.core.PadPath
import dev.syncr.core.PadToolMessage
import dev.syncr.core.StrokeOutbox
import dev.syncr.core.newId
import dev.syncr.prototype.link.CanvasMirror
import dev.syncr.prototype.tablet.LinkRadio
import dev.syncr.prototype.tablet.RadioBlock
import dev.syncr.prototype.tablet.radioBlock
import dev.syncr.prototype.tablet.PadTools
import dev.syncr.prototype.tablet.TabletSettings
import dev.syncr.prototype.ui.SharedTools
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.debounce
import dev.syncr.prototype.link.BluetoothInk
import dev.syncr.prototype.link.CanvasRect
import dev.syncr.prototype.link.PadWish
import dev.syncr.prototype.link.LinkWishes
import dev.syncr.prototype.link.ClientConfig
import dev.syncr.prototype.link.DeltaExport
import dev.syncr.prototype.link.LinkEvent
import dev.syncr.prototype.link.Clock
import dev.syncr.prototype.link.CorePreviewOut
import dev.syncr.prototype.link.Endpoint
import dev.syncr.prototype.link.IdPool
import dev.syncr.prototype.link.InkMirror
import dev.syncr.prototype.link.LinkClient
import dev.syncr.prototype.link.LinkPolicy
import dev.syncr.prototype.link.CopyOutcome
import dev.syncr.prototype.link.NoteDigest
import dev.syncr.prototype.link.NoteMeta
import dev.syncr.prototype.link.NoteSource
import dev.syncr.prototype.link.PenFeed
import dev.syncr.prototype.link.StrokeDelivery
import dev.syncr.prototype.link.PenDiagnostics
import dev.syncr.prototype.link.radioLine
import dev.syncr.prototype.link.Phase
import dev.syncr.prototype.link.SessionStatus
import dev.syncr.prototype.link.StreamPen
import dev.syncr.prototype.link.StreamTarget
import dev.syncr.prototype.link.PointerInput
import dev.syncr.prototype.link.PointerStatus
import dev.syncr.prototype.notes.InkCodec
import dev.syncr.prototype.notes.InkPreferencesStore
import dev.syncr.prototype.notes.NotesRepository
import dev.syncr.prototype.notes.NotesState
import java.io.File
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking

/** What Settings and the connection indicator show. */
data class LinkUi(
    val enabled: Boolean = false,
    val status: SessionStatus = SessionStatus(),
    val found: List<FoundMac> = emptyList(),
    /** The paired Mac's name, or null when this phone is not paired. */
    val pairedMac: String? = null,
    /** Whether the paired Mac's page was dark when it last said; kept across restarts and drops. */
    val macPaperDark: Boolean? = null,
    val target: StreamTarget = StreamTarget(),
    val pointer: PointerStatus = PointerStatus(),
    /** The pairing screen's subject while one is open (a scanned code, or a Mac picked from the list); null otherwise. */
    val pairing: PairingTarget? = null,
    /** Bluetooth ink v1: the third carrier's state for this connection; null when the Mac has not offered it. */
    val bluetooth: BluetoothInk? = null,
    /** What the person chose to connect by, and whether the last connection was the Bluetooth-only one (no note sync on it). */
    val radio: LinkRadio = LinkRadio.BOTH,
    val overBluetooth: Boolean = false,
    /** Bluetooth only: strokes of the shown note that are not where this phone last saw them ([LinkEvent.Gone]); null on Wi-Fi, where the copy says. */
    val gone: Set<String>? = null,
    /** Why the chosen way cannot work on this phone now; null when it can. */
    val blocked: RadioBlock? = null,
) {
    val connected get() = status.phase == Phase.CONNECTED
}

/**
 * What the pairing screen is about: the Mac's [name] and where it listens, or a [problem] (a code that expired, a link that is
 * not a pairing code) with nothing to connect to.
 */
data class PairingTarget(val name: String, val endpoint: Endpoint? = null, val problem: String? = null,
    /** Named by a link and not yet allowed: nothing has been sent to [endpoint]. */
    val ask: Boolean = false)

/**
 * The app's one link to the Mac, kept while the app is in the foreground and the link is enabled. It is off by default, and
 * nothing touches the network until it is turned on in Settings.
 */
class LinkController private constructor(private val app: Application) {
    private val prefs = app.getSharedPreferences("syncr-link", Context.MODE_PRIVATE)
    private val store = PrefsPairingStore(prefs)
    private val tablet = TabletSettings(app)
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val ui = MutableStateFlow(LinkUi(enabled = prefs.getBoolean(ENABLED, LinkPolicy.ENABLED_BY_DEFAULT), pairedMac = store.pairing()?.macName, macPaperDark = store.paper(), radio = tablet.radio))
    val state: StateFlow<LinkUi> = ui.asStateFlow()

    private val layoutFlow = MutableStateFlow<LinkMessage.Layout?>(null)
    /**
     * The newest `layout` of this connection; null before one, after a drop, or once the Mac shows another note. One carrying
     * the note's words (Bluetooth only) survives a drop until a Wi-Fi connection syncs. Its own flow: it changes often.
     */
    val macLayout: StateFlow<LinkMessage.Layout?> = layoutFlow.asStateFlow()

    private val selectionFlow = MutableStateFlow<LinkEvent.Selection?>(null)
    /** What the Mac has selected, the newest of this connection; null before one comes and after the link drops. */
    val macSelection: StateFlow<LinkEvent.Selection?> = selectionFlow.asStateFlow()

    /** The pen thread's ring and stroke IDs. Created once; the pen only ever touches these. */
    val feed = PenFeed()
    private val ids = IdPool(::newId)
    private val out by lazy { CorePreviewOut() }

    /**
     * Finished pad strokes the Mac has not confirmed yet, kept on disk in the app's own folder (never a cache folder: the system may empty
     * those). They outlive the client, which is remade whenever the app returns to the front, and the app itself.
     */
    private val outboxIo = java.util.concurrent.Executors.newSingleThreadExecutor { r -> Thread(r, "syncr-outbox").apply { isDaemon = true; priority = Thread.MIN_PRIORITY } }
    /** What note sync remembers across the clients that come and go with the foreground: copies that gained nothing. */
    private val syncMemory = dev.syncr.core.SyncMemory()
    /** Refused stroke IDs from the link thread: a non-blocking emit, only when the Mac refuses one. */
    private val refused = MutableSharedFlow<String>(replay = 32, onBufferOverflow = kotlinx.coroutines.channels.BufferOverflow.DROP_OLDEST)
    private val delivery = StrokeDelivery(::openOutbox, outboxIo::execute) { Log.i(TAG, it) }.also { d ->
        // Read the folder now, off the link thread, so the first welcome does not wait for the disk.
        outboxIo.execute { try { d.box } catch (e: Exception) { Log.w(TAG, "outbox not opened: ${e.javaClass.simpleName}") } }
        d.onRefused = { id -> refused.tryEmit(id) }
    }

    /** IDs of pad strokes the Mac refused, as they come; a new collector gets the last 32 again. The pad takes them off the glass. */
    val refusedStrokes: SharedFlow<String> = refused.asSharedFlow()

    private fun openOutbox(): StrokeOutbox {
        val box = try {
            StrokeOutbox.open(File(app.filesDir, "link/outbox").path)
        } catch (e: CoreException) {
            // The app's folder is unusable: keep strokes in memory-backed scratch space so ink is still sent while the app lives (logged; not durable).
            Log.w(TAG, "outbox folder unusable (${e.javaClass.simpleName}); strokes are kept for this run only")
            StrokeOutbox.open(java.nio.file.Files.createTempDirectory(app.cacheDir.toPath(), "outbox-").toString())
        }
        val report = box.openReport()
        Log.i(TAG, "outbox opened strokes=${report.loaded}")
        for (line in report.damaged) Log.w(TAG, "outbox damaged file: $line")
        return box
    }
    private var networkCallback: ConnectivityManager.NetworkCallback? = null

    /** For the note canvas. */
    val mirror: InkMirror = CanvasMirror(feed, ids)

    /** For the Tablet pad in Stream. */
    private val penDiagnostics = PenDiagnostics()
    val streamPen = StreamPen(feed, ids, { target }, { penBrush }, penDiagnostics::offer) {
        when {
            !ui.value.enabled -> "Mac link is off"
            ui.value.status.phase == Phase.NEEDS_CODE -> "Mac needs pairing code"
            ui.value.pairedMac == null -> "Mac is not paired"
            else -> "Mac is disconnected"
        }
    }

    /** What the app wants from the link (the pad, its mode and frame, the tool, the trackpad, the open note), for every client made. */
    private val wishes = LinkWishes()
    private val main = android.os.Handler(android.os.Looper.getMainLooper())

    init {
        // The editor's and the pad's tool state, settled for a moment so a change made in two steps goes out whole.
        @OptIn(kotlinx.coroutines.FlowPreview::class)
        scope.launch {
            combine(InkPreferencesStore.state(app), SharedTools.state) { prefs, tools -> PadTools.toWire(prefs, tools) }
                .debounce(TOOL_SETTLE_MS).distinctUntilChanged().collect { wire -> wishes.tool(wire) }
        }
        // The pen the pad writes with follows the tool bar wherever it was chosen (the pad's bar, the Mac's, a note's).
        scope.launch { SharedTools.state.map { it.brush }.distinctUntilChanged().collect { usePen(it) } }
        scope.launch {
            while (isActive) {
                penDiagnostics.drain { Log.i(TAG, it) }
                delay(100)
            }
        }
    }

    @Volatile private var target = StreamTarget()

    /** The tool-bar pen the phone last used in a note (family, size, ink); Stream strokes are written with it. */
    @Volatile private var chosenBrush: Brush = readBrush()

    /** [chosenBrush] as a stroke is stored: with the pen look and feel in the current ink preferences. */
    val penBrush: Brush get() = InkPreferencesStore.state(app).value.drawn(chosenBrush)

    /** Set under the monitor ([reconcile]); read by the UI, discovery, network and link threads. */
    @Volatile private var client: LinkClient? = null
    private var foreground = 0
    @Volatile private var wifiLock: WifiManager.WifiLock? = null
    /** Created only when the link first runs: with the link off, nothing here ever touches NsdManager. */
    private var finder: NsdFinder? = null

    @Volatile private var latest: Projection = Projection(emptyList(), null)

    private data class Projection(val notes: List<NoteMeta>, val open: String?)

    /** Counts this activity while it is started. Call from onCreate. */
    fun bind(owner: LifecycleOwner) {
        notes // made on the first screen, so sync has its notes before any screen asks for them
        owner.lifecycle.addObserver(object : DefaultLifecycleObserver {
            override fun onStart(owner: LifecycleOwner) { foreground++; reconcile() }
            override fun onStop(owner: LifecycleOwner) { foreground--; reconcile() }
        })
    }

    fun setEnabled(on: Boolean) {
        prefs.edit { putBoolean(ENABLED, on) }
        ui.update { it.copy(enabled = on) }
        reconcile()
    }

    /** Connect to a Mac chosen from the list. */
    fun connect(mac: FoundMac) = beginPairing(mac.endpoint)

    /**
     * Opens the pairing screen for [endpoint] and connects to it (turning the link on when it was off: scanning a code or tapping
     * a Mac is asking for exactly that). The Mac this phone is already paired with just reconnects, with no screen.
     */
    fun beginPairing(endpoint: Endpoint) {
        if (endpoint.macId != null && endpoint.macId == store.pairing()?.macId) {
            if (!ui.value.enabled) setEnabled(true)
            pairingEndpoint = endpoint
            client?.connect(endpoint)
            return
        }
        connectOnScreen(endpoint)
    }

    /** A link named a Mac. Any app or web page can fire one, so nothing is sent, the token least of all, until Connect. */
    fun offerPairing(endpoint: Endpoint) {
        pairingEndpoint = null
        ui.update { it.copy(pairing = PairingTarget(endpoint.name ?: endpoint.host, endpoint, ask = true)) }
    }

    /** Connect was tapped on [offerPairing]'s screen. */
    fun allowPairing() { ui.value.pairing?.endpoint?.let(::connectOnScreen) }

    private fun connectOnScreen(endpoint: Endpoint) {
        pairingEndpoint = endpoint
        val name = endpoint.name ?: endpoint.host
        // The status of an earlier connection says nothing about this one.
        ui.update { it.copy(pairing = PairingTarget(name, endpoint), status = SessionStatus(Phase.CONNECTING, name, message = "Connecting to $name…")) }
        if (!ui.value.enabled) setEnabled(true)
        client?.connect(endpoint)
    }

    /** A scanned link that cannot be used: the pairing screen says why. */
    fun pairingProblem(name: String, problem: String) {
        pairingEndpoint = null
        ui.update { it.copy(pairing = PairingTarget(name, null, problem)) }
    }

    /** The pairing screen closed. A connection that is waiting for its code stays, as in Settings. */
    fun endPairing() {
        pairingEndpoint = null
        ui.update { it.copy(pairing = null) }
    }

    /** The Mac a scanned code or a tap named, until the client exists to connect to it. */
    @Volatile private var pairingEndpoint: Endpoint? = null

    /** Connect to a typed `host:port`. Returns an error to show, or null. */
    fun connectManual(text: String): String? {
        val trimmed = text.trim()
        val colon = trimmed.lastIndexOf(':')
        val host = if (colon > 0) trimmed.substring(0, colon).trim().removePrefix("[").removeSuffix("]") else ""
        val port = if (colon > 0) trimmed.substring(colon + 1).trim().toIntOrNull() else null
        if (host.isEmpty() || port == null || port !in 1..65535) return "Type the address as the Mac shows it, for example 192.168.1.20:5050."
        val c = client ?: return "Turn the Mac link on first."
        c.connect(Endpoint(host, port))
        return null
    }

    /** What to connect by was chosen, or the phone allowed Bluetooth: the open connection takes it up at once, or is made again the other way. */
    @Synchronized
    fun setRadio(radio: LinkRadio) {
        val before = ui.value.radio
        tablet.radio = radio
        ui.update { it.copy(radio = radio) }
        if ((radio == LinkRadio.BLUETOOTH) != (before == LinkRadio.BLUETOOTH)) { stopClient(); reconcile() } else client?.bluetoothChanged()
        refreshBlocked() // also how a permission just given arrives here
    }

    /** The choice, the permission or the adapter changed, or the app came to the front. */
    @Synchronized
    private fun refreshBlocked() {
        val before = ui.value.blocked
        val now = if (!BleInkCarriers.supported) null else radioBlock(ui.value.radio, BleInkCarriers.granted(app),
            app.getSystemService(BluetoothManager::class.java)?.adapter?.isEnabled == true)
        ui.update { it.copy(blocked = now) }
        if (before != null && now == null) client?.kick() // it can work again: try at once
    }

    private var radioReceiver: BroadcastReceiver? = null

    /** Bluetooth switched on or off, while the link runs. */
    @Synchronized
    private fun watchRadio(on: Boolean) {
        if (on == (radioReceiver != null)) return
        if (!on) { radioReceiver?.let(app::unregisterReceiver); radioReceiver = null; return }
        val receiver = object : BroadcastReceiver() {
            override fun onReceive(context: Context, intent: Intent) = refreshBlocked()
        }
        ContextCompat.registerReceiver(app, receiver, IntentFilter(BluetoothAdapter.ACTION_STATE_CHANGED), ContextCompat.RECEIVER_NOT_EXPORTED)
        radioReceiver = receiver
    }

    private val bleLink by lazy { if (Build.VERSION.SDK_INT >= 33) BleLink(app) { Log.i(TAG, it) } else null }

    /** Link side: the sealed Bluetooth channel to the paired Mac. The reasons it cannot be are the owner's to read. */
    private fun openBluetooth(): java.net.Socket {
        val token = store.pairing()?.token ?: throw java.io.IOException("Pair this phone with your Mac over Wi-Fi first.")
        if (!BleInkCarriers.granted(app)) throw java.io.IOException("Syncr isn't allowed to use Bluetooth. Allow Nearby devices for Syncr in the phone's settings.")
        return (bleLink ?: throw java.io.IOException("Connecting by Bluetooth needs Android 13.")).connect(token, BLUETOOTH_CONNECT_MS)
    }

    fun submitCode(code: String) = client?.submitCode(code)

    /** Deletes this phone's pairing. The Mac keeps its own record until it forgets this phone there. */
    fun forget() {
        client?.forget() ?: store.forget()
        target = StreamTarget()
        layoutFlow.value = null
        selectionFlow.value = null
        ui.update { it.copy(pairedMac = null, macPaperDark = null, status = SessionStatus(), target = target) }
    }

    /** The pad opened or closed in Stream. */
    fun padOpened(on: Boolean) = wishes.pad(on)

    /** The pad's paths under Eraser, Lasso and Typing, and its Undo and Redo. Dropped unless connected with the pad open. */
    fun sendPath(path: PadPath) { client?.sendPath(path) }
    fun sendHistory(redo: Boolean) { client?.sendHistory(redo) }

    /** The Mac changed the tool: the notes' preferences and tool choice take it, so a tool chosen there is the tool in the notes. */
    private fun adoptTool(tool: PadToolMessage) = main.post {
        val (prefs, tools) = PadTools.fromWire(tool, InkPreferencesStore.state(app).value, SharedTools.state.value)
        InkPreferencesStore.update(app) { prefs }
        SharedTools.set(tools)
    }

    fun pointerOpened(on: Boolean) = wishes.pointer(on)
    fun pointerAgain() = wishes.pointerAgain()
    fun pointerInput(input: PointerInput) { client?.pointerInput(input) }

    /** How the pad maps; null when the pad is not asking. */
    fun setPadWish(wish: PadWish?) = wishes.padWish(wish)

    /** A finger gesture on the pad moved or resized the pen frame. */
    fun requestFrame(rect: CanvasRect) { client?.requestFrame(rect) }

    /** Remember the pen the notes are using, for Stream. */
    fun usePen(brush: Brush) {
        if (brush == chosenBrush) return
        chosenBrush = brush
        prefs.edit {
            putString(BRUSH_FAMILY, brush.family.name)
            putString(BRUSH_SIZE, brush.size.name)
            putString(BRUSH_COLOUR, brush.colour.name)
            putString(BRUSH_CUSTOM, brush.customInk?.let { InkCodec.encode(it) })
        }
    }

    /**
     * The app's repository, followed by the link from first use: sync applies Mac changes whichever screen is in front, even
     * in a process restored straight into the pad.
     */
    val notes: NotesRepository by lazy { NotesRepository.get(app).also(::attachNotes) }

    /** Sync and mirror work from the notes in [repo]. */
    private fun attachNotes(repo: NotesRepository) {
        scope.launch { repo.deletes.collect { client?.deleted(it) } }
        scope.launch {
            repo.state.map(::project).distinctUntilChanged().collect { p ->
                latest = p
                client?.notesChanged(p.notes)
                wishes.viewing(p.open)
            }
        }
    }

    private fun project(state: NotesState): Projection {
        val notes = LinkedHashMap<String, NoteMeta>()
        state.notes.forEach { notes[it.id] = NoteMeta(it.id, it.localSequence.toLong(), it.title) }
        // The open note's saved sequence comes from its snapshot: the library list is only re-read on close.
        state.snapshot?.let { notes[it.noteId] = NoteMeta(it.noteId, it.localSequence.toLong(), it.title) }
        return Projection(notes.values.toList(), state.snapshot?.noteId)
    }

    // Lifecycle

    /** The stop waiting out [LinkPolicy.STOP_GRACE_MS] after the last screen stopped; cancelled when a screen starts again. */
    private var pendingStop: Job? = null

    @Synchronized
    private fun reconcile() {
        if (LinkPolicy.shouldRun(ui.value.enabled, foreground)) {
            pendingStop?.cancel()
            pendingStop = null
            val f = finder ?: NsdFinder(app.getSystemService(NsdManager::class.java)) { found ->
                ui.update { it.copy(found = found) }
                // The paired Mac showed up (it restarted, or Wi-Fi is back): connect now, not at the next retry.
                val paired = store.pairing()
                if (paired != null && !ui.value.connected && found.any { it.macId == paired.macId }) client?.kick()
            }.also { finder = it }
            f.start()
            if (client == null) startClient()
        } else if (client != null && !LinkPolicy.stopsAtOnce(ui.value.enabled)) {
            if (pendingStop == null) pendingStop = scope.launch { delay(LinkPolicy.STOP_GRACE_MS); stopAfterGrace() }
        } else {
            pendingStop?.cancel()
            pendingStop = null
            stopClient()
            finder?.stop()
        }
        updateWifiLock()
        watchNetwork(client != null)
        watchRadio(client != null)
        refreshBlocked()
    }

    /** The grace ran out: stop unless a screen started (or the link was switched on) meanwhile. */
    @Synchronized
    private fun stopAfterGrace() {
        pendingStop = null
        if (LinkPolicy.shouldRun(ui.value.enabled, foreground)) return
        stopClient()
        finder?.stop()
        updateWifiLock()
        watchNetwork(false)
        watchRadio(false)
    }

    /**
     * Wi-Fi coming back, the address or the route changing: the client connects at once instead of waiting out its retry delay, and
     * a connection that is up is asked to prove it still works. Only while the link runs; no permission beyond ACCESS_NETWORK_STATE.
     */
    @Synchronized
    private fun watchNetwork(on: Boolean) {
        val manager = app.getSystemService(ConnectivityManager::class.java) ?: return
        if (!on) {
            networkCallback?.let { runCatching { manager.unregisterNetworkCallback(it) } }
            networkCallback = null
            return
        }
        if (networkCallback != null) return
        val callback = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) { Log.i(TAG, "network available"); client?.networkChanged() }
            override fun onLinkPropertiesChanged(network: Network, linkProperties: android.net.LinkProperties) {
                Log.i(TAG, "network link properties changed"); client?.networkChanged()
            }
        }
        networkCallback = runCatching { manager.registerDefaultNetworkCallback(callback); callback }.getOrNull()
    }

    private fun startClient() {
        val dir = File(app.cacheDir, "link-out").also { it.deleteRecursively() }
        val source = object : NoteSource {
            override fun list() = latest.notes
            override fun exportCopy(id: String, dest: File): Long? {
                dest.delete()
                return runBlocking { notes.exportCopy(id, dest.absolutePath) }
            }
            override fun digests(ids: List<String>): Map<String, NoteDigest> =
                runBlocking { notes.syncDigests(ids) }.mapValues { NoteDigest(it.value.digest, it.value.operationCount.toLong()) }
            override fun heads(id: String): Map<String, String>? = runBlocking { notes.syncHeads(id) }
            override fun editing(id: String): Boolean = notes.state.value.let { it.unsaved && it.snapshot?.noteId == id }
            override fun exportDelta(id: String, base: Map<String, String>, dest: File): DeltaExport? {
                dest.delete()
                return runBlocking { notes.exportDelta(id, base, dest.absolutePath) }?.let { DeltaExport(it.exportedLocalSequence.toLong(), it.operations.toInt()) }
            }
            override fun applyDelta(id: String, file: File): CopyOutcome {
                return try {
                    val r = runBlocking { notes.applyDelta(id, file.absolutePath) }
                    CopyOutcome.Applied(r.seq, NoteDigest(r.digest, r.operationCount), r.how, r.rejected)
                } catch (e: Exception) {
                    CopyOutcome.Refused((e.message ?: e.javaClass.simpleName).take(150))
                }
            }
            override fun trash(): List<String> = runBlocking { notes.trashIds() }
            override fun deletes() = runBlocking { notes.deletesToSend() }
            override fun applyDelete(delete: dev.syncr.core.GoneNote) = runBlocking { notes.applyPeerDelete(delete) }
            override fun takeBack(id: String) = runBlocking { notes.takeBack(id) }
            override fun applyCopy(id: String, file: File): CopyOutcome {
                return try {
                    val r = runBlocking { notes.applyCopy(id, file.absolutePath) }
                    CopyOutcome.Applied(r.seq, NoteDigest(r.digest, r.operationCount), r.how, r.rejected)
                } catch (e: Exception) {
                    CopyOutcome.Refused((e.message ?: e.javaClass.simpleName).take(150))
                }
            }
        }
        val config = ClientConfig(
            device = deviceName(), store = store, source = source, clock = Clock.SYSTEM, tempDir = dir, out = out, feed = feed,
            log = { Log.i(TAG, it) }, ids = ids, latencyContext = ::radioContext, delivery = delivery,
            transport = { endpoint, timeoutMs -> if (endpoint.bluetooth) openBluetooth() else TunedTcp.connect(endpoint, timeoutMs) },
            syncMemory = syncMemory, wishes = wishes,
            bluetooth = BleInkCarriers.factory(app, { ui.value.radio != LinkRadio.WIFI }, { bleLink?.device }) { state -> ui.update { it.copy(bluetooth = state) } },
        )
        lateinit var self: LinkClient
        val listener: (LinkEvent) -> Unit = { event ->
            when (event) {
                is LinkEvent.Status -> {
                    val status = event.status
                    if (client === self) {
                        if (status.phase == Phase.CONNECTED) pairingEndpoint = null
                        // The pad goes on through a drop: its target stays, so ink drawn meanwhile is kept.
                        if (status.phase != Phase.CONNECTED && layoutFlow.value?.title == null) layoutFlow.value = null
                        if (status.phase != Phase.CONNECTED) selectionFlow.value = null
                        ui.update { it.copy(status = status, pairedMac = store.pairing()?.macName, macPaperDark = store.paper(), target = target,
                            pointer = if (status.phase == Phase.CONNECTED) it.pointer else PointerStatus(),
                            bluetooth = if (status.phase == Phase.CONNECTED) it.bluetooth else null) }
                        updateWifiLock()
                    }
                }
                is LinkEvent.Target -> if (client === self) {
                    val target = event.target
                    this@LinkController.target = target
                    if (layoutFlow.value?.note != target.noteId) layoutFlow.value = null
                    ui.update { it.copy(target = target) }
                }
                is LinkEvent.Layout -> if (client === self) layoutFlow.value = event.layout
                is LinkEvent.Selection -> if (client === self) selectionFlow.value = event
                LinkEvent.Paper -> if (client === self) ui.update { it.copy(macPaperDark = store.paper()) }
                is LinkEvent.Pointer -> if (client === self) ui.update { it.copy(pointer = event.status) }
                is LinkEvent.Tool -> if (client === self) adoptTool(event.tool)
                is LinkEvent.Gone -> if (client === self) ui.update { it.copy(gone = event.ids) }
                is LinkEvent.Connected -> {
                    val bluetooth = event.endpoint.bluetooth
                    if (!bluetooth) store.saveEndpoint(event.endpoint.host, event.endpoint.port)
                    if (client === self) {
                        if (!bluetooth) layoutFlow.value = null
                        ui.update { it.copy(overBluetooth = bluetooth, gone = if (bluetooth) it.gone else null) }
                    }
                }
                // The client acts on these itself, and nothing here asked for them.
                is LinkEvent.Close, is LinkEvent.Datagrams, is LinkEvent.Bluetooth, is LinkEvent.Log, is LinkEvent.Wanted, is LinkEvent.Delivered -> Unit
            }
        }
        val c = LinkClient(config, ::endpointFor, listener)
        self = c
        client = c
        c.notesChanged(latest.notes)
        c.start()
        pairingEndpoint?.let { c.connect(it) }
    }

    private fun stopClient() {
        val c = client ?: return
        client = null
        c.stop()
        target = StreamTarget()
        ui.update { it.copy(status = SessionStatus(), found = emptyList(), target = target, pointer = PointerStatus()) }
    }

    /** Where the paired Mac is: near, with Bluetooth only; else seen by discovery, or the address of the last good connection. */
    private fun endpointFor(pairing: dev.syncr.prototype.link.Pairing): Endpoint? {
        if (ui.value.radio == LinkRadio.BLUETOOTH) return Endpoint.bluetooth(pairing)
        ui.value.found.firstOrNull { it.macId == pairing.macId }?.let { return it.endpoint }
        return store.lastEndpoint()?.let { (host, port) -> Endpoint(host, port, pairing.macName, pairing.macId) }
    }

    /** The low-latency Wi-Fi lock is held only while a session is connected and the app is in front. */
    @Synchronized
    private fun updateWifiLock() {
        val want = LinkPolicy.wantsWifiLock(foreground, ui.value.connected && !ui.value.overBluetooth)
        if (want && wifiLock == null) {
            val wifi = app.applicationContext.getSystemService(WifiManager::class.java) ?: return
            val mode = if (Build.VERSION.SDK_INT >= 29) WifiManager.WIFI_MODE_FULL_LOW_LATENCY else WifiManager.WIFI_MODE_FULL_HIGH_PERF
            wifiLock = try {
                wifi.createWifiLock(mode, "syncr-link").apply { setReferenceCounted(false); acquire() }.also {
                    Log.i(TAG, "wifi lock acquired held=${it.isHeld} requested=$wifiMode low-latency-effect=unobservable(public API reports isHeld only)")
                }
            } catch (e: RuntimeException) {
                Log.i(TAG, "wifi lock acquire failed held=false requested=$wifiMode reason=${e.javaClass.simpleName}")
                null
            }
        } else if (!want) {
            wifiLock?.let { lock ->
                try {
                    if (lock.isHeld) lock.release()
                    Log.i(TAG, "wifi lock released held=${lock.isHeld} requested=$wifiMode")
                } catch (e: RuntimeException) {
                    Log.i(TAG, "wifi lock release failed reason=${e.javaClass.simpleName}")
                }
            }
            wifiLock = null
        }
    }

    private val wifiMode get() = if (Build.VERSION.SDK_INT >= 29) "WIFI_MODE_FULL_LOW_LATENCY" else "WIFI_MODE_FULL_HIGH_PERF"

    /** ACCESS_WIFI_STATE exposes radio metrics, not location identifiers. Never requests a runtime permission. */
    @Suppress("DEPRECATION")
    @SuppressLint("MissingPermission")
    private fun radioContext(): String {
        val info = runCatching { app.getSystemService(WifiManager::class.java)?.connectionInfo }.getOrNull()
        val saver = runCatching { app.getSystemService(PowerManager::class.java)?.isPowerSaveMode }.getOrNull()
        return radioLine(runCatching { wifiLock?.isHeld == true }.getOrDefault(false), wifiMode,
            info?.linkSpeed?.takeIf { it > 0 }, info?.frequency?.takeIf { it > 0 },
            info?.rssi?.takeIf { it in -126..-1 }, saver)
    }

    private fun deviceName(): String =
        (Settings.Global.getString(app.contentResolver, "device_name")?.takeIf { it.isNotBlank() } ?: Build.MODEL).take(64)

    private fun readBrush(): Brush {
        fun <T : Enum<T>> pick(key: String, all: Array<T>, fallback: T) = all.firstOrNull { it.name == prefs.getString(key, null) } ?: fallback
        return Brush(
            pick(BRUSH_FAMILY, BrushFamily.entries.toTypedArray(), BrushFamily.PEN),
            pick(BRUSH_SIZE, BrushSize.entries.toTypedArray(), BrushSize.MEDIUM),
            pick(BRUSH_COLOUR, InkColour.entries.toTypedArray(), InkColour.INK),
            customInk = prefs.getString(BRUSH_CUSTOM, null)?.let { InkCodec.decodeOklch(it) },
        )
    }

    companion object {
        const val TAG = "SyncrLink"
        /** Looking for the Mac by Bluetooth, connecting and proving the pairing, all together. */
        private const val BLUETOOTH_CONNECT_MS = 10_000
        private const val ENABLED = "enabled"
        private const val BRUSH_FAMILY = "brush_family"
        private const val BRUSH_SIZE = "brush_size"
        /** A change of tool, ink or size made in two steps (a store, then the tool choice) goes out as one. */
        private const val TOOL_SETTLE_MS = 40L
        private const val BRUSH_COLOUR = "brush_colour"
        private const val BRUSH_CUSTOM = "brush_custom_ink"

        @Volatile private var instance: LinkController? = null

        fun get(context: Context): LinkController = instance ?: synchronized(this) {
            instance ?: LinkController(context.applicationContext as Application).also { instance = it }
        }
    }
}
