import AppKit
import Foundation
import os
import SyncrCore

// Main-thread glue between the phone link and the app: the listener's lifetime, who is connected,
// the pairing code on screen, installing synced notes, Follow phone, the Tablet Stream target, and
// the debug event lines. The protocol itself is `LinkSession`; sockets are `LinkServer`.

/// What the Tablet Stream target says, without the revision: the thing whose change makes the Mac send it again.
package struct TargetSnapshot: Equatable {
    var note: String?
    var sheet: String?
    package var writable = false
    package var view = Viewport()
    /// Pad additions, sent to a phone that asked for them (`padmode`): the pen frame, the visible canvas, the page's end, and the
    /// pages' bounds the pen frame keeps inside.
    package var frame: CGRect?
    package var visible: CGRect?
    package var pageHeight: Double?
    package var paper: CGRect?
    package init(note: String? = nil, sheet: String? = nil, writable: Bool = false, view: Viewport = Viewport(), frame: CGRect? = nil, visible: CGRect? = nil, pageHeight: Double? = nil) {
        self.note = note; self.sheet = sheet; self.writable = writable; self.view = view
        self.frame = frame; self.visible = visible; self.pageHeight = pageHeight
    }
}

/// Decides when `target` goes to the phone. A burst of changes (scrolling) is coalesced: the first goes out at once, later
/// ones wait for the minimum interval, and whatever the state is when the wait ends is sent, so the final state always arrives.
@MainActor package final class TargetPublisher {
    package var minIntervalMs = 50.0
    package var current: () -> TargetSnapshot = { TargetSnapshot() }
    package var send: (LinkControl) -> Void = { _ in }
    package var now: () -> Double = { Double(monotonicNs()) / 1e6 }
    package let timer = Coalescer()
    package private(set) var sent: TargetSnapshot?
    private var lastSentAt: Double?
    package init() {}

    /// A new connection: the phone knows nothing yet.
    package func reset() { sent = nil; lastSentAt = nil }

    package func changed() {
        let want = current()
        guard want != sent else { return }
        let elapsed = lastSentAt.map { now() - $0 } ?? .infinity
        if elapsed >= minIntervalMs { flush(); return }
        timer.request(afterMs: minIntervalMs - elapsed) { [weak self] in self?.flush() }
    }

    private func flush() {
        let want = current()
        guard want != sent else { return }
        guard let note = want.note, let sheet = want.sheet else {
            sent = want; lastSentAt = now(); send(.target(nil)); return
        }
        sent = want; lastSentAt = now()
        send(.target(TargetInfo(note: note, sheet: sheet, writable: want.writable,
                                frameRect: want.frame, viewRect: want.visible, pageHeight: want.pageHeight, paperRect: want.paper)))
    }
}

/// Decides when `layout` goes to the phone (native pad v1 N.3): where this Mac put the text lines and cards of the sheet it shows. A change
/// is told at once when the last one went more than `minIntervalMs` ago, else when that time has passed, with whatever the layout is then, so
/// a burst of typing sends a few a second and the last one always arrives. Nothing goes when the layout equals what was sent; `reset` makes
/// the next one go whatever it was (the pad came on, a phone connected). The layout is read on a later turn of the main queue, never inside
/// the change that announced it.
@MainActor package final class LayoutPublisher {
    var minIntervalMs = 250.0
    package var current: () -> LinkControl? = { nil }
    package var send: (LinkControl) -> Void = { _ in }
    package var now: () -> Double = { Double(monotonicNs()) / 1e6 }
    package let timer = Coalescer()
    private(set) var sent: LinkControl?
    private var lastSentAt: Double?
    package init() {}

    package func reset() { sent = nil; lastSentAt = nil }

    package func changed() {
        let elapsed = lastSentAt.map { now() - $0 } ?? .infinity
        timer.request(afterMs: max(0, minIntervalMs - elapsed)) { [weak self] in self?.flush() }
    }

    private func flush() {
        guard let want = current(), want != sent else { return }
        sent = want; lastSentAt = now()
        send(want)
    }
}

/// Where the view has the shown note's typed text and cards.
package struct PadLayout {
    package var scale: Double, blocks: [LayoutBlock], cards: [LayoutCard]
    /// The note's title, while `blocks` are all the typed text it has; nil while some is not laid out, or is over the limits.
    package var title: String?
    /// The ink that is shown away from where it is stored.
    package var shifts: [LayoutShift]
    package init(scale: Double, blocks: [LayoutBlock], cards: [LayoutCard], title: String?, shifts: [LayoutShift] = []) {
        self.scale = scale; self.blocks = blocks; self.cards = cards; self.title = title; self.shifts = shifts
    }

    /// Runs of equally shifted strokes in ID order. `ids` is every stroke of the sheet, so a run never takes in one that stays.
    package static func runs(of ids: [String], shifts: [String: SIMD2<Float>]) -> [LayoutShift] {
        var out: [LayoutShift] = [], open: SIMD2<Float>?
        for id in ids.sorted() {
            let by = shifts[id] ?? .zero
            if by == .zero { open = nil }
            else if by == open { out[out.count - 1].last = id }
            else { out.append(LayoutShift(first: id, last: id, dx: Double(by.x), dy: Double(by.y))); open = by }
        }
        // shortcut: past the limit only the newest strokes keep their shift on the pad; more would need a second message.
        return Array(out.suffix(Int(wireLimits().maxLayoutShifts)))
    }

    /// The places alone: a phone on Wi-Fi has the words in its own copy. With `words` for one on Bluetooth only, which takes no copy: the title
    /// and every word too, unless some are missing or they are too long for that radio. Nil with nothing to say.
    package func message(note: String, sheet: String, words: Bool) -> LinkControl? {
        if words, let title {
            // The phone reads no string of more than 1,024 characters.
            let shown = String(String.UnicodeScalarView(title.unicodeScalars.prefix(1_024)))
            let whole = LinkControl.layout(note: note, sheet: sheet, scale: scale, blocks: blocks, cards: cards, title: shown, shifts: shifts)
            // The shifts are not counted: they must never cost the phone the words.
            let words = LinkControl.layout(note: note, sheet: sheet, scale: scale, blocks: blocks, cards: cards, title: shown, shifts: [])
            if let size = try? encodeLinkMessage(message: words).count, size <= Self.mostWords { return whole }
        }
        guard !blocks.isEmpty || !cards.isEmpty else { return nil }
        let places = blocks.map { LayoutBlock(id: $0.id, stamp: $0.stamp, x: $0.x, w: $0.w, starts: $0.starts, tops: $0.tops) }
        return .layout(note: note, sheet: sheet, scale: scale, blocks: places, cards: cards, title: nil, shifts: shifts)
    }
    /// Bytes: about 4,000 words, a fraction of a second by Bluetooth.
    static let mostWords = 24_000
}

/// One session per phone: a new connection from a phone that is already connected replaces the old one.
package final class LinkRegistry<Session: AnyObject> {
    package private(set) var byPhone: [String: Session] = [:]
    package init() {}
    /// Registers `session`; returns the one it displaced, if any (the caller closes it).
    package func register(phoneId: String, _ session: Session) -> Session? {
        let old = byPhone[phoneId]
        byPhone[phoneId] = session
        return old === session ? nil : old
    }
    package func remove(_ session: Session) { for (id, s) in byPhone where s === session { byPhone[id] = nil } }
    func phoneId(of session: Session) -> String? { byPhone.first { $0.value === session }?.key }
    package var sessions: [Session] { Array(byPhone.values) }
    package var isEmpty: Bool { byPhone.isEmpty }
}

/// Bluetooth only: no copies of a note go back to the phone, so it is told which strokes of the shown note are no longer where it shows them
/// (undone, erased or moved), all of them each time. It shows each where its own copy has it, or where it was first written on this link.
package struct PhoneSight {
    private var places: [String: [String: Affine]] = [:]
    /// The notes the phone has said how far its copy of goes, on this connection: before that nothing is known of what it shows.
    private var known: Set<String> = []
    private var told: (note: String, gone: Set<String>)?
    /// More would not fit one message; the newest are kept, which are what the phone is likeliest to be showing.
    static let most = 2_000
    package init() {}

    /// Where the phone's copy of `note` has the strokes that changed here since.
    package mutating func shows(note: String, _ before: [StrokePlace]) {
        places[note, default: [:]].merge(before.map { ($0.markId, $0.transform) }) { _, copy in copy }
        known.insert(note)
    }

    /// What to tell the phone now that `note` holds `strokes`; nil when it knows, or has yet to say what it shows.
    package mutating func gone(note: String, strokes: [DrawStroke]) -> [String]? {
        var now: [String: Affine] = [:]
        for s in strokes { if let id = s.markId { now[id] = s.transform } }
        let shown = places[note, default: [:]].merging(now) { first, _ in first }
        places[note] = shown
        guard known.contains(note) else { return nil }
        let gone = Set(shown.filter { now[$0.key] != $0.value }.keys)
        if let told, told.note == note, told.gone == gone { return nil }
        told = (note, gone)
        return Array(gone.sorted().suffix(Self.most))
    }
}

extension LinkController: MacPadHost {
    package var padVisibleRect: CGRect { live.visibleRect() }
    package var padPageBottom: CGFloat { live.pageBottom() }
    package var padNoteIsCanvas: Bool { model.drawing?.geometry.isCanvas ?? false }
    package var padPaper: CGRect? { model.drawing?.geometry.penPaper(inkInMargins: AppPreferences.shared.values.inkInMargins, across: live.sidewaysSpan()) }
    package var padNoteId: String? { workspace.active }
    package var padViewSettled: Bool { workspace.active != nil && model.shownNote == workspace.active && live.viewSettled() }
    package var padHasWritableNote: Bool { workspace.active != nil && workspace.activeIsWritable }
    package var padPeersHaveTools: Bool { !registry.isEmpty }
    package func padOpenNewNote() throws { _ = try workspace.newNote() }
    package func padScrollView(dx: CGFloat, dy: CGFloat) { live.scrollBy(dx, dy) }
    package func padShowFrame(_ rect: CGRect?) { live.showPadFrame(rect) }
    package func padSendTool(_ message: PadToolMessage) {
        for s in registry.sessions { let s = s; s.onExecutor { s.send(.tool(message)) } }
    }
    package func padTargetChanged() { publishTarget() }
    package func padSelected(note: String?, ids: [String]) {
        // Letting go is said of the note that was boxed, whichever note is shown by now.
        guard let note = ids.isEmpty ? selected?.note : note else { return }
        selected = ids.isEmpty ? nil : (note, ids)
        for s in registry.sessions { s.onExecutor { s.send(.selection(note: note, ids: ids)) } }
    }
    package func padLayoutStale() { layoutOut.reset(); wordsOut.reset() }
    package func padStatusChanged() { onStatus?() }
    package func padLog(_ line: String) { log(line) }
}

/// The sink every session is given: the events of all connections arrive here on their queues, and each goes to the main thread
/// once (deepen-link-v2 R.1). Two do not: a log line needs no hop, and a closed session is untracked before the hop.
final class LinkBridge: @unchecked Sendable {
    weak var controller: LinkController?
    private let all = OSAllocatedUnfairLock(initialState: [ObjectIdentifier: LinkSession]())

    var sessions: [LinkSession] { all.withLock { Array($0.values) } }
    func track(_ s: LinkSession) { all.withLock { $0[ObjectIdentifier(s)] = s } }

    func receive(_ event: LinkEvent) {
        if case .log(let line) = event { controller?.sessionLog(line); return }
        if case .closed(let session) = event { all.withLock { $0[ObjectIdentifier(session)] = nil } }
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { if let c = self?.controller { c.handle(event) } }
        }
    }
}

/// Where a lost connection's one line also goes (the unified log: `log show --predicate 'subsystem == "dev.syncr.mac"'`).
private let disconnectLogger = Logger(subsystem: "dev.syncr.mac", category: "link")

@MainActor package final class LinkController {
    package struct Options {
        /// nil: any free port.
        var port: UInt16?
        var loopbackOnly = false
        var advertise = true
        package init(port: UInt16? = nil, loopbackOnly: Bool = false, advertise: Bool = true) {
            self.port = port; self.loopbackOnly = loopbackOnly; self.advertise = advertise
        }
        @MainActor static func fromEnvironment() -> Options {
            var o = Options()
            o.port = ProcessInfo.processInfo.environment["SYNCR_MAC_LINK_PORT"].flatMap { UInt16($0) }
            if LiveInkCoordinator.debugRequested && ProcessInfo.processInfo.environment["SYNCR_MAC_LINK_LOOPBACK"] == "1" { o.loopbackOnly = true; o.advertise = false }
            return o
        }
    }

    package enum Status: Equatable {
        case off, starting, waiting(port: UInt16), pairing(phone: String), connected(phone: String), failed(String)
    }

    let model: LibraryModel
    let workspace: Workspace
    let live: LiveInkCoordinator
    let options: Options
    private let debug: Bool
    package let publisher = TargetPublisher()
    /// The selection as the pad was last told it, so a pad that opens later is told too.
    private var selected: (note: String, ids: [String])?
    /// Tells the pad where this Mac's text lines and cards are (native pad v1 N.3).
    let layoutOut = LayoutPublisher()
    /// The same with the words, for a phone on Bluetooth only: more bytes on a slower radio, so less often.
    let wordsOut = LayoutPublisher()
    /// The shown note's text lines and cards, as the view has them (the window sets it): at most this many lines and cards, nil with none.
    var textLayout: ((_ lines: Int, _ cards: Int) -> PadLayout?)?
    package private(set) var settings = LinkSettings()
    package private(set) var store: PairedPhoneStore
    package private(set) var port: UInt16?
    private(set) var failure: String?
    private(set) var pairingCode: (phone: String, code: String)?
    package private(set) var viewing: String?
    /// The Mac's side of the phone's pad (`MacPadSession`).
    let pad = MacPadSession()
    package var padOn: Bool { pad.on }
    package var tools: PadTools { pad.tools }
    /// Where the pad's paths and its Undo and Redo go (`MacPadSession.onPath`, `onHistory`). Ink editing sets these.
    package var onPadPath: ((PadPath) -> Void)? {
        get { pad.onPath }
        set { pad.onPath = newValue }
    }
    package var onPadHistory: ((_ redo: Bool) -> Void)? {
        get { pad.onHistory }
        set { pad.onHistory = newValue }
    }
    /// The phone has Trackpad control of the Mac right now (else the pad is the pen).
    var trackpadOn: Bool { remotePointer.isOn }
    package var toolsOn: Bool { pad.toolsOn }
    package var padMode: (local: Bool, aspect: CGFloat)? { pad.mode }
    package var padFrame: PadFrame? { pad.frame }
    /// The note the phone is writing in right now: the pad's target while it is open, else the note it views.
    var liveNote: String? { registry.sessions.isEmpty ? nil : (padOn ? workspace.active : viewing) }
    private let bridge = LinkBridge()
    fileprivate let registry = LinkRegistry<LinkSession>()
    fileprivate let remotePointer = RemotePointer()
    /// The window Trackpad's consent sheet goes on.
    var consentWindow: () -> NSWindow? {
        get { remotePointer.consentWindow }
        set { remotePointer.consentWindow = newValue }
    }

    fileprivate func pointerMode(_ session: LinkSession, version: Int, on: Bool) {
        guard registry.phoneId(of: session) != nil else { return }
        remotePointer.request(session, version: version, on: on)
    }
    #if SYNCR_DEBUG_CONTROL
    /// Debug only (`pointer-arm`): the connected phone's pointer session starts at once with the recorder in place of posting.
    func debugArmPointer() -> Bool {
        guard let session = registry.sessions.first else { return false }
        return remotePointer.debugArm(session)
    }
    func debugDisarmPointer() { remotePointer.stopAll() }
    #endif
    private var server: LinkServer?
    private var sights: [ObjectIdentifier: PhoneSight] = [:]
    private var pairingSession: LinkSession?
    private var pendingFollow: String?
    private var latestClock = ClockSync()
    #if SYNCR_DEBUG_CONTROL
    private var latencyLog: DispatchWorkItem?
    #endif
    /// The sessions the Mac already sent its full notes list to. What each phone has been told is the session's plan's.
    private var announced: [ObjectIdentifier: Bool] = [:]
    /// What note sync remembers across connections: operation sets whose copy gained nothing (shared by every session's plan).
    private let syncMemory = SyncMemory()
    private var dirty: Set<String> = []
    private let announceTimer = Coalescer()
    private let epochs = OSAllocatedUnfairLock(initialState: UInt32(0))
    private var macName: String { Host.current().localizedName ?? ProcessInfo.processInfo.hostName }

    /// The status indicator or a command's state changed.
    package var onStatus: (() -> Void)?
    /// The four digits to show (phone name, code), or nil to hide them.
    package var onPairing: (((phone: String, code: String)?) -> Void)?
    /// A phone finished pairing (it typed the right digits): its name.
    package var onPaired: ((String) -> Void)?
    /// The session whose digits went away just now: if it is welcomed next, it paired.
    private weak var justHidden: LinkSession?
    /// Whether the Mac's page is dark now, which the phone's page follows (`paper`); checks replace it.
    package var paperDark: () -> Bool = { NSApplication.shared.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua }
    /// What each session was last told.
    private var paperSent: [ObjectIdentifier: Bool] = [:]
    private var appearanceWatch: NSKeyValueObservation?

    package init(model: LibraryModel, workspace: Workspace, live: LiveInkCoordinator, options: Options = .fromEnvironment()) {
        self.model = model; self.workspace = workspace; self.live = live; self.options = options; debug = live.debug
        settings = LinkSettings.load(model.readState)
        store = PairedPhoneStore(folder: model.folder.appendingPathComponent(".mac", isDirectory: true))
        if model.readState(LinkSettings.fileName) == nil { saveSettings() }  // this Mac's ID is generated once and kept
        bridge.controller = self
        BluetoothInk.shared.onState = { [weak self] in DispatchQueue.main.async { MainActor.assumeIsolated { self?.onStatus?() } } }
        pad.host = self
        pointDisconnectLog()
        publisher.current = { [weak self] in self?.desiredTarget() ?? TargetSnapshot() }
        publisher.send = { [weak self] in self?.sendTarget($0) }
        layoutOut.current = { [weak self] in self?.desiredLayout(bluetooth: false) }
        layoutOut.send = { [weak self] in self?.sendLayout($0, bluetooth: false) }
        wordsOut.minIntervalMs = 1_000
        wordsOut.current = { [weak self] in self?.desiredLayout(bluetooth: true) }
        wordsOut.send = { [weak self] in self?.sendLayout($0, bluetooth: true) }
        appearanceWatch = NSApplication.shared.observe(\.effectiveAppearance) { [weak self] _, _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.paperChanged() } }
        }
        // An announcement is felt on the phone as typing lag, so its timer is one the system does not stretch.
        announceTimer.schedule = { ms, block in StrictTimer.run(after: ms / 1000, DispatchWorkItem { MainActor.assumeIsolated(block) }) }
        live.onViewport = { [weak self] _ in self?.publishTarget() }
        model.onCommit = { [weak self] id in self?.noteCommitted(id) }
        model.onDelete = { [weak self] gone in self?.tellDeletes([gone], to: self?.registry.sessions ?? []) }
        live.onStrokeResolved = { [weak self] stroke, answer in self?.ackStroke(stroke, answer) }
        live.onStrokeSaved = { [weak self] note, stroke in
            self?.log("link: stroke-saved note=\(note) stroke=\(stroke)")
        }
        live.onStrokeNotDrawn = { [weak self] note, stroke, why in
            self?.log("link: stroke-saved-undrawn note=\(note) stroke=\(stroke) why=\(why)")
        }
        #if SYNCR_DEBUG_CONTROL
        live.engine.onStrokeEnded = { [weak self] in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.scheduleLatencyLog() } }
        }
        #endif
    }

    // MARK: Switches

    package var enabled: Bool { settings.enabled }
    package var follow: Bool { settings.follow }
    package var hasPairedPhones: Bool { !store.all.isEmpty }
    /// The phone Settings names: the connected one, else the one paired last.
    var phoneName: String? { registry.sessions.first?.phoneName ?? store.all.last?.name }
    var connectedPhones: [String] { registry.sessions.map(\.phoneName) }

    package func start() { if settings.enabled { startServer() } }

    package func setEnabled(_ on: Bool) {
        guard on != settings.enabled || (on && server == nil) else { return }
        settings.enabled = on; saveSettings()
        if on { startServer() } else { stopServer(bye: "link off") }
        onStatus?()
    }

    /// What carries live ink besides Wi-Fi (`BluetoothInk.State`), nil with the switch off.
    package var bluetooth: BluetoothInk.State? { BluetoothInk.enabled ? BluetoothInk.shared.state : nil }

    /// The Bluetooth switch in Settings: takes effect on the open connection.
    func setBluetooth(_ on: Bool) {
        guard on != BluetoothInk.enabled else { return }
        BluetoothInk.enabled = on
        listenBluetooth()
        // With Bluetooth off nothing is left for a phone that has no Wi-Fi link.
        if !on { for s in registry.sessions where s.config.overBluetooth { s.onExecutor { s.close(bye: "bluetooth off") } } }
        for s in registry.sessions {
            s.onExecutor {
                if on { s.offerBluetooth() } else if s.withdrawBluetooth() { BluetoothInk.shared.close(connection: s.config.udpKey) }
            }
        }
        onStatus?()
    }

    package func setFollow(_ on: Bool) { settings.follow = on; saveSettings(); onStatus?() }

    private func saveSettings() {
        if let data = try? JSONEncoder().encode(settings) { model.writeState(LinkSettings.fileName, data) }
    }

    /// The library folder changed: the paired phones, identity and staging area belong to the old one.
    func libraryFolderChanged() {
        let was = server != nil
        stopServer(bye: "link off")
        settings = LinkSettings.load(model.readState)
        if model.readState(LinkSettings.fileName) == nil { saveSettings() }
        store = PairedPhoneStore(folder: model.folder.appendingPathComponent(".mac", isDirectory: true))
        pointDisconnectLog()
        if was && settings.enabled { startServer() }
        onStatus?()
    }

    package func stop() { stopServer(bye: "link off") }

    // MARK: Listener

    private var stagingDir: URL { model.folder.appendingPathComponent(".incoming-link", isDirectory: true) }

    private func startServer() {
        guard server == nil else { return }
        failure = nil
        try? FileManager.default.removeItem(at: stagingDir)  // leftovers of a crash; no session exists yet
        try? FileManager.default.removeItem(at: model.outgoingFolder)
        let name = macName, macId = settings.macId
        let server = LinkServer(config: .init(port: options.port, loopbackOnly: options.loopbackOnly, advertise: options.advertise,
                                              macName: name, macId: macId))
        let bridge = bridge, store = store, engine = live.engine, staging = stagingDir, epochs = epochs, memory = syncMemory, injector = remotePointer.injector
        server.makeSession = { [weak server] connection, bluetooth in
            let epoch = epochs.withLock { n -> UInt32 in n &+= 1; if n == 0 { n = 1 }; return n }
            // Incoming note bytes are written and hashed here, never on the queue that reads live frames.
            let files = DispatchQueue(label: "dev.syncr.mac.link.files.\(epoch)", qos: .userInitiated)
            let io = LinkSession.IO(
                send: { connection.send($0) }, close: { connection.close() },
                liveReceive: { engine.receive($0, at: $1) },
                liveReset: { engine.reset(epoch: $0, key: $1, wait: true, bluetoothOnly: bluetooth) },
                liveDatagram: { engine.receive(datagram: $0, at: $1) },
                bluetoothOpen: { [weak self] seal in
                    let log: (String) -> Void = { line in self?.log("link: " + line) }
                    let connection = seal.connection
                    let receive: (Data, UInt64) -> Bool = { write, ns in
                        guard let payload = seal.open(write) else { return false }
                        if !payload.isEmpty { engine.receive(bluetooth: payload, at: ns) }
                        return true
                    }
                    if bluetooth { return BluetoothInk.shared.openOverLink(connection: connection, log: log, receive: receive) ? BluetoothInk.linkService : nil }
                    let service = UUID()
                    return BluetoothInk.shared.open(service: service, connection: connection, log: log, receive: receive) ? service : nil
                },
                run: { block in connection.queue.async(execute: block) },
                sendBulk: { connection.sendBulk($0, done: $1) },
                // Only a large copy waits for the pen (a small delta goes at once); it waits until the pen has rested a while.
                penActive: { engine.penActive(within: LinkLimits.timings.macHoldMs * 1_000_000) },
                files: { files.async(execute: $0) },
                // Trackpad packets go from the connection's queue to the injector: no hop to the main thread (deepen-link-v2 T.2).
                pointer: { injector.receive($1, from: $0) })
            var config = LinkSession.Config(macName: name, macId: macId, epoch: epoch, stagingDir: staging,
                                            udpPort: bluetooth ? nil : server?.udpPort, udpKey: UInt64.random(in: 1...UInt64.max), memory: memory)
            config.overBluetooth = bluetooth
            let session = LinkSession(config: config, store: store, io: io)
            session.events = { [bridge] in bridge.receive($0) }
            bridge.track(session)
            return session
        }
        server.onListening = { [weak self] port in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.listening(port) } }
        }
        server.onFailed = { [weak self] message in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.listenFailed(message) } }
        }
        self.server = server
        do { try server.start() } catch { self.server = nil; listenFailed(error.localizedDescription) }
        listenBluetooth()
        onStatus?()
    }

    /// Bluetooth only: while the link is on, a phone paired with this Mac can also come by a Bluetooth channel, sealed with its pairing.
    private func listenBluetooth() {
        guard let server, hasPairedPhones else { BluetoothInk.shared.listen(nil); return }
        BluetoothInk.shared.listen(log: { [weak self] in self?.log("link: " + $0) }) { [weak server, store] pipe in
            server?.accept(pipe, tokens: { store.all.map(\.token) })
        }
    }

    private func listening(_ port: UInt16) {
        self.port = port
        log("link: listening port=\(port)")
        #if SYNCR_HITCH
        if let fake = FakeRadio.shared { log("link: fake-bluetooth port=\(fake.port)") }
        #endif
        onStatus?()
    }

    private func listenFailed(_ message: String) {
        failure = message; server?.stop(); server = nil; port = nil; listenBluetooth()
        log("link: listen-failed reason=\(message)")
        onStatus?()
    }

    private func stopServer(bye: String) {
        remotePointer.stopAll()
        server?.stop(); server = nil; port = nil; listenBluetooth()
        for s in bridge.sessions { let s = s; s.onExecutor { s.close(bye: bye) } }
        pairingSession = nil; setPairing(nil)
        endMirror()
        onStatus?()
    }

    // MARK: Status

    package var status: Status {
        if !settings.enabled { return .off }
        if let failure { return .failed(failure) }
        if let first = registry.sessions.first { return .connected(phone: first.phoneName) }
        if let p = pairingCode { return .pairing(phone: p.phone) }
        if let port { return .waiting(port: port) }
        return .starting
    }

    var statusText: String {
        switch status {
        case .off: "Phone link: off"
        case .starting: "Phone link: starting"
        case .waiting: "Phone link: waiting for phone"
        case .pairing(let phone): "Phone link: pairing with \(phone)"
        case .connected(let phone): "Phone link: \(phone) connected · \(path)"
        case .failed: "Phone link: could not start"
        }
    }

    /// `statusText` for the Phone link row of Settings, which says "Phone link" itself.
    var connectionText: String {
        switch status {
        case .off: "Off"
        case .starting: "Starting"
        case .waiting: bluetooth == nil ? "Waiting for your phone on this Wi-Fi" : "Waiting for your phone, on this Wi-Fi or near by Bluetooth"
        case .pairing(let phone): "Pairing with \(phone)"
        case .connected(let phone): "\(phone) is connected · \(path)"
        case .failed(let why): "Could not start: \(why)"
        }
    }

    /// Which radios are reaching a phone now: a link over each, or for Bluetooth its ink carrier beside Wi-Fi.
    var radios: (wifi: Bool, bluetooth: Bool) {
        (registry.sessions.contains { !$0.config.overBluetooth }, registry.sessions.contains { $0.config.overBluetooth } || bluetooth == .connected)
    }

    private var path: String { Self.path(bluetooth, only: registry.sessions.first?.config.overBluetooth == true) }

    /// What the link runs over now, in words.
    package nonisolated static func path(_ bluetooth: BluetoothInk.State?, only: Bool = false) -> String {
        only ? "Bluetooth only" : bluetooth == .connected ? "Wi-Fi and Bluetooth" : "Wi-Fi"
    }

    /// What the Bluetooth switch's row says about it.
    package nonisolated static func bluetoothText(_ state: BluetoothInk.State?) -> String {
        switch state {
        case nil: "Off: your phone connects by Wi-Fi only, and its ink waits when Wi-Fi stalls."
        case .idle: "Keeps ink moving when Wi-Fi stalls, and lets your phone write here with no Wi-Fi at all."
        case .waiting: "Waiting for your phone's Bluetooth. See Connect by in Syncr's settings there."
        case .connected: "Connected: your phone's ink also comes by Bluetooth."
        case .notAllowed: "macOS has not allowed Syncr to use Bluetooth, so your phone connects by Wi-Fi only."
        case .radioOff: "Bluetooth is off on this Mac, so your phone connects by Wi-Fi only."
        case .unavailable: "This Mac cannot use Bluetooth for this, so your phone connects by Wi-Fi only."
        }
    }

    private func setPairing(_ value: (phone: String, code: String)?) {
        pairingCode = value
        onPairing?(value)
        onStatus?()
    }

    // MARK: Pairing window

    /// "Pair a phone" turns the link on: asking to pair is asking for it.
    func setEnabledForPairing() { if !settings.enabled { setEnabled(true) } }

    /// The code for the "Pair a phone" window: where this Mac listens and who it is. nil, with the reason to show, when there is no
    /// port yet (the link is starting or failed) or no local address (no Wi-Fi).
    package func pairingLink(now: Date = Date()) -> (link: PairingLink?, reason: String) {
        guard settings.enabled else { return (nil, "The phone link is off. Turn it on to pair a phone.") }
        guard let port else { return (nil, failure.map { "The phone link could not start: \($0)" } ?? "The phone link is starting. Try again in a moment.") }
        guard let host = PairingLink.localAddress() else { return (nil, "This Mac is not on a local network. Connect to Wi-Fi to pair a phone.") }
        let expires = UInt64(now.timeIntervalSince1970 + PairingLink.lifetime)
        return (PairingLink(host: host, port: port, macId: settings.macId, name: macName, expires: expires), "")
    }

    // MARK: Forget

    package func forget(phoneId: String) {
        if let session = registry.byPhone[phoneId] { remotePointer.stop(session) }
        remotePointer.forget(phone: phoneId)
        store.forget(id: phoneId)
        if let s = registry.byPhone[phoneId] { let s = s; s.onExecutor { s.close(bye: "unpaired") } }
        for s in bridge.sessions where s.phoneId == phoneId { let s = s; s.onExecutor { s.close(bye: "unpaired") } }
        listenBluetooth()
        onStatus?()
    }

    // MARK: Session events (main thread)

    /// The one place a session's events are handled (deepen-link-v2 R.1). No `default`: a new event is a build error until it is here.
    package func handle(_ event: LinkEvent) {
        switch event {
        case .needsCode(let session, let phone, let code): showCode(session, phone: phone, code: code)
        case .codeEnded(let session): hideCode(session)
        case .welcomed(let session): welcomed(session)
        case .notes(let session, let notes, let reply): want(for: notes, from: session, reply: reply)
        case .install(let session, let offer, let file, let reply): install(offer, file: file, from: session, reply: reply)
        case .export(_, let id, let base, let reply): export(id, base: base, reply: reply)
        case .heads(_, let id, let reply): model.syncHeads(id) { reply($0) }
        case .have(_, let id, let digest, let reply): peerHave(id, digest: digest, reply: reply)
        case .pushRefused(let session, let id): pushRefused(id, from: session)
        case .clock(_, let clock): clockUpdated(clock)
        case .closed(let session): closed(session)
        case .message(let session, let message): phoneMessage(message, from: session)
        case .log(let line): sessionLog(line)  // the bridge answers a log line without a hop; here for completeness
        }
    }

    /// The messages the session hands up (the second heading of `LinkSession.handle`). Anything else it never sends here.
    private func phoneMessage(_ message: LinkMessage, from session: LinkSession) {
        switch message {
        case .viewing(let id): phoneViewing(id)
        case .gone(let notes): phoneDeleted(notes, session)
        case .kept(let ids): phoneKept(ids, session)
        case .want(let ids, let base): if let id = ids.first { phoneHas(id, base?[id] ?? [:], session) }
        case .pad(let on):
            pad.setOn(on)
            if on, let s = selected { session.onExecutor { session.send(.selection(note: s.note, ids: s.ids)) } }
        case .padMode(let local, let aspect): pad.setMode(local: local, aspect: aspect)
        case .frame(let rect): pad.setFrame(CGRect(rect))
        case .tool(let tool): tools.adopt(tool)
        case .path(let path):
            pad.path(path)
            if path.pts.count >= 2 { live.engine.pen(noteId: path.note, x: Float(path.pts[path.pts.count - 2]), y: Float(path.pts[path.pts.count - 1])) }
        case .history(let redo): pad.history(redo: redo)
        case .pointerMode(let version, let on): pointerMode(session, version: Int(version), on: on)
        default: log("link: message not handled by the app")
        }
    }

    // MARK: Session callbacks (main thread)

    fileprivate func showCode(_ session: LinkSession, phone: String, code: String) {
        pairingSession = session
        log("link: pairing-code \(code) phone=\"\(phone)\"")
        setPairing((phone, code))
    }

    fileprivate func hideCode(_ session: LinkSession) {
        guard pairingSession === session else { return }
        pairingSession = nil
        justHidden = session
        setPairing(nil)
    }

    fileprivate func welcomed(_ session: LinkSession) {
        guard let id = session.phoneId else { return }
        if justHidden === session { justHidden = nil; onPaired?(session.phoneName); listenBluetooth() }
        if let old = registry.register(phoneId: id, session) {
            remotePointer.stop(old, resumable: true)
            let old = old
            log("link: replaced phone=\"\(session.phoneName)\" the new connection took over from an old one")
            old.onExecutor { old.close(bye: "replaced") }
        }
        live.mirrorEnabled = true
        pad.newPeer()
        log("link: connected phone=\"\(session.phoneName)\" id=\(id) epoch=\(session.config.epoch)")
        publisher.reset()
        padLayoutStale()
        publishTarget()
        sights[ObjectIdentifier(session)] = nil
        tellGone()
        announced[ObjectIdentifier(session)] = nil
        tellDeletes((try? model.deletesToSend()) ?? [], to: [session])
        paperChanged()
        onStatus?()
    }

    /// Tells each welcomed phone whether the Mac's page is dark, when it has not been told that.
    package func paperChanged() {
        let dark = paperDark()
        for s in registry.sessions where paperSent[ObjectIdentifier(s)] != dark {
            paperSent[ObjectIdentifier(s)] = dark
            let s = s; s.onExecutor { s.send(.paper(dark: dark)) }
        }
    }

    /// Tells the phone (when it asked to be told) that this pad stroke is in the note, or never will be.
    fileprivate func ackStroke(_ id: String, _ answer: StrokeAnswer) {
        if case .refused(let why) = answer { log("link: stroke-refused stroke=\(id) why=\(why)") }
        if case .later = answer { log("link: stroke-later stroke=\(id)") }
        let ok = answer == .saved, why = answer.why
        for s in registry.sessions { let s = s; s.onExecutor { s.sendStrokeAck(id: id, ok: ok, why: why) } }
    }

    fileprivate func closed(_ session: LinkSession) {
        remotePointer.stop(session, resumable: true)
        let wasRegistered = registry.phoneId(of: session) != nil
        registry.remove(session)
        announced[ObjectIdentifier(session)] = nil
        paperSent[ObjectIdentifier(session)] = nil
        sights[ObjectIdentifier(session)] = nil
        hideCode(session)
        guard wasRegistered else { return }
        log("link: disconnected phone=\"\(session.phoneName)\"")
        log("link: second-path frames=\(live.engine.datagramFrames(epoch: session.config.epoch))")
        BluetoothInk.shared.close(connection: session.config.udpKey)
        #if SYNCR_DEBUG_CONTROL
        logLatency("session end")
        #endif
        if registry.isEmpty { endMirror(closing: session.config.epoch) }
        onStatus?()
    }

    /// No phone is connected: previews, offsets and revisions of the old connection are gone. `closing`: the epoch of the session
    /// that ended; the live-ink reset then happens only if the engine is still in it (a phone that reconnected at once has already
    /// had the engine moved to its own epoch, and clearing that would drop its ink).
    private func endMirror(closing epoch: UInt32? = nil) {
        live.mirrorEnabled = false
        live.engine.reset(onlyIfEpoch: epoch)
        live.engine.setClockOffset(nil)
        latestClock = ClockSync()
        viewing = nil; pendingFollow = nil
        pad.disconnected()
    }

    fileprivate func clockUpdated(_ clock: ClockSync) {
        latestClock = clock
        live.engine.setClockOffset(clock.offsetMs)
        #if SYNCR_HITCH
        if let rtt = clock.latestRttMs { HitchRecorder.shared.ping(rttMs: rtt) }
        #endif
    }

    // MARK: Deletes

    /// Before a delete from the phone is judged, for a note on screen or with writing still to be saved: the pen lifts and the
    /// writing reaches the file. False when it cannot be saved. The window sets it.
    package var settle: ((String) async -> Bool)?
    private var deleting: Task<Void, Never>?

    private func tellDeletes(_ notes: [GoneNote], to sessions: [LinkSession]) {
        guard !notes.isEmpty else { return }
        for s in sessions { s.onExecutor { s.tellDeletes(notes) } }
    }

    /// The phone's deletes, in turn. A note with newer writing here is kept, and the phone is told so once.
    private func phoneDeleted(_ notes: [GoneNote], _ session: LinkSession) {
        let before = deleting
        deleting = Task { [weak self] in
            await before?.value
            var kept: [String] = []
            for note in notes {
                guard let self else { return }
                if await apply(note) == .kept { kept.append(note.id) }
            }
            guard !kept.isEmpty else { return }
            let ids = kept
            session.onExecutor { session.send(.kept(ids: ids)) }
        }
    }

    /// Nil when the note was left as it is, to be told again at the next connection.
    private func apply(_ delete: GoneNote) async -> PeerDelete? {
        if model.liveIds.contains(delete.id), await settle?(delete.id) == false { return nil }
        // Nothing holds a note open between the worker's jobs, which the model waits for, so the core does not answer `.open`.
        do {
            let outcome = try model.applyPeerDelete(delete)
            if outcome == .removed { workspace.removedByPhone(delete.id) }
            return outcome
        } catch {
            log("link: delete-failed id=\(delete.id) reason=\(error.localizedDescription)")
            return nil
        }
    }

    /// The phone kept notes deleted here: the records of those deletes go back, and the whole notes are asked for.
    private func phoneKept(_ ids: [String], _ session: LinkSession) {
        do {
            let taken = try model.takeBack(ids)
            workspace.libraryChanged()
            session.onExecutor { session.askForKept(taken) }
        } catch { log("link: take-back-failed reason=\(error.localizedDescription)") }
    }

    // MARK: Note sync (two-way, the Mac is primary)

    /// What to ask the phone for: every announced note whose operation set differs from the Mac's.
    fileprivate func want(for notes: [NoteAnnounce], from session: LinkSession, reply: @escaping @Sendable ([String]) -> Void) {
        let refused = model.gone
        let ids = notes.map(\.id).filter { model.liveIds.contains($0) }
        // (Operation sets whose copy gained nothing are left out by the session's plan, which remembers them.)
        model.syncDigests(ids) { [self] digests in
            reply(LinkSync.want(announced: notes, digests: digests.mapValues(\.digest), refused: refused))
            announceAll(to: session)
        }
    }

    /// A verified copy is staged. A note the Mac lacks is installed; one it has is merged (never replaced); the heavy work
    /// runs off the main thread, and only the library refresh and the in-place reload run here.
    fileprivate func install(_ offer: FileOffer, file: URL, from session: LinkSession, reply: @escaping @Sendable (InstallOutcome) -> Void) {
        let incoming = offer.delta ? model.syncIncomingDelta : model.syncIncoming
        log("link: file-in id=\(offer.id) size=\(offer.size) delta=\(offer.delta) epoch=\(Int64(Date().timeIntervalSince1970 * 1000))")
        incoming(file, offer.id, session.phoneName) { [self] result in
            switch result {
            case .success(let r):
                if offer.delta {
                    log("link: delta-merged id=\(offer.id) applied=\(r.applied) duplicates=\(r.duplicates) rejected=\(r.rejected) short=\(r.short) seq=\(r.seq) epoch=\(Int64(Date().timeIntervalSince1970 * 1000))")
                    if r.rejected > 0 { log("link: sync-conflict note=\(offer.id) rejected=\(r.rejected) saved-in=.mac/sync-conflicts/\(offer.id)") }
                    if r.applied > 0 { installed(offer.id) }
                    reply(r.short ? .deltaShort : .installed(seq: r.seq, digest: r.digest, ops: r.ops, rejected: Int(r.rejected)))
                    return
                }
                if r.installed {
                    workspace.libraryChanged()
                    log("link: note-installed id=\(offer.id) seq=\(r.seq)")
                } else {
                    log("link: note-merged id=\(offer.id) applied=\(r.applied) duplicates=\(r.duplicates) rejected=\(r.rejected) seq=\(r.seq)")
                    log("link: note-installed id=\(offer.id) seq=\(r.seq)")  // every accepted copy leaves this line
                }
                if r.rejected > 0 { log("link: sync-conflict note=\(offer.id) rejected=\(r.rejected) saved-in=.mac/sync-conflicts/\(offer.id)") }
                if r.installed || r.applied > 0 { installed(offer.id) }
                // Nothing applied and something rejected: asking for this operation set again would change nothing (the plan remembers it).
                reply(.installed(seq: r.seq, digest: r.digest, ops: r.ops, rejected: Int(r.rejected), nothingNew: !r.installed && r.applied == 0 && r.rejected > 0))
            case .failure(let error):
                log("link: note-refused id=\(offer.id) reason=\(error.localizedDescription)")
                reply(.refused("import: \(error.localizedDescription)"))
            }
        }
    }

    /// The phone wants a note: stage a copy of it for the session to send.
    fileprivate func export(_ id: String, base: [String: String]?, reply: @escaping @Sendable (ExportOutcome) -> Void) {
        guard model.liveIds.contains(id) else { reply(.refused("no such note")); return }
        model.syncExport(noteId: id, base: base) { result in
            switch result {
            case .success(let e): reply(.file(url: e.file, size: e.size, sha256: e.sha256, seq: e.seq, digest: e.digest, delta: e.delta, heads: e.heads))
            case .failure(let error): reply(.refused(error.localizedDescription))
            }
        }
    }

    /// The phone installed a Mac copy and reports its operation set: ask for it back if it holds something the Mac lacks.
    fileprivate func peerHave(_ id: String, digest: String, reply: @escaping @Sendable (Bool) -> Void) {
        model.syncDigests([id]) { [self] digests in
            let differs = digests[id].map { $0.digest != digest } ?? false
            log("link: phone-have id=\(id) equal=\(!differs)")
            reply(differs)
        }
    }

    /// The full notes list to a phone, once per connection. (The session's plan leaves out the notes the phone deleted.)
    private func announceAll(to session: LinkSession) {
        let key = ObjectIdentifier(session)
        guard announced[key] == nil else { return }
        announced[key] = true
        model.syncAnnouncements { [self] list in
            log("link: announce-all count=\(list.count)")
            let s = session
            s.onExecutor { s.announce(list, all: true) }
        }
    }

    /// A commit on the Mac (typing, ink, companion, pad strokes, renames, menu imports): tell the phones within `announceCoalesceMs`.
    /// Commits inside that window ride along, and none pushes it back, so continuous typing is announced as often as it commits.
    static let announceCoalesceMs = 10.0

    private func noteCommitted(_ id: String) {
        guard !announced.isEmpty else { return }
        dirty.insert(id)
        announceTimer.request(afterMs: Self.announceCoalesceMs) { [weak self] in self?.flushAnnouncements() }
    }

    /// Tells each phone what changed. A phone known to hold everything older gets just the new operations pushed (small ones
    /// even while its pen is writing: the session sends only large copies after the pen rests); otherwise the note is announced
    /// and the phone asks for it.
    private func flushAnnouncements() {
        let ids = dirty
        dirty = []
        guard !ids.isEmpty else { return }
        let targets = registry.sessions.filter { announced[ObjectIdentifier($0)] != nil }
        guard !targets.isEmpty else { return }
        for s in targets {
            s.onExecutor { [weak self] in
                let rest = ids.filter { !s.push($0) }
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.announce(ids: Set(rest), pushed: ids.subtracting(rest), to: s) } }
            }
        }
    }

    private func announce(ids: Set<String>, pushed: Set<String>, to s: LinkSession) {
        let key = ObjectIdentifier(s)
        for id in pushed { log("link: push id=\(id) epoch=\(Int64(Date().timeIntervalSince1970 * 1000))") }
        guard !ids.isEmpty, announced[key] != nil else { return }
        model.syncAnnouncements(only: ids) { [self] list in
            // The session's plan tells the phone only what it has not been told (a digest that differs, a sequence not gone backwards).
            guard !list.isEmpty else { return }
            log("link: announce ids=\(list.map(\.id).joined(separator: ","))")
            s.onExecutor { s.announce(list) }
        }
    }

    /// The phone refused a delta the Mac pushed: announce the note instead.
    fileprivate func pushRefused(_ id: String, from s: LinkSession) {
        log("link: push-refused id=\(id)")
        announce(ids: [id], pushed: [], to: s)
    }

    /// A copy of `id` changed in the library. The shown note is reloaded in place (viewport kept) and its previews are
    /// dropped in the same main-thread block as the swap; a note the phone is viewing and that was waiting for its first
    /// copy opens now.
    private func installed(_ id: String) {
        if workspace.active == id {
            model.reloadInPlace(id: id) { [engine = live.engine] ids in engine.finishMirror(strokeIds: ids) }
        } else if pendingFollow == id {
            pendingFollow = nil
            followViewing()
        }
    }

    // MARK: Live mirror: Follow phone

    fileprivate func phoneViewing(_ id: String?) {
        viewing = id
        onStatus?()
        log("link: viewing id=\(id ?? "none")")
        pendingFollow = nil
        followViewing()
    }

    private func followViewing() {
        guard settings.follow, !padOn, let id = viewing else { return }
        if model.notes.contains(where: { $0.id == id }) { workspace.open(id) }
        else { pendingFollow = id }
    }

    // MARK: Tablet Stream

    /// Call when the shown note, its writability, the shown note or the viewport may have changed.
    package func stateChanged() {
        pad.noteKindChanged(); live.syncTarget(); publishTarget(); tellGone()
        if padOn { onStatus?() }
    }

    /// Bluetooth only: the phone's own copy of `id` goes as far as `heads` (the newest operation per author; none when it has no copy).
    private func phoneHas(_ id: String, _ heads: [String: String], _ session: LinkSession) {
        model.strokePlaces(id, since: heads) { [weak self] places in
            guard let self, registry.phoneId(of: session) != nil else { return }
            sights[ObjectIdentifier(session), default: PhoneSight()].shows(note: id, places)
            tellGone()
        }
    }

    private func tellGone() {
        guard !model.loading, let id = workspace.active, model.shownNote == id, let drawing = model.drawing else { return }
        for s in registry.sessions where s.config.overBluetooth {
            guard let gone = sights[ObjectIdentifier(s), default: PhoneSight()].gone(note: id, strokes: drawing.strokes) else { continue }
            log("link: strokes-gone note=\(id) count=\(gone.count)")
            s.onExecutor { s.send(.strokesGone(ids: gone)) }
        }
    }

    /// Only while a phone is connected: nothing is recorded or logged for an empty room.
    fileprivate func publishTarget() {
        guard !registry.isEmpty else { return }
        publisher.changed()
        layoutChanged()
        live.showPadFrame(pad.shownFrame(in: live.visibleRect()))
    }

    private func desiredTarget() -> TargetSnapshot {
        guard let id = workspace.active, model.shownNote == id, let sheet = model.drawing?.sheetId else { return TargetSnapshot() }
        var target = TargetSnapshot(note: id, sheet: sheet, writable: workspace.activeIsWritable, view: live.viewport())
        pad.add(to: &target)
        return target
    }

    /// The text lines or cards of the shown note may have moved. Only a pad that said `padmode` is told.
    func layoutChanged() {
        guard padOn, padMode != nil, !registry.isEmpty else { return }
        layoutOut.changed(); wordsOut.changed()
    }

    /// What the phones that came by Wi-Fi, or by Bluetooth only, are told about the shown sheet's text: the target's own note and sheet, and
    /// what the view has laid out. Nil with no such phone.
    func desiredLayout(bluetooth: Bool) -> LinkControl? {
        guard padOn, padMode != nil, registry.sessions.contains(where: { $0.config.overBluetooth == bluetooth }),
              let id = workspace.active, model.shownNote == id, let sheet = model.drawing?.sheetId else { return nil }
        return textLayout?(LinkLimits.layoutLines, LinkLimits.layoutCards)?.message(note: id, sheet: sheet, words: bluetooth)
    }

    private func sendLayout(_ message: LinkControl, bluetooth: Bool) {
        if case .layout(let note, _, let scale, let blocks, let cards, let title, let shifts) = message {
            let size = (try? encodeLinkMessage(message: message).count) ?? 0
            log("link: layout note=\(note) scale=\(scale) blocks=\(blocks.count) lines=\(blocks.reduce(0) { $0 + $1.starts.count }) cards=\(cards.count) words=\(title != nil) shifts=\(shifts.count) bytes=\(size)")
        }
        for s in registry.sessions where s.config.overBluetooth == bluetooth { s.onExecutor { s.send(message) } }
    }

    #if SYNCR_DEBUG_CONTROL
    /// For the debug control: what a `padmode` and a `frame` from the phone do, without a phone.
    package func debugPad(local: Bool, aspect: Double, frame: CGRect?) { pad.debug(local: local, aspect: aspect, frame: frame) }
    #endif

    private func sendTarget(_ control: LinkControl) {
        if case .target(let info) = control {
            log("link: target note=\(info?.note ?? "none") sheet=\(info?.sheet ?? "none") writable=\(info?.writable ?? false) view=\(publisher.sent?.view.left ?? 0),\(publisher.sent?.view.top ?? 0),\(publisher.sent?.view.zoom ?? 1)")
        }
        for s in registry.sessions { let s = s; s.onExecutor { s.send(control) } }
    }

    #if SYNCR_DEBUG_CONTROL
    // MARK: Latency log (debug flag)

    private func scheduleLatencyLog() {
        guard live.debug else { return }
        latencyLog?.cancel()
        // Presented handlers trail the last frame by a refresh or two.
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.logLatency("stroke end") } }
        latencyLog = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    /// p50/p95/max of phone pump (a frame's `sent_ms`) to Mac presented, with the round trip and what the figure leaves out.
    package func logLatency(_ when: String) {
        let s = live.engine.phoneLatency.summary()
        guard s.count > 0 else { return }
        let rtt = latestClock.latestRttMs.map { String(format: "%.1f", $0) } ?? "n/a"
        let best = latestClock.bestRttMs.map { String(format: "%.1f", $0) } ?? "n/a"
        log(String(format: "link: latency [%@] phone-pump-to-mac-presented p50=%.1f p95=%.1f max=%.1f ms n=%d rtt-last=%@ ms rtt-best=%@ ms (%@)",
                   when, s.p50, s.p95, s.max, s.count, rtt, best, LiveInk.phoneScope))
    }
    #endif

    // MARK: Disconnect record (K.7)

    /// The file a lost connection leaves its one line in: `<library>/.mac/link-disconnects.log`, newest last, never more than about 64 KB.
    /// The same line goes to the unified log (subsystem `dev.syncr.mac`, category `link`), so `log show` finds it too.
    private let disconnectFile = OSAllocatedUnfairLock<URL?>(initialState: nil)
    private let disconnectQueue = DispatchQueue(label: "dev.syncr.mac.link.disconnect-log", qos: .utility)

    private func pointDisconnectLog() {
        let url = model.folder.appendingPathComponent(".mac", isDirectory: true).appendingPathComponent("link-disconnects.log")
        disconnectFile.withLock { $0 = url }
    }

    /// Called on a connection's queue. The line holds a cause, times and byte counts: no note content, no token, no address.
    nonisolated func recordDisconnect(_ line: String) {
        let text = ISO8601DateFormatter().string(from: Date()) + " " + String(line.dropFirst("link: ".count).prefix(400))
        disconnectLogger.info("\(text, privacy: .public)")
        guard let url = disconnectFile.withLock({ $0 }) else { return }
        disconnectQueue.async {
            let fm = FileManager.default
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            var old = (try? Data(contentsOf: url)) ?? Data()
            if old.count > 64 * 1024 {
                // Keep the newest half, starting at a line.
                old = old.suffix(old.count / 2)
                if let nl = old.firstIndex(of: 0x0A) { old = old.suffix(from: old.index(after: nl)) }
            }
            old.append(Data((text + "\n").utf8))
            try? old.write(to: url, options: .atomic)
        }
    }

    // MARK: Logging

    /// A session's log line: one line per lost connection is kept even without the debug flag (K.7), so a real drop can be read afterwards.
    nonisolated func sessionLog(_ line: String) {
        if line.hasPrefix("link: disconnect ") { recordDisconnect(line) }
        log(line)
    }

    /// Single greppable lines on stderr, only with the debug flag (the one the replay uses). Never tokens.
    nonisolated func log(_ line: String) {
        guard debug else { return }
        FileHandle.standardError.write(Data((line + "\n").utf8))
    }
}
