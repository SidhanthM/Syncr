import Foundation
import SyncrCore
import SyncrCompanion

/// One validated write path for recorded and live providers. Only the model's serial worker
/// calls these functions; a provider never receives a core handle or writes the user's words.
package enum CompanionStore {
    /// The fixed words and default settings, from the core, which also keeps the thread rules the phone shares.
    package static let words = companionWords()
    package static func settings(_ snapshot: NoteSnapshot) -> CompanionSettings {
        snapshot.companionSettings?.settings ?? words.defaultSettings
    }
    static func mode(_ value: SyncrCore.CompanionMode) -> SyncrCompanion.CompanionMode {
        switch value { case .off: .off; case .whenAsked: .whenAsked; case .thinksWithYou: .thinksWithYou }
    }
    static func unpinned(_ snapshot: NoteSnapshot) -> Int {
        snapshot.companionItems.filter { if case .marginNote(_, _, _, _, .open, _) = $0.body { return !$0.tombstone }; return false }.count
    }
    /// The note's threads by their root's ID, from the core's rules for where each sits.
    package static func threads(_ items: [CompanionItemView]) -> [String: ThreadView] {
        Dictionary(companionThreads(items: items).map { ($0.rootId, $0) }, uniquingKeysWith: { first, _ in first })
    }
    /// A stored note or ask as its card shows it, and where. Nil for what is not a thread, or was dismissed.
    package static func thread(_ item: CompanionItemView, in items: [CompanionItemView]) -> (content: CompanionThreadContent, inMargin: Bool)? {
        thread(item, among: threads(items))
    }
    package static func thread(_ item: CompanionItemView, among views: [String: ThreadView]) -> (content: CompanionThreadContent, inMargin: Bool)? {
        guard case .marginNote(_, let kind, let text, let reader, _, let sources) = item.body, let view = views[item.id] else { return nil }
        var content = CompanionThreadContent(id: item.id)
        content.pinned = view.pinned
        content.sources = sources
        content.note = view.isAsk ? nil : text
        content.meta = view.isAsk ? (view.isChallenge ? "Challenge" : "") : "\(reader) · \(String(describing: kind).capitalized)"
        // An ask's first message is what was asked (the passage, or the Challenge's words): the card sits by it and does not repeat it.
        content.messages = (view.isAsk ? [] : [.init(companion: true, text: text)])
            + view.messages.dropFirst(view.isAsk ? 1 : 0).map { .init(companion: $0.who == .companion, text: $0.text) }
        return (content, view.inMargin)
    }
    /// Creates the ask thread: an anchor on the passage, its parent note and the owner's words as message 0.
    package static func addAsk(threadID: String, span: ByteSpan, ask: String, note: Note) throws {
        let s = try note.snapshot()
        guard let block = s.textBlocks.first(where: { $0.role == .document && !$0.tombstone }) else { return }
        _ = try note.submit(command: askThreadCommand(input: AskThreadInput(blockId: block.id, blockHead: block.head.operationId, start: UInt32(span.start), end: UInt32(span.end), threadId: threadID, question: ask, answer: nil)))
    }
    package static func saveSettings(_ settings: CompanionSettings, note: Note) throws {
        let s = try note.snapshot()
        guard let initial = s.sheets.first?.creationOperationId else { return }
        let head = s.companionSettings?.head ?? EntityHead(operationId: initial, confirmedRevision: nil)
        _ = try note.submit(command: Command(operationId: newId(), dependencies: [head.operationId], body: .setCompanionSettings(settings: settings, base: .operation(operationId: head.operationId))))
    }
    /// Where `span` of `old` stands in `new`: what was asked about may be edited while the answer is on its way, and the
    /// answer still hangs in the same place. Words typed just outside the span stay outside it. When nothing of it is left,
    /// the paragraph there; nil only in a blank note.
    package static func moved(_ span: ByteSpan, from old: String, to new: String) -> ByteSpan? {
        guard let splice = TextSplice.between(old, new) else { return span }
        let at = Int(splice.offset), end = at + Int(splice.delete), grown = splice.insert.utf8.count, shift = grown - Int(splice.delete)
        let start = span.start < at ? span.start : span.start >= end ? span.start + shift : at
        let stop = span.end <= at ? span.end : span.end >= end ? span.end + shift : at + grown
        if start < stop { return ByteSpan(start: start, end: stop) }
        let place = String(decoding: Array(new.utf8).prefix(at), as: UTF8.self).utf16.count
        return CompanionRequestBuilder.selection(NSRange(location: place, length: 0), in: new)
    }
    /// The anchor of an answer, with why Syncr began it (nil: asked). One it noticed by itself arrives folded.
    static func anchorMutations(_ id: String, _ target: AnchorTarget, began: Began?) -> [CompanionMutation] {
        let anchor = CompanionMutation(id: id, base: .absent, tombstone: false, body: .anchor(target: target, began: began))
        guard began == .noticed else { return [anchor] }
        return [anchor, CompanionMutation(id: newId(), base: .absent, tombstone: false, body: .stand(anchorId: id, how: .folded))]
    }
    /// A noticed answer the owner has not opened: folded by Syncr, and nothing of the owner's says where it stands since.
    package static func unopenedNoticed(_ items: [CompanionItemView]) -> Bool {
        companionAnswers(items: items).contains { answer in
            guard answer.began == .noticed, let author = items.first(where: { $0.id == answer.anchorId })?.authorId else { return false }
            let stands = items.filter { if case .stand(answer.anchorId, _) = $0.body { return !$0.tombstone }; return false }
            return !stands.isEmpty && stands.allSatisfy { $0.authorId == author }
        }
    }
    /// What a finished pass staged, written as one companion command. `expectedText` is what was read: quotes are found in
    /// it, and each place is carried to the note as it is now.
    package static func apply(_ items: [StreamItem], note: Note, reader: String, expectedText: String, readingAlong: Bool = false, pageRegion: CanvasRegion? = nil, selection: ByteSpan? = nil, began: Began? = nil) throws {
        let s = try note.snapshot()
        let block = s.textBlocks.first(where: { $0.role == .document && !$0.tombstone })
        guard settings(s).mode != .off else { return }
        let threadIDs = Set(s.companionItems.compactMap { v -> String? in if case .marginNote = v.body, !v.tombstone { return v.id }; return nil })
        let plan = ResponsePlan.additions(items, markdown: expectedText, threadIDs: threadIDs, readingAlong: readingAlong, unpinnedNotes: unpinned(s), pageRegion: pageRegion, selection: selection)
        var mutations: [CompanionMutation] = [], deps = Set(block.map { [$0.head.operationId] } ?? [])
        var nextOrders: [String: UInt32] = [:]
        func anchor(_ asked: ByteSpan) -> String? {
            guard let block, let span = moved(asked, from: expectedText, to: block.text) else { return nil }
            let id = newId(); mutations += anchorMutations(id, .text(blockId: block.id, start: UInt32(span.start), end: UInt32(span.end), detached: false), began: began); return id
        }
        for addition in plan {
            switch addition {
            case .margin(let span, let kind, let text, let sources):
                guard let anchorID = anchor(span) else { continue }
                mutations.append(CompanionMutation(id: newId(), base: .absent, tombstone: false, body: .marginNote(anchorId: anchorID, kind: kind == "flag" ? .flag : kind == "question" ? .question : .explanation, text: text, reader: reader, state: .open, sources: urls(sources))))
            case .canvasMargin(let region,let kind,let text,let sources):
                guard let sheet = s.sheets.first else { continue }; deps.insert(sheet.creationOperationId)
                let anchorID = newId()
                mutations += anchorMutations(anchorID, .canvas(sheetId:sheet.id,x:region.x,y:region.y,width:region.width,height:region.height), began: began)
                mutations.append(CompanionMutation(id:newId(),base:.absent,tombstone:false,body:.marginNote(anchorId:anchorID,kind:kind == "flag" ? .flag : kind == "question" ? .question : .explanation,text:text,reader:reader,state:.open,sources:urls(sources))))
            case .reply(let id, let text, let sources):
                guard let margin = s.companionItems.first(where: { $0.id == id }) else { continue }; deps.insert(margin.head.operationId)
                var order = nextOrders[id] ?? s.companionItems.compactMap { v -> UInt32? in if case .threadMessage(let parent, let order, _, _, _) = v.body, parent == id { return order }; return nil }.max().map { $0 + 1 } ?? 0
                // The core stores at most 8,192 bytes a message and the parser allows an answer twice that: a long one is several messages.
                for (index, piece) in pieces(text).enumerated() {
                    mutations.append(CompanionMutation(id: newId(), base: .absent, tombstone: false, body: .threadMessage(marginId: id, order: order, who: .companion, text: piece, sources: index == 0 ? urls(sources) : [])))
                    order += 1
                }
                nextOrders[id] = order
            }
        }
        guard !mutations.isEmpty else { return }
        _ = try note.submitAgent(command: Command(operationId: newId(), dependencies: deps.sorted(), body: .companionMarks(mutations: mutations)))
    }
    /// `text` in parts of at most `limit` bytes, cut after a line break where there is one, and inside a character only when it is longer than that.
    package static func pieces(_ text: String, limit: Int = 8192) -> [String] {
        var parts: [String] = [], rest = text
        while rest.utf8.count > limit {
            var cut = rest.utf8.index(rest.utf8.startIndex, offsetBy: limit)
            while cut.samePosition(in: rest) == nil { cut = rest.utf8.index(before: cut) }
            if cut == rest.startIndex {
                cut = rest.utf8.index(cut, offsetBy: limit)
                while cut.samePosition(in: rest.unicodeScalars) == nil { cut = rest.utf8.index(before: cut) }
            }
            if let line = rest[..<cut].lastIndex(of: "\n"), rest.utf8.distance(from: rest.startIndex, to: line) > limit / 2 { cut = rest.index(after: line) }
            parts.append(String(rest[..<cut])); rest = String(rest[cut...])
        }
        return parts + [String(rest)]
    }
    static func urls(_ sources: [Source]) -> [CompanionSource] { sources.map { CompanionSource(title: $0.title, url: $0.url) } }
    package static func setState(_ id: String, _ state: MarginState, note: Note) throws {
        let s = try note.snapshot(); guard let v = s.companionItems.first(where: { $0.id == id }) else { return }
        let command: Command
        // Not a margin note, or its anchor is gone: nothing to change.
        do { command = try marginStateCommand(items: s.companionItems, itemId: id, expectedHead: nil, state: state) } catch CoreError.InvalidInput { return }
        // The owner's tap. The core lets the companion change only its own items; an ask thread is the owner's.
        _ = try v.authorId == note.agentAuthorId() ? note.submitAgent(command: command) : note.submit(command: command)
    }
    /// Takes out an ask or Challenge the companion never answered (stopped, failed, or nothing kept): its anchor, its thread and
    /// the question, as the owner, who started it. A thread with an answer stays.
    package static func dropUnanswered(_ id: String, note: Note) throws {
        let s = try note.snapshot()
        guard let thread = s.companionItems.first(where: { $0.id == id && !$0.tombstone }), case .marginNote(let a, _, _, _, _, _) = thread.body else { return }
        let messages = s.companionItems.filter { if case .threadMessage(id, _, _, _, _) = $0.body { return !$0.tombstone }; return false }
        guard !messages.contains(where: { if case .threadMessage(_, _, .companion, _, _) = $0.body { return true }; return false }) else { return }
        // Each goes while what it hangs from is still there: the question, the thread, then its anchor.
        let gone = messages + [thread] + s.companionItems.filter { $0.id == a && !$0.tombstone }
        let blocks = s.textBlocks.filter { $0.role == .document && !$0.tombstone }.map(\.head.operationId)
        _ = try note.submit(command: Command(operationId: newId(), dependencies: Set(gone.map(\.head.operationId) + blocks).sorted(), body: .companionMarks(mutations: gone.map {
            CompanionMutation(id: $0.id, base: .operation(operationId: $0.head.operationId), tombstone: true, body: $0.body)
        })))
    }
    package static func userReply(_ id: String, text: String, note: Note) throws {
        let s = try note.snapshot(); guard let margin = s.companionItems.first(where: { $0.id == id && !$0.tombstone }) else { return }
        let text = pieces(text)[0]  // the core refuses more than 8,192 bytes
        let order = s.companionItems.compactMap { v -> UInt32? in if case .threadMessage(let p, let n, _, _, _) = v.body, p == id { return n }; return nil }.max().map { $0 + 1 } ?? 0
        _ = try note.submit(command: Command(operationId: newId(), dependencies: [margin.head.operationId], body: .companionMarks(mutations: [CompanionMutation(id: newId(), base: .absent, tombstone: false, body: .threadMessage(marginId: id, order: order, who: .you, text: text, sources: []))])))
    }
}
