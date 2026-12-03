import CryptoKit
import Foundation
import os
import SyncrCore

// The protocol logic of one phone connection: hello and pairing (3.1), clock (3.2), note transfer
// (3.3) and the pass-through of live frames, viewing and pad messages. No sockets and no UI: bytes
// arrive as decoded frames, replies leave through `IO`, and anything that needs the library or the
// window goes up as a `LinkEvent` through one sink. All of it runs on one serial executor (the connection's
// queue in the app, the caller's thread in checks), so its state is not locked; what other threads read (`Peer`) is.

package enum InstallOutcome: Equatable, Sendable {
    /// A delta merged but left the note short of the phone's (rejected operations, or fewer from some author): ask for the whole note.
    case deltaShort
    /// `digest` and `ops` describe the Mac's operation set afterwards; they go to v1 phones only. `rejected`: operations of the
    /// phone's that did not apply (saved as conflicts). `nothingNew`: none applied and some were rejected, so asking for this
    /// operation set again would change nothing.
    case installed(seq: UInt64, digest: String? = nil, ops: UInt64? = nil, rejected: Int = 0, nothingNew: Bool = false)
    /// The Mac already holds this sequence or a newer one.
    case current(seq: UInt64)
    case refused(String)
}

/// What the Mac has ready to send when the phone wants a note (link v1).
package enum ExportOutcome: Sendable {
    /// A staged copy. The session deletes `file` when the transfer ends.
    /// `heads` is what the Mac held per author when it exported: the phone holds exactly that once it reports the same digest.
    case file(url: URL, size: UInt64, sha256: String, seq: UInt64, digest: String, delta: Bool, heads: [String: String] = [:])
    case refused(String)
}

/// Everything a session tells the app, as one stream (deepen-link-v2 R.1). Called on the session executor; the app's sink decides
/// where each goes. Requests that need an answer carry their reply (any thread).
package enum LinkEvent: Sendable {
    /// Four digits to show for `phoneName`: hop to main to draw them.
    case needsCode(LinkSession, phoneName: String, code: String)
    case codeEnded(LinkSession)
    case welcomed(LinkSession)
    /// The phone's note list. Reply with the IDs to fetch. (A v1 phone's Recently deleted is by then in `session.peerTrash`.)
    case notes(LinkSession, [NoteAnnounce], reply: @Sendable ([String]) -> Void)
    /// v1: the phone wants this note. Stage a copy of it, or just the operations newer than `base` (the newest operation the phone
    /// holds per author) when that is smaller, and reply.
    case export(LinkSession, id: String, base: [String: String]?, reply: @Sendable (ExportOutcome) -> Void)
    /// Delta sync: the newest operation ID per author the Mac holds for this note (empty when it has none).
    case heads(LinkSession, id: String, reply: @Sendable ([String: String]) -> Void)
    /// v1: the phone installed a note and reports its operation set. Reply true if the Mac still differs and should ask for it.
    case have(LinkSession, id: String, digest: String, reply: @Sendable (Bool) -> Void)
    /// A verified file is staged at `file`. Install it and reply. The session deletes the file afterwards.
    case install(LinkSession, offer: FileOffer, file: URL, reply: @Sendable (InstallOutcome) -> Void)
    /// A delta the Mac pushed unasked was refused: the note must be announced the ordinary way.
    case pushRefused(LinkSession, id: String)
    case clock(LinkSession, ClockSync)
    /// The session is over. The sink untracks it before it hops.
    case closed(LinkSession)
    /// A message the session does not act on itself, as the core decoded it (`LinkSession.handle` says which ones come here).
    case message(LinkSession, LinkMessage)
    /// One log line. Safe from any thread: the sink does not hop for it.
    case log(String)
}

package final class LinkSession: @unchecked Sendable {
    enum Phase: Equatable { case awaitingHello, pairing, ready, closed }

    package struct Config: Sendable {
        var macName: String
        var macId: String
        var epoch: UInt32
        /// Hidden folder inside the library for partial transfers.
        var stagingDir: URL
        /// Where this connection's preview frames may also arrive as datagrams, and the key they start with. nil: none.
        var udpPort: UInt16? = nil
        var udpKey: UInt64 = 0
        /// What note sync remembers across connections (operation sets whose copy gained nothing); the app shares one.
        var memory = SyncMemory()
        package init(macName: String, macId: String, epoch: UInt32,
                     stagingDir: URL, udpPort: UInt16? = nil, udpKey: UInt64 = 0, memory: SyncMemory = SyncMemory()) {
            self.macName = macName; self.macId = macId; self.epoch = epoch; self.stagingDir = stagingDir; self.udpPort = udpPort; self.udpKey = udpKey
            self.memory = memory
        }
    }

    package struct IO: @unchecked Sendable {
        /// Framed bytes for the socket.
        var send: (Data) -> Void
        /// Flush what was sent, then close.
        var close: () -> Void
        /// A preview or stroke-commit message read from the connection (kind byte included) and its receive time.
        var liveReceive: (Data, UInt64) -> Void
        /// A new connection starts: new epoch and datagram key, nothing left over from before. Must have taken effect when it returns.
        var liveReset: (UInt32, UInt64) -> Void
        /// A datagram of this connection's second path, key included, and its receive time. Called on the datagram queue: it goes
        /// straight to the live ink inbox, which puts the two paths' frames in order.
        var liveDatagram: (Data, UInt64) -> Void = { _, _ in }
        /// Bluetooth ink v1: at welcome, starts advertising a Bluetooth service for this connection and returns its UUID (nil: no
        /// Bluetooth carrier, by setting or because it cannot run here). Its payloads go straight to the live ink inbox.
        var bluetoothOpen: (() -> UUID?)? = nil
        /// Runs a block on the session's executor (for replies from other threads).
        var run: (@escaping @Sendable () -> Void) -> Void
        /// Sends one file chunk and calls back when it has left, so control and preview messages queue behind at most one chunk.
        /// nil: no pacing (checks); every chunk is sent at once.
        var sendBulk: ((Data, @escaping @Sendable () -> Void) -> Void)? = nil
        /// True while the phone's pen is writing or hovering. File chunks wait meanwhile; `tick` resumes them.
        var penActive: (() -> Bool)? = nil
        /// A stroke the phone is sending again was begun at this target revision (`stroke_rev`); the stroke's commit follows.
        var expectResend: ((String, UInt32, [Double]?) -> Void)? = nil
        /// Where an incoming file's bytes are written and hashed, in order, off the executor that reads live frames
        /// (remaining-v1 L.5). nil: on the executor (checks).
        var files: ((@escaping @Sendable () -> Void) -> Void)? = nil
        /// Writes one chunk of an incoming file (checks slow it down).
        var diskWrite: @Sendable (FileHandle, Data) throws -> Void = { try $0.write(contentsOf: $1) }
        /// A trackpad packet from this session, on the session's executor: straight to the injector, with no hop to the main thread
        /// (deepen-link-v2 T.2). nil: packets are ignored.
        var pointer: ((LinkSession, PointerPacket) -> Void)? = nil
        /// The clock (`monotonicNs`): read only when a ping leaves, so the welcome ping is stamped when it is sent, not when the hello
        /// that led to it was read (the pairing check between the two is a few ms the clock offset must not count).
        var now: () -> UInt64 = monotonicNs

        package init(send: @escaping (Data) -> Void, close: @escaping () -> Void, liveReceive: @escaping (Data, UInt64) -> Void,
                     liveReset: @escaping (UInt32, UInt64) -> Void, liveDatagram: @escaping (Data, UInt64) -> Void = { _, _ in },
                     bluetoothOpen: (() -> UUID?)? = nil, run: @escaping (@escaping @Sendable () -> Void) -> Void,
                     sendBulk: ((Data, @escaping @Sendable () -> Void) -> Void)? = nil, penActive: (() -> Bool)? = nil,
                     expectResend: ((String, UInt32, [Double]?) -> Void)? = nil, files: ((@escaping @Sendable () -> Void) -> Void)? = nil,
                     diskWrite: @escaping @Sendable (FileHandle, Data) throws -> Void = { try $0.write(contentsOf: $1) },
                     pointer: ((LinkSession, PointerPacket) -> Void)? = nil, now: @escaping () -> UInt64 = monotonicNs) {
            self.send = send; self.close = close; self.liveReceive = liveReceive; self.liveReset = liveReset; self.liveDatagram = liveDatagram
            self.bluetoothOpen = bluetoothOpen; self.run = run; self.sendBulk = sendBulk; self.penActive = penActive
            self.expectResend = expectResend; self.files = files; self.diskWrite = diskWrite; self.pointer = pointer; self.now = now
        }
    }

    /// A transfer small enough to go while the pen is writing (latency-v1 T.3); a larger one waits for the pen to rest.
    static let smallTransfer: UInt64 = LinkLimits.timings.macSmallTransferBytes

    /// The file being sent to the phone: its read position and whether `file_end` has gone. Which note, why, and when to give up on
    /// it is the plan's.
    private struct Outgoing {
        let offer: FileOffer
        let file: URL
        let handle: FileHandle
        var nextIndex: Int64 = 0
        var ended = false
    }

    /// A file staged by an export the plan has not yet offered.
    private struct Staged {
        let file: URL
        let handle: FileHandle
    }

    /// An incoming file. The plan judges its chunks and end. `hasher`, `failed` and the handle's writes are touched only inside
    /// `onFiles` blocks; `reported` and `received` only on the executor.
    private final class Transfer: @unchecked Sendable {
        let offer: FileOffer
        let file: URL
        let handle: FileHandle
        var hasher = SHA256()
        var failed = false
        /// This file has been given up: the plan knows, and what was staged is going (executor only).
        var reported = false
        /// Bytes taken, for the line an aborted transfer leaves in the log (executor only).
        var received: Int64 = 0
        init(offer: FileOffer, file: URL, handle: FileHandle) { self.offer = offer; self.file = file; self.handle = handle }
    }

    /// Bytes of incoming chunks handed to `IO.files` and not yet written. The connection stops reading while it is over
    /// `maxFileBacklog`, so a slow disk slows the phone down instead of filling memory.
    private let backlog = OSAllocatedUnfairLock(initialState: UInt64(0))
    package var fileBacklog: UInt64 { backlog.withLock { $0 } }
    package static let maxFileBacklog: UInt64 = LinkLimits.timings.receiveBacklogBytes

    /// Runs `block` where file bytes go: `IO.files` in order, or right here.
    private func onFiles(_ block: @escaping @Sendable () -> Void) {
        if let files = io.files { files(block) } else { block() }
    }

    private struct Pairing { var code: String; var expiresNs: UInt64; var failures = 0 }

    let config: Config
    private let store: PairedPhoneStore
    private let io: IO
    /// Where every event goes (deepen-link-v2 R.1). nil: nothing listens, and a request gets its fallback answer.
    package var events: (@Sendable (LinkEvent) -> Void)?

    /// What other threads read of a session (the app reads it on the main thread). Written on the executor.
    private struct Peer: Sendable {
        var phoneId: String?
        var name = "Phone"
        var features: LinkFeatures?
        var trash: Set<String> = []
        var bluetoothService: UUID?
    }
    private let peer = OSAllocatedUnfairLock(initialState: Peer())

    private(set) var phase: Phase = .awaitingHello
    private(set) var phoneId: String? {
        get { peer.withLock { $0.phoneId } }
        set { peer.withLock { $0.phoneId = newValue } }
    }
    private(set) var phoneName: String {
        get { peer.withLock { $0.name } }
        set { peer.withLock { $0.name = newValue } }
    }
    /// The clock offset as of the last pong (the samples live in `watch`).
    private(set) var clock = ClockSync()
    private var pairing: Pairing?
    private var lastInboundNs: UInt64 = 0
    private var lastFileInboundNs: UInt64 = 0
    /// The core's dead-link watch for this connection (pings, silence limits, the clock window): made again at `start`.
    private var watch = LinkWatch(role: .mac, nowMs: 0)
    /// The core's plan for note sync: which note to ask for, announce and send, and when to give up. This session carries out what
    /// it says (see "Note sync" below). Not private for one check, which has to make the plan and the session disagree.
    package let plan: SyncPlan
    /// The incoming file whose chunks are arriving, and the one whose chunks are all in (being hashed, then merged).
    private var transfer: Transfer?
    private var verifying: Transfer?
    /// What this connection carries, as the core judged it from the phone's hello (`negotiate`); nil before one.
    private(set) var features: LinkFeatures? {
        get { peer.withLock { $0.features } }
        set { peer.withLock { $0.features = newValue } }
    }
    package var peerVersion: Int { Int(features?.version ?? 0) }
    /// The phone can send and merge deltas.
    package var peerDelta: Bool { features?.delta == true }
    /// The phone also takes a delta nobody asked for (latency-v1 T.3).
    package var peerPush: Bool { features?.push == true }
    /// The phone keeps pad strokes until confirmed (link K.4): the Mac confirms each one by ID.
    package var peerKeep: Bool { features?.keep == true }
    /// The phone stamps pointer packets with its clock (`ptime`), so the Mac can tell how late one is (remaining-v1 P.2).
    package var peerPointerTime: Bool { features?.ptime == true }
    /// Both sides speak `tools` (tablet-tools-v1): the phone sent it in hello, so the Mac says it in welcome.
    package var peerTools: Bool { features?.tools == true }
    /// Why the session ended, for the one line it leaves in the log.
    private var cause = "io"
    /// A pad or pointer session is open: a quiet link is then caught in seconds, not tens of seconds.
    private var padOpen = false
    private var pointerOpen = false
    /// The phone's Recently deleted, from its last `notes` message (v1).
    private(set) var peerTrash: Set<String> {
        get { peer.withLock { $0.trash } }
        set { peer.withLock { $0.trash = newValue } }
    }
    private var outgoing: Outgoing?
    private var staged: [UInt64: Staged] = [:]
    private var chunkInFlight = false
    private var nowNs: UInt64 = 0

    package init(config: Config, store: PairedPhoneStore, io: IO) {
        self.config = config; self.store = store; self.io = io
        plan = SyncPlan(role: .mac, memory: config.memory)
    }

    package var isReady: Bool { phase == .ready }
    /// A phone's file is arriving, being checked or being merged.
    package var transferInProgress: Bool { plan.receiving() }

    package func start(atNs ns: UInt64) { lastInboundNs = ns; watch = LinkWatch(role: .mac, nowMs: ns / 1_000_000) }

    // MARK: Input

    /// A framing or parsing error: the connection cannot be trusted any further.
    func protocolError(_ error: Error) { log("protocol error: \(error)"); cause = "protocol"; shutdown(bye: nil) }

    package func receive(_ frame: LinkFrame, at ns: UInt64) {
        guard phase != .closed else { return }
        lastInboundNs = ns; nowNs = ns
        switch frame {
        case .preview(let bytes), .strokeCommit(let bytes):
            guard phase == .ready else { log("live frame before welcome"); shutdown(bye: nil); return }
            io.liveReceive(bytes, ns)
        case .fileChunk(let xfer, let index, let data):
            guard phase == .ready else { log("file chunk before welcome"); shutdown(bye: nil); return }
            lastFileInboundNs = ns
            receiveChunk(xfer: xfer, index: index, data: data)
        case .control(let control):
            handle(control, at: ns)
        case .ignored: break  // a type this build does not know: nothing to do
        }
    }

    /// The one place every message a phone can send is sorted (deepen-link-v2 R.3), with no `default`: a new `LinkMessage` variant does
    /// not build until it is put under one of the three headings. Each case either (1) is acted on here, (2) goes up as
    /// `.message` for the app, after the checks that belong to the session (version, `tools`, a valid ID), or (3) is not something a
    /// phone sends: logged once per kind and ignored. Before welcome only hello, code and bye are read.
    private func handle(_ control: LinkControl, at ns: UInt64) {
        if phase != .ready { guard Self.opening(control) else { return } }
        switch control {
        // 1. Handled by the session.
        case .hello(let device, let id, let token, let v, let delta, let push, let keep, let ptime, let tools): receiveHello(v: Int(v), device: device, phoneId: id, token: token, delta: delta, push: push, keep: keep, ptime: ptime, tools: tools, at: ns)
        case .code(let code): receiveCode(code, at: ns)
        case .bye: cause = "bye"; shutdown(bye: nil)
        case .ping(let id, let at): send(.pong(id: id, at: at, now: Int64(ns / 1_000_000), gotUs: Int64(ns / 1_000), nowUs: Int64(ns / 1_000)))
        case .pong(let id, _, let now, let gotUs, let nowUs): receivePong(id: UInt64(id), remoteNow: UInt64(now), gotUs: gotUs, nowUs: nowUs, at: ns)
        case .notes(let list, let trash): receiveNotes(list, trash: trash)
        case .want(let ids, let base): receiveWant(ids, base: base)
        case .have(let id, let seq, let digest, _): receiveHave(id: id, seq: seq, digest: digest)
        case .fileError(let xfer, let id, let reason): receiveFileError(xfer: xfer, id: id, reason: reason)
        case .file(let offer): receiveFile(offer)
        case .fileEnd(let xfer): receiveFileEnd(xfer: xfer)
        case .strokeRev(let id, let rev, let vp): if peerKeep { io.expectResend?(id, UInt32(clamping: rev), vp) }
        case .pointer(let seq, let dx, let dy, let sx, let sy, let buttons, let click, let scrollEnd, let ts):
            if peerVersion >= 1 {
                io.pointer?(self, placed(PointerPacket(seq: seq, dx: dx, dy: dy, sx: sx, sy: sy, buttons: buttons, click: click, scrollEnd: scrollEnd, ts: ts), decodedNs: ns))
            }
        // 2. Handed to the app.
        case .viewing(let id): if id == nil || LinkIds.valid(id!) { emit(.message(self, control)) }
        case .pointerMode(_, let on): if peerVersion >= 1 { pointerOpen = on; emit(.message(self, control)) }
        case .pad(let on): padOpen = on; emit(.message(self, control))
        case .padMode, .frame: emit(.message(self, control))
        case .scroll: if peerVersion >= 1 { emit(.message(self, control)) }
        case .tool, .path, .history: if peerTools { emit(.message(self, control)) }
        // 3. Not expected from a phone (the Mac's own messages, or sent in the wrong direction).
        case .welcome, .pairRequest, .paired, .denied, .target, .layout, .udp, .bluetooth, .pointerState, .strokeAck: notExpected(control)
        }
    }

    /// The messages a phone may send before it is welcomed.
    private static func opening(_ control: LinkControl) -> Bool {
        if case .hello = control { return true }
        if case .code = control { return true }
        if case .bye = control { return true }
        return false
    }

    /// One line per kind of message and session, with the kind's name and nothing of what it carried.
    private var notExpectedSeen = Set<String>()
    private func notExpected(_ control: LinkControl) {
        let kind = String(String(describing: control).prefix { $0 != "(" })
        if notExpectedSeen.insert(kind).inserted { log("not-expected-from-phone kind=\(kind)") }
    }

    private func emit(_ event: LinkEvent) { events?(event) }

    // MARK: Hello and pairing (3.1)

    private func receiveHello(v: Int, device: String?, phoneId id: String?, token: String?, delta: Bool, push: Bool, keep: Bool, ptime: Bool, tools: Bool = false, at ns: UInt64) {
        guard phase == .awaitingHello else { return }
        watch.helloDone()
        let theirs = LinkOffer(v: Int32(clamping: v), delta: delta, push: push, keep: keep, ptime: ptime, tools: tools)
        guard let agreed = negotiate(mine: linkOffer(version: Int32(LinkLimits.version)), theirs: theirs) else { cause = "version"; shutdown(bye: "version"); return }
        features = agreed
        guard let id, LinkIds.validHex(id, count: 32) else { log("hello without a valid phone_id"); shutdown(bye: nil); return }
        phoneId = id.lowercased()
        phoneName = Self.cleanName(device)
        if let token, let known = store.phone(id: phoneId!), PairedPhoneStore.sameToken(known.token, token) {
            if known.name != phoneName { store.add(PairedPhone(phoneId: known.phoneId, name: phoneName, token: known.token)) }
            welcome(at: ns)
        } else {
            pairing = Pairing(code: PairedPhoneStore.newCode(), expiresNs: ns + LinkLimits.codeLifetimeNs)
            phase = .pairing
            send(.pairRequest)
            emit(.needsCode(self, phoneName: phoneName, code: pairing!.code))
        }
    }

    private func receiveCode(_ code: String, at ns: UInt64) {
        guard phase == .pairing, var p = pairing else { return }
        if ns >= p.expiresNs { endPairing(); shutdown(bye: "expired"); return }
        if code == p.code {
            let token = PairedPhoneStore.newToken()
            store.add(PairedPhone(phoneId: phoneId!, name: phoneName, token: token))
            endPairing()
            send(.paired(token: token))
            log("paired phone=\"\(phoneName)\" id=\(phoneId!)")
            welcome(at: ns)
        } else {
            p.failures += 1
            pairing = p
            let left = max(0, LinkLimits.codeTries - p.failures)
            send(.denied(left: Int32(left)))
            if left == 0 { endPairing(); shutdown(bye: nil) }
        }
    }

    private func endPairing() {
        guard pairing != nil else { return }
        pairing = nil
        emit(.codeEnded(self))
    }

    private func welcome(at ns: UInt64) {
        guard let features else { return }
        phase = .ready
        io.liveReset(config.epoch, config.udpKey)
        let says = features.answer  // not the features: `delta` and `push` in welcome say what the Mac can do
        send(.welcome(v: says.v, mac: String(config.macName.prefix(Int(wireLimits().maxDevice))), macId: config.macId, epoch: Int64(config.epoch), delta: says.delta, push: says.push, keep: says.keep, ptime: says.ptime, tools: says.tools))
        if peerVersion >= 1, let port = config.udpPort, config.udpKey != 0 { send(.udp(port: Int32(port), key: String(format: "%016llx", config.udpKey))) }
        if peerVersion >= 1, config.udpKey != 0, bluetoothService == nil, let service = io.bluetoothOpen?() {
            bluetoothService = service
            send(.bluetooth(service: service.uuidString.lowercased(), key: String(format: "%016llx", config.udpKey)))
        }
        let first = watch.welcome(nowMs: ns / 1_000_000)
        plan.connected(version: Int32(peerVersion), delta: peerDelta, push: peerPush)
        emit(.welcomed(self))
        if peerVersion >= 1 {
            send(.pointerState(v: 1, ready: false, message: "Choose Trackpad on the phone to request Mac control."))
        }
        if case .sendPing(let id) = first { sendPing(id, at: io.now()) }
    }

    /// Display names come from the phone: keep them short and printable.
    static func cleanName(_ raw: String?) -> String {
        let printable = (raw ?? "").unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        let text = String(String.UnicodeScalarView(printable)).trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? "Phone" : String(text.prefix(64))
    }

    // MARK: Clock (3.2)

    /// When the socket reader last got bytes (set by the connection before it decodes them): a trackpad packet's age starts here.
    package var pointerReadNs: UInt64 = 0

    /// What the injector needs to judge a packet's age, with no core call: the read time, and the phone's `ts` on the Mac's clock from
    /// the offset the last pong left (`clock`), only when the phone said `ptime`. Debug builds add the `PointerTrace` stamps.
    func placed(_ incoming: PointerPacket, decodedNs: UInt64) -> PointerPacket {
        var packet = incoming
        packet.readNs = pointerReadNs == 0 ? decodedNs : pointerReadNs
        if peerPointerTime, let sent = packet.sentMs { packet.sentOnMacMs = clock.macMs(fromPhoneMs: Double(sent)) }
        #if SYNCR_DEBUG_CONTROL
        if PointerTrace.enabled {
            packet.trace = PointerTrace.Stamps(read: packet.readNs, decoded: decodedNs, sentOnMacMs: packet.sentOnMacMs,
                                               offsetMs: packet.sentOnMacMs.map { $0 - Double(packet.sentMs ?? 0) }, sentMs: packet.sentMs.map { Double($0) })
        }
        #endif
        return packet
    }

    package func tick(atNs ns: UInt64) {
        switch phase {
        case .awaitingHello:
            if case .close = watchPass(at: ns) { log("no hello"); shutdown(bye: nil) }
        case .pairing:
            if let p = pairing, ns >= p.expiresNs { endPairing(); shutdown(bye: "expired") }
        case .ready:
            nowNs = ns
            // The core's watch: silence limits (a pass that came late, or the Mac's own slow disk, is not the phone's silence) and pings.
            switch watchPass(at: ns) {
            case .close: log("idle"); cause = "watchdog"; shutdown(bye: nil); return
            case .sendPing(let id): sendPing(id, at: io.now())
            case .nothing: break
            }
            // Requests the bounce guard held back, and a transfer nobody answered, are the plan's.
            run(plan.tick(nowMs: ns / 1_000_000))
            pumpChunks()
        case .closed: break
        }
    }

    private func watchPass(at ns: UInt64) -> WatchAction {
        watch.pass(input: WatchPass(nowMs: ns / 1_000_000, lastInboundMs: lastInboundNs / 1_000_000, lastFileInboundMs: lastFileInboundNs / 1_000_000,
                                    padOpen: padOpen, pointerOpen: pointerOpen, penActive: false, transfer: plan.receiving() || outgoing != nil || plan.transferOpen(),
                                    diskHeld: fileBacklog > Self.maxFileBacklog))
    }

    /// Something would be lost or stuck if the link died unnoticed: a pad or pointer is open, or a note is in transit.
    private var isActive: Bool { padOpen || pointerOpen || transfer != nil || outgoing != nil }

    /// The codec dropped list entries of a message as malformed: one line, no content.
    func noteSkippedEntries(_ count: UInt32) { log("skipped \(count) malformed list entries") }

    /// Any bytes at all from the phone, even half a message, are life (a long note copy on a slow link is not a dead one).
    package func noteInbound(at ns: UInt64) { if phase != .closed { lastInboundNs = ns } }

    /// The Mac says the stroke is in its note, or never will be.
    /// [why] (when not ok): `later` (send it again), `gone`, `readonly`, `unplaceable` or `invalid` (it never will be taken).
    package func sendStrokeAck(id: String, ok: Bool, why: String? = nil) { if peerKeep { send(.strokeAck(id: id, ok: ok, why: ok ? nil : why)) } }

    /// The watch is told the ping's time in fractions of a ms (and the pong's below): on loopback, where a round trip is well under a
    /// millisecond, whole ms would bias the clock offset, and with it every phone-to-presented figure, by up to one.
    private func sendPing(_ id: UInt64, at ns: UInt64) {
        watch.pingSent(id: id, atMs: Double(ns) / 1e6)
        send(.ping(id: Int64(id), at: Int64(ns / 1_000_000)))
    }

    /// A phone that says when it read the ping and wrote the pong (`gotUs`, `nowUs`) has its hold taken out: the first ping waits on
    /// its link thread at welcome, and that wait, with the whole-ms `now`, put the loopback offset 1 to 7 ms off for the first second.
    private func receivePong(id: UInt64, remoteNow: UInt64, gotUs: Int64?, nowUs: Int64?, at ns: UInt64) {
        let nowMs = Double(ns) / 1e6
        if let gotUs, let nowUs {
            guard watch.pongHeld(id: id, remoteGotMs: Double(gotUs) / 1e3, remoteSentMs: Double(nowUs) / 1e3, nowMs: nowMs) != nil else { return }
        } else {
            guard watch.pong(id: id, remoteNowMs: remoteNow, nowMs: nowMs) != nil else { return }
        }
        clock = ClockSync(watch)
        emit(.clock(self, clock))
    }

    // MARK: Note sync (3.3)

    private var nowMs: UInt64 { nowNs / 1_000_000 }

    /// Carries out what the plan decided, in order. The plan never waits and never calls back: what takes time (reading heads,
    /// exporting, merging) goes up as an event, and its answer comes back here as an event on the session's executor.
    private func run(_ actions: [SyncAction]) {
        for action in actions { execute(action) }
    }

    private func execute(_ action: SyncAction) {
        switch action {
        case .send(let message): send(message)
        case .log(let line): log(line)
        // The Mac's listings carry their digests already.
        case .readDigests(let ticket, _, _): run(plan.digestsRead(ticket: ticket, digests: [], trash: nil))
        case .compare(let ticket, let notes, let fromHave): compare(ticket, notes, fromHave: fromHave)
        case .readHeads(let ticket, let id): readHeads(ticket, id: id)
        case .export(let ticket, let id, let base, _): export(ticket, id: id, base: base)
        case .offer(let ticket, let offer, let pushed): offerFile(ticket, offer, pushed: pushed)
        case .discard(let ticket): dropStaged(ticket)
        case .endTransfer(let xfer): if outgoing?.offer.xfer == xfer { finishOutgoing() }
        case .acceptFile(let offer): accept(offer)
        case .apply(let ticket, let offer): apply(ticket, offer)
        case .delivered: break
        case .pushRefused(let id): emit(.pushRefused(self, id: id))
        }
    }

    // The phone's notes.

    private func receiveNotes(_ list: [NoteAnnounce], trash: [String]?) {
        if peerVersion >= 1, let trash { peerTrash = Set(trash) }
        guard !list.isEmpty || peerVersion >= 1 else { return }
        if peerVersion >= 1 {
            run(plan.peerNotes(notes: list, trash: trash))
        } else {
            // A link v0 phone announces sequences only: the app works out which differ, and the plan asks.
            emit(.notes(self, list, reply: { [self] ids in
                io.run { [self] in
                    guard phase == .ready else { return }
                    let by = Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
                    run(plan.askFor(notes: ids.compactMap { by[$0] }, nowMs: nowMs))
                }
            }))
        }
    }

    /// Which of these notes differ from the Mac's copy (and are not in its Recently deleted)? The app knows; the plan asks.
    private func compare(_ ticket: UInt64, _ notes: [NoteAnnounce], fromHave: Bool) {
        guard let events else { return }
        let answer: @Sendable ([String]) -> Void = { [self] ids in
            io.run { [self] in
                guard phase == .ready else { return }
                run(plan.compared(ticket: ticket, ids: ids, nowMs: nowMs))
            }
        }
        if fromHave, let note = notes.first, let digest = note.digest {
            events(.have(self, id: note.id, digest: digest, reply: { differs in answer(differs ? [note.id] : []) }))
        } else {
            events(.notes(self, notes, reply: answer))
        }
    }

    /// Say what the Mac already holds so the phone can send just the rest. Nothing held asks for the note whole.
    private func readHeads(_ ticket: UInt64, id: String) {
        guard let events else { run(plan.headsRead(ticket: ticket, heads: nil)); return }
        events(.heads(self, id: id, reply: { [self] heads in
            io.run { [self] in
                guard phase == .ready else { return }
                run(plan.headsRead(ticket: ticket, heads: heads.isEmpty ? nil : heads))
            }
        }))
    }

    /// Link v1: the Mac's own notes list (split to fit the message limit): the first one of a connection (`all`) or what changed.
    /// The plan tells the phone the notes it has not been told about. Call on the executor.
    func announce(_ list: [NoteAnnounce], all: Bool = false) {
        guard phase == .ready, peerVersion >= 1 else { return }
        run(plan.localNotes(notes: list, replace: false, first: all))
    }

    // MARK: Mac to phone transfers (link v1)

    /// A note changed on the Mac and the phone is known to hold everything older: queue just the newer operations as if the
    /// phone had asked (latency-v1 T.3). False when it cannot be pushed (no push peer, heads not known): announce instead.
    /// Call on the executor.
    package func push(_ id: String) -> Bool {
        guard phase == .ready, peerPush else { return false }
        let outcome = plan.tryPush(id: id)
        run(outcome.actions)
        return outcome.pushed
    }

    private func receiveWant(_ ids: [String], base: [String: [String: String]]?) {
        guard peerVersion >= 1 else { return }
        run(plan.peerWant(ids: ids, base: base))
    }

    /// Stages a copy of the note, or just the operations newer than `base`, through the app.
    private func export(_ ticket: UInt64, id: String, base: [String: String]?) {
        guard let events else { run(plan.exportDone(ticket: ticket, result: .failed(reason: "no host"), nowMs: nowMs)); return }
        events(.export(self, id: id, base: base, reply: { [self] outcome in
            io.run { [self] in
                switch outcome {
                case .refused(let why):
                    guard phase == .ready else { return }
                    run(plan.exportDone(ticket: ticket, result: .failed(reason: why), nowMs: nowMs))
                case .file(let url, let size, let sha, let seq, let digest, let delta, let heads):
                    guard phase == .ready else { try? FileManager.default.removeItem(at: url); return }
                    guard size >= 1, size <= LinkLimits.maxFileBytes, let handle = try? FileHandle(forReadingFrom: url) else {
                        log("export-unusable id=\(id)"); try? FileManager.default.removeItem(at: url)
                        run(plan.exportDone(ticket: ticket, result: .gone, nowMs: nowMs)); return
                    }
                    staged[ticket] = Staged(file: url, handle: handle)
                    let chunks = (size + UInt64(LinkLimits.maxFileChunk) - 1) / UInt64(LinkLimits.maxFileChunk)
                    run(plan.exportDone(ticket: ticket, result: .ready(seq: seq, size: size, sha256: sha, chunks: chunks, delta: delta,
                                                                      heads: heads.isEmpty ? nil : heads, digest: digest), nowMs: nowMs))
                }
            }
        }))
    }

    private func dropStaged(_ ticket: UInt64) {
        guard let s = staged.removeValue(forKey: ticket) else { return }
        try? s.handle.close()
        try? FileManager.default.removeItem(at: s.file)
    }

    /// The plan offers the export: send the `file` message; the chunks follow.
    private func offerFile(_ ticket: UInt64, _ offer: FileOffer, pushed: Bool) {
        guard let s = staged.removeValue(forKey: ticket) else { return }
        outgoing = Outgoing(offer: offer, file: s.file, handle: s.handle)
        log("out-file id=\(offer.id) xfer=\(offer.xfer) size=\(offer.size) chunks=\(offer.chunks) delta=\(offer.delta) pushed=\(pushed) epoch=\(Int64(Date().timeIntervalSince1970 * 1000))")
        send(.file(offer))
        pumpChunks()
    }

    /// One chunk at a time when the socket can say it has sent it; then `file_end`.
    private func pumpChunks() {
        while phase == .ready, var out = outgoing, !out.ended, !chunkInFlight {
            // A large note copy must not compete with live ink for the phone's radio; the next tick looks again. A small
            // delta (a few typed words) is cheap and goes at once, behind the live frames, which queue ahead of it.
            if io.penActive?() == true, out.offer.size > Self.smallTransfer { return }
            if out.nextIndex >= out.offer.chunks {
                send(.fileEnd(xfer: out.offer.xfer))
                out.ended = true; outgoing = out
                try? out.handle.close()
                // The phone's answer is awaited from here.
                plan.transferSent(xfer: out.offer.xfer, nowMs: nowMs)
                return
            }
            guard let data = try? out.handle.read(upToCount: LinkLimits.maxFileChunk), !data.isEmpty else {
                log("out-read-failed id=\(out.offer.id)")
                run(plan.outgoingFailed(xfer: out.offer.xfer)); return
            }
            let framed = LinkFrameDecoder.fileChunk(xfer: UInt32(truncatingIfNeeded: out.offer.xfer), index: UInt32(truncatingIfNeeded: out.nextIndex), data: data)
            out.nextIndex += 1; outgoing = out
            if let bulk = io.sendBulk {
                chunkInFlight = true
                bulk(framed) { [self] in io.run { [self] in chunkInFlight = false; pumpChunks() } }
                return
            }
            io.send(framed)
        }
    }

    private func finishOutgoing() {
        guard let out = outgoing else { return }
        try? out.handle.close()
        try? FileManager.default.removeItem(at: out.file)
        outgoing = nil
    }

    private func receiveHave(id: String, seq: Int64, digest: String?) {
        guard peerVersion >= 1 else { return }
        log("have-in id=\(id) epoch=\(Int64(Date().timeIntervalSince1970 * 1000))")
        run(plan.peerHave(id: id, seq: seq, digest: digest))
    }

    private func receiveFileError(xfer: Int64, id: String, reason: String) {
        guard peerVersion >= 1 else { return }
        if outgoing?.offer.xfer == xfer { log("out-file-error id=\(id) reason=\(reason)") }
        run(plan.peerFileError(xfer: xfer, id: id, reason: reason))
    }

    // MARK: Phone to Mac transfers

    private func receiveFile(_ offer: FileOffer) {
        run(plan.peerFile(offer: offer))
    }

    /// The plan accepted the offer: stage the file; chunks follow.
    private func accept(_ offer: FileOffer) {
        let fm = FileManager.default
        let file = config.stagingDir.appendingPathComponent("xfer-\(offer.xfer)-\(UUID().uuidString).syncr")
        do {
            try fm.createDirectory(at: config.stagingDir, withIntermediateDirectories: true)
            guard fm.createFile(atPath: file.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
            transfer = Transfer(offer: offer, file: file, handle: try FileHandle(forWritingTo: file))
        } catch {
            try? fm.removeItem(at: file)
            run(plan.incomingFailed(xfer: offer.xfer, reason: "staging"))
        }
    }

    private func receiveChunk(xfer: UInt32, index: UInt32, data: Data) {
        guard let t = transfer else { return }
        // The plan judges its order and size; a late chunk of an abandoned transfer is ignored.
        switch plan.incomingChunk(xfer: Int64(xfer), index: index, len: UInt32(clamping: data.count)) {
        case .ignore: return
        case .refused(let actions): refused(t, actions); return
        case .take: break
        }
        t.received += Int64(data.count)
        let size = UInt64(data.count), write = io.diskWrite, backlog = backlog
        backlog.withLock { $0 += size }
        onFiles { [weak self] in
            if !t.failed {
                do { try write(t.handle, data); t.hasher.update(data: data) } catch {
                    t.failed = true
                    // A chunk that cannot be written fails the transfer at once, not at `file_end`.
                    self?.io.run { [weak self] in self?.fail(t, "write") }
                }
            }
            backlog.withLock { $0 -= size }
        }
    }

    private func receiveFileEnd(xfer: Int64) {
        guard let t = transfer, t.offer.xfer == xfer else { return }
        switch plan.incomingEnd(xfer: xfer) {
        // The plan holds no such file: nothing will come of what was staged.
        case .ignore: refused(t, []); return
        case .refused(let actions): refused(t, actions); return
        case .take: break
        }
        transfer = nil
        verifying = t
        // Once every chunk of it is written: the files queue runs in order.
        onFiles { [self] in
            try? t.handle.close()
            let sha = t.failed ? nil : t.hasher.finalize().map({ String(format: "%02x", $0) }).joined()
            io.run { [self] in
                guard phase == .ready else { try? FileManager.default.removeItem(at: t.file); return }
                guard let sha else { fail(t, "write"); return }
                hashed(t, sha)
            }
        }
    }

    /// Every byte is written and hashed: the plan says whether the file is the one offered.
    private func hashed(_ t: Transfer, _ sha: String) {
        guard !t.reported else { return }
        do {
            switch try plan.incomingHashed(xfer: t.offer.xfer, sha256: sha) {
            case .ignore: refused(t, [])
            case .refused(let actions): refused(t, actions)
            case .take(let actions): run(actions)
            }
        } catch {
            // Out of order: a fault of this session's. The file is given up and the phone told, so it can send it again.
            log("incoming-order id=\(t.offer.id) error=\(error)")
            fail(t, "order")
        }
    }

    /// This side could not take the file, for `reason`: it goes, and the plan has the phone told at once.
    private func fail(_ t: Transfer, _ reason: String) {
        if drop(t) { run(plan.incomingFailed(xfer: t.offer.xfer, reason: reason)) }
    }

    /// The plan refused the file: it goes, and `actions` tell the phone.
    private func refused(_ t: Transfer, _ actions: [SyncAction]) {
        drop(t)
        run(actions)
    }

    /// Forgets and deletes what was staged of `t`. False when that was done already.
    @discardableResult private func drop(_ t: Transfer) -> Bool {
        if transfer === t { transfer = nil }
        if verifying === t { verifying = nil }
        guard !t.reported else { return false }
        t.reported = true
        discard(t)
        return true
    }

    /// Closes and deletes an incoming file once any write of it still queued is done.
    private func discard(_ t: Transfer) {
        onFiles { t.failed = true; try? t.handle.close(); try? FileManager.default.removeItem(at: t.file) }
    }

    /// A verified file is staged: the app installs or merges it.
    private func apply(_ ticket: UInt64, _ offer: FileOffer) {
        guard let t = verifying, t.offer.xfer == offer.xfer else { return }
        verifying = nil
        guard let events else { try? FileManager.default.removeItem(at: t.file); return }
        events(.install(self, offer: offer, file: t.file, reply: { [self] outcome in
            io.run { [self] in
                try? FileManager.default.removeItem(at: t.file)
                guard phase == .ready else { return }
                run(plan.applied(ticket: ticket, result: Self.result(of: outcome), nowMs: nowMs))
            }
        }))
    }

    private static func result(of outcome: InstallOutcome) -> ApplyResult {
        switch outcome {
        case .installed(let seq, let digest, let ops, let rejected, let nothingNew):
            .applied(seq: seq, digest: digest, ops: ops, rejected: UInt32(clamping: rejected), nothingNew: nothingNew)
        case .current(let seq): .current(seq: seq)
        case .refused(let why): .refused(reason: why)
        case .deltaShort: .deltaShort
        }
    }

    // MARK: The pad's second path

    /// A datagram routed to this connection by its key. Safe from the datagram queue: it touches no session state and hands the
    /// datagram on as it is; the live ink engine checks the key and puts the frames of both paths in order.
    package func receiveDatagram(_ datagram: Data, at ns: UInt64) { io.liveDatagram(datagram, ns) }

    /// Bluetooth ink v1: the service this connection advertised after welcome, if any (closed with the connection).
    package private(set) var bluetoothService: UUID? {
        get { peer.withLock { $0.bluetoothService } }
        set { peer.withLock { $0.bluetoothService = newValue } }
    }

    // MARK: Output and teardown

    package func send(_ control: LinkControl) {
        guard phase != .closed else { return }
        var control = control
        // The placement echo is for a phone that keeps strokes; any other peer gets the target it always got.
        if !peerKeep, case .target(var info?) = control, info.vp != nil { info.vp = nil; control = .target(info) }
        io.send(control.framed())
    }

    /// Closes, telling the phone why when `bye` is given ("link off", "unpaired"). Call on the executor.
    package func close(bye: String?) { cause = bye.map { "closed:\($0)" } ?? "closed"; shutdown(bye: bye) }

    /// Runs a block on this session's executor; the way other threads reach it.
    func onExecutor(_ block: @escaping @Sendable () -> Void) { io.run(block) }

    private func shutdown(bye: String?) {
        guard phase != .closed else { return }
        if let bye { io.send(LinkControl.bye(reason: bye).framed()) }
        finish()
        io.close()
    }

    /// The socket is gone.
    package func connectionClosed() { guard phase != .closed else { return }; finish() }

    private func finish() {
        if phase == .ready || phase == .pairing {
            let sinceMs = nowNs >= lastInboundNs ? (nowNs - lastInboundNs) / 1_000_000 : 0
            let file = outgoing.map { max(0, Int64($0.offer.size) - Int64($0.nextIndex) * Int64(LinkLimits.maxFileChunk)) } ?? 0
            log("disconnect cause=\(cause) since-inbound=\(sinceMs)ms active=\(isActive) queued=control/0 file/\(file)B")
        }
        endPairing()
        plan.closed()
        let events = events  // `.log` is safe from any thread (the sink does not hop for it)
        for t in [transfer, verifying].compactMap({ $0 }) {
            // The partial file goes after any write of it still queued; the line says so once it is gone.
            let received = t.received  // the executor's: read here, not on the files queue
            onFiles {
                t.failed = true; try? t.handle.close(); try? FileManager.default.removeItem(at: t.file)
                events?(.log("link: transfer-aborted id=\(t.offer.id) received=\(received) of=\(t.offer.size) partial-file-removed=\(!FileManager.default.fileExists(atPath: t.file.path))"))
            }
        }
        transfer = nil; verifying = nil
        for ticket in Array(staged.keys) { dropStaged(ticket) }
        finishOutgoing()
        phase = .closed
        emit(.closed(self))
    }

    private func log(_ text: String) { emit(.log("link: \(text)")) }
}

/// What the Mac asks of the phone. A v1 phone announces each note's operation-set digest: the Mac asks for any note
/// it lacks or holds a different set of, except one in its own Recently deleted (it would come back from the trash).
/// A v0 phone has only sequences: the Mac asks when the sequence differs from the last one it merged (or, with no
/// record, from the one it holds, which for a note it only ever copied is the same number).
package enum LinkSync {
    package static func want(announced: [NoteAnnounce], digests: [String: String], refused: Set<String>) -> [String] {
        var seen = Set<String>()
        return announced.compactMap { note in
            guard !refused.contains(note.id), seen.insert(note.id).inserted else { return nil }
            guard let theirs = note.digest else { return nil }
            return digests[note.id] == theirs ? nil : note.id
        }
    }

    package static func wantV0(announced: [NoteAnnounce], merged: [String: UInt64], held: [String: UInt64], refused: Set<String>) -> [String] {
        var seen = Set<String>()
        return announced.compactMap { note in
            guard !refused.contains(note.id), seen.insert(note.id).inserted else { return nil }
            return (merged[note.id] ?? held[note.id]).map({ Int64(clamping: $0) }) == note.seq ? nil : note.id
        }
    }
}
