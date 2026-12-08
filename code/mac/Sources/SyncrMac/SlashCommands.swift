import Foundation
import SyncrCore

/// The slash menu's commands and what running one does (editor-v2 §3). Pure: text and selection in, text and selection out.
package struct EditorCommand: Equatable {
    package enum Line: Equatable { case text, heading(Int), bullet, number, todo, quote }
    package enum Effect: Equatable {
        case line(Line), code, rule(String), inline(open: String, close: String), link, note, date, time, ask, sketch, user(String)
    }
    package var name: String
    package var aliases: [String] = []
    package var title: String
    package var group: String
    var icon: String
    var effect: Effect
}

package enum EditorAction: Equatable { case ask, sketch, completeNote }

package struct SlashToken: Equatable {
    /// The `/` and what follows it, up to the caret.
    var range: NSRange
    package var query: String
    package init(range: NSRange, query: String) { self.range = range; self.query = query }
}
package struct SlashOutcome: Equatable { package var edit: EditorEdit; package var action: EditorAction? }

package enum SlashCatalog {
    /// What each command does here and the symbol its row draws: the Mac's half of the table. The names, titles, groups and aliases come from the core.
    package static let actions: [String: (icon: String, effect: EditorCommand.Effect)] = [
        "text": ("text.alignleft", .line(.text)), "h1": ("textformat.size.larger", .line(.heading(1))),
        "h2": ("textformat.size", .line(.heading(2))), "h3": ("textformat.size.smaller", .line(.heading(3))),
        "bullet": ("list.bullet", .line(.bullet)), "number": ("list.number", .line(.number)),
        "todo": ("checkmark.square", .line(.todo)), "quote": ("text.quote", .line(.quote)),
        "code": ("curlybraces", .code), "divider": ("minus", .rule("---")),
        "dashedline": ("line.3.horizontal", .rule("- - -")), "dots": ("ellipsis", .rule("...")),
        "bold": ("bold", .inline(open: "**", close: "**")), "italic": ("italic", .inline(open: "*", close: "*")),
        "strike": ("strikethrough", .inline(open: "~~", close: "~~")), "highlight": ("highlighter", .inline(open: "==", close: "==")),
        "inlinecode": ("chevron.left.forwardslash.chevron.right", .inline(open: "`", close: "`")),
        "link": ("link", .link), "note": ("doc.text", .note), "date": ("calendar", .date), "time": ("clock", .time),
        "ask": ("sparkles", .ask), "sketch": ("scribble", .sketch)
    ]
    /// The core's table of editor-v2 §3.5 in menu order, read once. A command with no action here is a bug a check catches.
    package static let builtIn: [EditorCommand] = slashCommands().sorted { $0.order < $1.order }.map { row in
        guard let action = actions[row.name] else { fatalError("/\(row.name) has no action on the Mac") }
        return EditorCommand(name: row.name, aliases: row.aliases, title: row.title, group: row.group, icon: action.icon, effect: action.effect)
    }
    /// Built-ins, then the library's own in a last group. A user entry named like a built-in is ignored.
    package static func all(user: [SlashCommand] = []) -> [EditorCommand] {
        let taken = Set(builtIn.flatMap { [$0.name] + $0.aliases })
        let mine = user.filter { !taken.contains($0.name.lowercased()) && !$0.name.isEmpty }
            .map { EditorCommand(name: $0.name, title: $0.name, group: "Yours", icon: "text.cursor", effect: .user($0.insertion)) }
        return builtIn + mine
    }
    /// What `slash.json` holds, without the old copy of the built-ins.
    package static func userCommands(fromFile list: [SlashCommand]) -> [SlashCommand] { list == SlashCommand.legacyDefaults ? [] : list }
}

package enum SlashEngine {
    private static func allowed(_ u: unichar) -> Bool {
        (u >= 48 && u <= 57) || (u >= 65 && u <= 90) || (u >= 97 && u <= 122) || u == 45
    }
    /// The token the caret ends, if the menu may be open for it (§3.1).
    package static func token(_ text: String, selection: NSRange, parsed: (() -> [MarkdownLine])? = nil) -> SlashToken? {
        guard selection.length == 0 else { return nil }
        let ns = text as NSString
        let caret = min(selection.location, ns.length)
        var i = caret
        while i > 0, allowed(ns.character(at: i - 1)) { i -= 1 }
        guard i > 0, ns.character(at: i - 1) == 47 else { return nil }
        let slash = i - 1
        if slash > 0 {
            let before = ns.substring(with: NSRange(location: slash - 1, length: 1))
            guard before.rangeOfCharacter(from: .whitespacesAndNewlines) != nil else { return nil }
        }
        let (start, _) = MarkdownEditing.lineBounds(text, slash)
        let lines = parsed?() ?? Markdown.lines(text)
        guard let line = lines.first(where: { $0.range.location == start }) else { return nil }
        switch line.kind { case .code, .fence: return nil; default: break }
        for span in line.spans {
            let inside = slash >= span.range.location && slash < NSMaxRange(span.range)
            switch span.kind {
            case .code: if inside { return nil }
            case .link:
                // §3.1 shuts the menu in a link's target and a bare address; the words of `[words](target)` are text.
                if inside, !(span.syntax.count >= 2 && slash < span.syntax[span.syntax.count - 1].location) { return nil }
            default: break
            }
        }
        return SlashToken(range: NSRange(location: slash, length: caret - slash), query: ns.substring(with: NSRange(location: slash + 1, length: caret - slash - 1)))
    }

    /// §3.3: name or alias starts with the token, then a title word does, then the letters of the token appear in
    /// the name in order; each rank keeps the catalog's order.
    package static func match(_ query: String, in commands: [EditorCommand]) -> [EditorCommand] {
        let q = query.lowercased()
        guard !q.isEmpty else { return commands }
        func rank(_ cmd: EditorCommand) -> Int? {
            if ([cmd.name] + cmd.aliases).contains(where: { $0.lowercased().hasPrefix(q) }) { return 1 }
            if cmd.title.lowercased().split(separator: " ").contains(where: { $0.hasPrefix(q) }) { return 2 }
            var rest = q[...]
            for ch in cmd.name.lowercased() where ch == rest.first { rest = rest.dropFirst() }
            return rest.isEmpty ? 3 : nil
        }
        return commands.enumerated().compactMap { i, cmd in rank(cmd).map { ($0, i, cmd) } }.sorted { ($0.0, $0.1) < ($1.0, $1.1) }.map(\.2)
    }

    package static func stamp(_ format: String, _ now: Date) -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = format
        return f.string(from: now)
    }

    /// Runs `command` in place of `token` (an empty range at the caret when there is none). One edit.
    package static func run(_ command: EditorCommand, text: String, token: SlashToken, now: Date = Date()) -> SlashOutcome {
        let ns = text as NSString
        let (start, end) = MarkdownEditing.lineBounds(text, token.range.location)
        func inline(_ insert: String, caret: NSRange? = nil, action: EditorAction? = nil) -> SlashOutcome {
            let edit = MarkdownEditing.replace(text, token.range, insert, selection: caret.map { NSRange(location: token.range.location + $0.location, length: $0.length) })
            return SlashOutcome(edit: edit, action: action)
        }
        switch command.effect {
        case .inline(let open, let close):
            return inline(open + close, caret: NSRange(location: open.utf16.count, length: 0))
        case .link: return inline("[text](url)", caret: NSRange(location: 1, length: 4))
        case .note: return inline("[[]]", caret: NSRange(location: 2, length: 0), action: .completeNote)
        case .date: return inline(stamp("yyyy-MM-dd", now))
        case .time: return inline(stamp("HH:mm", now))
        case .user(let value):
            return inline(value.replacingOccurrences(of: "{date}", with: stamp("yyyy-MM-dd", now)).replacingOccurrences(of: "{time}", with: stamp("HH:mm", now)))
        default: break
        }
        // The rest work on the line: the token comes out, and the line's words stay.
        let before = ns.substring(with: NSRange(location: start, length: token.range.location - start))
        let after = ns.substring(with: NSRange(location: NSMaxRange(token.range), length: max(0, end - NSMaxRange(token.range))))
        var kept = before + after
        if after.isEmpty { kept = before.replacingOccurrences(of: "[ \\t]+$", with: "", options: .regularExpression) }
        else if before.hasSuffix(" ") && after.hasPrefix(" ") { kept = String(before.dropLast()) + after }
        func put(_ line: String, caret: Int, tail: String = "") -> SlashOutcome {
            let range = NSRange(location: start, length: end - start)
            return SlashOutcome(edit: MarkdownEditing.replace(text, range, line + tail, selection: NSRange(location: start + caret, length: 0)), action: nil)
        }
        switch command.effect {
        case .ask, .sketch:
            let out = put(kept, caret: (kept as NSString).length)
            return SlashOutcome(edit: out.edit, action: command.effect == .ask ? .ask : .sketch)
        case .code, .rule:
            let block: String, caretIn: Int
            if case .rule(let mark) = command.effect { block = mark + "\n"; caretIn = block.utf16.count } else { block = "```\n\n```"; caretIn = 4 }
            if kept.trimmingCharacters(in: .whitespaces).isEmpty { return put(block, caret: caretIn) }
            let lead = (kept as NSString).length
            return put(kept, caret: lead + 1 + caretIn, tail: "\n" + block)
        case .line(let kind):
            let indent = String(kept.prefix(while: { $0 == " " || $0 == "\t" }))
            var words = String(kept.dropFirst(indent.count))
            if let m = Markdown.matches("^(#{1,6}\\s+|[-*] \\[[ xX]\\] |[-*] |[0-9]+\\. |> )", words).first { words = (words as NSString).substring(from: m.range.length) }
            let lead: String
            switch kind {
            case .text: lead = indent
            case .heading(let n): lead = String(repeating: "#", count: n) + " "
            case .bullet: lead = indent + "- "
            case .number: lead = indent + "1. "
            case .todo: lead = indent + "- [ ] "
            case .quote: lead = indent + "> "
            }
            let line = lead + words
            var out = put(line, caret: (line as NSString).length)
            if kind == .number {
                let numbered = MarkdownEditing.renumberAround(out.edit)
                let (_, e) = MarkdownEditing.lineBounds(numbered.text, start)
                out.edit = EditorEdit(text: numbered.text, selection: NSRange(location: e, length: 0))
            }
            return out
        default: return put(kept, caret: (kept as NSString).length)
        }
    }
}
