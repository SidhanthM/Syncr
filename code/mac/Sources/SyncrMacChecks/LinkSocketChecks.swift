import Foundation
import Network
import SyncrCore
import SyncrMacKit

// The controller's side: mirror and Stream drawing, the target and layout publishers, and a real loopback socket through the
// Network.framework layer with a Swift fake phone (`FakePhone`).

// MARK: - A Metal rig for mirror and Stream

/// The rig's workspace wired to load notes as the window does.
@MainActor private final class MirrorRig: InkRig {
    init() throws {
        try super.init(dir: linkTemp(), debug: false)
        // As the window wires it: opening a tab loads the note.
        workspace.onActivate = { [unowned self] id in if let id { model.openAsync(id: id) } else { model.clearDrawing() } }
        live.syncTarget(); live.viewChanged(viewport)
    }

    func openAndWait(_ id: String) throws {
        workspace.open(id)
        try linkPump("note loaded") { !model.loading && model.shownNote == id && model.drawing?.sheetId != nil }
        live.syncTarget(); engine.waitIdle()
    }
}

// MARK: - Mirror

@MainActor func mirrorChecks() throws {
    let rig = try MirrorRig()
    let phone = try PhoneNote(dir: rig.dir, title: "Mirrored")
    let v1 = try phone.export()
    _ = try rig.model.importCopy(from: v1.file)
    try rig.openAndWait(phone.noteId)
    let copy = DocumentFiles.file(id: phone.noteId, kind: .note, in: rig.model.folder)
    let bytes = try Data(contentsOf: copy)
    try check(rig.workspace.activeIsWritable, "the phone copy is writable on the Mac")
    let strokeId = newId()
    let plan = try ReplayGenerator.plan(kind: .pen, noteId: phone.noteId, sheetId: phone.sheetId, epoch: rig.engine.epoch, view: rig.viewport, strokeId: strokeId)

    // A phone preview still draws over the note, and nothing is written (the phone's own copy is what lands later).
    rig.live.mirrorEnabled = true; rig.engine.waitIdle()
    let steps = previewSteps(plan)
    try rig.feed(steps.prefix(steps.count / 2))
    try check(rig.engine.currentFrame.strokes.count == 1, "mirror: the preview is drawn over the note")
    let partial = inkPixels(try rig.render())
    try check(partial > 500, "mirror: there is ink on screen (\(partial))")
    try check(rig.model.drawing?.strokes.isEmpty == true, "mirror: the drawing is untouched")
    try rig.feed(steps.dropFirst(steps.count / 2))
    try check(inkPixels(try rig.render()) > partial, "mirror: the stroke grows")
    try check(rig.engine.stats.commitsSaved == 0, "mirror: previews write nothing")
    try check(try Data(contentsOf: copy) == bytes, "mirror: the note on disk is byte-identical")
    try check(rig.engine.currentFrame.strokes.count == 1, "mirror: the ended preview is still held, waiting for its copy")
    // A second, ended stroke the next copy will not contain stays through the swap.
    let otherId = newId()
    let other = try ReplayGenerator.plan(kind: .highlighter, noteId: phone.noteId, sheetId: phone.sheetId, epoch: rig.engine.epoch, view: rig.viewport, strokeId: otherId)
    try rig.feed(previewSteps(other).prefix(20))
    try check(rig.engine.currentFrame.strokes.count == 2, "two previews held")

    // The newer copy contains the first stroke. Install it and swap, observing every main-thread turn.
    try phone.addStroke(id: strokeId, channels: plan.channels, brush: Brush(family: .pen, size: .medium, colour: .blue))
    let v2 = try phone.export()
    let old = rig.model.drawing
    _ = try rig.model.importCopy(from: v2.file)
    let inkBefore = inkPixels(try rig.render())
    var both = 0, blank = 0, neither = 0, done = false
    rig.model.reloadInPlace(id: phone.noteId) { ids in rig.engine.finishMirror(strokeIds: ids); done = true }
    try linkPump("swap") {
        let inDrawing = !(rig.model.drawing?.strokes.isEmpty ?? true)
        let wet = rig.engine.currentFrame.strokes.contains { $0.id == strokeId }
        if inDrawing && wet { both += 1 }
        if !inDrawing && !wet { neither += 1 }
        if rig.model.drawing == nil { blank += 1 }
        return done
    }
    rig.engine.waitIdle()
    try check(both == 0 && blank == 0 && neither == 0, "swap: no turn with the stroke twice, in neither place, or with no drawing (\(both)/\(neither)/\(blank))")
    try check(rig.model.drawing !== old && rig.model.drawing?.strokes.count == 1, "swap: the new copy is shown with its stroke")
    let frame = rig.engine.currentFrame
    try check(!frame.strokes.contains { $0.id == strokeId }, "swap: the mirrored stroke's preview is gone")
    try check(frame.strokes.contains { $0.id == otherId }, "swap: a preview the copy does not contain stays")
    let after = try rig.render(wet: false)
    try check(inkPixels(after) > 500 && inkPixels(after) >= inkBefore / 2, "swap: the saved stroke is on screen (\(inkPixels(after)) px, was \(inkBefore))")
    // Late frames of the swapped stroke cannot bring it back; a Cancel for the other one drops it.
    try rig.feed(steps.suffix(4))
    try check(!rig.engine.currentFrame.strokes.contains { $0.id == strokeId }, "swap: late frames do not resurrect the stroke")
    // The phone saves the other stroke and erases it before the next copy: the copy holds it deleted, and its
    // preview goes with that copy instead of lingering until the hold expires.
    try phone.addStroke(id: otherId, channels: other.channels, brush: Brush(family: .highlighter, size: .medium, colour: .ink))
    try phone.deleteStroke(id: otherId)
    _ = try rig.model.importCopy(from: try phone.export().file)
    var erasedSwap = false
    rig.model.reloadInPlace(id: phone.noteId) { ids in rig.engine.finishMirror(strokeIds: ids); erasedSwap = true }
    try linkPump("erased swap") { erasedSwap }
    rig.engine.waitIdle()
    try check(!rig.engine.currentFrame.strokes.contains { $0.id == otherId } && rig.model.drawing?.strokes.count == 1,
              "swap: a stroke erased on the phone before the copy leaves no preview behind")
    // Ending the link clears everything.
    rig.live.mirrorEnabled = false; rig.engine.reset(); rig.engine.waitIdle()
    try check(rig.engine.currentFrame.isEmpty, "link ended: the wet layer is cleared")
    // An ended preview with no copy within 10 s just expires.
    rig.live.mirrorEnabled = true; rig.engine.waitIdle()
    let lone = try ReplayGenerator.plan(kind: .pen, noteId: phone.noteId, sheetId: phone.sheetId, epoch: rig.engine.epoch, view: rig.viewport)
    try rig.feed(previewSteps(lone))
    try check(rig.engine.currentFrame.strokes.count == 1, "an ended preview is held")
    rig.engine.tick(atNs: monotonicNs() + 11_000_000_000); rig.engine.waitIdle()
    try check(rig.engine.currentFrame.strokes.isEmpty, "mirror: no copy within the hold, the preview expires")
}

// MARK: - Coalescer

/// One waiting run however often it is asked for; `cancel` drops it and `restart` waits again, so only the last wait runs.
@MainActor func coalescerChecks() throws {
    var scheduled: [@MainActor () -> Void] = [], ran: [Int] = []
    let c = Coalescer()
    c.schedule = { _, block in scheduled.append(block) }
    func fire() { let due = scheduled; scheduled = []; due.forEach { $0() } }
    c.request(afterMs: 5) { ran.append(1) }; c.request(afterMs: 5) { ran.append(2) }
    try check(scheduled.count == 1, "coalescer: one wait for many requests")
    fire(); try check(ran == [1], "coalescer: the waiting run is the one that happens (\(ran))")
    c.request(afterMs: 5) { ran.append(3) }; c.cancel(); fire()
    try check(ran == [1], "coalescer: a cancelled run does nothing (\(ran))")
    c.request(afterMs: 5) { ran.append(4) }; c.restart(afterMs: 5) { ran.append(5) }; fire()
    try check(ran == [1, 5], "coalescer: after restart only the new wait runs (\(ran))")
}

// MARK: - Layout publisher (native pad v1 N.3)

/// A phone on Wi-Fi is told the places alone. One on Bluetooth only takes no copy of the note, so the title and the words go with them.
@MainActor func layoutWordsChecks() throws {
    func block(_ id: String, _ text: String, free: Bool = false) -> LayoutBlock {
        LayoutBlock(id: id, stamp: layoutTextStamp(text: text), x: 100, w: 1400, starts: [0], tops: [260], text: text, free: free)
    }
    func parts(_ m: LinkControl?) throws -> (title: String?, texts: [String?], free: [Bool]) {
        guard case .layout(_, _, _, let blocks, _, let title, _)? = m else { throw CheckFailure(description: "no layout: \(String(describing: m))") }
        return (title, blocks.map(\.text), blocks.map(\.free))
    }
    var page = PadLayout(scale: 1, blocks: [block("D", "eggs and milk"), block("F", "a box", free: true)], cards: [], title: "Shopping")
    let wifi = try parts(page.message(note: "N", sheet: "S", words: false)), radio = try parts(page.message(note: "N", sheet: "S", words: true))
    try check(wifi.title == nil && wifi.texts == [nil, nil], "by Wi-Fi no words are sent twice")
    try check(radio.title == "Shopping" && radio.texts == ["eggs and milk", "a box"] && radio.free == [false, true], "by Bluetooth only they are the page")
    // Too long for that radio, or not all there yet: the places alone, which the phone uses where its own words are the same.
    page.blocks[0] = block("D", String(repeating: "word ", count: 6_000))
    try check(try parts(page.message(note: "N", sheet: "S", words: true)).title == nil, "a very long page goes without its words")
    page.blocks[0] = block("D", "eggs"); page.title = nil
    let part = try parts(page.message(note: "N", sheet: "S", words: true))
    try check(part.title == nil && part.texts == [nil, nil], "words that are not all there are not passed off as the page")
    // Nothing typed: by Bluetooth that is news (the phone's copy may still have words), by Wi-Fi it is not.
    let empty = PadLayout(scale: 1, blocks: [], cards: [], title: "Shopping")
    try check(empty.message(note: "N", sheet: "S", words: false) == nil, "an empty page needs no message by Wi-Fi")
    try check(try parts(empty.message(note: "N", sheet: "S", words: true)).title == "Shopping", "by Bluetooth only it does")
    // The phone drops a message with a title longer than it reads.
    page = PadLayout(scale: 1, blocks: [block("D", "eggs")], cards: [], title: String(repeating: "👩‍🌾 long ", count: 400))
    let sent = try page.message(note: "N", sheet: "S", words: true).map { try decodeLinkMessage(bytes: encodeLinkMessage(message: $0)).message } ?? nil
    let long = try parts(sent)
    try check(long.title?.isEmpty == false && long.texts == ["eggs"], "a very long title is cut, and the phone reads the page")
}

@MainActor func layoutPublisherChecks() throws {
    var sent: [LinkControl] = [], clock = 0.0
    var scheduled: [(due: Double, block: @MainActor () -> Void)] = []
    var lines: [UInt32] = [0, 71], tops: [Double] = [260, 333]
    func message() -> LinkControl {
        .layout(note: "N", sheet: "S", scale: 1, blocks: [LayoutBlock(id: "D", stamp: layoutTextStamp(text: "a"), x: 100, w: 1400, starts: lines, tops: tops)], cards: [], title: nil)
    }
    let p = LayoutPublisher()
    p.current = { message() }; p.send = { sent.append($0) }
    p.now = { clock }; p.timer.schedule = { ms, block in scheduled.append((clock + ms, block)) }
    func advance(_ ms: Double) { clock += ms; let due = scheduled.filter { $0.due <= clock }; scheduled.removeAll { $0.due <= clock }; due.forEach { $0.block() } }

    p.changed()
    try check(sent.isEmpty && scheduled.count == 1, "layout: a change is read on a later turn, never inside the change")
    advance(0)
    try check(sent == [message()], "layout: the first goes out as soon as that turn comes")
    p.changed(); advance(0)
    try check(sent.count == 1, "layout: no change, no message")
    // Typing: a change every 40 ms for a second sends a few, the last one with the final lines.
    for i in 1...25 {
        lines.append(UInt32(71 + i * 10)); tops.append(333 + Double(i) * 73); p.changed(); advance(40)
    }
    advance(300)
    try check(sent.count >= 3 && sent.count <= 6, "layout: a second of typing sends a few, not one per change (\(sent.count))")
    try check(sent.last == message(), "layout: the last layout of a burst is what the phone ends up with")
    // Waiting out the interval, a change goes at once; reset sends the same layout again.
    advance(500); let count = sent.count
    p.reset(); p.changed(); advance(0)
    try check(sent.count == count + 1, "layout: after reset the layout is sent again")
    advance(500); lines.append(5000); tops.append(5000); p.changed(); advance(0)
    try check(sent.count == count + 2, "layout: a change after a quiet spell goes at once")
}

// MARK: - Stream target

@MainActor func targetChecks() throws {
    var sent: [LinkControl] = [], clock = 0.0
    var scheduled: [(due: Double, block: @MainActor () -> Void)] = []
    var state = TargetSnapshot(note: "N", sheet: "S", writable: true, view: Viewport())
    let p = TargetPublisher()
    p.current = { state }; p.send = { sent.append($0) }
    p.now = { clock }; p.timer.schedule = { ms, block in scheduled.append((clock + ms, block)) }
    func advance(_ ms: Double) { clock += ms; let due = scheduled.filter { $0.due <= clock }; scheduled.removeAll { $0.due <= clock }; due.forEach { $0.block() } }

    p.changed()
    try check(sent == [.target(TargetInfo(note: "N", sheet: "S", writable: true))], "first state goes out at once")
    p.changed(); try check(sent.count == 1, "no change, no message")
    // A scroll burst: many changes in a few ms produce one more message, with the final viewport.
    for i in 1...40 { clock += 0.2; state.view = Viewport(left: Float(i) * 10, top: Float(i) * 5, zoom: 1); p.changed() }
    try check(sent.count == 1 && scheduled.count == 1, "a burst is held back, one wake-up scheduled (\(sent.count) sent)")
    advance(60)
    try check(sent.count == 2 && p.sent == state, "the trailing state is sent, with the final viewport")
    // Idle then one change: immediate.
    advance(500)
    state.writable = false; p.changed()
    try check(sent.last == .target(TargetInfo(note: "N", sheet: "S", writable: false)), "writability change: sent")
    // No note, then a note again.
    advance(500); state = TargetSnapshot(); p.changed()
    try check(sent.last == .target(nil), "no active note: note null")
    advance(500); state = TargetSnapshot(note: "M", sheet: "T", writable: true, view: Viewport()); p.changed()
    try check(sent.last == .target(TargetInfo(note: "M", sheet: "T", writable: true)), "new note: sent")
    // A new connection hears the state again.
    advance(500); let count = sent.count; p.reset(); p.changed()
    try check(sent.count == count + 1, "after reset the state is sent again")
    // The final state is always sent even if the last change lands inside the window.
    advance(500); state.view.top = 1; p.changed(); advance(10); state.view.top = 2; p.changed(); advance(10); state.view.top = 3; p.changed()
    advance(100)
    try check(p.sent == state, "the last state of a burst is what the phone ends up with")
}

// MARK: - Fake phone over a real socket

private final class FakePhone: @unchecked Sendable {
    private let nw: NWConnection
    private let queue = DispatchQueue(label: "fake-phone")
    private let lock = NSLock()
    private var inbox: [LinkControl] = []
    private var isClosed = false
    private var wasRefused = false
    private var decoder = LinkFrameDecoder()
    /// This phone's monotonic clock runs this far ahead of the Mac's.
    let clockOffsetMs = 1000.0
    var phoneNowMs: Double { Double(monotonicNs()) / 1e6 + clockOffsetMs }

    init(port: UInt16) {
        let tcp = NWProtocolTCP.Options(); tcp.noDelay = true
        nw = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: NWParameters(tls: nil, tcp: tcp))
        nw.stateUpdateHandler = { [weak self] state in
            if case .failed = state { self?.markClosed() }
            if case .cancelled = state { self?.markClosed() }
            if case .waiting = state { self?.lock.lock(); self?.wasRefused = true; self?.lock.unlock() }
        }
        nw.start(queue: queue)
        loop()
    }
    private func markClosed() { lock.lock(); isClosed = true; lock.unlock() }
    private func loop() {
        nw.receive(minimumIncompleteLength: 1, maximumLength: 70_000) { [weak self] data, _, complete, error in
            guard let self else { return }
            if let data {
                decoder.append(data)
                while let frame = try? decoder.next() {
                    if case .control(let c) = frame {
                        if case .ping(let id, let at) = c { send(.pong(id: id, at: at, now: Int64(phoneNowMs))); continue }
                        lock.lock(); inbox.append(c); lock.unlock()
                    }
                }
            }
            if complete || error != nil { markClosed(); return }
            loop()
        }
    }
    func send(_ c: LinkControl) { nw.send(content: c.framed(), completion: .contentProcessed { _ in }) }
    func sendRaw(_ d: Data) { nw.send(content: d, completion: .contentProcessed { _ in }) }
    func sendCore(_ d: Data) { sendRaw(LinkFrameDecoder.frame(core: d)) }
    var closed: Bool { lock.lock(); defer { lock.unlock() }; return isClosed }
    /// The connection could not be made (nothing listening).
    var refused: Bool { lock.lock(); defer { lock.unlock() }; return wasRefused }
    var received: [LinkControl] { lock.lock(); defer { lock.unlock() }; return inbox }
    /// Removes and returns the first received message that matches.
    func take(_ match: (LinkControl) -> Bool) -> LinkControl? {
        lock.lock(); defer { lock.unlock() }
        guard let i = inbox.firstIndex(where: match) else { return nil }
        return inbox.remove(at: i)
    }
    func close() { nw.cancel() }
}

/// A `want` for just this note, whatever the Mac says it already holds.
private func isWant(_ c: LinkControl, _ id: String) -> Bool {
    if case .want(let ids, _) = c { return ids == [id] }
    return false
}

private func isHave(_ c: LinkControl, _ id: String, seq: UInt64) -> Bool {
    if case .have(let note, let s, _, _) = c { return note == id && s == Int64(seq) }
    return false
}

private func isTarget(_ c: LinkControl, note: String, writable: Bool) -> Bool {
    if case .target(let t) = c, let t { return t.note == note && t.writable == writable }
    return false
}

/// Deletes over the link: the Mac's go at the welcome and as each is made; the phone's are applied once what is unsaved is
/// written, and a note kept is answered; a note the phone kept is taken back, asked for, and says why until it is opened.
@MainActor func linkDeleteChecks() throws {
    let rig = try MirrorRig()
    let model = rig.model, workspace = rig.workspace
    let notebook = NotebookController(model: model, workspace: workspace)
    let link = LinkController(model: model, workspace: workspace, live: rig.live,
                              options: .init(port: nil, loopbackOnly: true, advertise: false))
    link.settle = { await notebook.settle($0, penDown: { false }, flushShown: {}) }
    var code: String?
    link.onPairing = { code = $0?.code ?? code }
    defer { link.stop() }

    // What the phone's delete of a note as it is now would carry, and the copy it deleted.
    let other = try openLibrary(rootPath: rig.dir.appendingPathComponent("phone").path)
    func phonesDelete(_ id: String) throws -> (GoneNote, URL) {
        try linkPump("note at rest") { !model.loading }
        model.worker.sync {}
        let note = try model.library!.openNote(noteId: id)
        let copy = rig.dir.appendingPathComponent(id + ".copy.snote")
        _ = try note.exportCopy(destinationPath: copy.path); try note.closeNote()
        _ = try other.installCopy(copyPath: copy.path)
        return (try other.deleteNoteForever(noteId: id), copy)
    }

    let before = try model.createNote(title: "Gone before", notebook: nil)
    try model.deleteNote(id: before)
    link.start()
    try linkPump("listening") { link.port != nil }
    guard let port = link.port else { return }
    let phone = FakePhone(port: port)
    defer { phone.close() }
    phone.send(.hello(device: "Test Phone", phoneId: "aabbccddeeff00112233445566778899", token: nil, v: wireLimits().version))
    try linkPump("pair request") { phone.take { $0 == .pairRequest } != nil && code != nil }
    phone.send(.code(code!))
    try linkPump("the delete made before arrives at the welcome") { phone.take { isGone($0, before) } != nil }
    let made = try model.createNote(title: "Gone now", notebook: nil)
    try model.deleteNote(id: made)
    try linkPump("a delete is told as it is made") { phone.take { isGone($0, made) } != nil }

    func has(_ id: String) -> Bool { model.notes.contains { $0.id == id } }

    // The phone's delete of the shown note: gone, with nothing shown in its place.
    let first = try workspace.newNote(), second = try workspace.newNote()
    phone.send(.gone(notes: [try phonesDelete(second).0]))
    try linkPump("removed") { !has(second) }
    try check(workspace.active == nil && workspace.back == [first], "whoever looked at it goes to the list")

    // Typed and not yet saved: saved first, so the note is kept and the phone is told.
    workspace.open(first)
    let older = try phonesDelete(first).0
    notebook.document(note: first).replace(with: "written after the delete")
    phone.send(.gone(notes: [older]))
    try linkPump("kept") { phone.take { $0 == .kept(ids: [first]) } != nil }
    try check(has(first) && workspace.active == first, "the note with newer writing stays where it was")

    // The phone kept a note deleted here: the record goes back and the note is asked for whole.
    let wanted = try model.createNote(title: "Wanted", notebook: nil)
    let copy = try phonesDelete(wanted).1
    try model.deleteNote(id: wanted)
    phone.send(.kept(ids: [wanted]))
    try linkPump("asked for") { phone.take { isWant($0, wanted) } != nil }
    try check(!model.gone.contains(wanted), "no longer refused")
    _ = try model.importCopy(from: copy)
    func marked() -> Bool { workspace.sidebar.flatMap(\.notes).first { $0.id == wanted }?.kept == true }
    try check(marked(), "the list says why it is back")
    workspace.open(wanted)
    try check(!marked(), "until it is opened")
}

private func isGone(_ c: LinkControl, _ id: String) -> Bool {
    if case .gone(let notes) = c { return notes.contains { $0.id == id } }
    return false
}

// MARK: - The server and its connections

/// What the server made, held weakly, and what it listens on.
private final class Made: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [() -> (AnyObject?, AnyObject?)] = []
    private var listening: UInt16?
    func add(_ connection: LinkConnection, _ session: LinkSession) {
        lock.lock(); list.append { [weak connection, weak session] in (connection, session) }; lock.unlock()
    }
    var port: UInt16? { get { lock.lock(); defer { lock.unlock() }; return listening } set { lock.lock(); listening = newValue; lock.unlock() } }
    var count: Int { lock.lock(); defer { lock.unlock() }; return list.count }
    var alive: (connections: Int, sessions: Int) {
        lock.lock(); defer { lock.unlock() }
        let held = list.map { $0() }
        return (held.filter { $0.0 != nil }.count, held.filter { $0.1 != nil }.count)
    }
}

/// A server on loopback whose sessions hold their connection as the controller's do.
@MainActor private func madeServer(_ made: Made, dir: URL) throws -> (LinkServer, UInt16) {
    let server = LinkServer(config: .init(port: nil, loopbackOnly: true, advertise: false, macName: "Test Mac", macId: "fedcba9876543210fedcba9876543210"))
    let store = PairedPhoneStore(folder: dir.appendingPathComponent("state"))
    server.makeSession = { connection, _ in
        let io = LinkSession.IO(send: { connection.send($0) }, close: { connection.close() }, liveReceive: { _, _ in }, liveReset: { _, _ in },
                                run: { block in connection.queue.async(execute: block) }, sendBulk: nil, penActive: { false })
        let session = LinkSession(config: .init(macName: "Test Mac", macId: "fedcba9876543210fedcba9876543210", epoch: 1,
                                                stagingDir: dir.appendingPathComponent("staging")), store: store, io: io)
        made.add(connection, session)
        return session
    }
    server.onListening = { made.port = $0 }
    try server.start()
    try linkPump("listening") { made.port != nil }
    return (server, made.port ?? 0)
}

@MainActor func closedConnectionIsFreedChecks() throws {
    let dir = linkTemp(); defer { try? FileManager.default.removeItem(at: dir) }
    let made = Made()
    let (server, port) = try madeServer(made, dir: dir)
    defer { server.stop() }
    // One the phone closes, and one the Mac closes on a protocol error.
    let leaving = FakePhone(port: port), hostile = FakePhone(port: port)
    try linkPump("two connections") { made.count == 2 }
    try check(made.alive == (2, 2), "both are held while open (\(made.alive))")
    hostile.sendRaw(Data([0xff, 0xff, 0xff, 0xff, 1]))
    try linkPump("hostile closed") { hostile.closed }
    leaving.close()
    try linkPump("closed connections and their sessions are freed") { made.alive == (0, 0) }
}

/// Sixteen connections at once, and no more; one that ends frees its place.
@MainActor func connectionLimitChecks() throws {
    let dir = linkTemp(); defer { try? FileManager.default.removeItem(at: dir) }
    let made = Made()
    let (server, port) = try madeServer(made, dir: dir)
    var phones = (0..<16).map { _ in FakePhone(port: port) }
    defer { phones.forEach { $0.close() }; server.stop() }
    try linkPump("sixteen connections") { made.count == 16 }
    let extra = FakePhone(port: port)
    try linkPump("the seventeenth is refused", timeout: 5) { extra.closed }
    try check(made.count == 16 && phones.allSatisfy { !$0.closed }, "no session for it, and the sixteen stay")
    phones.removeFirst().close()
    try linkPump("its connection is gone") { made.alive.connections == 15 }
    phones.append(FakePhone(port: port))
    try linkPump("its place is taken again", timeout: 5) { made.count == 17 }
}

@MainActor func loopbackEndToEnd() throws {
    let rig = try MirrorRig()
    let model = rig.model, workspace = rig.workspace
    let link = LinkController(model: model, workspace: workspace, live: rig.live,
                              options: .init(port: nil, loopbackOnly: true, advertise: false))
    var shownCode: (phone: String, code: String)?
    var pairedName: String?
    link.onPairing = { shownCode = $0 }
    link.onPaired = { pairedName = $0 }
    workspace.onChange = { link.stateChanged() }
    model.onChange = { link.stateChanged() }
    defer { link.stop() }
    try check(link.enabled && link.follow, "link and Follow phone are on by default")
    link.start()
    try linkPump("listening") { link.port != nil }
    guard let port = link.port else { return }
    try check(link.status == .waiting(port: port), "no phone yet: waiting")
    // The pairing window's code says where this Mac listens (no address on a Mac without a local network: then there is only a reason).
    let offered = link.pairingLink()
    if let made = offered.link {
        try check(made.port == port && made.macId == link.settings.macId && PairingLink.isPrivate(made.host) && made.expires != nil, "the QR code names the listening port, this Mac and an address on the network (\(made.url))")
        try check(PairingLink.parse(made.url) == made, "and reads back as it was written")
    } else { try check(!offered.reason.isEmpty, "no local address: the window says why") }

    // Pair: wrong code, then the one on the screen.
    let phone = FakePhone(port: port)
    let phoneId = "aabbccddeeff00112233445566778899"
    phone.send(.hello(device: "Test Phone", phoneId: phoneId, token: nil, v: wireLimits().version))
    var gotPair = false
    try linkPump("pair request") { if phone.take({ $0 == .pairRequest }) != nil { gotPair = true }; return gotPair && shownCode != nil }
    try check(shownCode?.phone == "Test Phone" && link.status == .pairing(phone: "Test Phone"), "the Mac shows the code with the phone's name")
    let code = shownCode!.code
    phone.send(.code(code == "0000" ? "0001" : "0000"))
    try linkPump("denied") { phone.take { $0 == .denied(left: 4) } != nil }
    phone.send(.code(code))
    var token = "", epoch: UInt32 = 0
    try linkPump("paired and welcome") {
        if case .paired(let t)? = phone.take({ if case .paired = $0 { true } else { false } }) { token = t }
        if case .welcome(_, _, _, let e)? = phone.take({ if case .welcome = $0 { true } else { false } }) { epoch = UInt32(e) }
        return !token.isEmpty && epoch != 0
    }
    try check(shownCode == nil, "the code is hidden once paired")
    try linkPump("paired event") { pairedName != nil }
    try check(pairedName == "Test Phone", "the pairing window is told the phone paired")
    try linkPump("connected") { link.status == .connected(phone: "Test Phone") }
    try check(link.store.phone(id: phoneId)?.token == token && link.hasPairedPhones, "the pairing is stored")
    try check(rig.live.engine.epoch == epoch && rig.live.mirrorEnabled, "the live-ink epoch is the welcome's")
    try linkPump("first target") { phone.take { $0 == .target(nil) } != nil }

    // Clock: the Mac pings and learns the offset (the phone's clock is 1000 ms ahead).
    try linkPump("clock offset", timeout: 5) { link.status == .connected(phone: "Test Phone") && rig.live.mirrorEnabled && abs((rig.live.engine.clockOffset ?? 0) - phone.clockOffsetMs) < 5 }

    // Sync a fixture note.
    let source = try PhoneNote(dir: rig.dir, title: "Synced note")
    let v1 = try source.export()
    let digest1 = try source.note.syncDigest().digest
    phone.send(.notes([NoteAnnounce(id: source.noteId, seq: Int64(v1.seq), title: "Synced note", digest: digest1)]))
    try linkPump("want") { phone.take { isWant($0, source.noteId) } != nil }
    let (o1, p1) = try offer(for: v1.file, id: source.noteId, seq: v1.seq, xfer: 1)
    phone.send(.file(o1))
    for (i, piece) in p1.enumerated() { phone.sendRaw(LinkFrameDecoder.fileChunk(xfer: 1, index: UInt32(i), data: piece)) }
    phone.send(.fileEnd(xfer: 1))
    try linkPump("have") { phone.take { isHave($0, source.noteId, seq: v1.seq) } != nil }
    try check(model.notes.contains { $0.id == source.noteId } && workspace.sidebar.contains { $0.notes.contains { $0.id == source.noteId } }, "the synced note is in the library and the sidebar")
    try check((try? FileManager.default.contentsOfDirectory(atPath: rig.model.folder.appendingPathComponent(".incoming-link").path))?.isEmpty ?? true, "staging area is empty")

    // Follow phone: viewing opens it.
    phone.send(.viewing(source.noteId))
    try linkPump("follow") { workspace.active == source.noteId && model.shownNote == source.noteId && model.drawing?.sheetId != nil }
    try linkPump("target for the copy") { phone.take { isTarget($0, note: source.noteId, writable: true) } != nil }
    try check(link.follow && workspace.active == source.noteId, "Follow phone opened the note")
    // With Follow off the note is not opened; back on, it is.
    workspace.closeNote()
    link.setFollow(false)
    phone.send(.viewing(nil)); phone.send(.viewing(source.noteId))
    try linkPump("viewing seen") { link.viewing == source.noteId }
    try check(workspace.active == nil, "Follow phone off: the note stays closed")
    link.setFollow(true)
    phone.send(.viewing(source.noteId))
    try linkPump("follow again") { workspace.active == source.noteId && model.shownNote == source.noteId && model.drawing?.sheetId != nil }
    rig.live.syncTarget(); rig.engine.waitIdle()

    // Mirror a stroke live over the socket. The frames carry the phone's clock in sent_ms.
    let strokeId = newId()
    var view = rig.viewport; view.left = 0
    let plan = try ReplayGenerator.plan(kind: .pen, noteId: source.noteId, sheetId: source.sheetId, epoch: epoch, view: view, strokeId: strokeId)
    for step in previewSteps(plan) {
        guard var frame = step.preview else { continue }
        frame.sentMs = UInt64(phone.phoneNowMs)
        phone.sendCore(try encodePreviewFrame(frame: frame))
        Thread.sleep(forTimeInterval: 0.002)
    }
    try linkPump("mirrored stroke") { rig.engine.currentFrame.strokes.contains { $0.id == strokeId } }
    try check(model.drawing?.strokes.isEmpty == true, "mirror over the socket: nothing written")
    try check(inkPixels(try rig.render()) > 500, "mirror over the socket: ink on screen")
    let taken = rig.engine.take()
    try rig.renderer.render(model.drawing, wet: taken.frame, viewport: rig.viewport, dark: false, target: rig.texture,
                            stage: rig.engine.stageSink(taken.times, sent: taken.sent))
    let latency = rig.engine.phoneLatency.summary()
    // The upper bound is wall-clock: a shared CI machine with no real display misses it, so it is judged on a developer Mac only.
    let slowHost = ProcessInfo.processInfo.environment["CI"] != nil
    try check(latency.count > 0 && latency.p50 > -5 && (latency.p50 < 1000 || slowHost), "phone pump to Mac presented is measured and plausible (n=\(latency.count), p50 \(latency.p50) ms)")
    link.logLatency("check")

    // The newer copy lands: swap, no doubled ink.
    try source.addStroke(id: strokeId, channels: plan.channels, brush: Brush(family: .pen, size: .medium, colour: .blue))
    let v2 = try source.export()
    let digest2 = try source.note.syncDigest().digest
    phone.send(.notes([NoteAnnounce(id: source.noteId, seq: Int64(v2.seq), title: "", digest: digest2)]))
    try linkPump("want v2") { phone.take { isWant($0, source.noteId) } != nil }
    let (o2, p2) = try offer(for: v2.file, id: source.noteId, seq: v2.seq, xfer: 2)
    phone.send(.file(o2))
    for (i, piece) in p2.enumerated() { phone.sendRaw(LinkFrameDecoder.fileChunk(xfer: 2, index: UInt32(i), data: piece)) }
    var both = 0
    phone.send(.fileEnd(xfer: 2))
    try linkPump("swap over the socket") {
        let inDrawing = !(model.drawing?.strokes.isEmpty ?? true), wet = rig.engine.currentFrame.strokes.contains { $0.id == strokeId }
        if inDrawing && wet { both += 1 }
        return inDrawing && !wet
    }
    try check(both == 0 && model.drawing?.strokes.count == 1, "the copy replaced the preview with no doubled ink")
    try linkPump("have v2") { phone.take { isHave($0, source.noteId, seq: v2.seq) } != nil }

    // Tablet Stream: the pad opens, the Mac makes a note, the phone draws into it.
    // A phone note is writable on the Mac now, so with it open the pad would write into it: close it so the pad makes a note.
    workspace.closeNote()
    phone.send(.pad(on: true))
    var target: TargetInfo?
    try linkPump("stream target") {
        if case .target(let t)? = phone.take({ if case .target(let t) = $0 { t?.writable == true } else { false } }) { target = t }
        return target != nil
    }
    guard let target else { return }
    try check(workspace.active == target.note && model.isWritable(target.note), "pad on: a Mac-created note is open and writable")
    let relative = try ReplayGenerator.plan(kind: .pen, noteId: target.note, sheetId: target.sheet, epoch: epoch, view: rig.viewport)
    for step in relative.steps {
        if var frame = step.preview {
            frame.sentMs = UInt64(phone.phoneNowMs)
            phone.sendCore(try encodePreviewFrame(frame: frame))
        }
        if let commit = step.commit { for chunk in try encodeStrokeCommit(commit: commit) { phone.sendCore(chunk) } }
        Thread.sleep(forTimeInterval: 0.002)
    }
    try linkPump("stream stroke saved") { rig.engine.stats.commitsSaved == 1 }
    try check(model.drawing?.strokes.count == 1 && rig.engine.currentFrame.strokes.isEmpty, "Stream: the stroke is drawn in the Mac note and its preview is gone")
    let macNote = target.note
    try model.open(id: macNote)
    try check(model.drawing?.strokes.count == 1, "Stream: the stroke is on disk in the Mac note")
    phone.send(.pad(on: false))

    // A second connection from the same phone replaces the first.
    let phone2 = FakePhone(port: port)
    phone2.send(.hello(device: "Test Phone", phoneId: phoneId, token: token, v: wireLimits().version))
    try linkPump("replacement welcome") { phone2.take({ if case .welcome = $0 { true } else { false } }) != nil }
    try linkPump("old connection closed") { phone.closed }
    try check(link.status == .connected(phone: "Test Phone"), "still one connected phone")
    // Dropping it recovers to waiting; mirror is off and previews are cleared; reconnecting with the token just works.
    phone2.close()
    try linkPump("disconnect") { link.status == .waiting(port: port) && !rig.live.mirrorEnabled }
    rig.engine.waitIdle()
    try check(rig.engine.currentFrame.isEmpty, "disconnect clears the live layer")
    let phone3 = FakePhone(port: port)
    phone3.send(.hello(device: "Test Phone", phoneId: phoneId, token: token, v: wireLimits().version))
    try linkPump("reconnect") { phone3.take({ if case .welcome = $0 { true } else { false } }) != nil }
    // A hostile peer: bad length closes it, the others are unaffected.
    let hostile = FakePhone(port: port)
    hostile.sendRaw(Data([0xff, 0xff, 0xff, 0xff, 1]))
    try linkPump("hostile closed") { hostile.closed }
    try check(!phone3.closed && link.status == .connected(phone: "Test Phone"), "a hostile connection does not disturb the paired one")
    // Forget: the phone is told, and its old token no longer works.
    link.forget(phoneId: phoneId)
    try linkPump("bye unpaired") { phone3.take { $0 == .bye(reason: "unpaired") } != nil }
    try linkPump("closed after forget") { phone3.closed }
    try check(!link.hasPairedPhones, "forgotten")
    let phone4 = FakePhone(port: port)
    phone4.send(.hello(device: "Test Phone", phoneId: phoneId, token: token, v: wireLimits().version))
    try linkPump("pair again") { phone4.take { $0 == .pairRequest } != nil }
    // Link off: the phone is told and the listener goes away.
    link.setEnabled(false)
    try linkPump("bye link off") { phone4.take { $0 == .bye(reason: "link off") } != nil || phone4.closed }
    try linkPump("listener closed") { link.port == nil && link.status == .off }
    let refused = FakePhone(port: port)
    try linkPump("no listener", timeout: 5) { refused.refused || refused.closed }
    link.setEnabled(true)
    try linkPump("listening again") { link.port != nil }
    try check(link.enabled, "link back on")
}
