import Foundation
import SyncrCore

// Wi-Fi link wire format (see "Phone link" in code/mac/README.md). The control messages are the core's
// `LinkMessage`: one definition, one writer and one reader for both ends (deepen-link C). What stays here is the stream
// framing, the file chunk header and the pointer packet's lateness policy. No sockets, no clocks, no UI. Everything here treats
// its input as hostile.

/// The control messages ARE the core's `LinkMessage`; this name is kept for the many places that handle one.
package typealias LinkControl = LinkMessage
/// One note in a manifest (`digest` and `ops` are link v1).
package typealias NoteAnnounce = NoteEntry

package enum LinkLimits {
    /// The link version the Mac speaks. It accepts a phone at version 0 or 1 (sync-v1.md; the core's `negotiate`).
    static let version = 1
    /// Sizes and counts the two ends agree on come from the core's `wire_limits()`, read once each (timings below are policy).
    package static let maxMessage = Int(wireLimits().maxMessage)
    static let maxFileChunk = Int(wireLimits().fileChunkData)
    package static let maxFileBytes = UInt64(wireLimits().maxFileBytes)
    /// The Stream reference: view-relative units across, which is also the canvas width.
    static let referenceWidth = CGFloat(wireLimits().referenceWidth)
    /// What one `layout` message holds (native pad v1 N.3): lines over all its text blocks, and cards.
    static let layoutLines = Int(wireLimits().maxLayoutLines)
    static let layoutCards = Int(wireLimits().maxLayoutCards)
    static let codeLifetimeNs: UInt64 = 120_000_000_000
    static let codeTries = 5
    /// Every link timing (dead-link limits, ping cadence, hellos, the transfer answer, the bounce guard, the holds) comes from the
    /// core's `link_timings()`: read once, never typed in here (deepen-link P.1).
    static let timings = linkTimings()
    /// A trackpad packet older than this, by the Mac's clock from the socket read or by the phone's `ts`, is neutered (the core's `link_timings()`).
    package static let pointerMaxAgeMs = Double(timings.pointerMaxAgeMs)
}

package enum LinkProtocolError: Error, Equatable, CustomStringConvertible {
    case badLength(Int)
    case unknownKind(UInt8)
    /// The core's codec refused a control message; the text is its fixed reason, never the message.
    case malformedControl(String)
    case badFileChunk
    package var description: String {
        switch self {
        case .badLength(let n): "message length \(n) outside 1...\(LinkLimits.maxMessage)"
        case .unknownKind(let b): "unknown message kind 0x" + String(b, radix: 16)
        case .malformedControl(let why): "malformed control message: \(why)"
        case .badFileChunk: "malformed file chunk"
        }
    }
}

/// The core's codec behind the Mac's own error type. Encoding and decoding happen on a connection queue, never on the main thread.
enum LinkCodec {
    /// Reads a whole control message: `message` starts with the kind byte `0x4A`.
    static func decode(_ message: Data) throws -> DecodedMessage {
        do { return try decodeLinkMessage(bytes: message) } catch CoreError.InvalidInput(let detail, _) {
            throw LinkProtocolError.malformedControl(detail)
        } catch { throw LinkProtocolError.malformedControl("unreadable") }
    }

    /// `{"t":"bye","reason":"error"}` framed: what goes out if a message cannot be written at all (a number that is not finite).
    static let fallback: Data = {
        let body = Data("{\"t\":\"bye\",\"reason\":\"error\"}".utf8)
        let n = UInt32(body.count + 1)
        return Data([UInt8(n >> 24 & 255), UInt8(n >> 16 & 255), UInt8(n >> 8 & 255), UInt8(n & 255), 0x4A]) + body
    }()
}

package extension LinkMessage {
    /// The message with its 4-byte length prefix and kind byte, ready for the socket (the core writes it in one buffer).
    func framed() -> Data {
        (try? encodeLinkMessageFramed(message: self)).map { Data($0) } ?? LinkCodec.fallback
    }

    // The generated cases carry labelled fields; these are the short forms the Mac's code is written in.
    static func target(_ info: TargetInfo?) -> LinkMessage { .target(info: info) }
    static func file(_ offer: FileOffer) -> LinkMessage { .file(offer: offer) }
    static func tool(_ message: PadToolMessage) -> LinkMessage { .tool(tool: message) }
    static func path(_ path: PadPath) -> LinkMessage { .path(path: path) }
    static func frame(_ rect: CGRect) -> LinkMessage { .frame(rect: WireRect(rect)) }
    static func code(_ code: String) -> LinkMessage { .code(code: code) }
    static func viewing(_ id: String?) -> LinkMessage { .viewing(id: id) }
    static func notes(_ list: [NoteAnnounce], trash: [String]? = nil) -> LinkMessage { .notes(notes: list, trash: trash) }
    static func want(_ ids: [String], base: [String: [String: String]]? = nil) -> LinkMessage { .want(ids: ids, base: base) }
    static func pointer(_ p: PointerPacket) -> LinkMessage {
        .pointer(seq: Int64(p.seq), dx: p.dx, dy: p.dy, sx: p.sx, sy: p.sy, buttons: Int32(p.buttons), click: Int32(p.click), scrollEnd: p.scrollEnd, ts: p.sentMs.map { Int64($0) })
    }
}

extension WireRect {
    package init(_ r: CGRect) { self.init(x: r.minX, y: r.minY, w: r.width, h: r.height) }
}

extension CGRect {
    package init(_ r: WireRect) { self.init(x: r.x, y: r.y, width: r.w, height: r.h) }
}

extension TargetInfo {
    /// A target in the Mac's own rectangles.
    init(note: String, sheet: String, writable: Bool, rev: UInt32, frameRect: CGRect?, viewRect: CGRect?, pageHeight: Double?, paperRect: CGRect? = nil) {
        self.init(note: note, sheet: sheet, writable: writable, rev: Int64(rev), frame: frameRect.map(WireRect.init), view: viewRect.map(WireRect.init),
                  pageHeight: pageHeight, vp: nil, paper: paperRect.map(WireRect.init))
    }
    package var frameRect: CGRect? { frame.map(CGRect.init) }
    package var viewRect: CGRect? { view.map(CGRect.init) }
}

extension PadPath {
    /// A path with no revision (canvas points).
    package init(kind: PadPathKind, id: String, note: String, sheet: String, space: PadPathSpace, pts: [Double], phase: PadPathPhase) {
        self.init(kind: kind, id: id, note: note, sheet: sheet, space: space, rev: nil, pts: pts, phase: phase)
    }
}

extension PointerPacket {
    /// The packet a decoded `pointer` message describes (lateness is marked by the session, not the wire).
    package init(seq: Int64, dx: Double, dy: Double, sx: Double, sy: Double, buttons: Int32, click: Int32, scrollEnd: Bool, ts: Int64?) {
        self.init(seq: UInt64(seq), dx: dx, dy: dy, sx: sx, sy: sy, buttons: Int(buttons), click: Int(click), scrollEnd: scrollEnd, sentMs: ts.map { UInt64($0) })
    }
}

package struct PointerPacket: Equatable, Sendable {
    package let seq: UInt64
    package let dx: Double
    package let dy: Double
    package let sx: Double
    package let sy: Double
    package let buttons: Int
    /// 0: none, 1: left, 2: right, 3: double-left.
    package let click: Int
    /// Closes a two-finger scroll (the "ended" phase). Optional `se` on the wire; older phones never send it.
    package var scrollEnd = false
    /// The phone's clock when it sent the packet (`ts` on the wire, only with a negotiated `ptime`); nil from an older phone.
    package var sentMs: UInt64? = nil
    /// Set by the session, not the wire: when the socket delivered the packet's bytes (`monotonicNs`; 0 when unknown).
    package var readNs: UInt64 = 0
    /// Set by the session, not the wire: the phone's `ts` on the Mac's clock (ms), only with `ptime` and a clock offset.
    package var sentOnMacMs: Double? = nil
    /// Set by the injector, not the wire: the packet was late when it got there (`late(atNs:)`).
    package var stale = false
    /// Debug only (`PointerTrace`): when the Mac read and decoded the packet. Nil in a normal run.
    package var trace: PointerTrace.Stamps? = nil

    package init(seq: UInt64, dx: Double, dy: Double, sx: Double, sy: Double, buttons: Int, click: Int, scrollEnd: Bool = false, sentMs: UInt64? = nil,
                 readNs: UInt64 = 0, sentOnMacMs: Double? = nil, stale: Bool = false, trace: PointerTrace.Stamps? = nil) {
        self.seq = seq; self.dx = dx; self.dy = dy; self.sx = sx; self.sy = sy
        self.buttons = buttons; self.click = click; self.scrollEnd = scrollEnd; self.sentMs = sentMs
        self.readNs = readNs; self.sentOnMacMs = sentOnMacMs; self.stale = stale; self.trace = trace
    }

    /// The one lateness rule on the Mac (deepen-link-v2 T.1.5): older than `LinkLimits.pointerMaxAgeMs` at [now] by the Mac's own clock
    /// since the socket read, or by the phone's `ts` when it can be placed on the Mac's clock. Without either, never late.
    package func late(atNs now: UInt64) -> Bool {
        if readNs != 0, now > readNs, Double(now - readNs) / 1e6 > LinkLimits.pointerMaxAgeMs { return true }
        if let sent = sentOnMacMs, Double(now) / 1e6 - sent > LinkLimits.pointerMaxAgeMs { return true }
        return false
    }

    /// What a late packet may still do: nothing that moves, scrolls, presses or clicks, since those would land after the finger
    /// moved on. A release and the end of a scroll always go through (fail-closed: a button is never left down). A late packet
    /// that still holds the button keeps it as it is.
    package func droppingLateMotion(buttonDown: Bool) -> PointerPacket {
        guard stale else { return self }
        return PointerPacket(seq: seq, dx: 0, dy: 0, sx: 0, sy: 0, buttons: buttons == 0 ? 0 : (buttonDown ? 1 : 0), click: 0,
                             scrollEnd: scrollEnd, sentMs: sentMs, readNs: readNs, sentOnMacMs: sentOnMacMs, stale: true, trace: trace)
    }
}

package enum LinkIds {
    /// Core IDs are 26-character ULIDs; the link accepts any short token of ID characters.
    static func valid(_ id: String) -> Bool {
        guard (1...64).contains(id.utf8.count) else { return false }
        return id.utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A) || $0 == 0x2D || $0 == 0x5F }
    }
    package static func validHex(_ s: String, count: Int) -> Bool {
        s.utf8.count == count && s.utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) || ($0 >= 0x41 && $0 <= 0x46) }
    }
}

extension Data {
    package init?(hex: String) {
        guard hex.utf8.count % 2 == 0 else { return nil }
        var bytes = [UInt8](); bytes.reserveCapacity(hex.utf8.count / 2)
        var high: UInt8?
        for c in hex.utf8 {
            let v: UInt8
            switch c {
            case 0x30...0x39: v = c - 0x30
            case 0x61...0x66: v = c - 0x61 + 10
            case 0x41...0x46: v = c - 0x41 + 10
            default: return nil
            }
            if let h = high { bytes.append(h << 4 | v); high = nil } else { high = v }
        }
        self.init(bytes)
    }
    package var hex: String { map { String(format: "%02x", $0) }.joined() }
}

/// One decoded message from the stream.
package enum LinkFrame: Equatable {
    /// The whole message including the kind byte, as the core wants it.
    case preview(Data)
    case strokeCommit(Data)
    case control(LinkControl)
    /// A control message to ignore: a type this build does not know, or a `tool`, `path` or `history` that did not read.
    case ignored(String)
    case fileChunk(xfer: UInt32, index: UInt32, data: Data)
}

/// Incremental reader of the length-prefixed stream. Feed it whatever arrives; ask for frames until
/// it returns nil. A throw is fatal for the connection (bad length, unknown kind, malformed control).
/// Each message is copied out once: what arrives is kept as it is and read from an offset, and only the
/// unread part of a message cut across two arrivals is moved before more is added.
package struct LinkFrameDecoder {
    private var buffer = Data()
    /// Where the next message starts, counted from `buffer.startIndex`; what is before it has been read.
    private var head = 0
    package var buffered: Int { buffer.count - head }
    /// List entries the codec dropped as malformed since the last [takeSkipped]; the connection logs them in one line.
    private var skipped: UInt32 = 0
    mutating func takeSkipped() -> UInt32 { defer { skipped = 0 }; return skipped }
    package init() {}

    package mutating func append(_ bytes: Data) {
        if head >= buffer.count { buffer = bytes; head = 0; return }
        if head > 0 { buffer.removeSubrange(buffer.startIndex..<(buffer.startIndex + head)); head = 0 }
        buffer.append(bytes)
    }

    package mutating func next() throws -> LinkFrame? {
        guard buffered >= 4 else { return nil }
        let s = buffer.startIndex + head
        let n = Int(buffer[s]) << 24 | Int(buffer[s + 1]) << 16 | Int(buffer[s + 2]) << 8 | Int(buffer[s + 3])
        guard n >= 1, n <= LinkLimits.maxMessage else { throw LinkProtocolError.badLength(n) }
        guard buffered >= 4 + n else { return nil }
        let m = s + 4
        head += 4 + n
        switch buffer[m] {
        case 0x50: return .preview(Data(buffer[m..<(m + n)]))
        case 0x43: return .strokeCommit(Data(buffer[m..<(m + n)]))
        case 0x4A:
            #if SYNCR_HITCH
            // The phone's development build sends its hitch ring at pen-up in a message the core does not know (a release Mac ignores it).
            if HitchRecorder.shared.phoneRing(Data(buffer[m..<(m + n)])) { return .ignored("hitch_ring") }
            #endif
            let decoded = try LinkCodec.decode(Data(buffer[m..<(m + n)]))
            skipped &+= decoded.skipped
            if let control = decoded.message { return .control(control) }
            return .ignored(decoded.ignored ?? "")
        case 0x46:
            guard n > 9, n - 9 <= LinkLimits.maxFileChunk else { throw LinkProtocolError.badFileChunk }
            func u32(_ at: Int) -> UInt32 { UInt32(buffer[at]) << 24 | UInt32(buffer[at + 1]) << 16 | UInt32(buffer[at + 2]) << 8 | UInt32(buffer[at + 3]) }
            return .fileChunk(xfer: u32(m + 1), index: u32(m + 5), data: Data(buffer[(m + 9)..<(m + n)]))
        default: throw LinkProtocolError.unknownKind(buffer[m])
        }
    }

    /// Frames a file chunk (each end sends them).
    package static func fileChunk(xfer: UInt32, index: UInt32, data: Data) -> Data {
        var out = Data()
        let n = UInt32(9 + data.count)
        out.append(contentsOf: [UInt8(n >> 24 & 255), UInt8(n >> 16 & 255), UInt8(n >> 8 & 255), UInt8(n & 255), 0x46])
        for v in [xfer, index] { out.append(contentsOf: [UInt8(v >> 24 & 255), UInt8(v >> 16 & 255), UInt8(v >> 8 & 255), UInt8(v & 255)]) }
        out.append(data)
        return out
    }

    /// Frames a core preview or stroke-commit message (the bytes already start with their kind byte).
    package static func frame(core bytes: Data) -> Data {
        var out = Data()
        let n = UInt32(bytes.count)
        out.append(contentsOf: [UInt8(n >> 24 & 255), UInt8(n >> 16 & 255), UInt8(n >> 8 & 255), UInt8(n & 255)])
        out.append(bytes)
        return out
    }
}

