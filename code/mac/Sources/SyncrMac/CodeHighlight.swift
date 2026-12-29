import AppKit
import SyncrCore

/// Fenced code colours from the core's tree-sitter, display only; cached by (language, code). Blocks under `inlineLimit`
/// highlight on the main thread; larger ones off it when `onReady` is passed, plain until then, used only if text still
/// matches.
@MainActor package enum CodeHighlight {
    package static let inlineLimit = 4096
    /// Above this, a block is left plain rather than parsed.
    static let hardLimit = 200_000
    private struct Key: Hashable { var language: String; var code: String }
    private static var cache: [Key: [CodeSpan]] = [:]
    private static var order: [Key] = []
    /// The blocks being highlighted, each with how to restyle every editor whose latest pass asked for it.
    private static var waiting: [Key: [ObjectIdentifier?: @MainActor () -> Void]] = [:]
    private static let capacity = 64

    /// The spans for `code`, or nil when a large block is still being highlighted (or is too big to be).
    static func spans(language: String, code: String, editor: ObjectIdentifier? = nil, onReady: (@MainActor () -> Void)? = nil) -> [CodeSpan]? {
        let key = Key(language: language, code: code)
        if let hit = cache[key] { return hit }
        let size = code.utf8.count
        if size > hardLimit { return nil }
        guard size >= inlineLimit, let onReady else {
            let spans = highlightCode(language: language, code: code)
            store(spans, for: key)
            return spans
        }
        let started = waiting[key] != nil
        waiting[key, default: [:]][editor] = onReady
        if !started {
            Task.detached(priority: .userInitiated) {
                let spans = highlightCode(language: language, code: code)
                await MainActor.run {
                    store(spans, for: key)
                    // None left when every text has moved on since: the result stays cached and nothing restyles.
                    for ready in (waiting.removeValue(forKey: key) ?? [:]).values { ready() }
                }
            }
        }
        return nil
    }

    /// Forgets which large blocks this editor's last styling pass asked for.
    static func beginPass(_ editor: ObjectIdentifier?) { for key in waiting.keys { waiting[key]?[editor] = nil } }

    private static func store(_ spans: [CodeSpan], for key: Key) {
        if cache[key] == nil { order.append(key) }
        cache[key] = spans
        while order.count > capacity { cache[order.removeFirst()] = nil }
    }

    private static var colours: [CodeToken: NSColor] = [:]
    /// Follows the system appearance like `Theme`'s colours, so a light/dark switch needs no restyle. One object per token: a
    /// restyle compares the colours it holds with the ones it wants, and two dynamic colours are never equal.
    package static func colour(_ token: CodeToken) -> NSColor {
        if let made = colours[token] { return made }
        let made = NSColor(name: nil) { @Sendable appearance in
            NSColor(argb: CodeColours.colour(token, appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua))
        }
        colours[token] = made
        return made
    }

    /// Variables, operators and punctuation draw in the plain code colour.
    static func isPlain(_ token: CodeToken) -> Bool { token == .variable || token == .operator || token == .punctuation }

    /// Colours the code lines of every fenced block in `text`, over the base ink `attributed` already set.
    static func colourBlocks(_ lines: [MarkdownLine], text: NSString, into out: NSMutableAttributedString, editor: ObjectIdentifier? = nil, onReady: (@MainActor () -> Void)? = nil) {
        var i = 0
        while i < lines.count {
            guard case .code(let language) = lines[i].kind else { i += 1; continue }
            var j = i
            while j + 1 < lines.count, case .code = lines[j + 1].kind { j += 1 }
            let start = lines[i].range.location, end = NSMaxRange(lines[j].range)
            i = j + 1
            guard end > start, end <= text.length, !language.isEmpty else { continue }
            let code = text.substring(with: NSRange(location: start, length: end - start))
            guard let spans = spans(language: language, code: code, editor: editor, onReady: onReady) else { continue }
            for span in spans {
                let range = NSRange(location: start + Int(span.start), length: Int(span.end - span.start))
                guard NSMaxRange(range) <= out.length else { continue }
                out.addAttribute(.foregroundColor, value: colour(span.token), range: range)
                if CodeColours.isItalic(span.token) { out.addAttribute(.obliqueness, value: 0.16, range: range) }
            }
        }
    }
}
