import CoreGraphics
import CryptoKit
import Foundation
import SyncrCore
import SyncrMacKit

// What the phone link checks share: the session rig (a `LinkSession` with no socket), a phone's note and the framing helpers.

func linkTemp() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("syncr-link-" + UUID().uuidString) }

@MainActor func linkPump(_ what: String, timeout: Double = 15, until condition: () -> Bool) throws {
    try spinMainLoop(what, timeout: timeout, until: condition)
}

func frames(_ data: Data) throws -> [LinkFrame] {
    var d = LinkFrameDecoder(); d.append(data)
    var out: [LinkFrame] = []
    while let f = try d.next() { out.append(f) }
    return out
}

private func controls(_ data: Data) -> [LinkControl] {
    ((try? frames(data)) ?? []).compactMap { if case .control(let c) = $0 { c } else { nil } }
}

/// A framed message of any kind with an arbitrary body.
func rawFrame(kind: UInt8, _ body: Data) -> Data { LinkFrameDecoder.frame(core: Data([kind]) + body) }

func sha256Hex(_ data: Data) -> String { Data(SHA256.hash(data: data)).hex }


// MARK: - Session rig (no socket)

/// Drives one `LinkSession` synchronously: a recording `IO`, an event sink with canned answers, a manual clock.
final class SessionRig: @unchecked Sendable {
    let dir: URL
    let store: PairedPhoneStore
    var session: LinkSession!
    var now: UInt64 = 5_000_000_000
    var sent = Data()
    var closed = false
    var live: [Data] = []
    var resetEpochs: [UInt32] = []
    var resetKeys: [UInt64] = []
    /// Datagrams the session handed to the live ink inbox (key included), as they came.
    var datagrams: [Data] = []
    var events: [String] = []
    var codes: [(phone: String, code: String)] = []
    var codeEnds = 0
    var clocks: [ClockSync] = []
    var viewing: [String?] = []
    var pad: [Bool] = []
    var notesSeen: [[NoteAnnounce]] = []
    var exportBases: [[String: String]?] = []
    var headsAnswer: [String: String] = [:]
    var exportAnswer: (String) -> ExportOutcome = { _ in .refused("none") }
    var haveDiffers = false
    var pushRefused: [String] = []
    var penOn = false
    var logs: [String] = []
    var wantAnswer: ([NoteAnnounce]) -> [String] = { $0.map(\.id) }
    var installAnswer: (FileOffer, URL) -> InstallOutcome = { _, _ in .installed(seq: 1) }
    /// While set, the host does not answer an install (the merge is still running); `releaseInstall` answers it.
    var holdInstall = false
    var heldInstall: (@Sendable (InstallOutcome) -> Void)?
    var heldAnswer: InstallOutcome?
    func releaseInstall() { if let reply = heldInstall, let answer = heldAnswer { heldInstall = nil; heldAnswer = nil; reply(answer) } }
    var installed: [(FileOffer, Int)] = []
    let phoneId = "0123456789abcdef0123456789abcdef"
    var macId = "fedcba9876543210fedcba9876543210"

    var controls: [LinkControl] { controlsList(sent) }
    var pings: [(id: Int64, at: Int64)] { controls.compactMap { if case .ping(let id, let at) = $0 { (id, at) } else { nil } } }
    func lastPing() throws -> (id: Int64, at: Int64) {
        guard let ping = pings.last else { throw CheckFailure(description: "the Mac sent no ping") }
        return ping
    }
    /// What the Mac's welcome said it will do; nil before one.
    var welcomeSaid: (keep: Bool, ptime: Bool, tools: Bool)? {
        for c in controls { if case .welcome(_, _, _, _, _, _, let keep, let ptime, let tools) = c { return (keep, ptime, tools) } }
        return nil
    }

    var resends: [(String, UInt32)] = []
    var resendPlacements: [[Double]?] = []
    var padModes: [(local: Bool, aspect: Double, read: Bool)] = []
    var scrolls: [(dx: Double, dy: Double, zoom: Double)] = []
    var frames: [CGRect] = []
    var pointerModes: [(Int, Bool)] = []
    var pointerPackets: [PointerPacket] = []
    /// A message handed up that no field above records (a check then fails on it by name).
    var handedUpOther: [LinkMessage] = []
    var toolMessages: [PadToolMessage] = []
    var paths: [PadPath] = []
    var histories: [Bool] = []

    /// Live frames go here too, on whatever thread `run` delivers them (the bulk check times them).
    var onLive: (@Sendable (Data) -> Void)?

    init(store: PairedPhoneStore? = nil, epoch: UInt32 = 7, dir: URL? = nil, udp: (port: UInt16, key: UInt64)? = nil, bluetooth: UUID? = nil,
         run: ((@escaping @Sendable () -> Void) -> Void)? = nil, files: ((@escaping @Sendable () -> Void) -> Void)? = nil,
         diskWrite: (@Sendable (FileHandle, Data) throws -> Void)? = nil, pointer: ((LinkSession, PointerPacket) -> Void)? = nil) {
        let d = dir ?? linkTemp()
        self.dir = d
        self.store = store ?? PairedPhoneStore(folder: d.appendingPathComponent("state"))
        session = LinkSession(config: .init(macName: "Test Mac", macId: macId, epoch: epoch, stagingDir: d.appendingPathComponent("staging"),
                                            udpPort: udp?.port, udpKey: udp?.key ?? 0),
                              store: self.store, io: LinkSession.IO(
            send: { [unowned self] in sent.append($0) },
            close: { [unowned self] in closed = true },
            liveReceive: { [unowned self] data, _ in live.append(data); onLive?(data) },
            liveReset: { [unowned self] epoch, key in resetEpochs.append(epoch); resetKeys.append(key); events.append("reset") },
            liveDatagram: { [unowned self] data, _ in datagrams.append(data) },
            bluetoothOpen: bluetooth.map { service in { service } },
            run: run ?? { $0() }, sendBulk: nil, penActive: { [unowned self] in penOn },
            expectResend: { [unowned self] id, rev, vp in resends.append((id, rev)); resendPlacements.append(vp) }, files: files,
            diskWrite: diskWrite ?? { try $0.write(contentsOf: $1) },
            pointer: pointer ?? { [unowned self] _, packet in pointerPackets.append(packet) },
            now: { [unowned self] in now }))
        session.events = { [unowned self] in receive($0) }
        session.start(atNs: now)
    }
    deinit { try? FileManager.default.removeItem(at: dir) }

    var stagingFiles: [String] { (try? FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("staging").path)) ?? [] }

    func feed(_ c: LinkControl) { session.receive(.control(c), at: now) }
    func feed(_ f: LinkFrame) { session.receive(f, at: now) }
    func tick(after seconds: Double) { now += UInt64(seconds * 1e9); session.tick(atNs: now) }
    func hello(token: String? = nil, v: Int = 0, device: String? = "Galaxy S23 Ultra", delta: Bool = false, push: Bool = false, keep: Bool = false, ptime: Bool = false, tools: Bool = false) {
        feed(.hello(device: device ?? "", phoneId: phoneId, token: token, v: Int32(v), delta: delta, push: push, keep: keep, ptime: ptime, tools: tools))
    }
    func clearSent() { sent = Data() }
    func controlsOffer() -> FileOffer? { for c in controls { if case .file(let o) = c { return o } }; return nil }

    /// Pairs and welcomes through the normal path. Returns the token.
    @discardableResult func welcome(v: Int = 0, delta: Bool = false, push: Bool = false, ptime: Bool = false, tools: Bool = false) throws -> String {
        hello(v: v, delta: delta, push: push, ptime: ptime, tools: tools)
        let code = codes.last?.code ?? ""
        feed(.code(code))
        guard case .paired(let token)? = controls.first(where: { if case .paired = $0 { true } else { false } }) else {
            throw CheckFailure(description: "pairing did not complete")
        }
        return token
    }

    /// The event stream: every event the session emits is recorded in the field it always had, and a request is answered from the canned answers.
    func receive(_ event: LinkEvent) {
        switch event {
        case .needsCode(_, let phone, let code): codes.append((phone, code)); events.append("code")
        case .codeEnded: codeEnds += 1
        case .welcomed: events.append("welcomed")
        case .notes(_, let notes, let reply): notesSeen.append(notes); reply(wantAnswer(notes))
        case .export(_, let id, let base, let reply): exportBases.append(base); reply(exportAnswer(id))
        case .heads(_, _, let reply): reply(headsAnswer)
        case .have(_, _, _, let reply): reply(haveDiffers)
        case .install(_, let offer, let file, let reply):
            installed.append((offer, (try? Data(contentsOf: file).count) ?? -1))
            if holdInstall { heldInstall = reply; heldAnswer = installAnswer(offer, file); return }
            reply(installAnswer(offer, file))
        case .pushRefused(_, let id): pushRefused.append(id)
        case .clock(_, let clock): clocks.append(clock)
        case .closed: events.append("closed")
        case .log(let line): logs.append(line)
        case .message(_, let message):
            switch message {
            case .viewing(let id): viewing.append(id)
            case .pad(let on): pad.append(on)
            case .padMode(let local, let aspect, let read): padModes.append((local, aspect, read))
            case .scroll(let dx, let dy, let zoom): scrolls.append((dx, dy, zoom))
            case .frame(let rect): frames.append(CGRect(rect))
            case .tool(let tool): toolMessages.append(tool)
            case .path(let path): paths.append(path)
            case .history(let redo): histories.append(redo)
            case .pointerMode(let version, let on): pointerModes.append((Int(version), on))
            default: handedUpOther.append(message)
            }
        }
    }
}

private func controlsList(_ data: Data) -> [LinkControl] { controls(data) }

// MARK: - A phone's note, as the phone would export it

final class PhoneNote {
    let dir: URL
    let library: SyncrLibrary
    let note: Note
    let noteId: String
    let sheetId: String
    let sheetOp: String
    private var exports = 0

    init(dir: URL, title: String, noteId: String = newId()) throws {
        self.dir = dir
        self.noteId = noteId
        library = try openLibrary(rootPath: dir.appendingPathComponent("phone-\(UUID().uuidString)").path)
        sheetId = newId()
        let first = newId()
        _ = try library.createNote(request: CreateNoteRequest(operationId: first, noteId: noteId, firstSheetId: sheetId, title: title, notebook: "Phone", kind: .note))
        note = try library.openNote(noteId: noteId)
        sheetOp = try note.snapshot().sheets.first!.creationOperationId
    }
    deinit { try? note.closeNote() }

    func addStroke(id: String, channels: SampleChannels, brush: Brush) throws {
        _ = try note.submit(command: Command(operationId: newId(), dependencies: [sheetOp],
            body: .marks(mutations: [.addStroke(markId: id, sheetId: sheetId, samples: try encodeSamples(channels: channels), brush: brush)])))
    }
    func deleteStroke(id: String) throws {
        let head = try note.snapshot().strokes.first { $0.id == id }!.head.operationId
        _ = try note.submit(command: Command(operationId: newId(), dependencies: [head],
            body: .marks(mutations: [.deleteStroke(markId: id, base: .operation(operationId: head))])))
    }
    func rename(_ title: String) throws {
        let head = try note.snapshot().metadataHead
        let base: Base = head.confirmedRevision.map { .confirmed(revision: $0) } ?? .operation(operationId: head.operationId)
        _ = try note.submit(command: Command(operationId: newId(), dependencies: [head.operationId], body: .renameNote(title: title, base: base)))
    }
    func export() throws -> (file: URL, seq: UInt64) {
        exports += 1
        let file = dir.appendingPathComponent("\(noteId)-export-\(exports).syncr")
        _ = try note.exportCopy(destinationPath: file.path)
        return (file, try note.snapshot().localSequence)
    }
}

func offer(for file: URL, id: String, seq: UInt64, xfer: UInt32, chunkSize: Int = 30_000) throws -> (FileOffer, [Data]) {
    let bytes = try Data(contentsOf: file)
    let pieces = stride(from: 0, to: bytes.count, by: chunkSize).map { bytes.subdata(in: $0..<min(bytes.count, $0 + chunkSize)) }
    let hash = sha256Hex(bytes)
    return (FileOffer(xfer: Int64(xfer), id: id, seq: Int64(seq), size: Int64(bytes.count), sha256: hash, chunks: Int64(pieces.count)), pieces)
}

func send(_ rig: SessionRig, _ offer: FileOffer, _ pieces: [Data], end: Bool = true) {
    rig.feed(.file(offer))
    for (i, p) in pieces.enumerated() { rig.feed(.fileChunk(xfer: UInt32(offer.xfer), index: UInt32(i), data: p)) }
    if end { rig.feed(.fileEnd(xfer: offer.xfer)) }
}
