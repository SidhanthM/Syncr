import Foundation
import SyncrCore

// Which words a note's ink belongs to (answers-v1 A): the records as the drawing holds them, and the offsets following what is typed.

/// Where an offset of one text lies in another: what was typed or deleted is taken to be one change, as the core's splice is.
struct TextShift<Unit: Equatable> {
    private let new: [Unit]
    private let prefix: Int, suffix: Int, old: Int
    init(_ old: [Unit], _ new: [Unit]) {
        var p = 0
        while p < old.count && p < new.count && old[p] == new[p] { p += 1 }
        var s = 0
        while s < old.count - p && s < new.count - p && old[old.count - 1 - s] == new[new.count - 1 - s] { s += 1 }
        self.new = new; prefix = p; suffix = s; self.old = old.count
    }
    /// A start is pushed by what is typed at it.
    func start(_ at: Int) -> Int { at < prefix ? at : at >= old - suffix ? at - old + new.count : whole(prefix, -1) }
    /// An end is not.
    func end(_ at: Int) -> Int { at <= prefix ? at : at > old - suffix ? at - old + new.count : whole(new.count - suffix, 1) }
    /// In UTF-8 a place inside the change may fall within a letter: it moves to the letter's edge.
    private func whole(_ at: Int, _ step: Int) -> Int {
        var at = at
        while at > 0, at < new.count, let byte = new[at] as? UInt8, byte & 0xC0 == 0x80 { at += step }
        return at
    }
}

/// The anchors of `block` in `body` moved from one text to another.
private func moved(_ body: CompanionBody, block: MarkId, _ shift: TextShift<UInt8>) -> CompanionBody {
    guard case .anchor(.text(let id, let start, let end, let detached), let began) = body, id == block else { return body }
    let from = shift.start(Int(start)), to = max(from, shift.end(Int(end)))
    return .anchor(target: .text(blockId: id, start: UInt32(from), end: UInt32(to), detached: detached || from == to), began: began)
}

/// Records to save with a command, their offsets counted in `text`.
package struct InkWrite: Sendable {
    package var mutations: [CompanionMutation]
    let block: MarkId
    let text: String
    /// The stored head of `text`; nil when it holds words not yet saved.
    let head: OperationId?

    /// The records and the dependency they need, on the thread that writes. A text that was typed past its last save is read
    /// back, which the text's own save, queued before this, has stored by now.
    func against(_ note: Note) throws -> (mutations: [CompanionMutation], head: OperationId) {
        if let head { return (mutations, head) }
        guard let block = try note.snapshot().textBlocks.first(where: { $0.id == block && !$0.tombstone }) else { throw ViewerError.unknownSheet }
        let shift = TextShift(Array(text.utf8), Array(block.text.utf8))
        let rebased = mutations.map { CompanionMutation(id: $0.id, base: $0.base, tombstone: $0.tombstone, body: moved($0.body, block: self.block, shift)) }
        return (rebased, block.head.operationId)
    }
}

/// Where each anchor on text is: its block, its start and its end.
typealias InkAnchors = [MarkId: (block: MarkId, start: UInt32, end: UInt32)]

/// Puts what records just made say over `ties`: they are the newest, so they hold, and a drawing's room is theirs.
func take(_ records: [CompanionMutation], over ties: inout [InkTie], anchors: InkAnchors) {
    var places = Dictionary(ties.indices.map { (ties[$0].stroke, $0) }, uniquingKeysWith: { a, _ in a })
    var rooms: [MarkId: InkRoom] = [:]
    for record in records {
        guard case .ink(let anchorId, let strokes, let x, let y, let room) = record.body, let anchor = anchors[anchorId] else { continue }
        rooms[anchorId] = room
        for stroke in strokes {
            let tie = InkTie(stroke: stroke, anchorId: anchorId, blockId: anchor.block, at: room == nil ? anchor.start : anchor.end, x: x, y: y, room: room)
            if let i = places[stroke] { ties[i] = tie } else { places[stroke] = ties.count; ties.append(tie) }
        }
    }
    for i in ties.indices where ties[i].room != nil { if let room = rooms[ties[i].anchorId] { ties[i].room = room } }
}

/// What a note says about which words its ink belongs to, as its drawing holds it.
package struct InkHomes {
    /// The note's anchors and `Ink` records, their offsets counted in `text`.
    private(set) var items: [CompanionItemView] = []
    /// What the newest record says about each stroke.
    package private(set) var ties: [InkTie] = []
    /// Every companion item the note holds: the core takes no more past its limit.
    private(set) var count = 0
    /// The document's text block; nil until it has one.
    private(set) var block: MarkId?
    /// The document text as the offsets above count it: what the editor held when they were last followed.
    private(set) var text = ""
    /// The text as stored, and its head.
    package private(set) var stored = ""
    private var storedHead: OperationId?
    /// The core took no home: not asked again.
    var full = false
    /// Changes whenever the records do, from one drawing to the next too.
    private(set) var revision = InkHomes.next()
    nonisolated(unsafe) private static var made = 0
    private static func next() -> Int { made += 1; return made }

    init() {}
    init(_ snapshot: NoteSnapshot) {
        let block = snapshot.textBlocks.first { $0.role == .document && !$0.tombstone }
        self.block = block?.id
        text = block?.text ?? ""; stored = text; storedHead = block?.head.operationId
        count = snapshot.companionItems.count
        items = snapshot.companionItems.filter {
            switch $0.body { case .anchor, .ink: true; default: false }
        }
        ties = inkTies(items: items)
    }

    var anchors: InkAnchors {
        var out: InkAnchors = [:]
        for item in items where !item.tombstone { if case .anchor(.text(let block, let start, let end, _), _) = item.body { out[item.id] = (block, start, end) } }
        return out
    }

    /// The offsets follow what was typed.
    mutating func follow(_ next: String) {
        guard next != text, let block else { return }
        let shift = TextShift(Array(text.utf8), Array(next.utf8))
        text = next
        if items.isEmpty { return }
        items = items.map { CompanionItemView(id: $0.id, authorId: $0.authorId, head: $0.head, tombstone: $0.tombstone, body: moved($0.body, block: block, shift)) }
        for i in ties.indices where ties[i].blockId == block {
            // A mark is at its words' start, a drawing at its paragraph's end.
            ties[i].at = UInt32(ties[i].room == nil ? shift.start(Int(ties[i].at)) : shift.end(Int(ties[i].at)))
        }
    }

    /// Records just made, counted in `text`.
    mutating func take(_ records: [CompanionMutation]) {
        // Newer than every stored record.
        let operation = newId()
        count += records.count
        items += records.map { CompanionItemView(id: $0.id, authorId: "", head: EntityHead(operationId: operation, confirmedRevision: nil), tombstone: false, body: $0.body) }
        SyncrMacKit.take(records, over: &ties, anchors: anchors)
        revision = Self.next()
    }
    /// Records about to be saved, counted in `text`.
    func write(_ mutations: [CompanionMutation]) -> InkWrite? {
        guard let block, !mutations.isEmpty else { return nil }
        return InkWrite(mutations: mutations, block: block, text: text, head: text == stored ? storedHead : nil)
    }
    /// What a command made now would be written against (`InkWrite.head`).
    var writing: InkWrite? {
        guard let block else { return nil }
        return InkWrite(mutations: [], block: block, text: text, head: text == stored ? storedHead : nil)
    }
}
