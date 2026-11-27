import Foundation
import os
import SyncrCore

// Main-thread glue between the phone link and the app: the listener's lifetime, who is connected,
// the pairing code on screen, installing synced notes, Follow phone, the Tablet Stream target, and
// the debug event lines. The protocol itself is `LinkSession`; sockets are `LinkServer`.

/// What the Tablet Stream target says, without the revision: the thing whose change makes the Mac send it again.
struct TargetSnapshot: Equatable {
    var note: String?
    var sheet: String?
    var writable = false
    var view = Viewport()
    /// Pad additions, sent to a phone that asked for them (`padmode`): the pen frame, the visible canvas, the page's end.
    var frame: CGRect?
    var visible: CGRect?
    var pageHeight: Double?
}

/// Decides when `target` goes to the phone and with which `rev`. A burst of changes (scrolling) is
/// coalesced: the first goes out at once, later ones wait for the minimum interval, and whatever the
/// state is when the wait ends is sent, so the final state always arrives. `rev` grows whenever the
/// note or viewport the phone is told about changes, and the viewport for each rev is recorded so a
/// stroke that names it is placed with it.
@MainActor final class TargetPublisher {
    var minIntervalMs = 50.0
    var current: () -> TargetSnapshot = { TargetSnapshot() }
    var send: (LinkControl) -> Void = { _ in }
    var recordView: (UInt32, Viewport) -> Void = { _, _ in }
    var now: () -> Double = { Double(monotonicNs()) / 1e6 }
    /// Runs the block after the given milliseconds.
    var schedule: (Double, @escaping @MainActor () -> Void) -> Void = { ms, block in
        DispatchQueue.main.asyncAfter(deadline: .now() + ms / 1000) { MainActor.assumeIsolated(block) }
    }
    private(set) var rev: UInt32 = 0
    private(set) var sent: TargetSnapshot?
    private var lastSentAt: Double?
    private var waiting = false

    /// A new connection: the phone knows nothing yet. (`rev` keeps counting so a stale stroke never matches.)
    func reset() { sent = nil; lastSentAt = nil }

    func changed() {
        let want = current()
        guard want != sent else { return }
        let elapsed = lastSentAt.map { now() - $0 } ?? .infinity
        if elapsed >= minIntervalMs { flush(); return }
        guard !waiting else { return }
        waiting = true
        schedule(minIntervalMs - elapsed) { [self] in waiting = false; flush() }
    }

    private func flush() {
        let want = current()
        guard want != sent else { return }
        guard let note = want.note, let sheet = want.sheet else {
            sent = want; lastSentAt = now(); send(.target(nil)); return
        }
        if sent?.note != want.note || sent?.view != want.view || sent?.sheet != want.sheet {
            rev &+= 1
            recordView(rev, want.view)
        }
        sent = want; lastSentAt = now()
        send(.target(TargetInfo(note: note, sheet: sheet, writable: want.writable, rev: rev,
                                frameRect: want.frame, viewRect: want.visible, pageHeight: want.pageHeight)))
    }
}

/// One session per phone: a new connection from a phone that is already connected replaces the old one.
final class LinkRegistry<Session: AnyObject> {
    private(set) var byPhone: [String: Session] = [:]
    /// Registers `session`; returns the one it displaced, if any (the caller closes it).
    func register(phoneId: String, _ session: Session) -> Session? {
        let old = byPhone[phoneId]
        byPhone[phoneId] = session
        return old === session ? nil : old
    }
    func remove(_ session: Session) { for (id, s) in byPhone where s === session { byPhone[id] = nil } }
    func phoneId(of session: Session) -> String? { byPhone.first { $0.value === session }?.key }
    var sessions: [Session] { Array(byPhone.values) }
    var isEmpty: Bool { byPhone.isEmpty }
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

@MainActor final class LinkController {
    struct Options {
        /// nil: any free port.
        var port: UInt16?
        var loopbackOnly = false
        var advertise = true
        @MainActor static func fromEnvironment() -> Options {
            var o = Options()
            o.port = ProcessInfo.processInfo.environment["SYNCR_MAC_LINK_PORT"].flatMap { UInt16($0) }
            if LiveInkCoordinator.debugRequested && ProcessInfo.processInfo.environment["SYNCR_MAC_LINK_LOOPBACK"] == "1" { o.loopbackOnly = true; o.advertise = false }
            return o
        }
    }

    enum Status: Equatable {
        case off, starting, waiting(port: UInt16), pairing(phone: String), connected(phone: String), failed(String)
    }

    let model: LibraryModel
    let workspace: Workspace
    let live: LiveInkCoordinator
    let options: Options
    private let debug: Bool
    let publisher = TargetPublisher()
    private(set) var settings = LinkSettings()
    private(set) var store: PairedPhoneStore
    private(set) var port: UInt16?
    private(set) var failure: String?
    private(set) var pairingCode: (phone: String, code: String)?
    private(set) var viewing: String?
    private(set) var padOn = false
    /// The tool state shared with the phone (tablet-tools-v1): the bar, the hotkeys, the status bar and ink editing read it.
    let tools = PadTools()
    /// Every `path` the phone sends while its pad is on and the tool is Eraser, Lasso or Typing (the pad's pen, not ink), in order.
    /// Ink editing sets this.
    var onPadPath: ((PadPath) -> Void)?
    /// The pad's Undo (`redo` false) or Redo. Ink editing sets this.
    var onPadHistory: ((_ redo: Bool) -> Void)?
    /// The phone has Trackpad control of the Mac right now (else the pad is the pen).
    var trackpadOn: Bool { remotePointer.isOn }
    /// The pad is on and both sides said `tools`: the Mac shows the phone's tool bar and listens for paths and history.
    var toolsOn: Bool { padOn && registry.sessions.contains { $0.peerTools } }
    /// The pen the phone last began a stroke with (look and ink); nil until it has written something this session.
    private(set) var penBrush: Brush?
    /// What the pad asked for with `padmode`; nil until it does (an older phone never does, and gets no pad additions).
    private(set) var padMode: (local: Bool, pics: Bool, aspect: CGFloat, read: Bool)?
    /// The pen frame while the pad is in Local mode.
    private(set) var padFrame: PadFrame?
    /// Pad strokes saved since this phone connected: the phone drops its own drawing of them once a picture shows them.
    private var padSaved: UInt32 = 0
    private var pictureWork: DispatchWorkItem?
    private var pictureDirtySince: Double?
    private var lastPictureAt = 0.0
    private var lastPictureHash = 0
    private let pictureQueue = DispatchQueue(label: "dev.syncr.mac.link.picture", qos: .utility)
    static let pictureIntervalMs = 200.0, pictureWidth = 720
    /// The note the phone is writing in right now: the pad's target while it is open, else the note it views.
    var liveNote: String? { registry.sessions.isEmpty ? nil : (padOn ? workspace.active : viewing) }
    private let bridge = LinkBridge()
    private let registry = LinkRegistry<LinkSession>()
    fileprivate let remotePointer = RemotePointer()

    fileprivate func pointerMode(_ session: LinkSession, version: Int, on: Bool) {
        guard registry.phoneId(of: session) != nil else { return }
        remotePointer.request(session, version: version, on: on)
    }
    /// Debug only (`pointer-arm`): the connected phone's pointer session starts at once with the recorder in place of posting.
    func debugArmPointer() -> Bool {
        guard let session = registry.sessions.first else { return false }
        return remotePointer.debugArm(session)
    }
    func debugDisarmPointer() { remotePointer.stopAll() }
    private var server: LinkServer?
    private var pairingSession: LinkSession?
    private var pendingFollow: String?
    private var latestClock = ClockSync()
    /// The phone that was connected last: its recorded views survive a drop, another phone's start empty.
    private var lastPhoneId: String?
    /// The pen the last phone wrote with: it shows again at once when that phone comes back after a drop.
    private var lastPenBrush: Brush?
    private var latencyLog: DispatchWorkItem?
    /// Link v1: the sessions the Mac already sent its full notes list to. What each phone has been told is the session's plan's.
    private var announced: [ObjectIdentifier: Bool] = [:]
    /// What note sync remembers across connections: operation sets whose copy gained nothing (shared by every session's plan).
    private let syncMemory = SyncMemory()
    private var dirty: Set<String> = []
    private var announceWork: DispatchWorkItem?
    /// v0 phones: per phone, the last sequence of each note the Mac merged (they announce no digests).
    private var seen: [String: [String: UInt64]] = [:]
    static let seenFile = "link-seen.json"
    private let epochs = OSAllocatedUnfairLock(initialState: UInt32(0))
    private var macName: String { Host.current().localizedName ?? ProcessInfo.processInfo.hostName }

    /// The status indicator or a command's state changed.
    var onStatus: (() -> Void)?
    /// The four digits to show (phone name, code), or nil to hide them.
    var onPairing: (((phone: String, code: String)?) -> Void)?
    /// A phone finished pairing (it typed the right digits): its name.
    var onPaired: ((String) -> Void)?
    /// The session whose digits went away just now: if it is welcomed next, it paired.
    private weak var justHidden: LinkSession?

    init(model: LibraryModel, workspace: Workspace, live: LiveInkCoordinator, options: Options = .fromEnvironment()) {
        self.model = model; self.workspace = workspace; self.live = live; self.options = options; debug = live.debug
        settings = LinkSettings.load(model.readState)
        store = PairedPhoneStore(folder: model.folder.appendingPathComponent(".mac", isDirectory: true))
        if model.readState(LinkSettings.fileName) == nil { saveSettings() }  // this Mac's ID is generated once and kept
        bridge.controller = self
        tools.onLocalChange = { [weak self] in self?.sendTools($0) }
        pointDisconnectLog()
        publisher.current = { [unowned self] in desiredTarget() }
        publisher.send = { [unowned self] in sendTarget($0) }
        publisher.recordView = { [engine = live.engine] rev, view in engine.recordView(view, rev: rev) }
        live.onViewport = { [weak self] _ in self?.publishTarget() }
        model.onCommit = { [weak self] id in self?.noteCommitted(id) }
        model.onPeerMerge = { [weak self] id in if id == self?.workspace.active { self?.pictureChanged() } }
        if let data = model.readState(Self.seenFile), let loaded = try? JSONDecoder().decode([String: [String: UInt64]].self, from: data) { seen = loaded }
        live.onStrokeResolved = { [weak self] stroke, answer in self?.ackStroke(stroke, answer) }
        live.onStrokeSaved = { [weak self] note, stroke in
            self?.log("link: stroke-saved note=\(note) stroke=\(stroke)")
            self?.padSaved &+= 1
            self?.pictureChanged()
        }
        live.engine.onStrokeEnded = { [weak self] in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.scheduleLatencyLog() } }
        }
        live.engine.onPenSeen = { [weak self] brush in
            DispatchQueue.main.async { MainActor.assumeIsolated {
                guard let self, !self.registry.isEmpty, self.penBrush != brush else { return }
                self.penBrush = brush; self.lastPenBrush = brush; self.onStatus?()
            } }
        }
    }

    // MARK: Switches

    var enabled: Bool { settings.enabled }
    var follow: Bool { settings.follow }
    var hasPairedPhones: Bool { !store.all.isEmpty }
    var connectedPhones: [String] { registry.sessions.map(\.phoneName) }

    func start() { if settings.enabled { startServer() } }

    func setEnabled(_ on: Bool) {
        guard on != settings.enabled || (on && server == nil) else { return }
        settings.enabled = on; saveSettings()
        if on { startServer() } else { stopServer(bye: "link off") }
        onStatus?()
    }

    func setFollow(_ on: Bool) { settings.follow = on; saveSettings(); onStatus?() }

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

    func stop() { stopServer(bye: "link off") }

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
        server.makeSession = { [weak server] connection in
            let epoch = epochs.withLock { n -> UInt32 in n &+= 1; if n == 0 { n = 1 }; return n }
            // Incoming note bytes are written and hashed here, never on the queue that reads live frames.
            let files = DispatchQueue(label: "dev.syncr.mac.link.files.\(epoch)", qos: .userInitiated)
            let io = LinkSession.IO(
                send: { connection.send($0) }, close: { connection.close() },
                liveReceive: { engine.receive($0, at: $1) },
                liveReset: { engine.reset(epoch: $0, key: $1, wait: true) },
                liveDatagram: { engine.receive(datagram: $0, at: $1) },
                bluetoothOpen: { [weak self] in
                    let service = UUID()
                    let log: (String) -> Void = { line in self?.log("link: " + line) }
                    return BluetoothInk.shared.open(service: service, log: log, receive: { engine.receive(bluetooth: $0, at: $1) }) ? service : nil
                },
                run: { block in connection.queue.async(execute: block) },
                sendBulk: { connection.sendBulk($0, done: $1) },
                // Only a large copy waits for the pen (a small delta goes at once); it waits until the pen has rested a while.
                penActive: { engine.penActive(within: LinkLimits.timings.macHoldMs * 1_000_000) },
                expectResend: { engine.expectResend(strokeId: $0, rev: $1, vp: $2) },
                files: { files.async(execute: $0) },
                // Trackpad packets go from the connection's queue to the injector: no hop to the main thread (deepen-link-v2 T.2).
                pointer: { injector.receive($1, from: $0) })
            let session = LinkSession(config: .init(macName: name, macId: macId, epoch: epoch, stagingDir: staging,
                                                    udpPort: server?.udpPort, udpKey: UInt64.random(in: 1...UInt64.max), memory: memory), store: store, io: io)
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
        onStatus?()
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
        failure = message; server?.stop(); server = nil; port = nil
        log("link: listen-failed reason=\(message)")
        onStatus?()
    }

    private func stopServer(bye: String) {
        remotePointer.stopAll()
        lastPhoneId = nil; live.engine.clearRecordedViews()
        server?.stop(); server = nil; port = nil
        for s in bridge.sessions { let s = s; s.onExecutor { s.close(bye: bye) } }
        pairingSession = nil; setPairing(nil)
        endMirror()
        onStatus?()
    }

    // MARK: Status

    var status: Status {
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
        case .connected(let phone): "Phone link: \(phone) connected"
        case .failed: "Phone link: could not listen"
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
    func pairingLink(now: Date = Date()) -> (link: PairingLink?, reason: String) {
        guard settings.enabled else { return (nil, "The phone link is off. Turn it on to pair a phone.") }
        guard let port else { return (nil, failure.map { "The phone link could not start: \($0)" } ?? "The phone link is starting. Try again in a moment.") }
        guard let host = PairingLink.localAddress() else { return (nil, "This Mac is not on a local network. Connect to Wi-Fi to pair a phone.") }
        let expires = UInt64(now.timeIntervalSince1970 + PairingLink.lifetime)
        return (PairingLink(host: host, port: port, macId: settings.macId, name: macName, expires: expires), "")
    }

    // MARK: Forget

    func forget(phoneId: String) {
        if let session = registry.byPhone[phoneId] { remotePointer.stop(session) }
        remotePointer.forget(phone: phoneId)
        store.forget(id: phoneId)
        if let s = registry.byPhone[phoneId] { let s = s; s.onExecutor { s.close(bye: "unpaired") } }
        for s in bridge.sessions where s.phoneId == phoneId { let s = s; s.onExecutor { s.close(bye: "unpaired") } }
        onStatus?()
    }

    // MARK: Session events (main thread)

    /// The one place a session's events are handled (deepen-link-v2 R.1). No `default`: a new event is a build error until it is here.
    func handle(_ event: LinkEvent) {
        switch event {
        case .needsCode(let session, let phone, let code): showCode(session, phone: phone, code: code)
        case .codeEnded(let session): hideCode(session)
        case .welcomed(let session): welcomed(session)
        case .notes(let session, let notes, _, let reply): want(for: notes, from: session, reply: reply)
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
        case .pad(let on): phonePad(on)
        case .padMode(let local, let pics, let aspect, let read): phonePadMode(local: local, pics: pics, aspect: aspect, read: read)
        case .scroll(let dx, let dy, let zoom): phoneScroll(dx: dx, dy: dy, zoom: zoom)
        case .frame(let rect): phoneFrame(CGRect(rect))
        case .tool(let tool): tools.adopt(tool)
        case .path(let path): phonePath(path)
        case .history(let redo): phoneHistory(redo: redo)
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
        if justHidden === session { justHidden = nil; onPaired?(session.phoneName) }
        if let old = registry.register(phoneId: id, session) {
            remotePointer.stop(old, resumable: true)
            let old = old
            log("link: replaced phone=\"\(session.phoneName)\" the new connection took over from an old one")
            old.onExecutor { old.close(bye: "replaced") }
        }
        // The revisions the phone was told about stay good for the same phone: a stroke it sends again after a drop names one.
        if lastPhoneId != id { live.engine.clearRecordedViews(); lastPenBrush = nil }
        lastPhoneId = id
        penBrush = lastPenBrush
        live.mirrorEnabled = true
        tools.newPeer()
        clearPad()
        log("link: connected phone=\"\(session.phoneName)\" id=\(id) epoch=\(session.config.epoch)")
        publisher.reset()
        publishTarget()
        announced[ObjectIdentifier(session)] = nil
        onStatus?()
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
        hideCode(session)
        guard wasRegistered else { return }
        log("link: disconnected phone=\"\(session.phoneName)\"")
        log("link: second-path frames=\(live.engine.datagramFrames(epoch: session.config.epoch))")
        if let service = session.bluetoothService { BluetoothInk.shared.close(service: service) }
        logLatency("session end")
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
        padOn = false; viewing = nil; pendingFollow = nil; penBrush = nil
        clearPad()
    }

    fileprivate func clockUpdated(_ clock: ClockSync) {
        latestClock = clock
        live.engine.setClockOffset(clock.offsetMs)
        #if SYNCR_HITCH
        if let rtt = clock.latestRttMs { HitchRecorder.shared.ping(rttMs: rtt) }
        #endif
    }

    // MARK: Note sync (link v1: two-way, the Mac is primary)

    /// What to ask the phone for. A v1 phone announces digests: ask for every note whose operation set differs from the
    /// Mac's. A v0 phone announces sequences only: ask when the sequence differs from the last one merged.
    fileprivate func want(for notes: [NoteAnnounce], from session: LinkSession, reply: @escaping @Sendable ([String]) -> Void) {
        let refused = Set(model.deleted.map(\.id))
        if session.peerVersion >= 1 {
            let ids = notes.map(\.id).filter { model.liveIds.contains($0) }
            // (Operation sets whose copy gained nothing are left out by the session's plan, which remembers them.)
            model.syncDigests(ids) { [self] digests in
                reply(LinkSync.want(announced: notes, digests: digests.mapValues(\.digest), refused: refused))
                announceAll(to: session)
            }
        } else {
            let held = Dictionary(model.notes.map { ($0.id, $0.localSequence) }, uniquingKeysWith: max)
            reply(LinkSync.wantV0(announced: notes, merged: seen[session.phoneId ?? ""] ?? [:], held: held, refused: refused))
        }
    }

    /// A verified copy is staged. A note the Mac lacks is installed; one it has is merged (never replaced); the heavy work
    /// runs off the main thread, and only the library refresh and the in-place reload run here.
    fileprivate func install(_ offer: FileOffer, file: URL, from session: LinkSession, reply: @escaping @Sendable (InstallOutcome) -> Void) {
        let phone = session.phoneId ?? ""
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
                if session.peerVersion < 1 { seen[phone, default: [:]][offer.id] = UInt64(clamping: offer.seq); saveSeen() }
                if r.installed {
                    workspace.libraryChanged()
                    log("link: note-installed id=\(offer.id) seq=\(r.seq)")
                } else {
                    log("link: note-merged id=\(offer.id) applied=\(r.applied) duplicates=\(r.duplicates) rejected=\(r.rejected) seq=\(r.seq)")
                    log("link: note-installed id=\(offer.id) seq=\(r.seq)")  // the v0 line, kept for old readers of the log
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

    private func saveSeen() {
        if let data = try? JSONEncoder().encode(seen) { model.writeState(Self.seenFile, data) }
    }

    /// The phone wants a note: stage a copy of it for the session to send.
    fileprivate func export(_ id: String, base: [String: String]?, reply: @escaping @Sendable (ExportOutcome) -> Void) {
        guard model.liveIds.contains(id) else { reply(.refused("no such note")); return }
        model.syncExport(noteId: id, base: base) { result in
            switch result {
            case .success(let e): reply(.file(url: e.file, size: e.size, sha256: e.sha256, seq: e.seq, digest: e.digest, ops: e.ops, delta: e.delta, heads: e.heads))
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

    /// The full notes list to a v1 phone, once per connection, without the notes in its Recently deleted.
    private func announceAll(to session: LinkSession) {
        let key = ObjectIdentifier(session)
        guard announced[key] == nil else { return }
        announced[key] = true
        model.syncAnnouncements(excluding: session.peerTrash) { [self] list in
            log("link: announce-all count=\(list.count)")
            let s = session
            s.onExecutor { s.announce(list, all: true) }
        }
    }

    /// A commit on the Mac (typing, ink, companion, pad strokes, renames, merges): tell v1 phones within `announceCoalesceMs`.
    /// Commits inside that window ride along, and none pushes it back, so continuous typing is announced as often as it commits.
    static let announceCoalesceMs = 10.0

    private func noteCommitted(_ id: String) {
        if id == workspace.active { pictureChanged() }
        guard !announced.isEmpty else { return }
        dirty.insert(id)
        guard announceWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.flushAnnouncements() } }
        announceWork = work
        StrictTimer.run(after: Self.announceCoalesceMs / 1000, work)
    }

    /// Tells each v1 phone what changed. A phone known to hold everything older gets just the new operations pushed (small ones
    /// even while its pen is writing: the session sends only large copies after the pen rests); otherwise the note is announced
    /// and the phone asks for it.
    private func flushAnnouncements() {
        let ids = dirty
        dirty = []; announceWork = nil
        guard !ids.isEmpty else { return }
        let targets = registry.sessions.filter { $0.peerVersion >= 1 && announced[ObjectIdentifier($0)] != nil }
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
        model.syncAnnouncements(only: ids, excluding: []) { [self] list in
            // The session's plan tells the phone only what it has not been told (a digest that differs, a sequence not gone backwards).
            let listed = list.filter { !s.peerTrash.contains($0.id) }
            guard !listed.isEmpty else { return }
            log("link: announce ids=\(listed.map(\.id).joined(separator: ","))")
            s.onExecutor { s.announce(listed) }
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
        if model.notes.contains(where: { $0.id == id }) { workspace.open(id, newTab: true) }
        else { pendingFollow = id }
    }

    // MARK: Tablet Stream

    /// The pad in Read mode only scrolls the Mac's view; a path or an Undo from it is refused like any edit in Read mode.
    fileprivate func phonePath(_ path: PadPath) {
        guard toolsOn, padMode?.read != true else { return }
        onPadPath?(path)
    }
    fileprivate func phoneHistory(redo: Bool) {
        guard toolsOn, padMode?.read != true else { return }
        onPadHistory?(redo)
    }
    /// The user changed the tool on the Mac: tell every phone that speaks `tools`.
    fileprivate func sendTools(_ message: PadToolMessage) {
        for s in registry.sessions where s.peerTools { let s = s; s.onExecutor { s.send(.tool(message)) } }
    }

    fileprivate func phonePad(_ on: Bool) {
        padOn = on
        log("link: pad on=\(on)")
        defer { onStatus?() }
        if on, !(workspace.active != nil && workspace.activeIsWritable) {
            do { _ = try workspace.newNote() } catch { log("link: pad-note-failed reason=\(error.localizedDescription)") }
        }
        if !on { padFrame = nil; live.engine.setHoverCanvas(false) }
        else if let mode = padMode { phonePadMode(local: mode.local, pics: mode.pics, aspect: Double(mode.aspect), read: mode.read); return }
        publishTarget()
        pictureChanged()
    }

    /// The pad says how it maps. Local: the pen writes inside a pen frame the Mac draws as an outline; otherwise the
    /// pad is the whole view, as before.
    fileprivate func phonePadMode(local: Bool, pics: Bool, aspect: Double, read: Bool = false) {
        padMode = (local, pics, PadFrame.cleanAspect(CGFloat(aspect)), read)
        if local && !read && padOn {
            var frame = padFrame ?? PadFrame(aspect: CGFloat(aspect))
            frame.aspect = PadFrame.cleanAspect(CGFloat(aspect))
            frame.unbounded = isCanvas
            padFrame = frame
        } else { padFrame = nil }
        live.engine.setHoverCanvas(padFrame != nil)
        log("link: padmode local=\(local) read=\(read) pics=\(pics) aspect=\(String(format: "%.3f", aspect))")
        publishTarget()
        pictureChanged()
    }

    /// The phone moved or resized the pen frame. It is sized to fit, the view scrolls so the frame stays in sight, and
    /// the answer is the next `target`.
    fileprivate func phoneFrame(_ wanted: CGRect) {
        guard padOn, var frame = padFrame else { return }
        frame.unbounded = isCanvas
        let before = live.visibleRect()
        let sized = frame.sized(wanted, view: before)
        let scroll = PadFrame.scroll(toShow: sized, view: before, unbounded: frame.unbounded)
        if abs(scroll.dx) > 0.5 || abs(scroll.dy) > 0.5 { live.scrollBy(scroll.dx, scroll.dy) }
        // A canvas camera applies its scroll a moment later: place the frame in the view the scroll will make, not the one read back now.
        frame.place(sized, view: isCanvas ? before.offsetBy(dx: scroll.dx, dy: scroll.dy) : live.visibleRect())
        padFrame = frame
        publishTarget()
        pictureChanged()
    }

    /// A canvas has no edges, so the pen frame is not held to the old page width on it.
    private var isCanvas: Bool { model.drawing?.geometry.isCanvas ?? false }

    /// Read on the pad: the phone moves the Mac's view and zooms it; nothing is written. Ignored unless the pad is open in Read.
    fileprivate func phoneScroll(dx: Double, dy: Double, zoom: Double) {
        guard padOn, padMode?.read == true else { return }
        if zoom != 1 { live.zoomBy(CGFloat(zoom)) }
        if abs(dx) > 0.001 || abs(dy) > 0.001 { live.scrollBy(CGFloat(dx), CGFloat(dy)) }
        publishTarget()
        pictureChanged()
    }

    private func clearPad() {
        padMode = nil; padFrame = nil; padSaved = 0
        pictureWork?.cancel(); pictureWork = nil; pictureDirtySince = nil; lastPictureHash = 0
        live.engine.setHoverCanvas(false)
        live.showPadFrame(nil)
    }

    /// Call when the active tab, its writability, the shown note or the viewport may have changed.
    func stateChanged() { padFrame?.unbounded = isCanvas; live.syncTarget(); publishTarget() }

    /// Only while a phone is connected: nothing is recorded or logged for an empty room.
    private func publishTarget() {
        guard !registry.isEmpty else { return }
        publisher.changed()
        live.showPadFrame(padOn ? padFrame?.rect(in: live.visibleRect()) : nil)
        pictureChanged()
    }

    private func desiredTarget() -> TargetSnapshot {
        guard let id = workspace.active, model.shownNote == id, let sheet = model.drawing?.sheetId else { return TargetSnapshot() }
        var target = TargetSnapshot(note: id, sheet: sheet, writable: workspace.activeIsWritable, view: live.viewport())
        if padOn, padMode != nil {
            let visible = live.visibleRect()
            target.visible = visible
            target.frame = padFrame?.rect(in: visible)
            // A canvas has no page: no `page` in the target is how the phone knows the frame has no edge to keep inside.
            if !isCanvas { target.pageHeight = Double(live.pageBottom() + visible.height) }
        }
        return target
    }

    // MARK: Pictures of what the pad covers

    /// What the pad covers changed, or may have: a picture goes to the phone soon, at most five a second, and waits
    /// while the pen is down (the phone draws its own stroke meanwhile) unless it has been stale for a second and a half.
    func pictureChanged() {
        guard padOn, padMode?.pics == true, !registry.isEmpty else { return }
        if pictureDirtySince == nil { pictureDirtySince = Double(monotonicNs()) / 1e6 }
        guard pictureWork == nil else { return }
        schedulePicture(after: 60)
    }

    private func schedulePicture(after ms: Double) {
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.pictureWork = nil; self?.sendPicture() } }
        pictureWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + ms / 1000, execute: work)
    }

    private func sendPicture() {
        guard padOn, padMode?.pics == true, let since = pictureDirtySince,
              let session = registry.sessions.first(where: { $0.peerVersion >= 1 }) else { pictureDirtySince = nil; return }
        #if SYNCR_HITCH
        if HitchSwitches.noPadPicture { pictureDirtySince = nil; return }
        #endif
        let now = Double(monotonicNs()) / 1e6
        if now - lastPictureAt < Self.pictureIntervalMs { schedulePicture(after: Self.pictureIntervalMs - (now - lastPictureAt)); return }
        if now - since < 1500, live.engine.strokeOpen || live.engine.penActive(within: 120_000_000) { schedulePicture(after: 100); return }
        guard let region = padRegion(), let image = live.padPicture(region, Self.pictureWidth) else { pictureDirtySince = nil; return }
        pictureDirtySince = nil; lastPictureAt = now
        let rev = publisher.rev, saved = padSaved, read = padMode?.read == true
        pictureQueue.async { [weak self] in
            guard let jpeg = PadPicture.jpeg(image) else { return }
            var hasher = Hasher()
            hasher.combine(jpeg); hasher.combine(region.minX); hasher.combine(region.minY); hasher.combine(region.width); hasher.combine(saved)
            let hash = hasher.finalize()
            DispatchQueue.main.async { MainActor.assumeIsolated {
                guard let self, self.lastPictureHash != hash, let framed = PadPicture.framed(rev: rev, saved: saved, region: region, image: jpeg, kind: read ? PadPicture.view : PadPicture.region) else { return }
                self.lastPictureHash = hash
                self.log("link: picture rev=\(rev) saved=\(saved) bytes=\(jpeg.count) region=\(Int(region.minX)),\(Int(region.minY)),\(Int(region.width)),\(Int(region.height))")
                session.onExecutor { session.sendPicture(framed) }
            } }
        }
    }

    /// The canvas the pad covers: the pen frame in Local mode, else the 4800 by 3000 reference window of the view.
    private func padRegion() -> CGRect? {
        guard workspace.active != nil, model.drawing != nil else { return nil }
        if padMode?.read == true { return live.visibleRect() }
        if let frame = padFrame { return frame.rect(in: live.visibleRect()) }
        let v = live.viewport()
        return CGRect(x: CGFloat(v.left), y: CGFloat(v.top), width: LinkLimits.referenceWidth / CGFloat(v.zoom), height: LinkLimits.referenceHeight / CGFloat(v.zoom))
    }

    /// For the debug control: writes the picture the phone would get now to `path` (a JPEG); the region it shows.
    func debugPicture(to path: String) -> CGRect? {
        guard let region = padRegion() ?? Optional(live.visibleRect()), let image = live.padPicture(region, Self.pictureWidth),
              let jpeg = PadPicture.jpeg(image) else { return nil }
        try? jpeg.write(to: URL(fileURLWithPath: path))
        return region
    }

    /// For the debug control: what a `padmode` and a `frame` from the phone do, without a phone.
    func debugPad(local: Bool, aspect: Double, frame: CGRect?, read: Bool = false) {
        padOn = true
        phonePadMode(local: local, pics: true, aspect: aspect, read: read)
        if let frame { phoneFrame(frame) }
        live.showPadFrame(padFrame?.rect(in: live.visibleRect()))
    }

    /// For the debug control: what a `scroll` from the phone does.
    func debugScroll(dx: Double, dy: Double, zoom: Double) { phoneScroll(dx: dx, dy: dy, zoom: zoom) }

    private func sendTarget(_ control: LinkControl) {
        if case .target(let info) = control {
            log("link: target note=\(info?.note ?? "none") sheet=\(info?.sheet ?? "none") writable=\(info?.writable ?? false) rev=\(info?.rev ?? 0) view=\(publisher.sent?.view.left ?? 0),\(publisher.sent?.view.top ?? 0),\(publisher.sent?.view.zoom ?? 1)")
        }
        var outgoing = control
        // The Mac's viewport for this revision goes with it, for a phone to hand back with a stroke it sends again.
        if case .target(var info?) = control, let v = publisher.sent?.view {
            info.vp = [Double(v.left), Double(v.top), Double(v.zoom), v.unbounded ? 1 : 0]
            outgoing = .target(info)
        }
        let message = outgoing
        for s in registry.sessions { let s = s; s.onExecutor { s.send(message) } }
    }

    // MARK: Latency log (debug flag)

    private func scheduleLatencyLog() {
        guard live.debug else { return }
        latencyLog?.cancel()
        // Presented handlers trail the last frame by a refresh or two.
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.logLatency("stroke end") } }
        latencyLog = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    /// p50/p95/max of phone socket write to Mac presented, with the round trip and what the figure leaves out.
    func logLatency(_ when: String) {
        let s = live.engine.phoneLatency.summary()
        guard s.count > 0 else { return }
        let rtt = latestClock.latestRttMs.map { String(format: "%.1f", $0) } ?? "n/a"
        let best = latestClock.bestRttMs.map { String(format: "%.1f", $0) } ?? "n/a"
        log(String(format: "link: latency [%@] phone-send-to-mac-presented p50=%.1f p95=%.1f max=%.1f ms n=%d rtt-last=%@ ms rtt-best=%@ ms (%@)",
                   when, s.p50, s.p95, s.max, s.count, rtt, best, LiveInk.phoneScope))
    }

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
