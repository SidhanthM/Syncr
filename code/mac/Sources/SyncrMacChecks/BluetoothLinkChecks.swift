import CryptoKit
import Foundation
import SyncrCore
import SyncrCheckKit
import SyncrMacKit
import os

/// Bluetooth only: the bytes of the sealed stream, pinned in `code/shared/link-v1/sealed-vectors.json`. The phone's tests run the same file.
private func sealedVectorChecks() throws {
    let v = try sharedJSON("link-v1/sealed-vectors.json")
    func bytes(_ any: Any?) -> Data { Data(hex: any as! String)! }
    let own = try P256.KeyAgreement.PrivateKey(rawRepresentation: bytes(v["mac_private"]))
    func link(tokens: [String]) -> SealedLink { SealedLink(tokens: { tokens }, own: own) }
    let token = v["token"] as! String
    var mac = link(tokens: [String(repeating: "0", count: 64), token])
    let hello = bytes(v["hello"])

    // The opening may come in pieces, and what follows it in the same bytes is opened too.
    let first = try mac.receive(hello.prefix(30))
    try check(first.plain.isEmpty && first.reply == nil, "half a hello says nothing yet")
    let phone = (v["phone_sends"] as! [[String: Any]]).map { (plain: bytes($0["plain"]), sealed: bytes($0["sealed"])) }
    let opened = try mac.receive(hello.dropFirst(30) + phone[0].sealed)
    try check(opened.reply == bytes(v["answer"]), "the Mac proves itself as pinned")
    try check(opened.plain == phone[0].plain, "a record that came with the hello is opened")
    for (i, record) in phone.dropFirst().enumerated() {
        let cut = record.sealed.count / 2
        let a = try mac.receive(record.sealed.prefix(cut)), b = try mac.receive(record.sealed.dropFirst(cut))
        try check(a.plain + b.plain == record.plain, "record \(i + 1) opens, in two pieces")
    }
    for (i, record) in (v["mac_sends"] as! [[String: Any]]).enumerated() {
        try check(try mac.seal(bytes(record["plain"])) == bytes(record["sealed"]), "the Mac's record \(i) is sealed as pinned")
    }

    var stranger = link(tokens: [String(repeating: "1", count: 64)])
    do { _ = try stranger.receive(hello); throw CheckFailure(description: "a phone this Mac does not know was let in") } catch SealedLink.Failure.notPaired {}
    var changed = link(tokens: [token])
    var bad = phone[0].sealed; bad[bad.count - 1] ^= 1
    do { _ = try changed.receive(hello + bad); throw CheckFailure(description: "a changed record was opened") } catch SealedLink.Failure.broken {}
    var replayed = link(tokens: [token])
    do { _ = try replayed.receive(hello + phone[0].sealed + phone[0].sealed); throw CheckFailure(description: "a record sent twice was opened twice") } catch SealedLink.Failure.broken {}
}

/// Live ink by Bluetooth: what the phone seals, and what this Mac refuses, whoever writes it.
private func inkSealChecks() throws {
    let v = try sharedJSON("link-v1/sealed-vectors.json")
    let token = v["token"] as! String, key = UInt64(v["ink_key"] as! String, radix: 16)!
    let writes = (v["ink"] as! [[String: Any]]).map { (payload: Data(hex: $0["payload"] as! String)!, write: Data(hex: $0["write"] as! String)!) }
    let seal = InkSeal(token: token, key: key)
    for (i, w) in writes.enumerated() {
        var bad = w.write; bad[bad.count - 1] ^= 1
        try check(seal.open(bad) == nil, "a changed write \(i) is refused, and does not spoil the next")
        try check(seal.open(w.write) == w.payload, "write \(i) opens as pinned")
        try check(seal.open(w.write) == nil, "write \(i) sent again is refused")
    }
    try check(seal.open(Data()) == nil && seal.open(Data(count: 19)) == nil && seal.open(writes[1].payload) == nil, "nothing, too little and plain ink are refused")
    let other = InkSeal(token: token, key: key ^ 1), stranger = InkSeal(token: String(repeating: "1", count: 64), key: key)
    try check(other.open(writes[1].write) == nil && stranger.open(writes[1].write) == nil, "another connection's ink and another phone's are refused")
}

/// Bluetooth only: a channel anyone near can open holds one of a few places until its phone proves itself, and gives it back.
private final class SilentPipe: LinkPipe, @unchecked Sendable {
    var ended: (@Sendable () -> Void)?, next: (@Sendable (Data?) -> Void)?, sent = Data(), cancelled = false
    func start(on queue: DispatchQueue, ended: @escaping @Sendable () -> Void) { self.ended = ended }
    func receive(_ next: @escaping @Sendable (Data?) -> Void) { self.next = next }
    func send(_ data: Data, taken: (@Sendable () -> Void)?) { sent += data }
    func finish() {}
    func cancel() { cancelled = true; let e = ended; ended = nil; e?() }
}
private func sealedPipeChecks() throws {
    let v = try sharedJSON("link-v1/sealed-vectors.json"), token = v["token"] as! String, hello = Data(hex: v["hello"] as! String)!
    let queue = DispatchQueue(label: "check.sealed-pipe")
    func pipe(tokens: [String]) -> (raw: SilentPipe, sealed: SealedPipe, settled: () -> Int) {
        let raw = SilentPipe(), count = OSAllocatedUnfairLock(initialState: 0)
        let sealed = SealedPipe(raw, link: SealedLink(tokens: { tokens })) { count.withLock { $0 += 1 } }
        queue.sync { sealed.start(on: queue) {}; sealed.receive { _ in } }
        return (raw, sealed, { queue.sync {}; return count.withLock { $0 } })
    }
    let mine = pipe(tokens: [token]), stranger = pipe(tokens: [String(repeating: "1", count: 64)]), silent = pipe(tokens: [token])
    queue.sync { mine.raw.next?(hello); stranger.raw.next?(hello) }
    try check(mine.settled() == 1 && !mine.raw.cancelled && !mine.raw.sent.isEmpty, "a phone that proves itself is answered and gives its place back")
    try check(stranger.settled() == 1 && stranger.raw.cancelled && stranger.raw.sent.isEmpty, "a stranger is cut off without a word")
    try check(silent.settled() == 0 && !silent.raw.cancelled, "one that says nothing has a little time")
    Thread.sleep(forTimeInterval: 3.3)
    try check(silent.settled() == 1 && silent.raw.cancelled, "and is then cut off")
    try check(mine.settled() == 1 && !mine.raw.cancelled, "the phone that proved itself stays")
}

/// Silent strangers do not keep the phone out: each device has one place, and when all are taken the oldest goes.
private func channelPlaceChecks() throws {
    var places = ChannelPlaces(), cut: [String] = []
    func come(_ name: String, from device: UUID?) -> UUID { let place = UUID(); places.take(place, device: device) { cut.append(name) }; return place }
    let stranger = UUID()
    let phone = come("phone", from: UUID())
    for i in 0..<20 { _ = come("s\(i)", from: stranger) }
    try check(cut == (0..<19).map { "s\($0)" }, "one device opening again and again only takes its own place (\(cut))")
    places.free(phone); cut = []
    for i in 0..<ChannelPlaces.most { _ = come("d\(i)", from: i % 2 == 0 ? UUID() : nil) }
    try check(cut == ["s19"], "many devices: the oldest goes, not the newest")
}

/// Bluetooth only: no copy of a note goes by it, whatever the phone's side asks for; over Wi-Fi the same messages are answered.
private func noSyncByBluetoothChecks() throws {
    for bluetoothOnly in [true, false] {
        let rig = SessionRig(bluetoothOnly: bluetoothOnly); try rig.welcome(); rig.clearSent()
        rig.feed(.notes([NoteAnnounce(id: "A1", seq: 5, title: "", digest: String(repeating: "a", count: 64))]))
        rig.feed(.want(["A1"], base: ["A1": ["me": "op"]]))
        try check(rig.notesSeen.isEmpty == bluetoothOnly && rig.exportBases.isEmpty == bluetoothOnly && rig.controls.isEmpty == bluetoothOnly,
                  "note sync, Bluetooth only \(bluetoothOnly): asked \(rig.notesSeen.count), exported \(rig.exportBases.count), sent \(rig.controls)")
        let said = rig.handedUpOther.contains { if case .want(["A1"], ["A1": ["me": "op"]]) = $0 { true } else { false } }
        try check(said == bluetoothOnly, "Bluetooth only, the app hears how far the phone's copy goes")
    }
}

/// Bluetooth only: what the phone is told of strokes that left the place it shows them at.
private func phoneSightChecks() throws {
    func stroke(_ id: String, dx: Double = 0) -> DrawStroke {
        DrawStroke(mesh: StrokeMesh(vertices: Data(), indices: Data(), minX: 0, minY: 0, maxX: 0, maxY: 0, discardSelfOverlap: false, rendererVersion: 0), colour: .ink, highlighter: false, markId: id,
                   transform: Affine(a: 1, b: 0, c: 0, d: 1, tx: dx, ty: 0))
    }
    let (a, b, c) = (stroke("A"), stroke("B"), stroke("C"))
    var sight = PhoneSight()
    try check(sight.gone(note: "N", strokes: [a, b]) == nil, "nothing is told until the phone says what it has")
    sight.shows(note: "N", [])
    try check(sight.gone(note: "N", strokes: [a, b]) == [], "then it is told, even that nothing is gone")
    try check(sight.gone(note: "N", strokes: [a, b, c]) == nil, "a new stroke is nothing to tell")
    try check(sight.gone(note: "N", strokes: [a, c]) == ["B"], "erased")
    try check(sight.gone(note: "N", strokes: [a, c]) == nil, "told once")
    try check(sight.gone(note: "N", strokes: [stroke("A", dx: 40), c]) == ["A", "B"], "moved, and all of them each time")
    try check(sight.gone(note: "N", strokes: [a, b, c]) == [], "undone: back where the phone shows them")
    try check(sight.gone(note: "N", strokes: [a, b]) == ["C"], "a stroke written on this link and undone")
    sight.shows(note: "M", [])
    try check(sight.gone(note: "M", strokes: []) == [] && sight.gone(note: "N", strokes: [a, b]) == ["C"], "another note and back: told again")
    // It connects again, or for the first time since this app opened: what changed before is known from how far its copy goes.
    sight = PhoneSight()
    func place(_ s: DrawStroke) -> StrokePlace { StrokePlace(markId: s.markId!, transform: s.transform) }
    let moved = stroke("A", dx: 40)
    try check(sight.gone(note: "N", strokes: [moved]) == nil, "it has yet to say")
    sight.shows(note: "N", [place(a), place(b)])
    try check(sight.gone(note: "N", strokes: [moved]) == ["A", "B"], "moved and erased before the connection")
    sight.shows(note: "N", [place(moved), place(b)])
    try check(sight.gone(note: "N", strokes: [moved]) == ["B"], "its copy has the move by now")
}

@MainActor let bluetoothLinkSuite: [Check] = [
    Check("link.sealed-vectors", "link") { try sealedVectorChecks() },
    Check("link.ink-seal", "link") { try inkSealChecks() },
    Check("link.sealed-pipe", "link") { try sealedPipeChecks() },
    Check("link.channel-places", "link") { try channelPlaceChecks() },
    Check("link.bluetooth-no-sync", "link") { try noSyncByBluetoothChecks() },
    Check("link.phone-sight", "link") { try phoneSightChecks() },
]
