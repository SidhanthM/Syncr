import CoreGraphics
import CryptoKit
import os
import Foundation
import Metal
import Network
import SyncrCore

// Wi-Fi link v0, Mac side (tasks/archive/contracts/wifi-link-v0.md section 6, item 1). Framing and hostile
// input, every shared vector, pairing, clock maths, the sync state machine, mirror mode, the Stream
// target and finally a real loopback socket through the Network.framework layer with a Swift fake
// phone. Everything runs on disposable libraries and binds to 127.0.0.1 only.

private func temp() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("syncr-link-" + UUID().uuidString) }

@MainActor private func pump(_ what: String, timeout: Double = 15, until condition: () -> Bool) throws {
    try spinMainLoop(what, timeout: timeout, until: condition)
}

private func frames(_ data: Data) throws -> [LinkFrame] {
    var d = LinkFrameDecoder(); d.append(data)
    var out: [LinkFrame] = []
    while let f = try d.next() { out.append(f) }
    return out
}

private func controls(_ data: Data) -> [LinkControl] {
    ((try? frames(data)) ?? []).compactMap { if case .control(let c) = $0 { c } else { nil } }
}

/// A framed message of any kind with an arbitrary body.
private func rawFrame(kind: UInt8, _ body: Data) -> Data { LinkFrameDecoder.frame(core: Data([kind]) + body) }

private func sha256Hex(_ data: Data) -> String { Data(SHA256.hash(data: data)).hex }


// MARK: - Framing and hostile input

private func framingChecks() throws {
    func decodeError(_ data: Data) -> LinkProtocolError? {
        do { _ = try frames(data) } catch { return error as? LinkProtocolError }
        return nil
    }
    try check(decodeError(Data([0, 0, 0, 0])) == .badLength(0), "length 0 closes")
    try check(decodeError(Data([0, 1, 0, 1, 0x4A])) == .badLength(65537), "length 65537 closes")
    try check(decodeError(Data([0xff, 0xff, 0xff, 0xff])) == .badLength(Int(UInt32.max)), "length 4 GiB closes before any buffering")
    try check(decodeError(rawFrame(kind: 0x99, Data([1, 2]))) == .unknownKind(0x99), "unknown kind closes")
    try check(decodeError(rawFrame(kind: 0x4A, Data("{".utf8))) != nil, "truncated JSON closes")
    try check(decodeError(rawFrame(kind: 0x4A, Data("[1]".utf8))) != nil, "non-object JSON closes")
    try check(decodeError(rawFrame(kind: 0x4A, Data("{\"x\":1}".utf8))) != nil, "missing t closes")
    try check(decodeError(rawFrame(kind: 0x4A, Data("{\"t\":5}".utf8))) != nil, "non-string t closes")
    try check(decodeError(rawFrame(kind: 0x4A, Data("{\"t\":\"ping\",\"id\":true,\"at\":1}".utf8))) != nil, "boolean where a number belongs closes")
    try check(decodeError(rawFrame(kind: 0x4A, Data("{\"t\":\"ping\",\"id\":-1,\"at\":1}".utf8))) != nil, "negative id closes")
    try check(decodeError(rawFrame(kind: 0x4A, Data("{\"t\":\"ping\",\"id\":1.5,\"at\":1}".utf8))) != nil, "fractional id closes")
    try check(decodeError(rawFrame(kind: 0x4A, Data("{\"t\":\"ping\",\"id\":1e999,\"at\":1}".utf8))) != nil, "overflowing number closes")
    try check(decodeError(rawFrame(kind: 0x4A, Data(String(repeating: "[", count: 60_000).utf8))) != nil, "deeply nested JSON closes, no crash")
    try check(decodeError(rawFrame(kind: 0x4A, Data("{\"t\":\"hello\",\"v\":0,\"phone_id\":\"x\",\"token\":5}".utf8))) != nil, "token of the wrong type closes")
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

private func vectorChecks() throws {
    var types = Set<String>()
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
            let json = v["json"] as! [String: Any]
            // The vector's own JSON (key order free) reads as the same message.
            let fromJSON = try parseControl(String(decoding: JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]), as: UTF8.self))
            try check(fromBytes == fromJSON, "\(name): framed bytes and json agree")
            // What we write is exactly the phone's writer output, and means the same.
            try check(fromBytes.framed() == framed, "\(name): produced bytes identical to the vector")
            try check(try frames(fromBytes.framed()) == [.control(fromBytes)], "\(name): round trip")
            try check(try writtenJSON(fromBytes).isEqual(to: json), "\(name): produced JSON equals the vector's values")
            types.insert(json["t"] as! String)
        }
    }
    for t in ["hello", "welcome", "pair", "code", "paired", "denied", "bye", "ping", "pong", "notes", "want", "file", "file_end", "have", "file_error", "viewing", "pad", "target",
              "padmode", "scroll", "frame", "udp", "pointermode", "pointerstate", "pointer", "stroke_ack", "stroke_rev", "tool", "path", "history"] {
        try check(types.contains(t), "a vector for \(t)")
    }
    // Spot values, so a symmetric mistake in parse and encode cannot hide.
    let welcome = try parseControl("{\"t\":\"welcome\",\"v\":0,\"mac\":\"MacBook Air\",\"mac_id\":\"fedcba9876543210fedcba9876543210\",\"epoch\":7}")
    try check(welcome == .welcome(v: 0, mac: "MacBook Air", macId: "fedcba9876543210fedcba9876543210", epoch: 7), "welcome values")
    let notes = try decodeText("{\"t\":\"notes\",\"notes\":[{\"id\":\"01JCN0TE000000000000000001\",\"seq\":42,\"title\":\"Ünïcode\"},{\"id\":5},{\"id\":\"bad id!\",\"seq\":1}]}")
    try check(notes.message == .notes([NoteAnnounce(id: "01JCN0TE000000000000000001", seq: 42, title: "Ünïcode")]) && notes.skipped == 2, "notes keep good entries and skip (and count) bad ones")
    try check(refused("{\"t\":\"have\",\"id\":\"A\",\"seq\":18446744073709551615}"), "a sequence above i64 is refused, not wrapped")
    try check(try parseControl("{\"t\":\"have\",\"id\":\"A\",\"seq\":9223372036854775807}") == .have(id: "A", seq: Int64.max), "the largest sequence survives")
}

/// The same input, the same answer: every row of the bad-input table, through the codec the app uses.
private func badInputChecks() throws {
    func hasKey(_ any: Any, _ key: String) -> Bool {
        if let d = any as? [String: Any] { return d[key] != nil || d.values.contains { hasKey($0, key) } }
        if let a = any as? [Any] { return a.contains { hasKey($0, key) } }
        return false
    }
    let list = try sharedFile("vectors-bad.json")["vectors"] as! [[String: Any]]
    try check(list.count >= 60, "one case per rule (\(list.count))")
    for v in list {
        let name = v["name"] as! String, outcome = v["outcome"] as! String
        let bytes: Data
        if let hex = v["body_hex"] as? String { bytes = Data(hex: hex)! }
        else if let r = v["body_repeat"] as? [String: Any] {
            bytes = Data([0x4A]) + Data(((r["prefix"] as! String) + String(repeating: r["unit"] as! String, count: r["count"] as! Int) + (r["suffix"] as! String)).utf8)
        } else { bytes = Data([0x4A]) + Data((v["body"] as! String).utf8) }
        let decoded = try? LinkCodec.decode(bytes)
        if outcome == "error" { try check(decoded == nil, "\(name): accepted"); continue }
        guard let got = decoded else { throw CheckFailure(description: "\(name): refused") }
        if outcome == "ignored" { try check(got.message == nil && got.ignored != nil, "\(name): not ignored"); continue }
        guard let message = got.message else { throw CheckFailure(description: "\(name): ignored") }
        let written = Data(try encodeLinkMessage(message: message))
        if outcome.hasPrefix("absent:") {
            let field = String(outcome.dropFirst(7))
            try check(!hasKey(try JSONSerialization.jsonObject(with: written.dropFirst()), field), "\(name): kept \(field)")
        } else if outcome.hasPrefix("skipped:") {
            try check(got.skipped == UInt32(outcome.dropFirst(8)), "\(name): skipped \(got.skipped), wanted \(outcome)")
        } else if outcome.hasPrefix("json:") {
            try check(String(decoding: written.dropFirst(), as: UTF8.self) == String(outcome.dropFirst(5)), "\(name): wrote \(String(decoding: written.dropFirst(), as: UTF8.self))")
        } else { throw CheckFailure(description: "\(name): unknown outcome \(outcome)") }
    }
}

/// The parts that stay native (file chunk, datagram) against vectors-binary.json.
private func binaryVectorChecks() throws {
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

private func clockChecks() throws {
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
private func watchdogChecks() throws {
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
private func latePointerChecks() throws {
    // Negotiated both ways: a phone that asks is told, one that does not ask is not.
    let rig = SessionRig(); try rig.welcome(v: 1, ptime: true)
    try check(rig.welcomeSaid?.ptime == true, "a v1 phone that stamps its pointer packets is told the Mac reads the stamps")
    let plain = SessionRig(); try plain.welcome(v: 1)
    try check(plain.welcomeSaid?.ptime == false, "a phone that did not ask is not offered it")
    let v0 = SessionRig(); try v0.welcome(v: 0, ptime: true)
    try check(!v0.session.peerPointerTime, "a v0 phone never takes part")
    try check(writtenJSON(.hello(device: "x", phoneId: "p", token: nil, v: 1))["ptime"] == nil && writtenJSON(.welcome(v: 1, mac: "m", macId: "i", epoch: 1))["ptime"] == nil, "no ptime key unless set")
    let stamped = PointerPacket(seq: 3, dx: 1, dy: 2, sx: 0, sy: 0, buttons: 1, click: 0, sentMs: 123_456)
    try check(try roundTripped(LinkControl.pointer(stamped)) == .pointer(stamped), "ts round-trips")
    try check(writtenJSON(LinkControl.pointer(PointerPacket(seq: 1, dx: 1, dy: 0, sx: 0, sy: 0, buttons: 0, click: 0)))["ts"] == nil, "an unstamped packet writes no ts")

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
private func strokeKeepChecks() throws {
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
    try check(try parseControl("{\"t\":\"stroke_ack\",\"id\":\"ABC\",\"ok\":false,\"why\":\"gone\"}") == .strokeAck(id: "ABC", ok: false, why: "gone"), "stroke_ack with why parses")
    try check(try parseControl("{\"t\":\"stroke_rev\",\"id\":\"ABC\",\"rev\":7,\"vp\":[1,2,3,0]}") == .strokeRev(id: "ABC", rev: 7, vp: [1, 2, 3, 0]), "stroke_rev with vp parses")
    try check(try parseControl("{\"t\":\"stroke_rev\",\"id\":\"ABC\",\"rev\":7,\"vp\":[1,2]}") == .strokeRev(id: "ABC", rev: 7), "a malformed placement is ignored, not refused")
    try check(LiveInk.viewport(echo: [1000, 500, 2, 1]) == Viewport(left: 1000, top: 500, zoom: 2, unbounded: true) && LiveInk.viewport(echo: [0, 0, 0, 0]) == nil, "an echo reads as a viewport, a zero zoom as none")

    // The wire forms.
    try check(try parseControl("{\"t\":\"stroke_ack\",\"id\":\"ABC\",\"ok\":true}") == .strokeAck(id: "ABC", ok: true), "stroke_ack parses")
    try check(try parseControl("{\"t\":\"stroke_rev\",\"id\":\"ABC\",\"rev\":7}") == .strokeRev(id: "ABC", rev: 7), "stroke_rev parses")
    try check((try? parseControl("{\"t\":\"stroke_rev\",\"id\":\"ABC\",\"rev\":-1}")) == nil, "a negative revision is refused")
    try check((try? parseControl("{\"t\":\"stroke_ack\",\"id\":\"a b\",\"ok\":true}")) == nil, "a bad stroke ID is refused")
}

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
        let d = dir ?? temp()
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

// MARK: - Pairing

private func pairingChecks() throws {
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

@MainActor private func deltaChecks() throws {
    let heads = ["AUTHOR1": "01M7PEC69Z6M1T1WDDDTS8FRSZ"]
    // The wire: additions are written only when used, and read back.
    let hello = try parseControl("{\"t\":\"hello\",\"v\":1,\"device\":\"x\",\"phone_id\":\"0123456789abcdef0123456789abcdef\",\"token\":null,\"delta\":true}")
    try check(hello == .hello(device: "x", phoneId: "0123456789abcdef0123456789abcdef", token: nil, v: 1, delta: true), "hello reads delta")
    try check(writtenJSON(.hello(device: "x", phoneId: "p", token: nil, v: 1))["delta"] == nil, "hello without delta writes no field")
    try check(writtenJSON(.welcome(v: 1, mac: "m", macId: "i", epoch: 1))["delta"] == nil, "welcome without delta writes no field")
    try check(writtenJSON(.want(["a"]))["base"] == nil && writtenJSON(.file(FileOffer(xfer: 1, id: "a", seq: 1, size: 1, sha256: "", chunks: 1)))["delta"] == nil, "want and file without additions are the old messages")
    for c: LinkControl in [.want(["A1"], base: ["A1": heads]), .file(FileOffer(xfer: 2, id: "A1", seq: 3, size: 756, sha256: String(repeating: "0", count: 64), chunks: 1, delta: true)),
                           .welcome(v: 1, mac: "m", macId: "i", epoch: 1, delta: true)] {
        try check(try frames(c.framed()) == [.control(c)], "\(c) round trips")
    }
    let hostile = try parseControl("{\"t\":\"want\",\"ids\":[\"A1\"],\"base\":{\"A1\":{\"x\":5},\"bad id\":{\"x\":\"y\"},\"A2\":\"nope\"}}")
    try check(hostile == .want(["A1"], base: nil), "a malformed base is dropped, the want stays")

    // The session. A delta phone is asked with what the Mac holds; an old one the old way.
    let dir = temp(); defer { try? FileManager.default.removeItem(at: dir) }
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
    try pump("heads") { !macHeads.isEmpty }
    let phoneDelta = dir.appendingPathComponent("phone.delta")
    let receipt = try phone.note.exportDelta(heads: macHeads.map { AuthorHead(authorId: $0.key, newestId: $0.value) }, destinationPath: phoneDelta.path)
    try check(receipt.anchored && receipt.operations == 2, "the phone's delta holds its two new operations (\(receipt))")
    var merged: Result<SyncResult, Error>?
    model.syncIncomingDelta(file: phoneDelta, noteId: phone.noteId, phone: "Test Phone") { merged = $0 }
    try pump("delta merged") { merged != nil }
    guard case .success(let r)? = merged else { throw CheckFailure(description: "delta merge failed: \(String(describing: merged))") }
    try check(r.applied == 2 && r.rejected == 0 && !r.short, "the Mac took both operations (\(r))")
    try check(r.digest == (try phone.note.syncDigest().digest), "the digests agree afterwards")
    // The other way: the Mac's rename comes back to the phone as a delta, and as a copy it is far bigger.
    try model.renameNote(id: phone.noteId, title: "Mac side")
    var export: Result<SyncExport, Error>?
    let phoneHeads = try phone.note.syncHeads().reduce(into: [String: String]()) { $0[$1.authorId] = $1.newestId }
    model.syncExport(noteId: phone.noteId, base: phoneHeads) { export = $0 }
    try pump("delta export") { export != nil }
    guard case .success(let e)? = export else { throw CheckFailure(description: "delta export failed") }
    try check(e.delta, "the Mac exports a delta when the phone says what it holds")
    let deltaMerge = try phone.note.mergeDelta(deltaPath: e.file.path)
    try check(deltaMerge.complete && deltaMerge.report.applied == 1 && deltaMerge.report.rejected.isEmpty, "the phone merges the Mac's delta")
    try check(try phone.note.syncDigest().digest == e.digest, "both sides hold the same operations")
    var whole: Result<SyncExport, Error>?
    model.syncExport(noteId: phone.noteId, base: nil) { whole = $0 }
    try pump("copy export") { whole != nil }
    guard case .success(let w)? = whole else { throw CheckFailure(description: "copy export failed") }
    try check(!w.delta && w.size > e.size, "without a base the whole note goes (\(w.size) bytes against \(e.size))")
    print("delta check: whole copy \(w.size) bytes, delta \(e.size) bytes")
}


// MARK: - Push (latency-v1 T.3)

@MainActor private func pushChecks() throws {
    let held = ["AUTHOR1": "01M7PEC69Z6M1T1WDDDTS8FRSZ"], exported = ["AUTHOR1": "01M7PEC69Z6M1T1WDDDTS8FRT0"]
    let digest = String(repeating: "c", count: 64)
    // The wire: push is written only when used and read back, in both messages.
    let hello = try parseControl("{\"t\":\"hello\",\"v\":1,\"device\":\"x\",\"phone_id\":\"0123456789abcdef0123456789abcdef\",\"token\":null,\"delta\":true,\"push\":true}")
    try check(hello == .hello(device: "x", phoneId: "0123456789abcdef0123456789abcdef", token: nil, v: 1, delta: true, push: true), "hello reads push")
    try check(writtenJSON(.hello(device: "x", phoneId: "p", token: nil, v: 1, delta: true))["push"] == nil && writtenJSON(.welcome(v: 1, mac: "m", macId: "i", epoch: 1, delta: true))["push"] == nil, "without push no field is written")
    try check(try frames(LinkControl.welcome(v: 1, mac: "m", macId: "i", epoch: 1, delta: true, push: true).framed()) == [.control(.welcome(v: 1, mac: "m", macId: "i", epoch: 1, delta: true, push: true))], "welcome with push round trips")

    let dir = temp(); defer { try? FileManager.default.removeItem(at: dir) }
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
    try check(try frames(LinkControl.file(FileOffer(xfer: 2, id: "A1", seq: 4, size: 300, sha256: sha, chunks: 1, delta: true, heads: phoneHeld)).framed())
              == [.control(.file(FileOffer(xfer: 2, id: "A1", seq: 4, size: 300, sha256: sha, chunks: 1, delta: true, heads: phoneHeld)))], "heads round trip")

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

@MainActor private func syncPolicyChecks() throws {
    let dir = temp(); defer { try? FileManager.default.removeItem(at: dir) }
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

// MARK: - A phone's note, as the phone would export it

private final class PhoneNote {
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

private func offer(for file: URL, id: String, seq: UInt64, xfer: UInt32, chunkSize: Int = 30_000) throws -> (FileOffer, [Data]) {
    let bytes = try Data(contentsOf: file)
    let pieces = stride(from: 0, to: bytes.count, by: chunkSize).map { bytes.subdata(in: $0..<min(bytes.count, $0 + chunkSize)) }
    let hash = sha256Hex(bytes)
    return (FileOffer(xfer: Int64(xfer), id: id, seq: Int64(seq), size: Int64(bytes.count), sha256: hash, chunks: Int64(pieces.count)), pieces)
}

private func send(_ rig: SessionRig, _ offer: FileOffer, _ pieces: [Data], end: Bool = true) {
    rig.feed(.file(offer))
    for (i, p) in pieces.enumerated() { rig.feed(.fileChunk(xfer: UInt32(offer.xfer), index: UInt32(i), data: p)) }
    if end { rig.feed(.fileEnd(xfer: offer.xfer)) }
}

// MARK: - Sync

@MainActor private func syncChecks() throws {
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

    let dir = temp(); defer { try? FileManager.default.removeItem(at: dir) }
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
    // An offer whose ID is not an ID never reaches the session: the codec refuses the message and the connection closes (C.2).
    try check(refused("{\"t\":\"file\",\"xfer\":3,\"id\":\"../x\",\"seq\":1,\"size\":3,\"sha256\":\"\(o2.sha256)\",\"chunks\":1}"), "bad id: the codec refuses the offer")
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
    let dir2 = temp(); defer { try? FileManager.default.removeItem(at: dir2) }
    let m2 = LibraryModel(folder: dir2.appendingPathComponent("lib"))
    _ = try m2.importCopy(from: v1.file)
    try m2.open(id: phone.noteId)
    let before = m2.drawing, generation = m2.generation
    _ = try m2.importCopy(from: v2.file)
    var emptyTurns = 0, swappedIds: Set<String>?
    m2.reloadInPlace(id: phone.noteId) { swappedIds = $0 }
    try pump("reload in place") { if m2.drawing == nil { emptyTurns += 1 }; return swappedIds != nil }
    try check(emptyTurns == 0 && m2.drawing !== before && m2.drawing?.title == "Renamed on phone" && m2.generation > generation, "reload swaps a new drawing in, never an empty one")
    m2.reloadInPlace(id: "someone-else") { _ in swappedIds = ["wrong"] }
    for _ in 0..<100 { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.002)) }
    try check(swappedIds != ["wrong"], "reloading a note that is not shown does nothing")
}

// MARK: - A Metal rig for mirror and Stream

/// The rig's workspace wired to load notes as the window does.
@MainActor private final class MirrorRig: InkRig {
    init() throws {
        try super.init(dir: temp(), debug: false)
        // As the window wires it: opening a tab loads the note.
        workspace.onActivate = { [unowned self] id in if let id { model.openAsync(id: id) } else { model.clearDrawing() } }
        live.syncTarget(); live.viewChanged(viewport)
    }

    func openAndWait(_ id: String) throws {
        workspace.open(id)
        try pump("note loaded") { !model.loading && model.shownNote == id && model.drawing?.sheetId != nil }
        live.syncTarget(); engine.waitIdle()
    }
}

// MARK: - Mirror

@MainActor private func mirrorChecks() throws {
    let rig = try MirrorRig()
    let phone = try PhoneNote(dir: rig.dir, title: "Mirrored")
    let v1 = try phone.export()
    _ = try rig.model.importCopy(from: v1.file)
    try rig.openAndWait(phone.noteId)
    let copy = DocumentFiles.file(id: phone.noteId, kind: .note, in: rig.model.folder)
    let bytes = try Data(contentsOf: copy)
    try check(rig.workspace.activeIsWritable, "the phone copy is writable on the Mac (link v1)")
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
    try pump("swap") {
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
    try pump("erased swap") { erasedSwap }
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

// MARK: - Layout publisher (native pad v1 N.3)

@MainActor private func layoutPublisherChecks() throws {
    var sent: [LinkControl] = [], clock = 0.0
    var scheduled: [(due: Double, block: @MainActor () -> Void)] = []
    var lines: [UInt32] = [0, 71], tops: [Double] = [260, 333]
    func message() -> LinkControl {
        .layout(note: "N", sheet: "S", scale: 1, blocks: [LayoutBlock(id: "D", stamp: layoutTextStamp(text: "a"), x: 100, w: 1400, starts: lines, tops: tops)], cards: [])
    }
    let p = LayoutPublisher()
    p.current = { message() }; p.send = { sent.append($0) }
    p.now = { clock }; p.schedule = { ms, block in scheduled.append((clock + ms, block)) }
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

// MARK: - Stream target and viewport revisions

@MainActor private func targetChecks() throws {
    var sent: [LinkControl] = [], recorded: [(UInt32, Viewport)] = [], clock = 0.0
    var scheduled: [(due: Double, block: @MainActor () -> Void)] = []
    var state = TargetSnapshot(note: "N", sheet: "S", writable: true, view: Viewport())
    let p = TargetPublisher()
    p.current = { state }; p.send = { sent.append($0) }; p.recordView = { recorded.append(($0, $1)) }
    p.now = { clock }; p.schedule = { ms, block in scheduled.append((clock + ms, block)) }
    func advance(_ ms: Double) { clock += ms; let due = scheduled.filter { $0.due <= clock }; scheduled.removeAll { $0.due <= clock }; due.forEach { $0.block() } }

    p.changed()
    try check(sent == [.target(TargetInfo(note: "N", sheet: "S", writable: true, rev: 1))] && recorded.count == 1 && recorded[0].0 == 1, "first state goes out at once as rev 1")
    p.changed(); try check(sent.count == 1, "no change, no message")
    // A scroll burst: many changes in a few ms produce one more message, with the final viewport.
    for i in 1...40 { clock += 0.2; state.view = Viewport(left: Float(i) * 10, top: Float(i) * 5, zoom: 1); p.changed() }
    try check(sent.count == 1 && scheduled.count == 1, "a burst is held back, one wake-up scheduled (\(sent.count) sent)")
    advance(60)
    try check(sent.count == 2 && recorded.count == 2, "the trailing state is sent")
    try check(sent[1] == .target(TargetInfo(note: "N", sheet: "S", writable: true, rev: 2)) && recorded[1].0 == 2 && recorded[1].1 == state.view, "it carries the final viewport as rev 2")
    // Idle then one change: immediate. Writability alone does not bump rev.
    advance(500)
    state.writable = false; p.changed()
    try check(sent.last == .target(TargetInfo(note: "N", sheet: "S", writable: false, rev: 2)), "writability change: sent, same rev")
    advance(500)
    state.view.left = 99; p.changed()
    try check(p.rev == 3 && recorded.last?.0 == 3, "a viewport change bumps rev")
    // No note, then a note again.
    advance(500); state = TargetSnapshot(); p.changed()
    try check(sent.last == .target(nil), "no active note: note null")
    advance(500); state = TargetSnapshot(note: "M", sheet: "T", writable: true, view: Viewport()); p.changed()
    try check(sent.last == .target(TargetInfo(note: "M", sheet: "T", writable: true, rev: 4)), "new note: new rev")
    // A new connection hears the state again.
    advance(500); let count = sent.count; p.reset(); p.changed()
    try check(sent.count == count + 1, "after reset the state is sent again")
    // The final state is always sent even if the last change lands inside the window.
    advance(500); state.view.top = 1; p.changed(); advance(10); state.view.top = 2; p.changed(); advance(10); state.view.top = 3; p.changed()
    advance(100)
    try check({ if case .target(let t?)? = sent.last { return t.rev == p.rev } else { return false } }() && p.sent == state, "the last state of a burst is what the phone ends up with")

    // The viewport named by a Begin's rev is used when still known, else the viewport at Begin.
    let rig = try MirrorRig()
    let id = try rig.workspace.newNote()
    try rig.openAndWait(id)
    let sheet = rig.model.drawing!.sheetId!
    let known = Viewport(left: 300, top: 500, zoom: 1), current = Viewport(left: 900, top: 100, zoom: 1)
    rig.engine.recordView(known, rev: 5)
    rig.viewport = current
    rig.engine.waitIdle()
    func minX(_ rev: UInt32) throws -> Float {
        rig.engine.reset(); rig.engine.waitIdle()
        var plan = try ReplayGenerator.plan(kind: .viewRelative, noteId: id, sheetId: sheet, epoch: rig.engine.epoch, view: current)
        plan = ReplayPlan(kind: plan.kind, strokeId: plan.strokeId, steps: plan.steps.map { step in
            guard var f = step.preview, case .begin(let brush, _, let space) = f.body else { return step }
            f.body = .begin(brush: brush, viewportRevision: rev, space: space)
            return ReplayStep(atMs: step.atMs, preview: f, commit: nil)
        }, channels: plan.channels)
        try rig.feed(previewSteps(plan))
        return rig.engine.currentFrame.strokes.flatMap(\.pieces).map(\.minX).min() ?? .nan
    }
    let atKnown = try minX(5), atBegin = try minX(99)
    try check(abs((atKnown - atBegin) - (known.left - current.left)) < 0.5, "rev 5 uses the viewport recorded for it, an unknown rev the one at Begin (\(atKnown - atBegin))")
    rig.engine.clearRecordedViews(); rig.engine.reset(); rig.engine.waitIdle()
    try check(abs((try minX(5)) - atBegin) < 0.5, "after clearing, rev 5 falls back to the viewport at Begin")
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

private func isTarget(_ c: LinkControl, note: String, writable: Bool) -> Bool {
    if case .target(let t) = c, let t { return t.note == note && t.writable == writable }
    return false
}

@MainActor private func loopbackEndToEnd() throws {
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
    try pump("listening") { link.port != nil }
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
    phone.send(.hello(device: "Test Phone", phoneId: phoneId, token: nil, v: 0))
    var gotPair = false
    try pump("pair request") { if phone.take({ $0 == .pairRequest }) != nil { gotPair = true }; return gotPair && shownCode != nil }
    try check(shownCode?.phone == "Test Phone" && link.status == .pairing(phone: "Test Phone"), "the Mac shows the code with the phone's name")
    let code = shownCode!.code
    phone.send(.code(code == "0000" ? "0001" : "0000"))
    try pump("denied") { phone.take { $0 == .denied(left: 4) } != nil }
    phone.send(.code(code))
    var token = "", epoch: UInt32 = 0
    try pump("paired and welcome") {
        if case .paired(let t)? = phone.take({ if case .paired = $0 { true } else { false } }) { token = t }
        if case .welcome(_, _, _, let e, _, _, _, _, _)? = phone.take({ if case .welcome = $0 { true } else { false } }) { epoch = UInt32(e) }
        return !token.isEmpty && epoch != 0
    }
    try check(shownCode == nil, "the code is hidden once paired")
    try pump("paired event") { pairedName != nil }
    try check(pairedName == "Test Phone", "the pairing window is told the phone paired")
    try pump("connected") { link.status == .connected(phone: "Test Phone") }
    try check(link.store.phone(id: phoneId)?.token == token && link.hasPairedPhones, "the pairing is stored")
    try check(rig.live.engine.epoch == epoch && rig.live.mirrorEnabled, "the live-ink epoch is the welcome's")
    try pump("first target") { phone.take { $0 == .target(nil) } != nil }

    // Clock: the Mac pings and learns the offset (the phone's clock is 1000 ms ahead).
    try pump("clock offset", timeout: 5) { link.status == .connected(phone: "Test Phone") && rig.live.mirrorEnabled && abs((rig.live.engine.clockOffset ?? 0) - phone.clockOffsetMs) < 5 }

    // Sync a fixture note.
    let source = try PhoneNote(dir: rig.dir, title: "Synced note")
    let v1 = try source.export()
    phone.send(.notes([NoteAnnounce(id: source.noteId, seq: Int64(v1.seq), title: "Synced note")]))
    try pump("want") { phone.take { $0 == .want([source.noteId]) } != nil }
    let (o1, p1) = try offer(for: v1.file, id: source.noteId, seq: v1.seq, xfer: 1)
    phone.send(.file(o1))
    for (i, piece) in p1.enumerated() { phone.sendRaw(LinkFrameDecoder.fileChunk(xfer: 1, index: UInt32(i), data: piece)) }
    phone.send(.fileEnd(xfer: 1))
    try pump("have") { phone.take { $0 == .have(id: source.noteId, seq: Int64(v1.seq)) } != nil }
    try check(model.notes.contains { $0.id == source.noteId } && workspace.sidebar.contains { $0.notes.contains { $0.id == source.noteId } }, "the synced note is in the library and the sidebar")
    try check((try? FileManager.default.contentsOfDirectory(atPath: rig.model.folder.appendingPathComponent(".incoming-link").path))?.isEmpty ?? true, "staging area is empty")

    // Follow phone: viewing opens it in a tab.
    phone.send(.viewing(source.noteId))
    try pump("follow") { workspace.active == source.noteId && model.shownNote == source.noteId && model.drawing?.sheetId != nil }
    try pump("target for the copy") { phone.take { isTarget($0, note: source.noteId, writable: true) } != nil }
    try check(link.follow && workspace.tabs.contains(source.noteId), "Follow phone opened the note in a tab")
    // With Follow off the note is not opened; back on, it is.
    workspace.closeTab(source.noteId)
    link.setFollow(false)
    phone.send(.viewing(nil)); phone.send(.viewing(source.noteId))
    try pump("viewing seen") { link.viewing == source.noteId }
    try check(workspace.active == nil, "Follow phone off: the note stays closed")
    link.setFollow(true)
    phone.send(.viewing(source.noteId))
    try pump("follow again") { workspace.active == source.noteId && model.shownNote == source.noteId && model.drawing?.sheetId != nil }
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
    try pump("mirrored stroke") { rig.engine.currentFrame.strokes.contains { $0.id == strokeId } }
    try check(model.drawing?.strokes.isEmpty == true, "mirror over the socket: nothing written")
    try check(inkPixels(try rig.render()) > 500, "mirror over the socket: ink on screen")
    let taken = rig.engine.take()
    try rig.renderer.render(model.drawing, wet: taken.frame, viewport: rig.viewport, dark: false, target: rig.texture,
                            stage: rig.engine.stageSink(taken.times, sent: taken.sent))
    let latency = rig.engine.phoneLatency.summary()
    try check(latency.count > 0 && latency.p50 > -5 && latency.p50 < 1000, "phone pump to Mac presented is measured and plausible (n=\(latency.count), p50 \(latency.p50) ms)")
    link.logLatency("check")

    // The newer copy lands: swap, no doubled ink.
    try source.addStroke(id: strokeId, channels: plan.channels, brush: Brush(family: .pen, size: .medium, colour: .blue))
    let v2 = try source.export()
    phone.send(.notes([NoteAnnounce(id: source.noteId, seq: Int64(v2.seq), title: "")]))
    try pump("want v2") { phone.take { $0 == .want([source.noteId]) } != nil }
    let (o2, p2) = try offer(for: v2.file, id: source.noteId, seq: v2.seq, xfer: 2)
    phone.send(.file(o2))
    for (i, piece) in p2.enumerated() { phone.sendRaw(LinkFrameDecoder.fileChunk(xfer: 2, index: UInt32(i), data: piece)) }
    var both = 0
    phone.send(.fileEnd(xfer: 2))
    try pump("swap over the socket") {
        let inDrawing = !(model.drawing?.strokes.isEmpty ?? true), wet = rig.engine.currentFrame.strokes.contains { $0.id == strokeId }
        if inDrawing && wet { both += 1 }
        return inDrawing && !wet
    }
    try check(both == 0 && model.drawing?.strokes.count == 1, "the copy replaced the preview with no doubled ink")
    try pump("have v2") { phone.take { $0 == .have(id: source.noteId, seq: Int64(v2.seq)) } != nil }

    // Tablet Stream: the pad opens, the Mac makes a note, the phone draws into it.
    // A phone note is writable on the Mac now, so with it open the pad would write into it: close it so the pad makes a note.
    workspace.closeTab(source.noteId)
    phone.send(.pad(on: true))
    var target: TargetInfo?
    try pump("stream target") {
        if case .target(let t)? = phone.take({ if case .target(let t) = $0 { t?.writable == true } else { false } }) { target = t }
        return target != nil
    }
    guard let target else { return }
    try check(workspace.active == target.note && model.isWritable(target.note), "pad on: a Mac-created note is open and writable")
    let known = rig.viewport
    let relative = try ReplayGenerator.plan(kind: .viewRelative, noteId: target.note, sheetId: target.sheet, epoch: epoch, view: known)
    for step in relative.steps {
        if var frame = step.preview {
            if case .begin(let brush, _, let space) = frame.body { frame.body = .begin(brush: brush, viewportRevision: UInt32(target.rev), space: space) }
            frame.sentMs = UInt64(phone.phoneNowMs)
            phone.sendCore(try encodePreviewFrame(frame: frame))
        }
        if let commit = step.commit { for chunk in try encodeStrokeCommit(commit: commit) { phone.sendCore(chunk) } }
        Thread.sleep(forTimeInterval: 0.002)
    }
    try pump("stream stroke saved") { rig.engine.stats.commitsSaved == 1 }
    try check(model.drawing?.strokes.count == 1 && rig.engine.currentFrame.strokes.isEmpty, "Stream: the stroke is drawn in the Mac note and its preview is gone")
    let macNote = target.note
    try model.open(id: macNote)
    try check(model.drawing?.strokes.count == 1, "Stream: the stroke is on disk in the Mac note")
    phone.send(.pad(on: false))

    // A second connection from the same phone replaces the first.
    let phone2 = FakePhone(port: port)
    phone2.send(.hello(device: "Test Phone", phoneId: phoneId, token: token, v: 0))
    try pump("replacement welcome") { phone2.take({ if case .welcome = $0 { true } else { false } }) != nil }
    try pump("old connection closed") { phone.closed }
    try check(link.status == .connected(phone: "Test Phone"), "still one connected phone")
    // Dropping it recovers to waiting; mirror is off and previews are cleared; reconnecting with the token just works.
    phone2.close()
    try pump("disconnect") { link.status == .waiting(port: port) && !rig.live.mirrorEnabled }
    rig.engine.waitIdle()
    try check(rig.engine.currentFrame.isEmpty, "disconnect clears the live layer")
    let phone3 = FakePhone(port: port)
    phone3.send(.hello(device: "Test Phone", phoneId: phoneId, token: token, v: 0))
    try pump("reconnect") { phone3.take({ if case .welcome = $0 { true } else { false } }) != nil }
    // A hostile peer: bad length closes it, the others are unaffected.
    let hostile = FakePhone(port: port)
    hostile.sendRaw(Data([0xff, 0xff, 0xff, 0xff, 1]))
    try pump("hostile closed") { hostile.closed }
    try check(!phone3.closed && link.status == .connected(phone: "Test Phone"), "a hostile connection does not disturb the paired one")
    // Forget: the phone is told, and its old token no longer works.
    link.forget(phoneId: phoneId)
    try pump("bye unpaired") { phone3.take { $0 == .bye(reason: "unpaired") } != nil }
    try pump("closed after forget") { phone3.closed }
    try check(!link.hasPairedPhones, "forgotten")
    let phone4 = FakePhone(port: port)
    phone4.send(.hello(device: "Test Phone", phoneId: phoneId, token: token, v: 0))
    try pump("pair again") { phone4.take { $0 == .pairRequest } != nil }
    // Link off: the phone is told and the listener goes away.
    link.setEnabled(false)
    try pump("bye link off") { phone4.take { $0 == .bye(reason: "link off") } != nil || phone4.closed }
    try pump("listener closed") { link.port == nil && link.status == .off }
    let refused = FakePhone(port: port)
    try pump("no listener", timeout: 5) { refused.refused || refused.closed }
    link.setEnabled(true)
    try pump("listening again") { link.port != nil }
    try check(link.enabled, "link back on")
}

// MARK: - The pad: pen frame, the datagram and Bluetooth paths (rework-v1 §V)

private func padChecks() throws {
    // The frame is fractions of the view: it starts at half the width, centred, at the top, in the pad's shape.
    let view = CGRect(x: -598, y: 0, width: 3200, height: 2283)
    var frame = PadFrame(aspect: 2.05)
    let usable = PadFrame.usable(view)
    try check(usable == CGRect(x: 0, y: 0, width: 2602, height: 2283), "only paper is usable: the view's part left of the canvas is not (\(usable))")
    let first = frame.rect(in: view)
    try check(abs(first.width - 1280) < 0.5 && abs(first.width / first.height - 2.05) < 1e-6 && abs(first.midX - 1301) < 0.5 && first.minY == 0, "default frame \(first)")
    try check(abs(frame.rect(in: view.offsetBy(dx: 598, dy: 0)).width - first.width) < 1e-6, "panning onto more paper does not resize the frame")
    // It follows the Mac's scrolling and zoom, and stays inside the view.
    let scrolled = frame.rect(in: view.offsetBy(dx: 0, dy: 900))
    try check(scrolled.minY == 900 && scrolled.width == first.width, "frame follows a scroll (\(scrolled))")
    let zoomed = frame.rect(in: CGRect(x: 0, y: 0, width: 1600, height: 1100))
    try check(abs(zoomed.width - 640) < 0.5 && zoomed.maxX <= 1600, "frame follows a zoom (\(zoomed))")
    // A request keeps its centre, takes the pad's shape and is limited to the view and to the smallest width.
    let asked = frame.sized(CGRect(x: 300, y: 200, width: 900, height: 400), view: view)
    try check(abs(asked.width - 900) < 1e-6 && abs(asked.midX - 750) < 1e-6 && abs(asked.midY - 400) < 1e-6 && abs(asked.height - 900 / 2.05) < 1e-6, "sized request \(asked)")
    try check(frame.sized(CGRect(x: 0, y: 0, width: 5, height: 5), view: view).width == PadFrame.minWidth, "smallest frame")
    let widest = frame.sized(CGRect(x: 0, y: 0, width: 99_999, height: 10), view: view)
    try check(abs(widest.width - 2602) < 0.5 && widest.minX >= 0 && widest.maxX <= 4800, "largest frame is the usable view (\(widest))")
    try check(frame.sized(CGRect(x: CGFloat.nan, y: 0, width: CGFloat.infinity, height: 1), view: view) == frame.rect(in: view), "a nonsense request changes nothing")
    try check(frame.sized(CGRect(x: -900, y: -900, width: 900, height: 400), view: view).origin == .zero, "a request off the paper is pulled on")
    // Placing it reproduces it; a request past the view's edge says how far to scroll first.
    frame.place(asked, view: view)
    let placed = frame.rect(in: view)
    try check(abs(placed.minX - asked.minX) < 0.01 && abs(placed.minY - asked.minY) < 0.01 && abs(placed.width - asked.width) < 0.01, "placed frame \(placed)")
    let below = CGRect(x: 300, y: 2100, width: 900, height: 439)
    let scroll = PadFrame.scroll(toShow: below, view: view)
    try check(scroll.dx == 0 && abs(scroll.dy - 256) < 0.01, "scroll to show a frame past the bottom (\(scroll))")
    try check(PadFrame.scroll(toShow: asked, view: view) == .zero, "no scroll for a frame in view")
    let after = view.offsetBy(dx: 0, dy: scroll.dy)
    frame.place(below, view: after)
    try check(abs(frame.rect(in: after).maxY - after.maxY) < 0.01, "after the scroll the frame sits at the bottom edge")
    try check(PadFrame.cleanAspect(CGFloat.nan) == 1.6 && PadFrame.cleanAspect(99) == 4 && PadFrame.cleanAspect(0.01) == 0.25, "aspect limits")

    // Shared vectors (code/shared/link-v1): a page keeps its bounds, a canvas has none.
    let padVectors = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../shared/link-v1/pad-frame-vectors.json").standardizedFileURL
    let padRoot = try JSONSerialization.jsonObject(with: Data(contentsOf: padVectors)) as! [String: Any]
    func rect(_ v: Any?) -> CGRect { let n = (v as! [NSNumber]).map { CGFloat(truncating: $0) }; return CGRect(x: n[0], y: n[1], width: n[2], height: n[3]) }
    for c in padRoot["mac_sized"] as! [[String: Any]] {
        var f = PadFrame(aspect: CGFloat(truncating: c["aspect"] as! NSNumber))
        f.unbounded = c["unbounded"] as! Bool
        let got = f.sized(rect(c["wanted"]), view: rect(c["view"])), want = rect(c["expect"])
        try check(abs(got.minX - want.minX) < 0.01 && abs(got.minY - want.minY) < 0.01 && abs(got.width - want.width) < 0.01 && abs(got.height - want.height) < 0.01,
                  "pad vector \(c["name"]!): \(got) vs \(want)")
    }
    // On a canvas the frame also follows the view anywhere, and the scroll to show it is measured against the view alone.
    var onCanvas = PadFrame(aspect: 2); onCanvas.unbounded = true
    let farView = CGRect(x: -9000, y: -5000, width: 3200, height: 1600)
    let farRect = onCanvas.rect(in: farView)
    try check(farView.contains(farRect), "canvas frame sits inside a view far off the old page (\(farRect))")
    try check(PadFrame.scroll(toShow: farRect, view: farView, unbounded: true) == .zero, "no scroll for a canvas frame in view")
    try check(PadFrame.scroll(toShow: CGRect(x: -9000, y: -3300, width: 400, height: 200), view: farView, unbounded: true) == CGVector(dx: 0, dy: 300), "canvas scroll toward a frame below the view")

    // Two paths, one ordered run: the ordering is the core's (`InkIn`); its Rust tests run the shared race vectors
    // (link-v1/datagram-vectors.json). The session only hands both on: stream frames as read, datagrams as they came, key and all.
    func f(_ n: UInt8) -> Data { Data([0x50, n]) }
    let rig = SessionRig(udp: (50_123, 0x00ff_10aa_bbcc_dd01))
    try rig.welcome(v: 1); rig.live = []
    try check(rig.controls.contains(.udp(port: 50_123, key: "00ff10aabbccdd01")), "welcome is followed by the datagram port and key")
    try check(rig.resetKeys == [0x00ff_10aa_bbcc_dd01], "the live ink engine is told the connection's key with its epoch")
    rig.feed(.preview(f(0)))
    let datagram = Data([0x00, 0xff, 0x10, 0xaa, 0xbb, 0xcc, 0xdd, 0x01, 0, 0, 0, 0, 0, 2, 0x50, 0, 0, 2, 0x50, 1])
    rig.session.receiveDatagram(datagram, at: rig.now)
    rig.feed(.preview(f(1))); rig.feed(.preview(f(2)))
    try check(rig.live == [f(0), f(1), f(2)] && rig.datagrams == [datagram], "the session hands every frame on as it came (\(rig.live.map(\.hex)))")
    // The engine puts them in order: a datagram's frames are drawn once, whichever path brings them first.
    let engine = LiveInk(device: MTLCreateSystemDefaultDevice()!)
    engine.reset(epoch: 3, key: 9, wait: true)
    let note = newId(), sheet = newId()
    engine.setTarget(noteId: note, writable: true)
    func hover(_ n: UInt32) throws -> Data {
        try encodePreviewFrame(frame: PreviewFrame(epoch: 3, noteId: note, sheetId: sheet, strokeId: nil, sequence: n + 1, sentMs: 0, body: .hover(x: Float(n), y: 1)))
    }
    func dgram(key: UInt64, first: UInt32, _ frames: [Data]) -> Data {
        var d = Data((0..<8).map { UInt8(key >> (56 - 8 * $0) & 255) })
        d.append(contentsOf: [UInt8(first >> 24 & 255), UInt8(first >> 16 & 255), UInt8(first >> 8 & 255), UInt8(first & 255)])
        for frame in frames { d.append(contentsOf: [UInt8(frame.count >> 8), UInt8(frame.count & 255)]); d.append(frame) }
        return d
    }
    engine.receive(datagram: dgram(key: 9, first: 0, [try hover(0)]), at: monotonicNs())
    engine.receive(datagram: dgram(key: 7, first: 1, [try hover(1)]), at: monotonicNs())  // another connection's key: ignored
    engine.receive(try hover(0), at: monotonicNs())  // the connection's copy of frame 0: skipped
    engine.receive(try hover(1), at: monotonicNs())
    engine.waitIdle()
    try check(engine.datagramFrames(epoch: 3) == 1, "one frame came first by datagram (\(engine.datagramFrames(epoch: 3)))")
    try check(engine.currentFrame.hover?.x == 1, "frames drawn in order, each once (hover at \(String(describing: engine.currentFrame.hover)))")
    try check(engine.stats.malformed == 0, "nothing malformed")
    engine.reset(epoch: 4, key: 10, wait: true)
    try check(engine.datagramFrames(epoch: 3) == 1 && engine.datagramFrames(epoch: 4) == 0, "an ended connection's count is kept for its disconnect line")
    let old = SessionRig(udp: (50_123, 7)); try old.welcome()
    try check(!old.controls.contains { if case .udp = $0 { true } else { false } }, "a v0 phone is not told about datagrams")
    // Bluetooth ink v1 B.3: a third path. At welcome the session offers the Bluetooth service it opened, with the connection's key;
    // a v0 phone, or a Mac whose Bluetooth carrier is off (nothing opened), sends no such message.
    let service = UUID(uuidString: "5C1D7E4F-0A1B-4C2D-9E3F-53796E637201")!
    let bt = SessionRig(udp: (50_123, 0x00ff_10aa_bbcc_dd01), bluetooth: service); try bt.welcome(v: 1)
    try check(bt.controls.contains(.bluetooth(service: "5c1d7e4f-0a1b-4c2d-9e3f-53796e637201", key: "00ff10aabbccdd01")),
              "welcome is followed by the Bluetooth service and the key")
    try check(bt.session.bluetoothService == service, "the session keeps its service to close with it")
    let btOld = SessionRig(udp: (50_123, 7), bluetooth: service); try btOld.welcome()
    let btOff = SessionRig(udp: (50_123, 7)); try btOff.welcome(v: 1)
    for (r, why) in [(btOld, "a v0 phone"), (btOff, "a Mac with the carrier off")] {
        try check(!r.controls.contains { if case .bluetooth = $0 { true } else { false } }, "\(why) is not offered Bluetooth")
    }
    // The engine races Bluetooth payloads (the core's compact layout) with the other paths and counts what they brought first.
    engine.reset(epoch: 5, key: 11, wait: true)
    func hover5(_ n: UInt32) throws -> Data {
        try encodePreviewFrame(frame: PreviewFrame(epoch: 5, noteId: note, sheetId: sheet, strokeId: nil, sequence: n + 1, sentMs: 0, body: .hover(x: Float(n), y: 2)))
    }
    engine.receive(bluetooth: encodeBluetoothInk(key: 11, first: 0, frames: [try hover5(0), try hover5(1)])!, at: monotonicNs())
    engine.receive(bluetooth: encodeBluetoothInk(key: 12, first: 2, frames: [try hover5(2)])!, at: monotonicNs())  // another key: ignored
    engine.receive(datagram: dgram(key: 11, first: 1, [try hover5(1), try hover5(2)]), at: monotonicNs())
    for n in 0..<3 { engine.receive(try hover5(UInt32(n)), at: monotonicNs()) }
    engine.waitIdle()
    try check(engine.bluetoothFrames() == 2 && engine.datagramFrames(epoch: 5) == 1, "Bluetooth brought frames 0 and 1 first, a datagram frame 2 (\(engine.bluetoothFrames()), \(engine.datagramFrames(epoch: 5)))")
    try check(engine.currentFrame.hover?.x == 2 && engine.stats.malformed == 0, "drawn in order, each once")
    // A late Bluetooth payload (its frames already came by another path) or a missing one changes nothing on screen.
    engine.reset(epoch: 6, key: 13, wait: true)
    func hover6(_ n: UInt32) throws -> Data {
        try encodePreviewFrame(frame: PreviewFrame(epoch: 6, noteId: note, sheetId: sheet, strokeId: nil, sequence: n + 1, sentMs: 0, body: .hover(x: Float(n), y: 3)))
    }
    for n in 0..<4 { engine.receive(try hover6(UInt32(n)), at: monotonicNs()) }  // frames 0 to 3 by the connection; no Bluetooth for 0 and 1
    engine.waitIdle()
    let shown = engine.currentFrame.hover
    engine.receive(bluetooth: encodeBluetoothInk(key: 13, first: 2, frames: [try hover6(2), try hover6(3)])!, at: monotonicNs())  // late
    engine.waitIdle()
    try check(engine.currentFrame.hover == shown && shown?.x == 3 && engine.bluetoothFrames() == 0 && engine.stats.malformed == 0,
              "late and missing Bluetooth payloads change nothing on screen (\(String(describing: engine.currentFrame.hover)))")
    // The pad's messages reach the host; an older Mac build's absence of them is the phone's concern.
    rig.feed(.padMode(local: true, aspect: 2.05, read: false)); rig.feed(.frame(CGRect(x: 1, y: 2, width: 300, height: 150)))
    try check(rig.padModes.count == 1 && rig.padModes[0].aspect == 2.05 && rig.frames == [CGRect(x: 1, y: 2, width: 300, height: 150)], "padmode and frame reach the host")
    // Read on the pad: the mode and the scroll message reach the host; nonsense is refused; an old padmode is Edit (its `pics` is read and ignored).
    rig.feed(.padMode(local: false, aspect: 2, read: true)); rig.feed(.scroll(dx: 0, dy: 300, zoom: 1.5))
    try check(rig.padModes.last?.read == true && rig.scrolls.count == 1 && rig.scrolls[0].dy == 300 && rig.scrolls[0].zoom == 1.5, "padmode read and scroll reach the host")
    if case .padMode(_, _, let read) = try parseControl("{\"t\":\"padmode\",\"local\":true,\"pics\":true,\"aspect\":2}") { try check(!read, "a padmode without a mode is Edit") }

    // Pointer controls cannot reach a host before pairing; v0 remains unchanged.
    let pointerRig = SessionRig()
    let pointerPacket = PointerPacket(seq: 1, dx: 5, dy: -3, sx: 0, sy: 0, buttons: 0, click: 0)
    pointerRig.feed(.pointerMode(v: 1, on: true)); pointerRig.feed(.pointer(pointerPacket))
    try check(pointerRig.pointerModes.isEmpty && pointerRig.pointerPackets.isEmpty, "pointer input before pairing is ignored")
    try pointerRig.welcome(v: 1)
    try check(pointerRig.controls.contains(.pointerState(v: 1, ready: false, message: "Choose Trackpad on the phone to request Mac control.")), "pointer capability is advertised only after welcome")
    pointerRig.feed(.pointerMode(v: 1, on: true)); pointerRig.feed(.pointer(pointerPacket))
    try check(pointerRig.pointerModes.count == 1 && pointerRig.pointerPackets.map({ var p = $0; p.readNs = 0; return p }) == [pointerPacket], "authenticated pointer request reaches the consent-gated host")
    let oldPointerRig = SessionRig(); try oldPointerRig.welcome(v: 0)
    oldPointerRig.feed(.pointerMode(v: 1, on: true)); oldPointerRig.feed(.pointer(pointerPacket))
    try check(oldPointerRig.pointerModes.isEmpty && oldPointerRig.pointerPackets.isEmpty, "v0 does not participate in the pointer extension")

    // Wire: the target's additions, and the pad's and the pointer's messages.
    var info = TargetInfo(note: "N1", sheet: "S1", writable: true, rev: 3)
    try check(writtenJSON(.target(TargetInfo(note: "N1", sheet: "S1", writable: true, rev: 3))).count == 5, "a target without pad additions is the v0 message")
    info.frame = WireRect(CGRect(x: 650.5, y: 0, width: 1300, height: 634.6)); info.view = WireRect(view); info.pageHeight = 4000.25
    guard case .target(let back?) = try roundTripped(.target(info)) else { throw CheckFailure(description: "target with additions did not parse") }
    try check(back.frame == info.frame && back.view == info.view && abs((back.pageHeight ?? 0) - 4000.3) < 0.001, "target additions round-trip to a tenth (\(back))")
    for c in [LinkControl.padMode(local: false, aspect: 1.9, read: true), .scroll(dx: -12.5, dy: 400, zoom: 1.25), .frame(CGRect(x: 10, y: 20.5, width: 300, height: 150)), .udp(port: 9, key: "0123456789abcdef"),
              .pointerMode(v: 1, on: true), .pointerState(v: 1, ready: false, message: "Allow on Mac"),
              .pointer(PointerPacket(seq: 7, dx: -1.25, dy: 9, sx: 2, sy: -8.5, buttons: 1, click: 3))] {
        try check(try roundTripped(c) == c, "\(c) round-trips")
    }
    for bad in [#"{"t":"scroll","dx":"a","dy":0}"#, #"{"t":"scroll","dx":0,"dy":1e12}"#, #"{"t":"scroll","dx":0,"dy":0,"zoom":0}"#, #"{"t":"scroll","dx":0,"dy":0,"zoom":100}"#,
                #"{"t":"frame","x":0,"y":0,"w":0,"h":1}"#, #"{"t":"frame","x":true,"y":0,"w":1,"h":1}"#, #"{"t":"padmode","local":true,"pics":true,"aspect":0}"#,
                #"{"t":"udp","port":70000,"key":"0123456789abcdef"}"#, #"{"t":"udp","port":9,"key":"xyz"}"#,
                #"{"t":"pointer","v":1,"seq":0,"dx":0,"dy":0,"sx":0,"sy":0,"buttons":0,"click":0}"#,
                #"{"t":"pointer","v":2,"seq":1,"dx":0,"dy":0,"sx":0,"sy":0,"buttons":0,"click":0}"#,
                #"{"t":"pointer","v":1,"seq":1,"dx":true,"dy":0,"sx":0,"sy":0,"buttons":0,"click":0}"#,
                #"{"t":"pointer","v":1,"seq":1,"dx":2049,"dy":0,"sx":0,"sy":0,"buttons":0,"click":0}"#] {
        try check(refused(bad), "malformed \(bad) is refused")
    }
    guard case .target(let lenient?) = try parseControl(#"{"t":"target","note":"N","sheet":"S","writable":true,"rev":1,"frame":{"x":"a"},"view":5}"#) else {
        throw CheckFailure(description: "target with broken additions did not parse")
    }
    try check(lenient.frame == nil && lenient.view == nil, "a broken addition is dropped, the target kept")
}

// MARK: - Live frames behind an incoming file (remaining-v1 L.5)

/// A phone sends a 2.6 MB note at 20 Mbit/s (a 65,000-byte chunk every 26 ms) to a Mac whose disk takes 15 ms per chunk, while
/// its pen sends a frame every 16.7 ms on the same connection. Each frame is timed from the moment the connection read it to
/// the moment it reached live ink. With the chunks written on the connection's own queue a frame waits behind a write; with
/// them written on the files queue it does not. The note still arrives whole.
@MainActor private func bulkInputChecks() throws {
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
@MainActor private func slowDiskWatchdogChecks() throws {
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
@MainActor private func replacedWhileWritingChecks() throws {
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

@MainActor func linkChecks() throws {
    let pixels: [[UInt8]] = [[255, 255, 255, 255], [255, 255, 255, 255], [254, 255, 255, 255],
                              [255, 254, 255, 255], [255, 255, 254, 255], [255, 255, 255, 254]]
    try check(inkPixels(pixels.flatMap { $0 }) == 4, "pixel counter compares every BGRA channel")
    try framingChecks()
    try vectorChecks()
    try badInputChecks()
    try binaryVectorChecks()
    try clockChecks()
    try watchdogChecks()
    try slowDiskWatchdogChecks()
    try replacedWhileWritingChecks()
    try strokeKeepChecks()
    try latePointerChecks()
    try pairingChecks()
    try negotiationChecks()
    try incomingOrderChecks()
    try syncChecks()
    try deltaChecks()
    try pushChecks()
    try syncPolicyChecks()
    try bulkInputChecks()
    try mirrorChecks()
    try targetChecks()
    try layoutPublisherChecks()
    try padChecks()
    try toolsChecks()
    try relayChecks()
    try loopbackEndToEnd()
}

// MARK: - What a connection carries, and an incoming file's order (improve-v1 A3, A4)

/// Every hello of `code/shared/link-v1/negotiate-v1.json`: what the Mac refuses, says in welcome and then acts on. The phone's
/// tests run the other half of the same table.
@MainActor private func negotiationChecks() throws {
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
@MainActor private func incomingOrderChecks() throws {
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
private func relayChecks() throws {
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

// MARK: - Tablet tools (tablet-tools-v1 W, B.6)

@MainActor private func toolsChecks() throws {
    // The capability is written only when true, and answered only to a phone that said it.
    try check(writtenJSON(.hello(device: "x", phoneId: "p", token: nil, v: 1))["tools"] == nil && writtenJSON(.welcome(v: 1, mac: "m", macId: "i", epoch: 1))["tools"] == nil, "no tools key unless true")
    let with = SessionRig(); try with.welcome(v: 1, tools: true)
    try check(with.welcomeSaid?.tools == true && with.session.peerTools, "welcome says tools to a phone that did")
    let without = SessionRig(); try without.welcome(v: 1)
    try check(without.welcomeSaid?.tools == false && !without.session.peerTools, "welcome says no tools to a phone that did not")
    let v0 = SessionRig(); try v0.welcome(v: 0, tools: true)
    try check(!v0.session.peerTools, "tools needs link v1")

    // The three messages reach the host only with the capability; anything else is ignored.
    let path = PadPath(kind: .erase, id: "P1", note: "N1", sheet: "S1", space: .canvas, pts: [1, 2, 3.5, 4], phase: .begin)
    let tool = PadToolMessage(tool: .eraser, pen: .fineliner, sizes: [.fountain: .small], inks: [.highlighter: "oklch:0.85,0.12,95.25"], lassoBox: true, n: 3)
    without.feed(.path(path)); without.feed(.tool(tool)); without.feed(.history(redo: true))
    try check(without.paths.isEmpty && without.toolMessages.isEmpty && without.histories.isEmpty, "without tools the three messages are ignored")
    with.feed(.path(path)); with.feed(.tool(tool)); with.feed(.history(redo: true)); with.feed(.history(redo: false))
    try check(with.paths == [path] && with.toolMessages == [tool] && with.histories == [true, false], "with tools they reach the host, in order")

    // Hostile input: a bad tool or path is ignored, never fatal.
    for json in ["{\"t\":\"tool\",\"tool\":\"brush\",\"pen\":\"fountain\",\"sizes\":{},\"inks\":{},\"n\":1}",
                 "{\"t\":\"path\",\"kind\":\"erase\",\"id\":\"a\",\"note\":\"n\",\"sheet\":\"s\",\"space\":\"canvas\",\"pts\":[1],\"phase\":\"begin\"}",
                 "{\"t\":\"path\",\"kind\":\"erase\",\"id\":\"a\",\"note\":\"n\",\"sheet\":\"s\",\"space\":\"canvas\",\"pts\":[1,\"x\"],\"phase\":\"begin\"}",
                 "{\"t\":\"history\"}"] {
        guard try decodeText(json).message == nil else { throw CheckFailure(description: "hostile message not ignored: \(json)") }
    }
    let huge = "{\"t\":\"path\",\"kind\":\"erase\",\"id\":\"a\",\"note\":\"n\",\"sheet\":\"s\",\"space\":\"canvas\",\"pts\":[" + Array(repeating: "1", count: 4098).joined(separator: ",") + "],\"phase\":\"move\"}"
    guard try decodeText(huge).message == nil else { throw CheckFailure(description: "an oversize path is ignored") }
    // A tool message drops entries for tools it does not know and keeps the rest.
    let partial = try parseControl("{\"t\":\"tool\",\"tool\":\"pen\",\"pen\":\"ballpoint\",\"sizes\":{\"fountain\":\"large\",\"quill\":\"small\"},\"inks\":{\"fountain\":\"named:BOGUS\",\"fineliner\":\"named:RED\"},\"n\":2}")
    guard case .tool(let kept) = partial else { throw CheckFailure(description: "partial tool message") }
    try check(kept.sizes == [.fountain: .large] && kept.inks[.fineliner] == "named:RED" && kept.tool == .pen && kept.pen == .ballpoint, "unknown entries are dropped, known ones kept")

    // PadTools: adopt, stale `n`, no echo, local change sends once.
    let model = PadTools()
    var sent: [PadToolMessage] = [], changes = 0
    model.onLocalChange = { sent.append($0) }; model.onChange = { changes += 1 }
    try check(model.adopt(PadToolMessage(tool: .lasso, pen: .fineliner, sizes: [.highlighter: .large], inks: [.ballpoint: "named:BLUE", .fineliner: "oklch:0.62,0.15,25.5"], lassoBox: true, n: 17)), "adopts a tool message")
    try check(model.state.tool == .lasso && model.state.pen == .fineliner && model.state.lassoBox && model.state.size(.highlighter) == .large
              && model.state.ink(.ballpoint) == .named(.blue) && model.state.ink(.fineliner) == .custom(Oklch(l: 0.62, c: 0.15, h: 25.5)), "its values are kept")
    try check(sent.isEmpty && changes == 1, "a received message is not echoed")
    try check(!model.adopt(PadToolMessage(tool: .pen, pen: .fountain, sizes: [:], inks: [:], lassoBox: false, n: 17)) && model.state.tool == .lasso, "a message whose n is not above the last is dropped")
    model.newPeer()
    try check(model.adopt(PadToolMessage(tool: .pen, pen: .fountain, sizes: [:], inks: [:], lassoBox: false, n: 1)) && model.tool == .pen, "a new connection starts counting again")
    model.choose(.eraser); model.choose(.eraser)
    try check(sent.count == 1 && sent[0].tool == .eraser && sent[0].n == 1, "a local change sends once, an unchanged one not at all")
    model.set(ink: .custom(Oklch(l: 0.5, c: 0.1, h: 10)))
    try check(sent.count == 2 && sent[1].n == 2 && sent[1].inks[.fountain] == "oklch:0.5,0.1,10.0" && model.recentInks.count == 1, "an ink change sends the custom ink in the phone's text")
    model.choose(pen: .ballpoint)
    try check(model.state.tool == .pen && model.state.brush.look == .ballpoint && sent.count == 3, "choosing a pen head selects the Pen")
    // Two changes that cross on the wire: the phone's was made before it saw the Mac's third, so the Mac keeps its own (the phone takes it).
    try check(!model.adopt(PadToolMessage(tool: .typing, pen: .fountain, sizes: [:], inks: [:], lassoBox: false, n: 2, ack: 2)) && model.tool == .pen,
              "a phone change that crossed the Mac's is dropped")
    try check(model.adopt(PadToolMessage(tool: .typing, pen: .fountain, sizes: [:], inks: [:], lassoBox: false, n: 3, ack: 3)) && model.tool == .typing,
              "one made after seeing the Mac's latest is taken")
    let acked = try parseControl("{\"t\":\"tool\",\"tool\":\"pen\",\"pen\":\"fountain\",\"sizes\":{},\"inks\":{},\"n\":4,\"ack\":3}")
    guard case .tool(let withAck) = acked else { throw CheckFailure(description: "tool with ack") }
    try check(withAck.ack == 3 && writtenJSON(.tool(withAck))["ack"] as? Int == 3, "ack reads and writes")
}
