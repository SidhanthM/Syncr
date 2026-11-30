import CoreGraphics
import CryptoKit
import os
import Foundation
import SyncrCore
import SyncrMacKit

// The session protocol, driven through `SessionRig` with no socket: framing and hostile input, the shared vectors, clock maths
// and the watchdog, pairing, negotiation, note sync and file transfer, and the stream of events.

// MARK: - Framing and hostile input

func framingChecks() throws {
    func decodeError(_ data: Data) -> LinkProtocolError? {
        do { _ = try frames(data) } catch { return error as? LinkProtocolError }
        return nil
    }
    try check(decodeError(Data([0, 0, 0, 0])) == .badLength(0), "length 0 closes")
    try check(decodeError(Data([0, 1, 0, 1, 0x4A])) == .badLength(65537), "length 65537 closes")
    try check(decodeError(Data([0xff, 0xff, 0xff, 0xff])) == .badLength(Int(UInt32.max)), "length 4 GiB closes before any buffering")
    try check(decodeError(rawFrame(kind: 0x99, Data([1, 2]))) == .unknownKind(0x99), "unknown kind closes")
    try check(decodeError(rawFrame(kind: 0x4A, Data("{".utf8))) != nil, "a message the core refuses closes the connection")
    try check(decodeError(rawFrame(kind: 0x46, Data([0, 0, 0, 1, 0, 0, 0, 0]))) == .badFileChunk, "file chunk with no data closes")
    try check(decodeError(rawFrame(kind: 0x46, Data([0, 0, 0]))) == .badFileChunk, "short file chunk header closes")
    try check(decodeError(rawFrame(kind: 0x46, Data(repeating: 1, count: 8 + 65_001))) == .badFileChunk, "file chunk over 65000 data bytes closes")
    try check(try frames(rawFrame(kind: 0x46, Data(repeating: 1, count: 8 + 65_000))).count == 1, "file chunk of exactly 65000 bytes is fine")
    // Unknown control types are ignored, not fatal; extra fields are fine.
    try check(try frames(rawFrame(kind: 0x4A, Data("{\"t\":\"zzz\",\"extra\":[1,2]}".utf8))) == [.ignored("zzz")], "unknown t is ignored, with its name")
    // Largest legal message, preview and commit pass through whole, including the kind byte.
    let big = Data([0x50]) + Data(repeating: 7, count: 65_535)
    let parsed = try frames(LinkFrameDecoder.frame(core: big))
    try check(parsed == [.preview(big)], "a 65536-byte preview message is accepted unchanged")
    try check(try frames(LinkFrameDecoder.frame(core: Data([0x43, 1, 2]))) == [.strokeCommit(Data([0x43, 1, 2]))], "stroke-commit passes through")

    // Byte-at-a-time and many-in-one delivery.
    let a = LinkControl.ping(id: 1, at: 2).framed(), b = LinkControl.pairRequest.framed(), c = LinkFrameDecoder.fileChunk(xfer: 9, index: 3, data: Data([1, 2, 3]))
    var slow = LinkFrameDecoder(); var got: [LinkFrame] = []
    for byte in a + b + c { slow.append(Data([byte])); while let f = try slow.next() { got.append(f) } }
    try check(got == [.control(.ping(id: 1, at: 2)), .control(.pairRequest), .fileChunk(xfer: 9, index: 3, data: Data([1, 2, 3]))], "byte-at-a-time delivery")
    try check(try frames(a + b + c).count == 3, "three messages in one buffer")
    var partial = LinkFrameDecoder(); partial.append(Data([0, 0, 0]))
    try check(try partial.next() == nil, "partial header waits")

    // A hostile writer: random bytes in random slices never crash and never buffer without bound.
    var seed: UInt64 = 0x9E3779B97F4A7C15
    func rnd() -> UInt64 { seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17; return seed }
    var decoded = 0, closed = 0
    for round in 0..<3000 {
        var d = LinkFrameDecoder()
        var stream = Data((0..<Int(rnd() % 300)).map { _ in UInt8(truncatingIfNeeded: rnd()) })
        if round % 3 == 0 { stream = rawFrame(kind: [0x4A, 0x46, 0x50, 0x43][Int(rnd() % 4)], stream) + stream }
        var offset = 0
        do {
            while offset < stream.count {
                let n = min(stream.count - offset, 1 + Int(rnd() % 40))
                d.append(stream.subdata(in: offset..<offset + n)); offset += n
                while try d.next() != nil { decoded += 1 }
                if d.buffered > LinkLimits.maxMessage + 4 + 40 { throw CheckFailure(description: "decoder buffered \(d.buffered) bytes") }
            }
        } catch let error as CheckFailure { throw error } catch { closed += 1 }
    }
    try check(closed > 100, "fuzz reached the error paths (\(closed) closes, \(decoded) frames)")
}

// MARK: - Shared vectors

private func sharedFile(_ name: String) throws -> [String: Any] {
    let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../shared/link-v0/\(name)").standardizedFileURL
    return try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
}

/// That the generated binding reads and writes the shared bytes unchanged. What each field means, and what bad input does, is the
/// core's tests' to check.
func vectorChecks() throws {
    for file in ["vectors.json", "vectors-v1.json"] {
        let vectors = try sharedFile(file)["vectors"] as! [[String: Any]]
        try check(vectors.count >= 22, "\(file): vectors present (\(vectors.count))")
        for v in vectors {
            let name = v["name"] as! String
            guard let framed = Data(hex: v["framed_hex"] as! String) else { throw CheckFailure(description: "\(name): bad hex") }
            let parsedFrames = try frames(framed)
            try check(parsedFrames.count == 1, "\(name): exactly one frame")
            if name == "file_chunk" {
                let data = Data(hex: v["data_hex"] as! String)!
                try check(parsedFrames[0] == .fileChunk(xfer: UInt32(v["transfer"] as! Int), index: UInt32(v["index"] as! Int), data: data), "\(name): parsed")
                try check(LinkFrameDecoder.fileChunk(xfer: 1, index: 2, data: data) == framed, "\(name): produced bytes identical")
                continue
            }
            guard case .control(let fromBytes) = parsedFrames[0] else { throw CheckFailure(description: "\(name): not a control frame") }
            // What we write is exactly the phone's writer output.
            try check(fromBytes.framed() == framed, "\(name): produced bytes identical to the vector")
        }
    }
}

/// The parts that stay native (file chunk, datagram) against vectors-binary.json.
func binaryVectorChecks() throws {
    let root = try sharedFile("vectors-binary.json")
    for v in root["file_chunks"] as! [[String: Any]] {
        let name = v["name"] as! String
        let message = Data(hex: v["message_hex"] as! String)!, data = Data(hex: v["data_hex"] as! String)!
        let xfer = UInt32(v["transfer"] as! UInt64), index = UInt32(v["index"] as! UInt64)
        try check(LinkFrameDecoder.fileChunk(xfer: xfer, index: index, data: data) == LinkFrameDecoder.frame(core: message), "\(name): chunk bytes")
        // The Mac refuses a chunk with no data (see "file chunk with no data closes"); the phone's parser takes it.
        if data.isEmpty { var refused: LinkProtocolError?; do { _ = try frames(LinkFrameDecoder.frame(core: message)) } catch { refused = error as? LinkProtocolError }
            try check(refused == .badFileChunk, "\(name): the Mac refuses an empty chunk"); continue }
        try check(try frames(LinkFrameDecoder.frame(core: message)) == [.fileChunk(xfer: xfer, index: index, data: data)], "\(name): chunk fields")
    }
    for v in root["bad_chunks"] as! [[String: Any]] {
        let message = Data(hex: v["message_hex"] as! String)! + Data(count: (v["extra_data_bytes"] as? Int) ?? 0)
        let read = try? frames(LinkFrameDecoder.frame(core: message))
        try check(!(read ?? []).contains { if case .fileChunk = $0 { true } else { false } }, "\(v["name"] as! String): not a chunk")
    }
    // `datagrams`, `datagrams_none` and `payload_bad` are built and read by the core now (`InkOut`, `InkIn`): its Rust tests run them.
}

// MARK: - Clock

func clockChecks() throws {
    // The clock window now lives in the core's LinkWatch (its Rust tests cover the 32-sample window); here the Mac's view of it.
    let w = LinkWatch(role: .mac, nowMs: 0)
    w.helloDone()
    try check(ClockSync(w).offsetMs == nil && ClockSync(w).macMs(fromPhoneMs: 1) == nil, "no offset before any sample")
    guard case .sendPing(let first) = w.welcome(nowMs: 100) else { throw CheckFailure(description: "the watch pings at welcome") }
    // Phone clock is 5000 ms ahead. A clean 20 ms round trip gives it exactly.
    try check(w.pong(id: first, remoteNowMs: 100 + 10 + 5000, nowMs: 120) == 20, "a pong gives its round trip")
    try check(ClockSync(w).offsetMs == 5000, "offset from a symmetric sample")
    // A slow, lopsided round trip is off by 30 ms; the lowest-RTT sample still wins.
    guard case .sendPing(let second) = w.pass(input: WatchPass(nowMs: 2_200, lastInboundMs: 2_200, lastFileInboundMs: 0, padOpen: false, pointerOpen: false, penActive: false, transfer: false, diskHeld: false)) else {
        throw CheckFailure(description: "the watch pings again")
    }
    _ = w.pong(id: second, remoteNowMs: 2_200 + 70 + 5000, nowMs: 2_280)
    let c = ClockSync(w)
    try check(c.offsetMs == 5000 && c.bestRttMs == 20 && c.latestRttMs == 80, "lowest round trip chooses the offset")
    try check(c.macMs(fromPhoneMs: 6000) == 1000, "phone ms to Mac ms")
    try check(w.pong(id: 9_999, remoteNowMs: 1, nowMs: 3_000) == nil, "an unknown pong is ignored")

    // Through a session: the Mac pings on welcome, the answer sets the offset.
    let rig = SessionRig()
    try rig.welcome()
    let (id, at) = try rig.lastPing()
    // Phone clock = Mac clock + 7000 ms; the pong comes back 12 ms later, answered 6 ms in.
    rig.now += 12_000_000
    rig.feed(.pong(id: id, at: at, now: Int64(Double(rig.now) / 1e6 - 6 + 7000)))
    try check(abs((rig.clocks.last?.offsetMs ?? 0) - 7000) < 1.01, "session derives the offset (\(rig.clocks.last?.offsetMs ?? -1))")
    rig.feed(.pong(id: id, at: at, now: 1))
    try check(rig.clocks.count == 1, "a repeated or unknown pong id is ignored")
    // Phone pings are answered with the Mac's clock.
    rig.feed(.ping(id: 77, at: 123))
    if case .pong(let pid, let pat, let now, let gotUs, let nowUs)? = rig.controls.last {
        try check(pid == 77 && pat == 123 && now == rig.now / 1_000_000, "pong echoes id and at, adds the Mac's clock")
        try check(gotUs == Int64(rig.now / 1_000) && nowUs == gotUs, "pong carries the Mac's clock in µs too")
    } else { throw CheckFailure(description: "ping is answered with a pong") }
    // A phone that says when it read the ping and wrote the pong: a 10 ms hold on its side moves neither offset nor round trip.
    // Same clock on both sides; the ping left at t, was read at t + 0.1 ms, answered at t + 10.1 ms, back at t + 10.2 ms.
    let held = SessionRig()
    try held.welcome()
    let (hid, hat) = try held.lastPing()
    let leftUs = Int64(held.now / 1_000)
    held.now += 10_200_000
    held.feed(.pong(id: hid, at: hat, now: (leftUs + 10_100) / 1_000, gotUs: leftUs + 100, nowUs: leftUs + 10_100))
    try check(abs(held.clocks.last?.offsetMs ?? 99) < 0.001 && abs((held.clocks.last?.bestRttMs ?? 99) - 0.2) < 0.001,
              "a held pong gives offset 0 and a 0.2 ms round trip (\(held.clocks.last?.offsetMs ?? -1), \(held.clocks.last?.bestRttMs ?? -1))")
    // The Mac pings every 2 s and drops a phone that has gone silent.
    let pings = rig.pings.count
    rig.tick(after: 2.1); rig.feed(.ping(id: 1, at: 1))
    try check(rig.pings.count == pings + 1, "Mac pings every 2 s")
    // Idle (no pad, pointer or transfer): quiet for 12 s is gone, as the watchdog's own timer sees it (a tick every half second).
    for _ in 0..<22 { rig.tick(after: 0.5) }
    try check(!rig.closed, "an idle phone silent for 11 s is not dropped")
    for _ in 0..<4 { rig.tick(after: 0.5) }
    try check(rig.closed, "an idle phone silent for 13 s is dropped")
    try check(rig.logs.contains { $0.contains("disconnect cause=watchdog since-inbound=") }, "the drop leaves one line with its cause")
}

/// Link K.1: a quiet link is caught in 5 s when something would be lost, a stalled Mac is never mistaken for a quiet phone.
func watchdogChecks() throws {
    // A pad is open: 5 s of silence closes it, 4 s does not.
    let pad = SessionRig(); try pad.welcome(v: 1)
    pad.feed(.pad(on: true))
    for _ in 0..<8 { pad.tick(after: 0.5) }
    try check(!pad.closed, "a pad session silent for 4 s stays open")
    for _ in 0..<3 { pad.tick(after: 0.5) }
    try check(pad.closed, "a pad session silent for 5.5 s is closed (watchdog)")
    try check(pad.logs.contains { $0.contains("disconnect cause=watchdog") && $0.contains("active=true") }, "the line says the session was active")

    // Any inbound byte is life, even half a message: a slow note copy never looks dead.
    let slow = SessionRig(); try slow.welcome(v: 1); slow.feed(.pad(on: true))
    for i in 0..<40 { slow.tick(after: 0.5); if i % 6 == 5 { slow.session.noteInbound(at: slow.now) } }
    try check(!slow.closed, "bytes every 3 s keep a pad session alive for 20 s")

    // The Mac itself stalled for 4 s (a long main-thread hop, a debugger): one late tick says nothing about the phone.
    let stalled = SessionRig(); try stalled.welcome(v: 1); stalled.feed(.pad(on: true))
    stalled.tick(after: 0.5); stalled.tick(after: 4.0)
    try check(!stalled.closed, "a tick that came 4 s late does not close the session")
    for _ in 0..<11 { stalled.tick(after: 0.5) }
    try check(stalled.closed, "a phone that stays silent after the stall is still closed")

    // The Mac pings once a second while a pad is open, every two seconds otherwise.
    let busy = SessionRig(); try busy.welcome(v: 1); busy.feed(.pad(on: true))
    let before = busy.pings.count
    for _ in 0..<8 { busy.tick(after: 0.5); busy.session.noteInbound(at: busy.now) }
    try check(busy.pings.count >= before + 2, "pings every second with a pad open")
}

/// Remaining-v1 P.2: a pointer packet that sat in the socket through a Mac stall is judged by the phone's clock, not by when the Mac read it.
func latePointerChecks() throws {
    // Negotiated both ways: a phone that asks is told, one that does not ask is not.
    let rig = SessionRig(); try rig.welcome(v: 1, ptime: true)
    try check(rig.welcomeSaid?.ptime == true, "a v1 phone that stamps its pointer packets is told the Mac reads the stamps")
    let plain = SessionRig(); try plain.welcome(v: 1)
    try check(plain.welcomeSaid?.ptime == false, "a phone that did not ask is not offered it")
    let v0 = SessionRig(); try v0.welcome(v: 0, ptime: true)
    try check(!v0.session.peerPointerTime, "a v0 phone never takes part")

    // The offset comes from the ping exchange: phone clock = Mac clock + 7000 ms.
    let (id, at) = try rig.lastPing()
    rig.now += 10_000_000
    rig.feed(.pong(id: id, at: at, now: Int64(Double(rig.now) / 1e6 - 5 + 7000)))
    func phoneNow() -> UInt64 { UInt64(Double(rig.now) / 1e6 + 7000) }
    func packet(_ seq: UInt64, dx: Double = 0, sy: Double = 0, buttons: Int = 0, click: Int = 0, ageMs: UInt64, end: Bool = false) -> PointerPacket {
        PointerPacket(seq: seq, dx: dx, dy: 0, sx: 0, sy: sy, buttons: buttons, click: click, scrollEnd: end, sentMs: phoneNow() - ageMs)
    }
    // The session places each packet for the injector's one rule (T.1.5): read time, and `ts` on the Mac's clock. No core call.
    // The Mac stalls for one second and then reads what was already in the socket.
    let sent = packet(1, dx: 4, ageMs: 0)
    rig.now += 1_000_000_000
    rig.feed(.pointer(sent)); rig.feed(.pointer(packet(2, dx: 4, ageMs: 5)))
    try check(rig.pointerPackets.count == 2 && rig.pointerPackets[0].late(atNs: rig.now) && !rig.pointerPackets[1].late(atNs: rig.now), "a packet sent before a one second stall is late when the Mac reads it")
    try check(rig.pointerPackets[0].readNs == rig.now, "the read time travels with the packet")
    try check(abs((rig.pointerPackets[0].sentOnMacMs ?? 0) - (Double(rig.now) / 1e6 - 1000)) < 6, "ts is placed on the Mac's clock by the pong's offset")
    // Fresh packets are not touched.
    rig.pointerPackets = []
    rig.feed(.pointer(packet(3, dx: 4, ageMs: 50)))
    try check(rig.pointerPackets.first?.late(atNs: rig.now) == false, "a packet 50 ms old is fresh")
    rig.feed(.pointer(packet(4, dx: 4, ageMs: 199)))
    try check(rig.pointerPackets.last?.late(atNs: rig.now) == false, "just inside the limit is fresh")
    rig.feed(.pointer(packet(5, dx: 4, ageMs: 260)))
    try check(rig.pointerPackets.last?.late(atNs: rig.now) == true, "past the limit is late")
    // Without a stamp, or without the negotiation, only the Mac's own clock judges.
    rig.feed(.pointer(PointerPacket(seq: 6, dx: 4, dy: 0, sx: 0, sy: 0, buttons: 0, click: 0)))
    try check(rig.pointerPackets.last?.sentOnMacMs == nil && rig.pointerPackets.last?.late(atNs: rig.now) == false, "an unstamped packet is judged by the read alone")
    let noOffset = SessionRig(); try noOffset.welcome(v: 1, ptime: true)
    noOffset.feed(.pointer(PointerPacket(seq: 1, dx: 4, dy: 0, sx: 0, sy: 0, buttons: 0, click: 0, sentMs: 1)))
    try check(noOffset.pointerPackets.last?.sentOnMacMs == nil, "before the first pong there is no offset and ts is not used")
    let old = SessionRig(); try old.welcome(v: 1)
    old.feed(.pointerMode(v: 1, on: true))
    old.feed(.pointer(PointerPacket(seq: 1, dx: 4, dy: 0, sx: 0, sy: 0, buttons: 0, click: 0, sentMs: 1)))
    try check(old.pointerPackets.last?.sentOnMacMs == nil, "a stamp from a phone that did not negotiate is ignored")
    // The Mac's own clock: a packet that waited on this side past the limit is late with or without a stamp.
    var waited = PointerPacket(seq: 1, dx: 4, dy: 0, sx: 0, sy: 0, buttons: 0, click: 0)
    waited.readNs = 1_000_000_000
    try check(!waited.late(atNs: 1_000_000_000 + UInt64(LinkLimits.pointerMaxAgeMs * 1e6)), "exactly the limit since the read is not late")
    try check(waited.late(atNs: 1_000_000_000 + UInt64(LinkLimits.pointerMaxAgeMs * 1e6) + 1_000_000), "past the limit since the read is late")
    try check(LinkLimits.pointerMaxAgeMs == Double(linkTimings().pointerMaxAgeMs), "the limit is the core's")

    // What a late packet may still do.
    let late = { (p: PointerPacket) in PointerPacket(seq: p.seq, dx: p.dx, dy: p.dy, sx: p.sx, sy: p.sy, buttons: p.buttons, click: p.click, scrollEnd: p.scrollEnd, sentMs: p.sentMs, stale: true) }
    let moved = late(PointerPacket(seq: 1, dx: 9, dy: -9, sx: 3, sy: 4, buttons: 0, click: 2)).droppingLateMotion(buttonDown: false)
    try check(moved.dx == 0 && moved.dy == 0 && moved.sx == 0 && moved.sy == 0 && moved.click == 0 && moved.buttons == 0, "late motion, scroll and clicks are dropped")
    try check(late(PointerPacket(seq: 1, dx: 9, dy: 0, sx: 0, sy: 0, buttons: 1, click: 0)).droppingLateMotion(buttonDown: false).buttons == 0, "a late press does not press")
    try check(late(PointerPacket(seq: 1, dx: 9, dy: 0, sx: 0, sy: 0, buttons: 1, click: 0)).droppingLateMotion(buttonDown: true).buttons == 1, "a late packet in a drag leaves the button as it is")
    try check(late(PointerPacket(seq: 1, dx: 9, dy: 0, sx: 0, sy: 0, buttons: 0, click: 0)).droppingLateMotion(buttonDown: true).buttons == 0, "a late release always releases")
    try check(late(PointerPacket(seq: 1, dx: 0, dy: 0, sx: 0, sy: 0, buttons: 0, click: 0, scrollEnd: true)).droppingLateMotion(buttonDown: false).scrollEnd, "a late end of scroll always ends it")
    let fresh = PointerPacket(seq: 1, dx: 9, dy: 0, sx: 0, sy: 0, buttons: 1, click: 0)
    try check(fresh.droppingLateMotion(buttonDown: false) == fresh, "a fresh packet is returned as it came")
}

/// Link K.4: the phone's stroke keeping is negotiated, confirmed by ID and placed by the revision it began at.
func strokeKeepChecks() throws {
    let keep = SessionRig(); keep.feed(.hello(device: "Phone", phoneId: keep.phoneId, token: nil, v: 1, delta: true, push: true, keep: true))
    keep.feed(.code(keep.codes.last?.code ?? ""))
    try check(keep.welcomeSaid?.keep == true, "a v1 phone that asks to keep strokes is told it may")
    keep.session.sendStrokeAck(id: "S1", ok: true); keep.session.sendStrokeAck(id: "S2", ok: false)
    try check(keep.controls.suffix(2) == [.strokeAck(id: "S1", ok: true), .strokeAck(id: "S2", ok: false)], "the Mac confirms strokes by ID, saved or refused")
    keep.feed(.strokeRev(id: "S1", rev: 42))
    try check(keep.resends.count == 1 && keep.resends[0].0 == "S1" && keep.resends[0].1 == 42, "stroke_rev reaches the engine")

    let plain = SessionRig(); try plain.welcome(v: 1)
    try check(plain.welcomeSaid?.keep == false, "a phone that did not ask is not offered it")
    let before = plain.controls.count
    plain.session.sendStrokeAck(id: "S1", ok: true); plain.feed(.strokeRev(id: "S1", rev: 1))
    try check(plain.controls.count == before && plain.resends.isEmpty, "an old phone gets no stroke_ack and its stroke_rev is ignored")

    // Deepen-link S.4: why a stroke was not taken, and the placement echo.
    keep.session.sendStrokeAck(id: "S3", ok: false, why: "later"); keep.session.sendStrokeAck(id: "S4", ok: true, why: "later")
    try check(keep.controls.suffix(2) == [.strokeAck(id: "S3", ok: false, why: "later"), .strokeAck(id: "S4", ok: true)], "stroke_ack carries why only when not ok")
    keep.feed(.strokeRev(id: "S5", rev: 9, vp: [10.5, 20, 2, 1]))
    try check(keep.resendPlacements.last.flatMap { $0 } == [10.5, 20, 2, 1], "stroke_rev's placement reaches the engine")
    let info = TargetInfo(note: "N", sheet: "S", writable: true, rev: 3, vp: [100, 200, 1.5, 0])
    keep.session.send(.target(info)); plain.session.send(.target(info))
    try check(keep.controls.last == .target(info), "a phone that keeps strokes is told the placement")
    var bare = info; bare.vp = nil
    try check(plain.controls.last == .target(bare), "any other phone gets the target it always got")
    try check(LiveInk.viewport(echo: [1000, 500, 2, 1]) == Viewport(left: 1000, top: 500, zoom: 2, unbounded: true) && LiveInk.viewport(echo: [0, 0, 0, 0]) == nil, "an echo reads as a viewport, a zero zoom as none")
}

// MARK: - Pairing

func pairingChecks() throws {
    // Unknown phone: pair, a code, wrong digits, then the right ones.
    let rig = SessionRig()
    rig.hello()
    try check(rig.controls == [.pairRequest], "an unpaired hello is answered with pair")
    try check(rig.codes.count == 1 && rig.codes[0].phone == "Galaxy S23 Ultra", "the phone's name goes with the code")
    let code = rig.codes[0].code
    try check(code.count == 4 && code.allSatisfy(\.isNumber), "four digits (\(code))")
    rig.feed(.ping(id: 1, at: 1)); rig.feed(.notes([NoteAnnounce(id: "A", seq: 1, title: "")])); rig.feed(.viewing("A")); rig.feed(.pad(on: true))
    try check(rig.controls == [.pairRequest] && rig.notesSeen.isEmpty && rig.viewing.isEmpty && rig.pad.isEmpty, "before welcome only hello and code are accepted")
    let wrong = code == "0000" ? "0001" : "0000"
    rig.feed(.code(wrong))
    try check(rig.controls.last == .denied(left: 4) && !rig.closed, "a wrong code is denied with 4 left")
    rig.feed(.code(code))
    let kinds = rig.controls.map { c -> String in
        switch c { case .paired: "paired"; case .welcome: "welcome"; case .pairRequest: "pair"; case .denied: "denied"; case .ping: "ping"; default: "other" }
    }
    try check(kinds == ["pair", "denied", "paired", "welcome", "ping"], "right code: paired, then welcome (\(kinds))")
    guard case .paired(let token) = rig.controls[2] else { throw CheckFailure(description: "paired") }
    try check(LinkIds.validHex(token, count: 64), "token is 64 hex characters")
    try check(rig.controls[3] == .welcome(v: 0, mac: "Test Mac", macId: rig.macId, epoch: 7), "welcome carries the epoch (and the phone's version, 0)")
    try check(rig.resetEpochs == [7] && rig.events == ["code", "reset", "welcomed"],
              "the live-ink epoch is set before welcome is announced (\(rig.events))")
    try check(rig.codeEnds == 1 && rig.session.isReady, "code hidden once paired")
    try check(rig.store.phone(id: rig.phoneId)?.token == token && rig.store.phone(id: rig.phoneId)?.name == "Galaxy S23 Ultra", "token and name stored")
    try check(!rig.logs.contains { $0.contains(token) }, "the token is never logged")
    // The store is on disk: a fresh store reads it back.
    try check(PairedPhoneStore(folder: rig.dir.appendingPathComponent("state")).phone(id: rig.phoneId)?.token == token, "pairing survives a restart")
    let mode = try FileManager.default.attributesOfItem(atPath: rig.dir.appendingPathComponent("state/paired-phones.json").path)[.posixPermissions] as? Int
    try check(mode == 0o600, "paired-phones file is private to the user")

    // The stored token welcomes the same phone straight away, on a new connection.
    let again = SessionRig(store: rig.store, epoch: 8)
    again.hello(token: token)
    try check(again.controls.first == .welcome(v: 0, mac: "Test Mac", macId: again.macId, epoch: 8) && again.codes.isEmpty, "stored token: welcome, no code")
    // Wrong, empty and other-phone tokens fall back to pairing.
    let wrongToken = SessionRig(store: rig.store); wrongToken.hello(token: String(repeating: "0", count: 64))
    try check(wrongToken.controls == [.pairRequest], "a wrong token starts pairing")
    let none = SessionRig(store: rig.store); none.hello(token: nil)
    try check(none.controls == [.pairRequest], "a null token starts pairing")
    // A code that already paired is worth nothing on the next connection: each connection gets its own, and the old one is refused.
    let reuse = SessionRig(store: rig.store); reuse.hello(token: nil)
    if reuse.codes[0].code != code {
        reuse.feed(.code(code))
        try check(reuse.controls.last == .denied(left: 4) && !reuse.controls.contains { if case .paired = $0 { true } else { false } }, "the code that paired the last phone is refused on a new connection")
    }
    // Forget: the old token no longer works.
    try check(rig.store.forget(id: rig.phoneId) && rig.store.all.isEmpty, "forget removes the phone")
    let forgotten = SessionRig(store: rig.store); forgotten.hello(token: token)
    try check(forgotten.controls == [.pairRequest], "after forget the old token starts pairing")
    try check(PairedPhoneStore(folder: rig.dir.appendingPathComponent("state")).all.isEmpty, "forget is on disk")

    // Five tries, then the connection closes, and the right code is too late.
    let five = SessionRig(); five.hello()
    let good = five.codes[0].code, bad = good == "9999" ? "9998" : "9999"
    for left in [4, 3, 2, 1, 0] {
        try check(!five.closed, "still open with \(left + 1) tries left")
        five.feed(.code(bad))
        try check(five.controls.last == .denied(left: Int32(left)), "denied, \(left) left")
    }
    try check(five.closed && five.codeEnds == 1, "five wrong codes close the connection and hide the code")
    five.feed(.code(good))
    try check(five.store.all.isEmpty && !five.controls.contains { if case .paired = $0 { true } else { false } }, "nothing pairs after the fifth miss")

    // Expiry: 120 s, by a late code or by the clock.
    let late = SessionRig(); late.hello()
    late.tick(after: 119)
    try check(!late.closed, "code valid at 119 s")
    late.now += 2_000_000_000; late.feed(.code(late.codes[0].code))
    try check(late.closed && late.controls.last == .bye(reason: "expired") && late.store.all.isEmpty && late.codeEnds == 1, "a code typed after 120 s is refused with bye")
    let clockExpiry = SessionRig(); clockExpiry.hello()
    clockExpiry.tick(after: 121)
    try check(clockExpiry.closed && clockExpiry.controls.last == .bye(reason: "expired") && clockExpiry.codeEnds == 1, "the code expires on the clock")

    // Version, bad identity, silence, hostile order.
    let version = SessionRig(); version.hello(v: 2)
    try check(version.controls == [.bye(reason: "version")] && version.closed, "version mismatch: bye and close")
    let badId = SessionRig(); badId.feed(.hello(device: "x", phoneId: "nope", token: nil, v: 0))
    try check(badId.closed && badId.controls.isEmpty, "a bad phone_id closes")
    let silent = SessionRig(); silent.tick(after: 11)
    try check(silent.closed, "no hello within 10 s closes")
    let early = SessionRig(); early.feed(.preview(Data([0x50, 1])))
    try check(early.closed && early.live.isEmpty, "a preview before welcome closes and reaches nothing")
    let earlyChunk = SessionRig(); earlyChunk.feed(.fileChunk(xfer: 1, index: 0, data: Data([1])))
    try check(earlyChunk.closed, "a file chunk before welcome closes")
    let twice = SessionRig(); twice.hello(); twice.hello()
    try check(twice.codes.count == 1 && twice.controls == [.pairRequest], "a second hello does not restart pairing")
    let hostileName = SessionRig(); hostileName.hello(device: "\u{7}\u{1b}[2J  \(String(repeating: "x", count: 500))")
    try check(hostileName.codes[0].phone.count == 64 && !hostileName.codes[0].phone.unicodeScalars.contains { $0.value < 32 }, "device names are cleaned and bounded")
    let empty = SessionRig(); empty.hello(device: nil)
    try check(empty.codes[0].phone == "Phone", "a missing device name shows as Phone")

    // After welcome: live frames reach the engine untouched, viewing and pad are passed on, bye closes.
    let ready = SessionRig(); try ready.welcome()
    ready.feed(.preview(Data([0x50, 1, 2]))); ready.feed(.strokeCommit(Data([0x43, 9])))
    try check(ready.live == [Data([0x50, 1, 2]), Data([0x43, 9])], "live frames go straight through")
    ready.feed(.viewing("ABC")); ready.feed(.viewing(nil)); ready.feed(.viewing("bad id!")); ready.feed(.pad(on: true)); ready.feed(.pad(on: false))
    try check(ready.viewing == ["ABC", nil] && ready.pad == [true, false], "viewing and pad reach the host (bad IDs do not)")
    ready.session.receive(.ignored("future"), at: ready.now); ready.feed(.welcome(v: 1, mac: "x", macId: "y", epoch: 1)); ready.feed(.want(["A"]))
    try check(!ready.closed, "unknown and misdirected control messages are ignored")
    ready.feed(.bye(reason: "bye")); try check(ready.closed, "bye from the phone closes")
    ready.feed(.preview(Data([0x50]))); try check(ready.live.count == 2, "nothing is read after close")

    // One connection per phone: the registry hands back the one it displaces.
    final class Dummy {}
    let registry = LinkRegistry<Dummy>(); let first = Dummy(), second = Dummy(), other = Dummy()
    try check(registry.register(phoneId: "p", first) == nil, "first connection registers")
    try check(registry.register(phoneId: "q", other) == nil && registry.sessions.count == 2, "another phone is independent")
    try check(registry.register(phoneId: "p", second) === first, "a new connection from the same phone displaces the old")
    registry.remove(first)
    try check(registry.byPhone["p"] === second, "removing the displaced connection leaves the new one")
    registry.remove(second); registry.remove(other)
    try check(registry.isEmpty, "registry empties")
    // Codes and tokens are random.
    try check(Set((0..<40).map { _ in PairedPhoneStore.newToken() }).count == 40 && Set((0..<200).map { _ in PairedPhoneStore.newCode() }).count > 100, "random codes and tokens")
    try check(PairedPhoneStore.sameToken("ab", "ab") && !PairedPhoneStore.sameToken("ab", "ac") && !PairedPhoneStore.sameToken("ab", "abc"), "token comparison")
}

// MARK: - Delta sync (tasks/archive/contracts/sync-delta.md)

@MainActor func deltaChecks() throws {
    let heads = ["AUTHOR1": "01M7PEC69Z6M1T1WDDDTS8FRSZ"]
    // The session. A delta phone is asked with what the Mac holds; an old one the old way.
    let dir = linkTemp(); defer { try? FileManager.default.removeItem(at: dir) }
    let rig = SessionRig(dir: dir.appendingPathComponent("a"))
    rig.headsAnswer = heads
    try rig.welcome(v: 1, delta: true); rig.clearSent()
    try check(rig.controls.isEmpty && rig.session.peerDelta, "the phone's delta flag is kept")
    rig.feed(.notes([NoteAnnounce(id: "A1", seq: 5, title: "", digest: String(repeating: "a", count: 64))]))
    try check(rig.controls == [.want(["A1"], base: ["A1": heads])], "a delta phone is asked with what the Mac holds (\(rig.controls))")
    let plain = SessionRig(dir: dir.appendingPathComponent("b"))
    plain.headsAnswer = heads
    try plain.welcome(v: 1, delta: false); plain.clearSent()
    plain.feed(.notes([NoteAnnounce(id: "A1", seq: 5, title: "", digest: String(repeating: "a", count: 64))]))
    try check(plain.controls == [.want(["A1"])], "a phone without delta is asked the old way")
    let none = SessionRig(dir: dir.appendingPathComponent("c"))
    try none.welcome(v: 1, delta: true); none.clearSent()
    none.feed(.notes([NoteAnnounce(id: "A1", seq: 5, title: "", digest: String(repeating: "a", count: 64))]))
    try check(none.controls == [.want(["A1"])], "nothing held: the whole note is wanted")

    // The Mac answers a want with a delta when the host staged one.
    let file = dir.appendingPathComponent("d.bin"); try Data(repeating: 7, count: 756).write(to: file)
    let sha = sha256Hex(Data(repeating: 7, count: 756))
    rig.exportAnswer = { _ in .file(url: file, size: 756, sha256: sha, seq: 9, digest: String(repeating: "c", count: 64), delta: true) }
    rig.clearSent()
    rig.feed(.want(["A1"], base: ["A1": heads]))
    try check(rig.exportBases.last! == heads, "the host is handed what the phone holds")
    guard case .file(let o)? = rig.controls.first else { throw CheckFailure(description: "no file offer: \(rig.controls)") }
    try check(o.delta && o.size == 756, "the offer says it is a delta")
    let old = SessionRig(dir: dir.appendingPathComponent("e"))
    try old.welcome(v: 1, delta: false); old.clearSent()
    old.exportAnswer = { _ in .refused("none") }
    old.feed(.want(["A1"], base: ["A1": heads]))
    try check(old.exportBases.last! == nil, "a base from a phone that did not say delta is ignored")

    // A delta from the phone: whole is answered with have; short asks for the whole note; refused does too.
    func receive(_ r: SessionRig, xfer: UInt32, delta: Bool) throws {
        let f = dir.appendingPathComponent("in-\(xfer).bin"); try Data(repeating: 1, count: 40).write(to: f)
        let (o, pieces) = try offer(for: f, id: "A1", seq: 3, xfer: xfer)
        send(r, FileOffer(xfer: o.xfer, id: o.id, seq: o.seq, size: o.size, sha256: o.sha256, chunks: o.chunks, delta: delta), pieces)
    }
    rig.installAnswer = { _, _ in .installed(seq: 3, digest: String(repeating: "d", count: 64), ops: 5) }
    rig.clearSent(); try receive(rig, xfer: 1, delta: true)
    try check(rig.controls == [.have(id: "A1", seq: 3, digest: String(repeating: "d", count: 64), ops: 5)], "a whole delta is answered with have")
    rig.installAnswer = { _, _ in .deltaShort }
    rig.clearSent(); try receive(rig, xfer: 2, delta: true)
    try check(rig.controls == [.fileError(xfer: 2, id: "A1", reason: "delta short"), .want(["A1"])], "a delta that fell short: no have, the phone's slot is freed, the whole note is asked for with no base (\(rig.controls))")
    rig.installAnswer = { _, _ in .refused("import: nope") }
    rig.clearSent(); try receive(rig, xfer: 3, delta: true)
    try check(rig.controls.contains(.want(["A1"])) && rig.controls.contains { if case .fileError = $0 { true } else { false } }, "a refused delta: file_error, then the whole note is asked for")
    rig.installAnswer = { _, _ in .installed(seq: 4, digest: String(repeating: "e", count: 64), ops: 6) }
    rig.clearSent(); try receive(rig, xfer: 4, delta: false)
    rig.clearSent()
    rig.feed(.notes([NoteAnnounce(id: "A1", seq: 9, title: "", digest: String(repeating: "b", count: 64))]))
    try check(rig.controls == [.want(["A1"], base: ["A1": heads])], "a whole copy lifts the whole-note-only rule")

    // The core underneath, on real notes: a phone and the Mac model diverge, and deltas bring them together.
    let model = LibraryModel(folder: dir.appendingPathComponent("lib"))
    let phone = try PhoneNote(dir: dir, title: "Shared")
    let first = try phone.export()
    _ = try model.importCopy(from: first.file)
    try phone.addStroke(id: newId(), channels: SampleChannels(x: [1, 2], y: [1, 2], pressure: [0.5, 0.5], elapsedMs: [0, 4], tilt: nil, orientation: nil),
                        brush: Brush(family: .pen, size: .medium, colour: .ink))
    try phone.rename("Phone side")
    // The phone asks the Mac for a delta; the Mac says what it holds.
    var macHeads: [String: String] = [:]
    model.syncHeads(phone.noteId) { macHeads = $0 }
    try linkPump("heads") { !macHeads.isEmpty }
    let phoneDelta = dir.appendingPathComponent("phone.delta")
    let receipt = try phone.note.exportDelta(heads: macHeads.map { AuthorHead(authorId: $0.key, newestId: $0.value) }, destinationPath: phoneDelta.path)
    try check(receipt.anchored && receipt.operations == 2, "the phone's delta holds its two new operations (\(receipt))")
    var merged: Result<SyncResult, Error>?
    model.syncIncomingDelta(file: phoneDelta, noteId: phone.noteId, phone: "Test Phone") { merged = $0 }
    try linkPump("delta merged") { merged != nil }
    guard case .success(let r)? = merged else { throw CheckFailure(description: "delta merge failed: \(String(describing: merged))") }
    try check(r.applied == 2 && r.rejected == 0 && !r.short, "the Mac took both operations (\(r))")
    try check(r.digest == (try phone.note.syncDigest().digest), "the digests agree afterwards")
    // The other way: the Mac's rename comes back to the phone as a delta, and as a copy it is far bigger.
    try model.renameNote(id: phone.noteId, title: "Mac side")
    var export: Result<SyncExport, Error>?
    let phoneHeads = try phone.note.syncHeads().reduce(into: [String: String]()) { $0[$1.authorId] = $1.newestId }
    model.syncExport(noteId: phone.noteId, base: phoneHeads) { export = $0 }
    try linkPump("delta export") { export != nil }
    guard case .success(let e)? = export else { throw CheckFailure(description: "delta export failed") }
    try check(e.delta, "the Mac exports a delta when the phone says what it holds")
    let deltaMerge = try phone.note.mergeDelta(deltaPath: e.file.path)
    try check(deltaMerge.complete && deltaMerge.report.applied == 1 && deltaMerge.report.rejected.isEmpty, "the phone merges the Mac's delta")
    try check(try phone.note.syncDigest().digest == e.digest, "both sides hold the same operations")
    var whole: Result<SyncExport, Error>?
    model.syncExport(noteId: phone.noteId, base: nil) { whole = $0 }
    try linkPump("copy export") { whole != nil }
    guard case .success(let w)? = whole else { throw CheckFailure(description: "copy export failed") }
    try check(!w.delta && w.size > e.size, "without a base the whole note goes (\(w.size) bytes against \(e.size))")
    print("delta check: whole copy \(w.size) bytes, delta \(e.size) bytes")
}


// MARK: - Push (latency-v1 T.3)

@MainActor func pushChecks() throws {
    let held = ["AUTHOR1": "01M7PEC69Z6M1T1WDDDTS8FRSZ"], exported = ["AUTHOR1": "01M7PEC69Z6M1T1WDDDTS8FRT0"]
    let digest = String(repeating: "c", count: 64)
    let dir = linkTemp(); defer { try? FileManager.default.removeItem(at: dir) }
    func stage(_ size: Int, to name: String) throws -> (URL, String) {
        let file = dir.appendingPathComponent(name)
        let bytes = Data(repeating: 7, count: size)
        try bytes.write(to: file)
        return (file, sha256Hex(bytes))
    }
    func answerWithFile(_ rig: SessionRig, size: Int = 756, delta: Bool = true) {
        rig.exportAnswer = { _ in
            let n = UUID().uuidString
            guard let (f, sha) = try? stage(size, to: n + ".bin") else { return .refused("stage") }
            return .file(url: f, size: UInt64(size), sha256: sha, seq: 9, digest: digest, delta: delta, heads: exported)
        }
    }

    // A phone that did not say push is never pushed to; one that did, only once the Mac knows what it holds.
    let plain = SessionRig(dir: dir.appendingPathComponent("a"))
    try plain.welcome(v: 1, delta: true); plain.clearSent()
    plain.feed(.want(["A1"], base: ["A1": held]))
    try check(!plain.session.push("A1") && !plain.session.peerPush, "a phone without push is not pushed to")
    let rig = SessionRig(dir: dir.appendingPathComponent("b"))
    try rig.welcome(v: 1, delta: true, push: true)
    try check(rig.session.peerPush && writtenJSON(rig.controls.first { if case .welcome = $0 { true } else { false } }!)["push"] as? Bool == true, "the Mac says push back to a phone that said it")
    rig.clearSent()
    try check(!rig.session.push("A1"), "heads not known: not pushed, the note is announced instead")

    // A want with a base teaches the heads; the phone's `have` for the same operation set keeps them current.
    answerWithFile(rig)
    rig.feed(.want(["A1"], base: ["A1": held]))
    try check(rig.exportBases.last! == held, "the want's base is handed to the host")
    rig.feed(.have(id: "A1", seq: 9, digest: digest, ops: 4))
    rig.clearSent()
    try check(rig.session.push("A1"), "heads known: pushed")
    try check(rig.exportBases.last! == exported, "the push is exported from what the phone held at the last equal digest (\(String(describing: rig.exportBases.last)))")
    guard case .file(let offer)? = rig.controls.first else { throw CheckFailure(description: "a push sends a file offer with no want: \(rig.controls)") }
    try check(offer.delta && offer.size == 756 && offer.id == "A1", "the pushed file is a delta of the note")
    try check(offer.heads == exported, "the offer says what the Mac held when it exported (remaining-v1 L.4)")

    // Another change while that file is in flight waits for its `have`, and then goes from the new heads.
    try check(rig.session.push("A1"), "a second push while one is in flight is accepted")
    let before = rig.exportBases.count
    rig.clearSent()
    rig.feed(.have(id: "A1", seq: 10, digest: digest, ops: 5))
    try check(rig.exportBases.count == before + 1 && rig.exportBases.last! == exported, "it is sent when the first one is confirmed")
    rig.feed(.have(id: "A1", seq: 11, digest: digest, ops: 6))

    // Whatever else the phone holds, a have means it applied the whole file: it holds what the Mac held when it exported.
    rig.feed(.want(["A2"], base: ["A2": held]))
    rig.feed(.have(id: "A2", seq: 9, digest: String(repeating: "f", count: 64), ops: 9))
    rig.clearSent()
    try check(rig.session.push("A2") && rig.exportBases.last! == exported, "a have teaches the heads whatever its digest says")
    rig.feed(.fileError(xfer: rig.controlsOffer()?.xfer ?? 0, id: "A2", reason: "busy"))
    try check(rig.pushRefused == ["A2"], "a refused push is handed back to be announced")
    try check(!rig.session.push("A2"), "and the heads are forgotten, so the next change is announced")

    // A phone file that says what the phone held: once it is installed, the next push leaves those operations out instead of
    // sending the phone's own typing back to it (remaining-v1 L.4).
    let echo = SessionRig(dir: dir.appendingPathComponent("d"))
    try echo.welcome(v: 1, delta: true, push: true)
    answerWithFile(echo)
    let phoneHeld = ["AUTHOR1": "01M7PEC69Z6M1T1WDDDTS8FRT5", "PHONE": "01M7PEC69Z6M1T1WDDDTS8FRT6"]
    let bytes = Data(repeating: 4, count: 300), sha = sha256Hex(bytes)
    echo.feed(.file(FileOffer(xfer: 2, id: "A1", seq: 4, size: 300, sha256: sha, chunks: 1, delta: true, heads: phoneHeld)))
    echo.feed(.fileChunk(xfer: 2, index: 0, data: bytes))
    echo.feed(.fileEnd(xfer: 2))
    echo.clearSent()
    try check(echo.session.push("A1") && echo.exportBases.last! == phoneHeld, "the phone's file teaches what it holds (\(String(describing: echo.exportBases.last)))")

    // Size decides whether the pen holds a transfer: a small delta goes while the pen is writing, a large copy waits.
    let pen = SessionRig(dir: dir.appendingPathComponent("c"))
    try pen.welcome(v: 1, delta: true, push: true)
    pen.penOn = true
    answerWithFile(pen, size: 756)
    pen.clearSent()
    pen.feed(.want(["A1"], base: ["A1": held]))
    try check(pen.sent.count > 756, "a small delta is sent while the pen is writing (\(pen.sent.count) bytes)")
    pen.feed(.have(id: "A1", seq: 9, digest: digest, ops: 4))
    answerWithFile(pen, size: 70_000, delta: false)
    pen.clearSent()
    pen.feed(.want(["A1"]))
    try check(pen.sent.count < 70_000, "a large copy waits while the pen is writing (\(pen.sent.count) bytes)")
    pen.penOn = false
    pen.tick(after: 0.1)
    try check(pen.sent.count > 70_000, "and goes when the pen has rested (\(pen.sent.count) bytes)")

}

// MARK: - One answer where the two sides differed (deepen-link P.4)

@MainActor func syncPolicyChecks() throws {
    let dir = linkTemp(); defer { try? FileManager.default.removeItem(at: dir) }
    let d1 = String(repeating: "a", count: 64), d2 = String(repeating: "b", count: 64)
    func oneFile(_ r: SessionRig, xfer: UInt32, id: String = "A1", chunk: Int = 40, send chunks: Bool = true) throws {
        let f = dir.appendingPathComponent("p-\(UUID().uuidString).bin"); try Data(repeating: 1, count: chunk).write(to: f)
        let (o, pieces) = try offer(for: f, id: id, seq: 3, xfer: xfer)
        send(r, o, pieces, end: chunks)
    }

    // A new file offered while one is being merged is refused "busy"; the phone's retry brings it back.
    let busy = SessionRig(dir: dir.appendingPathComponent("busy"))
    try busy.welcome(v: 1); busy.clearSent()
    busy.holdInstall = true
    busy.installAnswer = { _, _ in .installed(seq: 4, digest: d1, ops: 2) }
    try oneFile(busy, xfer: 1)
    try check(busy.heldInstall != nil && busy.session.transferInProgress, "the first file is being merged")
    busy.clearSent()
    try oneFile(busy, xfer: 2, id: "A2")
    try check(busy.controls == [.fileError(xfer: 2, id: "A2", reason: "busy")], "a second file while one is merging is refused busy (\(busy.controls))")
    busy.clearSent(); busy.releaseInstall()
    try check(busy.controls == [.have(id: "A1", seq: 4, digest: d1, ops: 2)] && !busy.session.transferInProgress, "the merge's answer is have, and the slot is free (\(busy.controls))")
    busy.clearSent(); busy.holdInstall = false
    try oneFile(busy, xfer: 3, id: "A2")
    try check(busy.controls.contains { if case .have(let id, _, _, _) = $0 { id == "A2" } else { false } }, "the retried file is taken")

    // A chunk that fails to write fails the transfer at once, not at file_end.
    let bad = SessionRig(dir: dir.appendingPathComponent("bad"), diskWrite: { _, _ in throw CocoaError(.fileWriteUnknown) })
    try bad.welcome(v: 1); bad.clearSent()
    try oneFile(bad, xfer: 1, chunk: 40, send: false)
    try check(bad.controls == [.fileError(xfer: 1, id: "A1", reason: "write")] && !bad.session.transferInProgress, "a failed write answers file_error at the chunk (\(bad.controls))")
    try check(bad.stagingFiles.isEmpty, "and leaves nothing staged")

    // A copy whose only extra operations were rejected is not asked for again until the phone's digest changes.
    let gain = SessionRig(dir: dir.appendingPathComponent("gain"))
    try gain.welcome(v: 1); gain.clearSent()
    gain.installAnswer = { _, _ in .installed(seq: 1, digest: d2, ops: 1, rejected: 3, nothingNew: true) }
    gain.feed(.notes([NoteAnnounce(id: "A1", seq: 5, title: "", digest: d1)]))
    try check(gain.controls == [.want(["A1"])], "asked for the first time")
    try oneFile(gain, xfer: 1)
    gain.clearSent()
    gain.feed(.notes([NoteAnnounce(id: "A1", seq: 5, title: "", digest: d1)]))
    try check(gain.controls.isEmpty, "the same operation set is not asked for again (\(gain.controls))")
    gain.feed(.notes([NoteAnnounce(id: "A1", seq: 6, title: "", digest: d2)]))
    try check(gain.controls == [.want(["A1"])], "another operation set is")

    // The bounce guard, both ways: three in a minute, the fourth held back and tried again when a slot frees.
    let guardRig = SessionRig(dir: dir.appendingPathComponent("guard"))
    try guardRig.welcome(v: 1); guardRig.clearSent()
    guardRig.haveDiffers = true
    var asked = 0
    for i in 0..<3 {
        guardRig.feed(.have(id: "A1", seq: Int64(i), digest: d1, ops: 1))
        asked += guardRig.controls.filter { $0 == .want(["A1"]) }.count
        guardRig.clearSent()
    }
    try check(asked == 3, "three requests in a minute go")
    guardRig.feed(.have(id: "A1", seq: 4, digest: d1, ops: 1))
    try check(guardRig.controls.isEmpty && guardRig.logs.contains { $0.contains("guard id=A1 direction=in held-back") }, "the fourth is held back")
    for _ in 0..<62 { guardRig.tick(after: 1); guardRig.session.noteInbound(at: guardRig.now) }
    try check(guardRig.controls.contains(.want(["A1"])), "and goes when a slot frees")

    // No answer after the last chunk: given up after 60 s, on this side too (the phone's retry rule is its own).
    let wait = SessionRig(dir: dir.appendingPathComponent("wait"))
    try wait.welcome(v: 1); wait.clearSent()
    let f = dir.appendingPathComponent("w.bin"), bytes = Data(repeating: 7, count: 200); try bytes.write(to: f)
    let sha = sha256Hex(bytes)
    wait.exportAnswer = { _ in .file(url: f, size: 200, sha256: sha, seq: 3, digest: d1, delta: false) }
    wait.feed(.want(["A1"]))
    for _ in 0..<58 { wait.tick(after: 1); wait.session.noteInbound(at: wait.now) }
    try check(!wait.logs.contains { $0.contains("no answer for transfer") }, "still waiting at 58 s")
    for _ in 0..<5 { wait.tick(after: 1); wait.session.noteInbound(at: wait.now) }
    try check(wait.logs.contains { $0.contains("no answer for transfer") }, "given up after 60 s")
}

// MARK: - Sync

@MainActor func syncChecks() throws {
    // The want computations. v0: by sequence against the last merged one (or the held one); v1: by digest.
    let ann = [NoteAnnounce(id: "A", seq: 5, title: ""), NoteAnnounce(id: "B", seq: 5, title: ""), NoteAnnounce(id: "C", seq: 5, title: ""),
               NoteAnnounce(id: "D", seq: 5, title: ""), NoteAnnounce(id: "E", seq: 5, title: ""), NoteAnnounce(id: "A", seq: 6, title: "")]
    try check(LinkSync.wantV0(announced: ann, merged: ["C": 4], held: ["B": 5, "C": 5, "D": 9], refused: ["E"]) == ["A", "C", "D"],
              "v0 want: unknown or changed sequences, once, never refused ones; the merged record wins over the held sequence")
    let d1 = String(repeating: "a", count: 64), d2 = String(repeating: "b", count: 64)
    let v1ann = [NoteAnnounce(id: "A", seq: 1, title: "", digest: d1), NoteAnnounce(id: "B", seq: 1, title: "", digest: d1),
                 NoteAnnounce(id: "C", seq: 1, title: "", digest: d1), NoteAnnounce(id: "E", seq: 1, title: "", digest: d1),
                 NoteAnnounce(id: "N", seq: 1, title: "")]
    try check(LinkSync.want(announced: v1ann, digests: ["B": d1, "C": d2], refused: ["E"]) == ["A", "C"],
              "v1 want: missing notes and different digests only, never refused ones or entries without a digest")

    let dir = linkTemp(); defer { try? FileManager.default.removeItem(at: dir) }
    let model = LibraryModel(folder: dir.appendingPathComponent("lib"))
    let phone = try PhoneNote(dir: dir, title: "Phone note")
    let v1 = try phone.export()
    try phone.rename("Renamed on phone")
    let v2 = try phone.export()
    try check(v2.seq > v1.seq, "fixture: the second export has a higher sequence")

    let rig = SessionRig(dir: dir.appendingPathComponent("rig"))
    rig.installAnswer = { offer, file in
        MainActor.assumeIsolated {
            do { let s = try model.importCopy(from: file); return .installed(seq: s.localSequence) }
            catch { return .refused("import: \(error.localizedDescription)") }
        }
    }
    rig.wantAnswer = { notes in MainActor.assumeIsolated {
        LinkSync.wantV0(announced: notes, merged: [:], held: Dictionary(model.notes.map { ($0.id, $0.localSequence) }, uniquingKeysWith: max), refused: [])
    } }
    try rig.welcome(); rig.clearSent()

    // want, then transfer, then have.
    rig.feed(.notes([NoteAnnounce(id: phone.noteId, seq: Int64(v1.seq), title: "Phone note")])) 
    try check(rig.controls == [.want([phone.noteId])], "an unknown note is wanted")
    rig.feed(.notes([NoteAnnounce(id: phone.noteId, seq: Int64(v1.seq), title: "")]))
    try check(rig.controls == [.want([phone.noteId])], "a note already requested is not requested twice")
    let (o1, p1) = try offer(for: v1.file, id: phone.noteId, seq: v1.seq, xfer: 1)
    try check(p1.count >= 2, "fixture spans several chunks (\(p1.count))")
    rig.clearSent()
    send(rig, o1, p1)
    try check(rig.controls == [.have(id: phone.noteId, seq: Int64(v1.seq))], "transfer installs and answers have (\(rig.controls))")
    try check(model.notes.map(\.id) == [phone.noteId] && model.isWritable(phone.noteId), "the note is in the library, and writable on the Mac")
    try check(rig.stagingFiles.isEmpty, "the staged file is gone after install")
    try check(rig.installed.first?.1 == Int(o1.size), "the host was handed the whole verified file")
    try check(!rig.session.transferInProgress, "no transfer left open")

    // Nothing wanted when current; wanted again at a higher sequence even though the first request completed.
    rig.clearSent()
    rig.feed(.notes([NoteAnnounce(id: phone.noteId, seq: Int64(v1.seq), title: "")]))
    try check(rig.controls.isEmpty, "a current note is not wanted")
    rig.feed(.notes([NoteAnnounce(id: phone.noteId, seq: Int64(v2.seq), title: "")]))
    try check(rig.controls == [.want([phone.noteId])], "a higher sequence is wanted")

    // Hash mismatch: error, nothing left behind, nothing changed; a retry with good bytes works.
    let (o2, p2) = try offer(for: v2.file, id: phone.noteId, seq: v2.seq, xfer: 2)
    var corrupt = p2; corrupt[0][10] ^= 0xFF
    rig.clearSent()
    send(rig, o2, corrupt)
    try check(rig.controls == [.fileError(xfer: 2, id: phone.noteId, reason: "hash")], "corrupt bytes: file_error hash")
    try check(rig.stagingFiles.isEmpty && model.notes.first?.title == "Phone note", "nothing installed, nothing left in staging")
    // Size mismatch (a chunk missing), out-of-order chunk, too many bytes, and a bad offer.
    rig.clearSent()
    send(rig, o2, Array(p2.dropLast()))
    try check(rig.controls == [.fileError(xfer: 2, id: phone.noteId, reason: "size")] && rig.stagingFiles.isEmpty, "a missing chunk: file_error size")
    rig.clearSent()
    rig.feed(.file(o2)); rig.feed(.fileChunk(xfer: 2, index: 1, data: p2[1]))
    try check(rig.controls == [.fileError(xfer: 2, id: phone.noteId, reason: "chunk")] && rig.stagingFiles.isEmpty && !rig.session.transferInProgress, "an out-of-order chunk aborts and cleans up")
    rig.clearSent()
    var tooBig = o2; tooBig.size = Int64(p2[0].count)
    rig.feed(.file(tooBig)); rig.feed(.fileChunk(xfer: 2, index: 0, data: p2[0] + Data([1])))
    try check(rig.controls == [.fileError(xfer: 2, id: phone.noteId, reason: "chunk")] && rig.stagingFiles.isEmpty, "more bytes than the offer: aborted")
    for (name, bad) in [("oversize", FileOffer(xfer: 3, id: "A", seq: 1, size: Int64(LinkLimits.maxFileBytes) + 1, sha256: o2.sha256, chunks: 10_000)),
                        ("zero size", FileOffer(xfer: 3, id: "A", seq: 1, size: 0, sha256: o2.sha256, chunks: 1)),
                        ("bad hash", FileOffer(xfer: 3, id: "A", seq: 1, size: 10, sha256: "zz", chunks: 1)),
                        ("too few chunks", FileOffer(xfer: 3, id: "A", seq: 1, size: 200_000, sha256: o2.sha256, chunks: 2)),
                        ("more chunks than bytes", FileOffer(xfer: 3, id: "A", seq: 1, size: 3, sha256: o2.sha256, chunks: 4))] {
        rig.clearSent(); rig.feed(.file(bad))
        try check(rig.controls == [.fileError(xfer: 3, id: bad.id, reason: "bad offer")] && !rig.session.transferInProgress, "\(name): offer refused")
    }
    // A stale chunk or file_end for nothing is ignored; a second offer while busy is refused without disturbing the first.
    rig.clearSent()
    rig.feed(.fileChunk(xfer: 99, index: 0, data: Data([1]))); rig.feed(.fileEnd(xfer: 99))
    try check(rig.controls.isEmpty, "late chunks of no transfer are ignored")
    rig.feed(.file(o2))
    rig.feed(.file(FileOffer(xfer: 4, id: "Z", seq: 1, size: 10, sha256: o2.sha256, chunks: 1)))
    try check(rig.controls == [.fileError(xfer: 4, id: "Z", reason: "busy")] && rig.session.transferInProgress, "a second offer while busy is refused")
    for (i, p) in p2.enumerated() { rig.feed(.fileChunk(xfer: 2, index: UInt32(i), data: p)) }
    rig.clearSent(); rig.feed(.fileEnd(xfer: 2))
    try check(rig.controls == [.have(id: phone.noteId, seq: Int64(v2.seq))] && model.notes.first?.title == "Renamed on phone", "merge-when-newer: the first transfer still completed")
    try check(rig.stagingFiles.isEmpty, "staging empty")
    // An older copy sent anyway: have with the Mac's sequence, library unchanged.
    rig.clearSent()
    let (oOld, pOld) = try offer(for: v1.file, id: phone.noteId, seq: v1.seq, xfer: 5)
    send(rig, oOld, pOld)
    try check(rig.controls == [.have(id: phone.noteId, seq: Int64(v2.seq))] && model.notes.first?.title == "Renamed on phone", "an older copy is merged as all duplicates and answered have with the Mac's sequence")
    // The connection dropping mid-transfer leaves nothing.
    rig.feed(.file(o2)); rig.feed(.fileChunk(xfer: 2, index: 0, data: p2[0]))
    try check(!rig.stagingFiles.isEmpty, "a partial transfer is staged while it runs")
    rig.session.connectionClosed()
    try check(rig.stagingFiles.isEmpty && rig.events.last == "closed", "a dropped connection deletes the partial file")

    // A different note under a Mac note's ID (another creation) is refused by the merge; the Mac note is untouched.
    let macId = try model.createNote(title: "Mine", notebook: nil)
    let impostor = try PhoneNote(dir: dir, title: "Impostor", noteId: macId)
    let imp = try impostor.export()
    let rig2 = SessionRig(epoch: 9, dir: dir.appendingPathComponent("rig2"))
    rig2.installAnswer = rig.installAnswer; rig2.wantAnswer = rig.wantAnswer
    try rig2.welcome(); rig2.clearSent()
    rig2.feed(.notes([NoteAnnounce(id: macId, seq: Int64(imp.seq + 100), title: "")]))
    let (oImp, pImp) = try offer(for: imp.file, id: macId, seq: imp.seq, xfer: 1)
    send(rig2, oImp, pImp)
    guard case .fileError(1, macId, let reason)? = rig2.controls.last else { throw CheckFailure(description: "Mac note offer is refused (\(rig2.controls))") }
    try check(reason.hasPrefix("import:") && rig2.stagingFiles.isEmpty, "merging a different note's copy is refused: \(reason)")
    try model.open(id: macId)
    try check(model.drawing?.title == "Mine" && model.isWritable(macId), "the Mac note is untouched")

    // Reload in place: the shown note swaps to the newer copy without ever being empty, viewport untouched by the model.
    let dir2 = linkTemp(); defer { try? FileManager.default.removeItem(at: dir2) }
    let m2 = LibraryModel(folder: dir2.appendingPathComponent("lib"))
    _ = try m2.importCopy(from: v1.file)
    try m2.open(id: phone.noteId)
    let before = m2.drawing, generation = m2.generation
    _ = try m2.importCopy(from: v2.file)
    var emptyTurns = 0, swappedIds: Set<String>?
    m2.reloadInPlace(id: phone.noteId) { swappedIds = $0 }
    try linkPump("reload in place") { if m2.drawing == nil { emptyTurns += 1 }; return swappedIds != nil }
    try check(emptyTurns == 0 && m2.drawing !== before && m2.drawing?.title == "Renamed on phone" && m2.generation > generation, "reload swaps a new drawing in, never an empty one")
    m2.reloadInPlace(id: "someone-else") { _ in swappedIds = ["wrong"] }
    for _ in 0..<100 { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.002)) }
    try check(swappedIds != ["wrong"], "reloading a note that is not shown does nothing")
}

// MARK: - Live frames behind an incoming file (remaining-v1 L.5)

/// A phone sends a 2.6 MB note at 20 Mbit/s (a 65,000-byte chunk every 26 ms) to a Mac whose disk takes 15 ms per chunk, while
/// its pen sends a frame every 16.7 ms on the same connection. Each frame is timed from the moment the connection read it to
/// the moment it reached live ink. With the chunks written on the connection's own queue a frame waits behind a write; with
/// them written on the files queue it does not. The note still arrives whole.
@MainActor func bulkInputChecks() throws {
    func run(offQueue: Bool) throws -> (p50: Double, p95: Double, max: Double, n: Int, installed: Bool) {
        let connection = DispatchQueue(label: "check.link.connection"), filesQueue = DispatchQueue(label: "check.link.files")
        let sentAt = OSAllocatedUnfairLock(initialState: [UInt32: UInt64]())
        let ages = OSAllocatedUnfairLock(initialState: [Double]())
        let rig = SessionRig(run: { connection.async(execute: $0) }, files: offQueue ? { filesQueue.async(execute: $0) } : nil,
                             diskWrite: { usleep(15_000); try $0.write(contentsOf: $1) })
        rig.onLive = { data in
            guard data.count == 5 else { return }
            let i = data.dropFirst().reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            if let t = sentAt.withLock({ $0.removeValue(forKey: i) }) { ages.withLock { $0.append(Double(monotonicNs() - t) / 1e6) } }
        }
        try connection.sync { _ = try rig.welcome(v: 1, delta: true) }
        let chunks = 40, size = chunks * 65_000
        let data = Data((0..<size).map { UInt8($0 % 251) })
        let sha = sha256Hex(data)
        connection.sync { rig.feed(.control(.file(FileOffer(xfer: 3, id: "01HBULKNOTE0000000000000000", seq: 2, size: Int64(size), sha256: sha, chunks: Int64(chunks), delta: false)))) }
        // Arrivals in time order: chunks at 2.5 MB/s, frames at 60 Hz, each handed to the connection queue when it is due.
        var events: [(at: Double, chunk: Int?, frame: UInt32?)] = (0..<chunks).map { (Double($0) * 26.0, $0, nil) }
        events += (0..<Int(Double(chunks) * 26 / 16.7)).map { (Double($0) * 16.7 + 3, nil, UInt32($0)) }
        events.sort { $0.at < $1.at }
        let start = monotonicNs()
        for e in events {
            let due = start + UInt64(e.at * 1e6)
            while monotonicNs() < due { usleep(200) }
            if let c = e.chunk {
                let piece = data.subdata(in: c * 65_000..<(c + 1) * 65_000)
                connection.async { rig.feed(.fileChunk(xfer: 3, index: UInt32(c), data: piece)) }
            } else if let i = e.frame {
                let now = monotonicNs()
                sentAt.withLock { $0[i] = now }
                connection.async { rig.feed(.preview(Data([0x50, UInt8(i >> 24 & 255), UInt8(i >> 16 & 255), UInt8(i >> 8 & 255), UInt8(i & 255)]))) }
            }
        }
        connection.sync { rig.feed(.control(.fileEnd(xfer: 3))) }
        // The end is checked once the files queue has written everything, then the install replies on the connection queue.
        for _ in 0..<200 where rig.installed.isEmpty { filesQueue.sync {}; connection.sync {}; usleep(10_000) }
        let a = ages.withLock { $0 }.sorted()
        func at(_ p: Double) -> Double { a.isEmpty ? -1 : a[min(a.count - 1, Int(Double(a.count) * p))] }
        return (at(0.5), at(0.95), a.last ?? -1, a.count, rig.installed.first?.1 == size)
    }
    let inline = try run(offQueue: false), off = try run(offQueue: true)
    print(String(format: "  live frames behind an incoming file, disk 15 ms a chunk: on the connection queue p50 %.1f p95 %.1f max %.1f ms (n=%d); on the files queue p50 %.1f p95 %.1f max %.1f ms (n=%d)",
                 inline.p50, inline.p95, inline.max, inline.n, off.p50, off.p95, off.max, off.n))
    try check(inline.installed && off.installed, "the note arrives whole either way")
    try check(off.p95 <= 8, "with the files queue a slow disk adds at most 8 ms p95 to live frames (\(off.p95) ms)")
}

/// Remaining-v1 merge: the connection stops reading while the Mac's own disk is 4 MB behind on an incoming note (L.5) and the
/// watchdog counts any inbound byte as life with a 5 s limit (K.1). A phone that is alive but not being read is not a dead one.
@MainActor func slowDiskWatchdogChecks() throws {
    func rigWithStuckDisk() throws -> (SessionRig, OSAllocatedUnfairLock<[@Sendable () -> Void]>) {
        let queued = OSAllocatedUnfairLock(initialState: [@Sendable () -> Void]())
        let rig = SessionRig(files: { block in queued.withLock { $0.append(block) } })
        try rig.welcome(v: 1, delta: true)
        rig.feed(.pad(on: true)) // the 5 s limit
        let chunks = 80, size = 65_000
        rig.feed(.control(.file(FileOffer(xfer: 3, id: "01HSTUCKDISK000000000000000", seq: 2, size: Int64(chunks * size), sha256: String(repeating: "0", count: 64), chunks: Int64(chunks), delta: false))))
        for c in 0..<70 { rig.feed(.fileChunk(xfer: 3, index: UInt32(c), data: Data(repeating: 7, count: size))) }
        return (rig, queued)
    }
    let (stuck, queued) = try rigWithStuckDisk()
    try check(stuck.session.fileBacklog > LinkSession.maxFileBacklog, "the disk is more than 4 MB behind (\(stuck.session.fileBacklog))")
    for _ in 0..<20 { stuck.tick(after: 0.5) } // 10 s: the connection is not reading, and says nothing
    try check(!stuck.closed, "a phone is not dropped as dead while the Mac's own disk is stuck behind (10 s, active session)")
    let pings = stuck.pings.count
    try check(pings >= 8, "the Mac keeps pinging meanwhile (\(pings))")
    // The disk catches up: the phone gets a full window from here, and one that is then silent is closed as before.
    for block in queued.withLock({ let b = $0; $0 = []; return b }) { block() }
    try check(stuck.session.fileBacklog == 0, "the disk caught up")
    for _ in 0..<8 { stuck.tick(after: 0.5) }
    try check(!stuck.closed, "4 s after the disk caught up the phone still has its window")
    for _ in 0..<4 { stuck.tick(after: 0.5) }
    try check(stuck.closed, "a phone silent for 5 s after the Mac reads again is closed")

    // A disk that never recovers does not keep a link up for ever.
    let (hung, _) = try rigWithStuckDisk()
    for _ in 0..<80 { hung.tick(after: 0.5) } // 40 s
    try check(hung.closed, "a disk stuck for more than 30 s no longer excuses the silence")
}

/// Remaining-v1 merge: the same phone connects again (K.2, the old session is told `bye: replaced`) while the old connection's
/// incoming note is still being written on its files queue (L.5). The old partial file must go once, after its queued writes, and
/// never install; the new connection's transfer of the same note completes and leaves staging empty.
@MainActor func replacedWhileWritingChecks() throws {
    let queued = OSAllocatedUnfairLock(initialState: [@Sendable () -> Void]())
    let old = SessionRig(files: { block in queued.withLock { $0.append(block) } })
    try old.welcome(v: 1, delta: true)
    let source = old.dir.appendingPathComponent("note.bin")
    try Data((0..<60).map { UInt8($0) }).write(to: source)
    let (o1, pieces) = try offer(for: source, id: "01HREPLACED00000000000000A", seq: 4, xfer: 1, chunkSize: 20)
    old.feed(.file(o1))
    old.feed(.fileChunk(xfer: 1, index: 0, data: pieces[0])) // written later: the disk is behind
    try check(old.stagingFiles.count == 1, "the old connection has its partial file in staging")
    // The new connection of the same phone takes over (a fresh session on the same staging folder, its files queue in order).
    old.clearSent()
    old.session.close(bye: "replaced")
    try check(old.closed && old.controls.contains(.bye(reason: "replaced")), "the old session is closed with bye: replaced")
    try check(old.stagingFiles.count == 1, "the partial file is not removed from under a write still queued")
    let new = SessionRig(dir: old.dir)
    try new.welcome(v: 1, delta: true)
    send(new, o1, pieces)
    try check(new.installed.count == 1, "the new connection's transfer completes (\(new.installed.count))")
    // The old queue now catches up: the write, then the abort, in order.
    for block in queued.withLock({ let b = $0; $0 = []; return b }) { block() }
    try check(old.installed.isEmpty, "the replaced session never installs its partial note")
    try check(old.stagingFiles.isEmpty, "staging is empty: the old partial file is gone and the new one was removed after install (\(old.stagingFiles))")
    try check(old.logs.contains { $0.contains("transfer-aborted") && $0.contains("partial-file-removed=true") }, "the abort is logged once the file is gone")
}

// MARK: - What a connection carries, and an incoming file's order (improve-v1 A3, A4)

/// Every hello of `code/shared/link-v1/negotiate-v1.json`: what the Mac refuses, says in welcome and then acts on. The phone's
/// tests run the other half of the same table.
@MainActor func negotiationChecks() throws {
    let rows = try sharedJSON("link-v1/negotiate-v1.json")["mac"] as! [[String: Any]]
    try check(rows.count == 128, "128 hellos (\(rows.count))")
    func side(_ any: Any?) -> (v: Int, on: Set<String>) { let d = any as! [String: Any]; return (d["v"] as! Int, Set(d["on"] as! [String])) }
    func named(_ flags: [(String, Bool)]) -> Set<String> { Set(flags.filter(\.1).map(\.0)) }
    for row in rows {
        let hello = side(row["hello"])
        let rig = SessionRig()
        let token = PairedPhoneStore.newToken()
        rig.store.add(PairedPhone(phoneId: rig.phoneId, name: "Galaxy S23 Ultra", token: token))
        rig.hello(token: token, v: hello.v, delta: hello.on.contains("delta"), push: hello.on.contains("push"), keep: hello.on.contains("keep"),
                  ptime: hello.on.contains("ptime"), tools: hello.on.contains("tools"))
        let welcome = rig.controls.compactMap { control -> (v: Int, on: Set<String>)? in
            guard case .welcome(let v, _, _, _, let delta, let push, let keep, let ptime, let tools) = control else { return nil }
            return (Int(v), named([("delta", delta), ("push", push), ("keep", keep), ("ptime", ptime), ("tools", tools)]))
        }.first
        if row["refused"] != nil {
            try check(welcome == nil && rig.controls == [.bye(reason: "version")] && rig.closed, "hello v\(hello.v) \(hello.on) is refused for its version (\(rig.controls))")
            continue
        }
        let says = side(row["welcome"]), features = side(row["features"])
        try check(welcome?.v == says.v && welcome?.on == says.on, "hello v\(hello.v) \(hello.on.sorted()): welcome says v\(says.v) \(says.on.sorted()) (\(String(describing: welcome)))")
        let s: LinkSession = rig.session
        let acted = named([("delta", s.peerDelta), ("push", s.peerPush), ("keep", s.peerKeep), ("ptime", s.peerPointerTime), ("tools", s.peerTools)])
        try check(s.peerVersion == features.v && acted == features.on, "hello v\(hello.v) \(hello.on.sorted()): the Mac acts on v\(features.v) \(features.on.sorted()) (v\(s.peerVersion) \(acted.sorted()))")
    }
}

/// A file refused part way says so once, whatever of it arrives afterwards, and a write that fails behind `file_end` says so once.
@MainActor func incomingOrderChecks() throws {
    let data = Data((0..<300).map { UInt8($0 % 251) })
    let sha = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    let offer = FileOffer(xfer: 4, id: "A1", seq: 1, size: Int64(data.count), sha256: sha, chunks: 3)
    let parts = (0..<3).map { data.subdata(in: ($0 * 100)..<(($0 + 1) * 100)) }

    let rig = SessionRig()
    try rig.welcome(v: 1); rig.clearSent()
    rig.feed(.file(offer)); rig.feed(.fileChunk(xfer: 4, index: 1, data: parts[1]))
    for (i, part) in parts.enumerated() { rig.feed(.fileChunk(xfer: 4, index: UInt32(i), data: part)) }
    rig.feed(.fileEnd(xfer: 4))
    try check(rig.controls == [.fileError(xfer: 4, id: "A1", reason: "chunk")] && rig.installed.isEmpty && rig.stagingFiles.isEmpty,
              "after a refusal the rest of the file is ignored (\(rig.controls))")

    final class Held: @unchecked Sendable { var blocks: [@Sendable () -> Void] = [] }
    let held = Held()
    let slow = SessionRig(files: { held.blocks.append($0) }, diskWrite: { _, _ in throw CocoaError(.fileWriteUnknown) })
    try slow.welcome(v: 1); slow.clearSent()
    slow.feed(.file(offer))
    for (i, part) in parts.enumerated() { slow.feed(.fileChunk(xfer: 4, index: UInt32(i), data: part)) }
    slow.feed(.fileEnd(xfer: 4))
    try check(slow.controls.isEmpty && slow.session.transferInProgress, "nothing is said before the disk has been asked")
    while !held.blocks.isEmpty { held.blocks.removeFirst()() }
    try check(slow.controls == [.fileError(xfer: 4, id: "A1", reason: "write")] && !slow.session.transferInProgress && slow.stagingFiles.isEmpty,
              "a write failing behind file_end refuses the file once, as a write (\(slow.controls))")

    // The core refuses by name a hash given before the end (N4). The session cannot get there on its own, so the plan is made to
    // disagree with it: with the hash still to come, the same transfer starts again behind the session's back.
    let later = Held()
    let odd = SessionRig(files: { later.blocks.append($0) })
    try odd.welcome(v: 1); odd.clearSent()
    odd.feed(.file(offer))
    for (i, part) in parts.enumerated() { odd.feed(.fileChunk(xfer: 4, index: UInt32(i), data: part)) }
    odd.feed(.fileEnd(xfer: 4))
    odd.session.plan.closed(); odd.session.plan.connected(version: 1, delta: false, push: false)
    _ = odd.session.plan.peerFile(offer: offer, nowMs: 0)
    while !later.blocks.isEmpty { later.blocks.removeFirst()() }
    try check(odd.controls == [.fileError(xfer: 4, id: "A1", reason: "order")] && odd.installed.isEmpty && odd.stagingFiles.isEmpty && !odd.session.transferInProgress,
              "a hash out of order is caught and refuses the file (\(odd.controls))")
    try check(odd.logs.contains { $0.hasPrefix("link: incoming-order id=A1 ") }, "and says so in the log (\(odd.logs))")
}

// MARK: - One stream of events (deepen-link-v2 R)

/// Every kind of message a phone can send is sorted in one place: acted on by the session, handed up as one `.message` event, or not
/// expected (logged once per kind). Messages that are not a phone's are ignored with one line, however often they come.
func relayChecks() throws {
    let rig = SessionRig()
    try rig.welcome(v: 1, delta: true, push: true, ptime: true, tools: true)
    rig.logs.removeAll()
    let wire = WireRect(x: 1, y: 2, w: 300, h: 150)
    let tool = PadToolMessage(tool: .pen, pen: .fountain, sizes: [:], inks: [:], lassoBox: false, n: 1)
    let path = PadPath(kind: .erase, id: "P1", note: "N1", sheet: "S1", space: .canvas, pts: [1, 2, 3, 4], phase: .begin)
    let handedUp: [LinkMessage] = [.viewing("A"), .pad(on: true), .padMode(local: true, aspect: 2.05, read: false), .scroll(dx: 1, dy: 2, zoom: 1),
                                   .frame(rect: wire), .tool(tool: tool), .path(path: path), .history(redo: true), .pointerMode(v: 1, on: true)]
    for message in handedUp { rig.feed(message) }
    try check(rig.viewing == ["A"] && rig.pad == [true] && rig.padModes.count == 1 && rig.scrolls.count == 1 && rig.frames == [CGRect(x: 1, y: 2, width: 300, height: 150)]
              && rig.toolMessages == [tool] && rig.paths == [path] && rig.histories == [true] && rig.pointerModes.count == 1 && rig.handedUpOther.isEmpty,
              "every message the session hands up arrives as one event carrying the message")
    try check(rig.logs.isEmpty, "a handed-up message logs nothing")
    // The Mac's own messages, sent by a phone, are not acted on: one line per kind.
    let wrongWay: [LinkMessage] = [.pairRequest, .denied(left: 1), .udp(port: 1, key: "0000000000000001"), .pointerState(v: 1, ready: true, message: "x"),
                                   .strokeAck(id: "A", ok: true, why: nil), .target(info: nil)]
    for message in wrongWay + wrongWay { rig.feed(message) }
    let lines = rig.logs.filter { $0.contains("not-expected-from-phone") }
    try check(lines.count == 6 && Set(lines).count == 6, "six kinds not expected from a phone: one line each, however often they come (\(lines))")
    try check(!lines.contains { $0.contains("0000000000000001") || $0.contains("\"x\"") }, "a line names the kind and nothing of what it carried")
    try check(rig.viewing == ["A"] && rig.pad == [true] && rig.handedUpOther.isEmpty, "they changed nothing and went nowhere")
    // Before welcome only hello, code and bye are read: a message to hand up is not.
    let early = SessionRig()
    early.hello()
    early.feed(.viewing("A")); early.feed(.pad(on: true)); early.feed(.pairRequest)
    try check(early.viewing.isEmpty && early.pad.isEmpty && !early.logs.contains { $0.contains("not-expected") }, "before welcome nothing is sorted: hello, code and bye only")
    // A session nobody listens to answers a request with its fallback and never crashes.
    let deaf = SessionRig()
    _ = try deaf.welcome(v: 1, delta: true)
    deaf.session.events = nil
    deaf.feed(.viewing("A")); deaf.feed(.want(["N1"], base: nil))
    try check(deaf.viewing.isEmpty && !deaf.closed, "with no sink an event is dropped and the session carries on")
}
