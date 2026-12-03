import Foundation
import SyncrCore
import SyncrCompanion

/// What a pass is for.
package enum CompanionPassKind: Equatable, Sendable {
    case ask, reply(thread: String), pause
}

/// Builds the engine's requests from the note's text, the selection, the note's companion settings and its threads. It reads no
/// view: the page picture, the stored images and the changed span are added to the request once they have been made.
package enum CompanionRequestBuilder {
    /// `explicit` (a reader asked by name), else the note's active reader.
    package static func reader(_ readers: [Reader], active: String, explicit: Reader? = nil) -> Reader {
        explicit ?? readers.first(where: { $0.id == active }) ?? Reader.starters[0]
    }

    /// The selected UTF-16 range as a byte span of `text`; an empty selection means its paragraph.
    package static func selection(_ selected: NSRange, in text: String) -> ByteSpan? {
        let ns = text as NSString
        guard selected.location <= ns.length else { return nil }
        let range = selected.length > 0 ? selected : ns.paragraphRange(for: selected)
        guard let r = Range(range, in: text) else { return nil }
        return ByteSpan(start: text[..<r.lowerBound].utf8.count, end: text[..<r.upperBound].utf8.count)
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
        guard let a = snapshot.companionItems.first(where: { $0.id == anchorID }), case .anchor(.text(_, let start, let end, _)) = a.body, Int(end) <= text.utf8.count else { return "" }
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
    package static func instruction(_ kind: CompanionPassKind, askThread: String? = nil, draw: Bool = false, namedReader: Bool = false, pictures: Bool) -> String {
        var instruction: String
        switch kind {
        case .reply(let thread): instruction = "Reply to thread_id \(thread), using reply."
        case .pause: instruction = "Read along quietly. Only speak if it sharpens this thought; at most one margin note."
        case .ask:
            if let askThread { instruction = "Answer the owner's question in the selected passage on thread_id \(askThread), using reply." }
            else if draw { instruction = "Explain the selected passage with a step-by-step picture, then two or three sentences on how to read it." }
            else if namedReader { instruction = "Return one margin note on the selected passage as this reader." }
            else { instruction = "Respond to the selected passage with one margin note." }
        }
        if !pictures { instruction += " Answer in words only; do not draw a picture." }
        return instruction
    }

    /// A pass over the note's text.
    package static func pass(_ kind: CompanionPassKind, text: String, selection: ByteSpan?, settings: SyncrCore.CompanionSettings, reader: Reader,
                             threads: [Conversation], askThread: String? = nil, draw: Bool = false, namedReader: Bool = false, pictures: Bool) -> RequestInput {
        RequestInput(tell: settings.tell, reader: reader, markdown: text, changed: nil, selection: selection, threads: threads,
                     instruction: instruction(kind, askThread: askThread, draw: draw, namedReader: namedReader, pictures: pictures),
                     web: settings.web, pagePNG: nil, askThreadID: askThread, pictures: pictures)
    }

    /// A note with ink and no text: nothing to quote, so only the page picture is read.
    package static func handwriting(settings: SyncrCore.CompanionSettings, reader: Reader) -> RequestInput {
        RequestInput(tell: settings.tell, reader: reader, markdown: "", changed: nil, selection: nil, threads: [],
                     instruction: "Respond to the handwriting with one margin note.", web: settings.web, pagePNG: nil)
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
