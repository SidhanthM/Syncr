import Foundation
import SyncrCore
import SyncrCompanion

/// One validated write path for recorded and live providers. Only the model's serial worker
/// calls these functions; a provider never receives a core handle or writes the user's words.
package enum CompanionStore {
    package static func settings(_ snapshot: NoteSnapshot) -> CompanionSettings {
        snapshot.companionSettings?.settings ?? CompanionSettings(tell: "", mode: .whenAsked, web: false, activeReader: "staff-engineer", colour: .ink)
    }
    static func mode(_ value: SyncrCore.CompanionMode) -> SyncrCompanion.CompanionMode {
        switch value { case .off: .off; case .whenAsked: .whenAsked; case .thinksWithYou: .thinksWithYou }
    }
    static func unpinned(_ snapshot: NoteSnapshot) -> Int {
        snapshot.companionItems.filter { if case .marginNote(_, _, _, _, .open, _) = $0.body { return !$0.tombstone }; return false }.count
    }
    /// A direct question: the thread the owner's ask started. Its parent note is a question by "You"; the ask itself is
    /// the thread's first message and the companion's answers follow it. It shows under its passage, not in the margin.
    package static let askReader = "You"
    package static func isAsk(_ item: CompanionItemView) -> Bool {
        if case .marginNote(_, .question, _, askReader, _, _) = item.body { return true }
        return false
    }
    /// Creates the ask thread: an anchor on the passage, its parent note and the owner's words as message 0.
    package static func addAsk(threadID: String, span: ByteSpan, ask: String, note: Note) throws {
        let s = try note.snapshot()
        guard let block = s.textBlocks.first(where: { $0.role == .document && !$0.tombstone }) else { return }
        let anchorID = newId()
        _ = try note.submit(command: Command(operationId: newId(), dependencies: [block.head.operationId], body: .companionMarks(mutations: [
            CompanionMutation(id: anchorID, base: .absent, tombstone: false, body: .anchor(target: .text(blockId: block.id, start: UInt32(span.start), end: UInt32(span.end), detached: false))),
            CompanionMutation(id: threadID, base: .absent, tombstone: false, body: .marginNote(anchorId: anchorID, kind: .question, text: "Question", reader: askReader, state: .open, sources: [])),
            CompanionMutation(id: newId(), base: .absent, tombstone: false, body: .threadMessage(marginId: threadID, order: 0, who: .you, text: String(ask.prefix(4000)), sources: []))
        ])))
    }
    package static func saveSettings(_ settings: CompanionSettings, note: Note) throws {
        let s = try note.snapshot()
        guard let initial = s.sheets.first?.creationOperationId else { return }
        let head = s.companionSettings?.head ?? EntityHead(operationId: initial, confirmedRevision: nil)
        _ = try note.submit(command: Command(operationId: newId(), dependencies: [head.operationId], body: .setCompanionSettings(settings: settings, base: .operation(operationId: head.operationId))))
    }
    /// What a finished pass staged, written as one companion command, with an embed line under the passage of each picture.
    /// `pictures` off leaves the model's pictures out.
    package static func apply(_ items: [StreamItem], note: Note, reader: String, expectedText: String, readingAlong: Bool = false, pageRegion: CanvasRegion? = nil, pictures: Bool = true) throws {
        let s = try note.snapshot()
        let block = s.textBlocks.first(where: { $0.role == .document && !$0.tombstone })
        guard settings(s).mode != .off, (block?.text ?? "") == expectedText else { return }
        let threadIDs = Set(s.companionItems.compactMap { v -> String? in if case .marginNote = v.body, !v.tombstone { return v.id }; return nil })
        let plan = ResponsePlan.additions(items, markdown: block?.text ?? "", threadIDs: threadIDs, readingAlong: readingAlong, unpinnedNotes: unpinned(s), pageRegion: pageRegion)
        var mutations: [CompanionMutation] = [], deps = Set(block.map { [$0.head.operationId] } ?? []), embeds: [(String, Int)] = []
        var nextOrders: [String: UInt32] = [:]
        func anchor(_ span: ByteSpan) -> String {
            let id = newId(); mutations.append(CompanionMutation(id: id, base: .absent, tombstone: false, body: .anchor(target: .text(blockId: block!.id, start: UInt32(span.start), end: UInt32(span.end), detached: false)))); return id
        }
        for addition in plan {
            switch addition {
            case .margin(let span, let kind, let text, let sources):
                let anchorID = anchor(span)
                mutations.append(CompanionMutation(id: newId(), base: .absent, tombstone: false, body: .marginNote(anchorId: anchorID, kind: kind == "flag" ? .flag : kind == "question" ? .question : .explanation, text: text, reader: reader, state: .open, sources: urls(sources))))
            case .canvasMargin(let region,let kind,let text,let sources):
                guard let sheet = s.sheets.first else { continue }; deps.insert(sheet.creationOperationId)
                let anchorID = newId()
                mutations.append(CompanionMutation(id:anchorID,base:.absent,tombstone:false,body:.anchor(target:.canvas(sheetId:sheet.id,x:region.x-Double(sheet.originX),y:region.y-Double(sheet.originY),width:region.width,height:region.height))))
                mutations.append(CompanionMutation(id:newId(),base:.absent,tombstone:false,body:.marginNote(anchorId:anchorID,kind:kind == "flag" ? .flag : kind == "question" ? .question : .explanation,text:text,reader:reader,state:.open,sources:urls(sources))))
            case .reply(let id, let text, let sources):
                guard let margin = s.companionItems.first(where: { $0.id == id }) else { continue }; deps.insert(margin.head.operationId)
                let order = nextOrders[id] ?? s.companionItems.compactMap { v -> UInt32? in if case .threadMessage(let parent, let order, _, _, _) = v.body, parent == id { return order }; return nil }.max().map { $0 + 1 } ?? 0
                nextOrders[id] = order + 1
                mutations.append(CompanionMutation(id: newId(), base: .absent, tombstone: false, body: .threadMessage(marginId: id, order: order, who: .companion, text: text, sources: urls(sources))))
            case .picture(let span, let title, let svg):
                // Filter first, then store exactly the filtered source (the core requires equality).
                guard pictures, let block, let clean = try? CorePictureInspector().filter(svg: svg) else { continue }
                let id = newId(), anchorID = anchor(span)
                mutations.append(CompanionMutation(id: id, base: .absent, tombstone: false, body: .picture(anchorId: anchorID, title: String(title.prefix(200)), svg: clean)))
                let bytes = Array(block.text.utf8); embeds.append((id, bytes[span.end...].firstIndex(of: 10) ?? bytes.count))
            }
        }
        guard !mutations.isEmpty else { return }
        _ = try note.submitAgent(command: Command(operationId: newId(), dependencies: deps.sorted(), body: .companionMarks(mutations: mutations)))
        for (id,offset) in embeds.sorted(by: { $0.1 > $1.1 }) {
            guard let block, let b = try note.snapshot().textBlocks.first(where: { $0.id == block.id }) else { continue }
            _ = try note.submitAgent(command: Command(operationId: newId(), dependencies: [b.head.operationId], body: .marks(mutations: [.spliceText(markId: b.id, base: .operation(operationId: b.head.operationId), offset: UInt32(offset), delete: 0, insert: "\n![[syncr-drawing:\(id)]]\n")])))
        }
    }
    static func urls(_ sources: [Source]) -> [CompanionSource] { sources.map { CompanionSource(title: $0.title, url: $0.url) } }
    package static func setState(_ id: String, _ state: MarginState, note: Note) throws {
        let s = try note.snapshot(); guard let v = s.companionItems.first(where: { $0.id == id }), case .marginNote(let a, let k, let text, let r, _, let urls) = v.body else { return }
        guard let anchor = s.companionItems.first(where: { $0.id == a }) else { return }
        _ = try note.submitAgent(command: Command(operationId: newId(), dependencies: [v.head.operationId,anchor.head.operationId], body: .companionMarks(mutations: [CompanionMutation(id: id, base: .operation(operationId: v.head.operationId), tombstone: false, body: .marginNote(anchorId: a, kind: k, text: text, reader: r, state: state, sources: urls))])))
    }
    package static func userReply(_ id: String, text: String, note: Note) throws {
        let s = try note.snapshot(); guard let margin = s.companionItems.first(where: { $0.id == id && !$0.tombstone }) else { return }
        let order = s.companionItems.compactMap { v -> UInt32? in if case .threadMessage(let p, let n, _, _, _) = v.body, p == id { return n }; return nil }.max().map { $0 + 1 } ?? 0
        _ = try note.submit(command: Command(operationId: newId(), dependencies: [margin.head.operationId], body: .companionMarks(mutations: [CompanionMutation(id: newId(), base: .absent, tombstone: false, body: .threadMessage(marginId: id, order: order, who: .you, text: text, sources: []))])))
    }
}
