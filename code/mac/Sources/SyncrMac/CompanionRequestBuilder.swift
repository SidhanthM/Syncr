import Foundation
import SyncrCore
import SyncrCompanion

/// What a pass is for.
package enum CompanionPassKind: Equatable, Sendable {
    /// `sketch`: draw the selected passage (companion ink v1); a refused drawing is answered in words in the same pass.
    /// `challenge`: an ask whose question is fixed.
    case ask, reply(thread: String), pause, sketch, challenge
}

/// Builds the engine's requests from the note's text, the selection, the note's companion settings and its threads. It reads no
/// view: the page picture, the stored images and the changed span are added to the request once they have been made.
package enum CompanionRequestBuilder {
    /// `explicit` (a reader asked by name), else the note's active reader.
    package static func reader(_ readers: [Reader], active: String, explicit: Reader? = nil) -> Reader {
        explicit ?? readers.first(where: { $0.id == active }) ?? Reader.starters[0]
    }

    /// The selected UTF-16 range as a byte span of `text`. With nothing selected it is the caret's paragraph, and on a blank line
    /// (after Return, or `/ask` on a line of its own) the one above it, or below when there is none. Nil in a blank note.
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

    /// The whole lines of the paragraphs that changed from `previous` to `text`, without the last line break: what a pause may draw.
    /// Nil when nothing changed or the change left only blank lines.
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

    /// The words of `span`.
    package static func passage(_ span: ByteSpan, in text: String) -> String {
        let bytes = Array(text.utf8)
        return String(decoding: bytes[span.start..<min(bytes.count, span.end)], as: UTF8.self)
    }

    /// The UTF-16 offset where `span` ends.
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
            let messages = snapshot.companionItems.compactMap { m -> (UInt32, ConversationMessage)? in
                guard !m.tombstone, case .threadMessage(let id, let order, let who, let text, let sources) = m.body, id == v.id else { return nil }
                return (order, ConversationMessage(who: who == .you ? "you" : "companion", text: text, sources: sources.map { Source(title: $0.title, url: $0.url) }))
            }.sorted { $0.0 < $1.0 }.map(\.1)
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

    /// A pass over the note's text.
    package static func pass(_ kind: CompanionPassKind, text: String, selection: ByteSpan?, settings: SyncrCore.CompanionSettings, reader: Reader,
                             threads: [Conversation], askThread: String? = nil, namedReader: Bool = false) -> RequestInput {
        RequestInput(tell: settings.tell, reader: reader, markdown: text, changed: nil, selection: selection, threads: threads,
                     instruction: instruction(kind, askThread: askThread, namedReader: namedReader),
                     web: settings.web, pagePNG: nil, askThreadID: askThread)
    }

    /// A note with ink and no text: nothing to quote, so only the page picture is read.
    /// A reply in one of its margin notes is answered in that thread, which the request then carries.
    package static func handwriting(settings: SyncrCore.CompanionSettings, reader: Reader, threads: [Conversation] = [], replyThread: String? = nil) -> RequestInput {
        RequestInput(tell: settings.tell, reader: reader, markdown: "", changed: nil, selection: nil, threads: threads,
                     instruction: replyThread.map { instruction(.reply(thread: $0)) } ?? "Respond to the handwriting with one margin note.",
                     web: settings.web, pagePNG: nil, askThreadID: replyThread)
    }

    /// A Sketch over handwriting: the tagged crop and its cluster numbers. Typed text caught in the loop goes with its note; without
    /// any, the note's text stays out.
    package static func marks(_ crop: TaggedCrop, text: String, selection: ByteSpan?, instruction: String, settings: SyncrCore.CompanionSettings, reader: Reader) -> RequestInput {
        var input = RequestInput(tell: settings.tell, reader: reader, markdown: selection == nil ? "" : text, selection: selection,
                                 instruction: instruction, web: settings.web, pagePNG: crop.png)
        input.pageRegion = CanvasRegion(x: Double(crop.region.minX), y: Double(crop.region.minY), width: Double(crop.region.width), height: Double(crop.region.height))
        input.clusters = crop.clusters.map { Int($0.number) }
        return input
    }

    /// Whether there is anything to ask about: typed text, or the picture of the page. Handwriting whose picture could not be made
    /// has neither, and nothing is sent.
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
