import Foundation
import SyncrCore
import SyncrCompanion

package enum CompanionPassKind: Equatable, Sendable {
    /// `sketch`: draw the selected passage; a refusal is answered in words in the same pass. `challenge`: an ask with a fixed
    /// question.
    case ask, reply(thread: String), pause, sketch, challenge
}

/// Builds engine requests from text, selection, settings and threads. Reads no view: picture, images and changed span are added
/// later.
package enum CompanionRequestBuilder {
    /// `explicit` (a reader asked by name), else the note's active reader.
    package static func reader(_ readers: [Reader], active: String, explicit: Reader? = nil) -> Reader {
        explicit ?? readers.first(where: { $0.id == active }) ?? Reader.starters[0]
    }

    /// Selected UTF-16 range as a byte span. Empty selection: caret's paragraph; on a blank line the one above, else below. Nil
    /// if note blank.
    package static func selection(_ selected: NSRange, in text: String) -> ByteSpan? {
        let ns = text as NSString
        guard NSMaxRange(selected) <= ns.length else { return nil }
        func blank(_ range: NSRange) -> Bool { ns.substring(with: range).allSatisfy(\.isWhitespace) }
        var range = selected
        if blank(range) { range = ns.paragraphRange(for: selected) }
        while blank(range), range.location > 0 { range = ns.paragraphRange(for: NSRange(location: range.location - 1, length: 0)) }
        while blank(range), NSMaxRange(range) < ns.length { range = ns.paragraphRange(for: NSRange(location: NSMaxRange(range), length: 0)) }
        guard !blank(range), let r = Range(range, in: text) else { return nil }
        return ByteSpan(start: text[..<r.lowerBound].utf8.count, end: text[..<r.upperBound].utf8.count)
    }

    /// Whole lines of paragraphs changed since `previous`, without the last line break (what a pause may draw). Nil if
    /// unchanged or only blank lines.
    package static func changedParagraph(from previous: String, to text: String) -> ByteSpan? {
        guard let changed = changedSpan(from: previous, to: text), changed.end <= text.utf8.count else { return nil }
        let bytes = Array(text.utf8), ns = text as NSString
        let start = String(decoding: bytes[..<changed.start], as: UTF8.self).utf16.count
        let length = String(decoding: bytes[changed.start..<changed.end], as: UTF8.self).utf16.count
        var range = ns.paragraphRange(for: NSRange(location: start, length: length))
        while range.length > 0, let c = Unicode.Scalar(ns.character(at: NSMaxRange(range) - 1)), CharacterSet.newlines.contains(c) { range.length -= 1 }
        guard range.length > 0, !ns.substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return selection(range, in: text)
    }

    package static func passage(_ span: ByteSpan, in text: String) -> String {
        let bytes = Array(text.utf8)
        let end = min(bytes.count, span.end)
        return String(decoding: bytes[min(end, span.start)..<end], as: UTF8.self)
    }

    package static func passageEnd(_ span: ByteSpan, in text: String) -> Int {
        String(decoding: Array(text.utf8)[..<min(text.utf8.count, span.end)], as: UTF8.self).utf16.count
    }

    /// The words a text anchor of the note covers, or nothing when it is not one or lies past the text.
    package static func quote(of anchorID: String, in snapshot: NoteSnapshot, text: String) -> String {
        guard let a = snapshot.companionItems.first(where: { $0.id == anchorID }), case .anchor(.text(_, let start, let end, _), _) = a.body, Int(end) <= text.utf8.count else { return "" }
        return String(decoding: Array(text.utf8)[Int(start)..<Int(end)], as: UTF8.self)
    }

    /// The note's margin threads, each with its messages in order.
    package static func threads(_ snapshot: NoteSnapshot, text: String) -> [Conversation] {
        snapshot.companionItems.compactMap { v in
            guard !v.tombstone, case .marginNote(let anchor, let kind, let body, let reader, let state, _) = v.body else { return nil }
            let messages = snapshot.companionItems.compactMap { m -> (UInt32, String, ConversationMessage)? in
                guard !m.tombstone, case .threadMessage(let id, let order, let who, let text, let sources) = m.body, id == v.id else { return nil }
                return (order, m.id, ConversationMessage(who: who == .you ? "you" : "companion", text: text, sources: sources.map { Source(title: $0.title, url: $0.url) }))
            }.sorted { ($0.0, $0.1) < ($1.0, $1.1) }.map(\.2)
            return Conversation(id: v.id, quote: quote(of: anchor, in: snapshot, text: text), kind: String(describing: kind), text: body, reader: reader, state: String(describing: state), messages: messages)
        }
    }

    /// What the model is told to do. `namedReader`: the reader was asked by name.
    package static func instruction(_ kind: CompanionPassKind, askThread: String? = nil, namedReader: Bool = false) -> String {
        let instruction: String
        switch kind {
        case .reply(let thread): instruction = "Reply to thread_id \(thread), using reply."
        case .pause: instruction = "Read along quietly. Only speak if it sharpens this thought; at most one margin note."
        case .sketch: instruction = ""  // the owner's own words; the Sketch command has none
        case .challenge: instruction = CompanionStore.words.challengeQuestion + (askThread.map { " Ask it on thread_id \($0), using reply." } ?? "")
        case .ask:
            if let askThread { instruction = "Answer the owner's question in the selected passage on thread_id \(askThread), using reply." }
            else if namedReader { instruction = "Return one margin note on the selected passage as this reader." }
            else { instruction = "Respond to the selected passage with one margin note." }
        }
        return instruction
    }

    package static func pass(_ kind: CompanionPassKind, text: String, selection: ByteSpan?, settings: SyncrCore.CompanionSettings, reader: Reader,
                             threads: [Conversation], askThread: String? = nil, namedReader: Bool = false) -> RequestInput {
        RequestInput(tell: settings.tell, reader: reader, markdown: text, changed: nil, selection: selection, threads: threads,
                     instruction: instruction(kind, askThread: askThread, namedReader: namedReader),
                     web: settings.web, pagePNG: nil, askThreadID: askThread)
    }

    /// Ink-only note: only the page picture is read. A margin-note reply is answered in that thread, carried in the request.
    package static func handwriting(settings: SyncrCore.CompanionSettings, reader: Reader, threads: [Conversation] = [], replyThread: String? = nil) -> RequestInput {
        RequestInput(tell: settings.tell, reader: reader, markdown: "", changed: nil, selection: nil, threads: threads,
                     instruction: replyThread.map { instruction(.reply(thread: $0)) } ?? "Respond to the handwriting with one margin note.",
                     web: settings.web, pagePNG: nil, askThreadID: replyThread)
    }

    /// Sketch over handwriting: tagged crop and cluster numbers. Typed text caught goes with its note; with none, note text
    /// stays out.
    package static func marks(_ crop: TaggedCrop, text: String, selection: ByteSpan?, instruction: String, settings: SyncrCore.CompanionSettings, reader: Reader) -> RequestInput {
        var input = RequestInput(tell: settings.tell, reader: reader, markdown: selection == nil ? "" : text, selection: selection,
                                 instruction: instruction, web: settings.web, pagePNG: crop.png)
        input.pageRegion = CanvasRegion(x: Double(crop.region.minX), y: Double(crop.region.minY), width: Double(crop.region.width), height: Double(crop.region.height))
        input.clusters = crop.clusters.map { Int($0.number) }
        return input
    }

    /// Whether there is typed text or a page picture; with neither, nothing is sent.
    package static func hasSubject(_ input: RequestInput) -> Bool { !input.markdown.isEmpty || input.pagePNG != nil }

    /// The scripted hour's pause (debug control): text and a changed span only.
    package static func scriptedPause(text: String, changed: ByteSpan) -> RequestInput {
        RequestInput(markdown: text, changed: changed, instruction: "Read along quietly.")
    }

    /// The span of `text` that differs from `previous`, or nil when they are the same.
    package static func changedSpan(from previous: String, to text: String) -> ByteSpan? {
        TextSplice.between(previous, text).map { ByteSpan(start: Int($0.offset), end: Int($0.offset) + $0.insert.utf8.count) }
    }
}
