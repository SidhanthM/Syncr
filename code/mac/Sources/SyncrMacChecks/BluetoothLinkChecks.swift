import Foundation
import SyncrCore
import SyncrCheckKit
import SyncrMacKit

/// Bluetooth only: the bytes of the sealed stream, pinned in `code/shared/link-v1/sealed-vectors.json`. The phone's tests run the same file.
private func sealedVectorChecks() throws {
    let v = try sharedJSON("link-v1/sealed-vectors.json")
    func bytes(_ any: Any?) -> Data { Data(hex: any as! String)! }
    func link(tokens: [String]) -> SealedLink { SealedLink(tokens: { tokens }, random: bytes(v["mac_random"])) }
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

/// Bluetooth only: what the phone is told of strokes that left the place it shows them at.
private func phoneSightChecks() throws {
    func stroke(_ id: String, dx: Double = 0) -> DrawStroke {
        DrawStroke(mesh: StrokeMesh(vertices: Data(), indices: Data(), minX: 0, minY: 0, maxX: 0, maxY: 0, discardSelfOverlap: false, rendererVersion: 0), colour: .ink, highlighter: false, markId: id,
                   transform: Affine(a: 1, b: 0, c: 0, d: 1, tx: dx, ty: 0))
    }
    let (a, b, c) = (stroke("A"), stroke("B"), stroke("C"))
    var sight = PhoneSight()
    sight.connected(synced: false)
    try check(sight.gone(note: "N", strokes: [a, b]) == [], "a new connection is told, even that nothing is gone")
    try check(sight.gone(note: "N", strokes: [a, b, c]) == nil, "a new stroke is nothing to tell")
    try check(sight.gone(note: "N", strokes: [a, c]) == ["B"], "erased")
    try check(sight.gone(note: "N", strokes: [a, c]) == nil, "told once")
    try check(sight.gone(note: "N", strokes: [stroke("A", dx: 40), c]) == ["A", "B"], "moved, and all of them each time")
    try check(sight.gone(note: "N", strokes: [a, b, c]) == [], "undone: back where the phone shows them")
    try check(sight.gone(note: "N", strokes: [a, b]) == ["C"], "a stroke written on this link and undone")
    try check(sight.gone(note: "M", strokes: []) == [] && sight.gone(note: "N", strokes: [a, b]) == ["C"], "another note and back: told again")
    sight.connected(synced: false)
    try check(sight.gone(note: "N", strokes: [a, b]) == ["C"], "the phone connects again and is told what it still shows")
    sight.connected(synced: true); sight.connected(synced: false)
    try check(sight.gone(note: "N", strokes: [a, b]) == [], "after Wi-Fi brought it copies it shows the note as it is")
}

@MainActor let bluetoothLinkSuite: [Check] = [
    Check("link.sealed-vectors", "link") { try sealedVectorChecks() },
    Check("link.phone-sight", "link") { try phoneSightChecks() },
]
