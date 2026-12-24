import AppKit
import Foundation
import SyncrCore
import SyncrMacKit
import SyncrCheckKit

/// editor-v2 §3.6 (S1...S20) and §4 (T1...T18), one check per number, over (text, selection) in the contract's
/// notation: `|` the caret, `«…»` a selection. `swift run SyncrMacChecks --editor` runs only these.
private struct Marked {
    var text: String
    var selection: NSRange
    init(_ source: String) {
        var out = "", from: Int?, to: Int?, caret: Int?
        for ch in source {
            switch ch {
            case "|": caret = out.utf16.count
            case "«": from = out.utf16.count
            case "»": to = out.utf16.count
            default: out.append(ch)
            }
        }
        text = out
        if let from, let to { selection = NSRange(location: from, length: to - from) }
        else { selection = NSRange(location: caret ?? out.utf16.count, length: 0) }
    }
    init(_ edit: EditorEdit) { text = edit.text; selection = edit.selection }
    var edit: EditorEdit { EditorEdit(text: text, selection: selection) }
    var shown: String {
        let ns = text as NSString
        if selection.length == 0 { return ns.replacingCharacters(in: selection, with: "|") }
        return ns.substring(to: selection.location) + "«" + ns.substring(with: selection) + "»" + ns.substring(from: NSMaxRange(selection))
    }
}

private func expect(_ got: String, _ want: String, _ name: String) throws {
    try check(got == want, "\(name): got \(got.debugDescription), wanted \(want.debugDescription)")
}

private let noon = Date(timeIntervalSince1970: 1_763_298_300)   // 2025-11-16 in UTC-ish; formatted in the local zone below
private func local(_ format: String) -> String { SlashEngine.stamp(format, noon) }

/// The shared typing examples (`code/shared/typing/examples-v1.json`): every row of editor-v2 §3.6 and §4, and each place the two
/// editors differed. The phone runs the same file in `EditorRulesTest`.
private struct StepStop: Error {}

@MainActor private func typingExampleChecks() throws {
    let doc = try sharedJSON("typing/examples-v1.json")
    let examples = doc["examples"] as! [[String: Any]]
    try check(examples.count >= 100, "typing examples present (\(examples.count))")
    let all = SlashCatalog.all()
    var ran = 0
    var failures: [String] = []
    func soft(_ ok: Bool, _ message: @autoclosure () -> String) { if !ok { failures.append(message()) } }
    func fill(_ text: String) -> String { text.replacingOccurrences(of: "{date}", with: local("yyyy-MM-dd")).replacingOccurrences(of: "{time}", with: local("HH:mm")) }
    func plainDelete(_ m: Marked) -> Marked {
        if m.selection.length > 0 { return Marked(MarkdownEditing.replace(m.text, m.selection, "")) }
        guard m.selection.location > 0 else { return m }
        let range = (m.text as NSString).rangeOfComposedCharacterSequence(at: m.selection.location - 1)
        return Marked(MarkdownEditing.replace(m.text, range, ""))
    }
    for ex in examples {
        let id = ex["id"] as! String
        if (ex["side"] as? String) == "phone" { continue }
        if ex["surface"] as? Bool == true { try surfaceExample(ex); ran += 1; continue }
        var m = Marked(ex["before"] as! String)
        var history: [Marked] = []
        steps: for (n, st) in (ex["steps"] as! [[String: Any]]).enumerated() {
            let op = st["op"] as! String, name = "\(id) step \(n + 1) (\(op))"
            let arg = st["arg"] as? String
            do {
            var action: String?
            func token() throws -> SlashToken {
                guard let t = SlashEngine.token(m.text, selection: m.selection) else { failures.append("\(name): no menu token in \(m.shown.debugDescription)"); throw StepStop() }
                return t
            }
            switch op {
            case "slash", "menu-enter":
                let t = try token()
                guard let cmd = op == "slash" ? all.first(where: { $0.name == arg }) : SlashEngine.match(t.query, in: all).first else { failures.append("\(name): no command"); throw StepStop() }
                let out = SlashEngine.run(cmd, text: m.text, token: t, now: noon)
                history.append(m); m = Marked(out.edit)
                action = out.action.map { $0 == .ask ? "ask" : "note" }
                soft(action == st["action"] as? String, "\(name): action \(String(describing: action)), wanted \(String(describing: st["action"]))")
            case "token":
                let t = SlashEngine.token(m.text, selection: m.selection)
                soft(t?.query == st["query"] as? String, "\(name): token \(String(describing: t?.query)), wanted \(String(describing: st["query"])) in \(m.shown.debugDescription)")
            case "menu":
                let names = SlashEngine.token(m.text, selection: m.selection).map { SlashEngine.match($0.query, in: all).map(\.name) } ?? []
                if let rows = st["rows"] as? [String] { soft(Array(names.prefix(rows.count)) == rows, "\(name): rows \(names.prefix(rows.count)), wanted \(rows)") }
                if let count = st["count"] as? Int { soft(names.count == count, "\(name): \(names.count) rows, wanted \(count)") }
                if let has = st["has"] as? [String] { soft(has.allSatisfy(names.contains), "\(name): rows \(names) lack \(has)") }
            case "enter": history.append(m); m = Marked(MarkdownEditing.enter(m.text, selection: m.selection))
            case "tab", "shift-tab": history.append(m); m = Marked(MarkdownEditing.indent(m.text, selection: m.selection, outdent: op == "shift-tab"))
            case "backspace":
                history.append(m)
                if let edit = MarkdownEditing.backspace(m.text, selection: m.selection) { m = Marked(edit) } else { m = plainDelete(m) }
            case "type":
                history.append(m)
                if let edit = MarkdownEditing.type(m.text, selection: m.selection, character: arg!) { m = Marked(edit) } else { m = Marked(MarkdownEditing.replace(m.text, m.selection, arg!)) }
            case "paste":
                history.append(m)
                if let edit = MarkdownEditing.pasteLink(m.text, selection: m.selection, pasted: arg!) { m = Marked(edit) } else { m = Marked(MarkdownEditing.replace(m.text, m.selection, arg!)) }
            case "toggle":
                history.append(m)
                let marks: [String: (String, String)] = ["bold": ("**", "**"), "italic": ("*", "*"), "strike": ("~~", "~~"), "highlight": ("==", "=="), "code": ("`", "`")]
                if arg == "link" { m = Marked(MarkdownEditing.link(m.text, selection: m.selection)) }
                else { let (o, c) = marks[arg!]!; m = Marked(MarkdownEditing.toggle(m.text, selection: m.selection, open: o, close: c)) }
            case "task": history.append(m); m = Marked(MarkdownEditing.task(m.text, selection: m.selection))
            case "flip":
                let lines = m.text.components(separatedBy: "\n"), index = (st["arg"] as! NSNumber).intValue
                let start = lines.prefix(index).reduce(0) { $0 + ($1 as NSString).length + 1 }
                if let flipped = MarkdownEditing.flipBox(m.text, lineStart: start) { m.text = flipped }
            case "renumber": history.append(m); m = Marked(MarkdownEditing.renumberAround(m.edit))
            case "undo":
                guard let before = history.popLast() else { failures.append("\(name): nothing to undo"); throw StepStop() }
                m = Marked(EditorEdit(text: before.text, selection: DocumentEditor.carry(m.text, before.text, m.selection)))
            case "every-command-clears-its-token":
                for cmd in all {
                    let out = SlashEngine.run(cmd, text: "x /\(cmd.name)", token: SlashToken(range: NSRange(location: 2, length: cmd.name.utf16.count + 1), query: cmd.name), now: noon)
                    soft(!out.edit.text.contains("/\(cmd.name)") && !out.edit.text.contains("{"), "\(id): command \(cmd.name) removes its token")
                }
            default: failures.append("\(name): unknown op"); throw StepStop()
            }
            if let want = (st["after"] as? String).map(fill) {
                let got = want.contains(where: { "|«»".contains($0) }) ? m.shown : m.text
                soft(got == want, "\(name): got \(got.debugDescription), wanted \(want.debugDescription)")
            }
            } catch { break steps }
        }
        ran += 1
    }
    soft(ran >= 100, "typing examples ran (\(ran))")
    try check(failures.isEmpty, "typing examples: \(failures.count) failed:\n  " + failures.joined(separator: "\n  "))
}

/// A shared example that needs the real editor: the menu's open state (S16).
@MainActor private func surfaceExample(_ ex: [String: Any]) throws {
    let id = ex["id"] as! String
    let editor = DocumentEditor()
    let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1000, height: 800), styleMask: [.titled], backing: .buffered, defer: true)
    let host = NSView(frame: CGRect(x: 0, y: 0, width: 1000, height: 800)); window.contentView = host
    editor.frame = host.bounds; host.addSubview(editor)
    editor.show(document: MemoryTextDocument(""), title: "T", width: 1600)
    let view = editor.textView
    window.makeFirstResponder(view)
    let start = Marked(ex["before"] as! String); editor.debugSetText(start.text); view.setSelectedRange(start.selection)
    for (n, st) in (ex["steps"] as! [[String: Any]]).enumerated() {
        let op = st["op"] as! String, name = "\(id) step \(n + 1) (\(op))"
        switch op {
        case "insert": view.insertText(st["arg"] as! String, replacementRange: view.selectedRange())
        case "escape": _ = editor.textView(view, doCommandBy: #selector(NSResponder.cancelOperation(_:)))
        case "menu-open": try check(!editor.debugMenu().isEmpty == (st["open"] as! Bool), "\(name): the menu is \(editor.debugMenu().isEmpty ? "closed" : "open"), wanted \(st["open"] as! Bool ? "open" : "closed")")
        default: throw CheckFailure(description: "\(name): unknown op")
        }
        if let want = st["after"] as? String {
            let got = Marked(EditorEdit(text: view.string, selection: view.selectedRange())).shown
            try check(got == want, "\(name): got \(got.debugDescription), wanted \(want.debugDescription)")
        }
    }
}

/// The drift guard between the two Markdown parsers (`code/shared/typing/markdown-v1.json`; the phone's `MarkdownVectorsTest` runs the
/// same file against `TextMarkdown.kt`): line kinds, line and prefix ends and inline spans with their hidden delimiters, in UTF-16 units.
@MainActor private func markdownVectorChecks() throws {
    func kind(_ k: MarkdownLine.Kind) -> String {
        switch k {
        case .plain: "plain"; case .heading(let n): "heading:\(n)"; case .bullet: "bullet"; case .numbered(let n): "numbered:\(n)"
        case .task(let checked): "task:\(checked)"; case .quote: "quote"; case .fence(let l): "fence:\(l)"; case .code(let l): "code:\(l)"; case .rule(let m): "rule:\(m)"
        }
    }
    func kind(_ k: MarkdownSpan.Kind) -> String {
        switch k { case .bold: "bold"; case .italic: "italic"; case .strike: "strike"; case .highlight: "highlight"; case .code: "code"; case .link: "link"; case .wiki: "wiki"; case .tag: "tag" }
    }
    let rows = try sharedJSON("typing/markdown-v1.json")["rows"] as! [[String: Any]]
    try check(rows.count >= 290, "the markdown rows are present (\(rows.count))")
    var wrong: [String] = []
    for row in rows {
        let got: [[Any]] = Markdown.lines(row["text"] as! String).map { line in
            [kind(line.kind), line.range.location, NSMaxRange(line.range), NSMaxRange(line.prefix),
             line.spans.map { span -> [Any] in [kind(span.kind), span.range.location, NSMaxRange(span.range), span.syntax.map { [$0.location, NSMaxRange($0)] }] }]
        }
        if !(got as NSArray).isEqual(row["mac"] as! NSArray) { wrong.append("\(row["name"]!): \(got)") }
    }
    try check(wrong.isEmpty, "the Mac reads every markdown row as written: \(wrong.prefix(5))")
}

@MainActor private func slashCatalogChecks() throws {
    let everything = SlashCatalog.all()
    try check(Set(everything.map(\.group)) == ["Basic", "Format", "Insert", "Syncr"] && everything.count == 23, "S1: the groups and 23 commands of §3.5")
    // User commands: a last group, built-in names win.
    do {
        let mine = SlashCatalog.all(user: [SlashCommand(name: "sig", insertion: "-- {date}"), SlashCommand(name: "h1", insertion: "no")])
        try check(mine.count == everything.count + 1 && mine.last?.group == "Yours" && mine.filter { $0.name == "h1" }.count == 1, "user commands: last group, built-in names win")
        let token = SlashToken(range: NSRange(location: 0, length: 4), query: "sig")
        try expect(SlashEngine.run(mine.last!, text: "/sig", token: token, now: noon).edit.text, "-- \(local("yyyy-MM-dd"))", "user command insertion")
    }
    // The pieces the editor lives on: where a selection goes when text is replaced from outside (undo, sync).
    try check(DocumentEditor.carry("- [ ] Buy milk", "Buy milk /to", NSRange(location: 14, length: 0)) == NSRange(location: 12, length: 0), "S20: after undo the caret is at the end of the restored token")
    try check(DocumentEditor.carry("a b c", "a X b c", NSRange(location: 5, length: 0)) == NSRange(location: 7, length: 0) && DocumentEditor.carry("a b c", "a X b c", NSRange(location: 1, length: 0)).location == 1, "carry: before and after a change")
}

/// Deepen link v2 Y.2 and Y.3: the Mac reads the core's slash table, typing throttle and ink numbers.
private func sharedNumberChecks() throws {
    let names = slashCommands().map(\.name)
    try check(Set(names) == Set(SlashCatalog.actions.keys) && names == SlashCatalog.builtIn.map(\.name) && names.count == 23, "slash table: every command in the core's table has an action here, and no action is left over")
    let todo = SlashCatalog.builtIn.first { $0.name == "todo" }
    try check(todo?.aliases == ["task", "checkbox", "check"] && todo?.title == "To-do" && todo?.group == "Basic", "slash table: names, aliases, titles and groups are the core's")
    try check(TypingThrottle.minGap == 0.15 && TypingThrottle.maxWait == 0.25, "typing throttle: 150 ms and 250 ms from the core")
    let n = inkNumbers()
    try check(n.speedDampingSeconds == 0.018 && n.pressureCurve == [0.25, 0.5, 0.6, 1] && InkGeometry.eraserRadius == 12, "ink numbers: 18 ms damping, the pressure curve, eraser 12")
    let widths = [BrushSize.small, .medium, .large].map { InkGeometry.brushWidth(Brush(family: .pen, size: $0, colour: .ink)) }
    try check(widths == [2, 4, 8] && InkGeometry.brushWidth(Brush(family: .highlighter, size: .large, colour: .ink)) == 40, "ink numbers: brush widths 2, 4, 8 and the highlighter five times")
}

/// The same rules through a real `DocumentEditor` (headless): keys, panel and undo steps.
@MainActor private func editorSurfaceChecks() throws {
    let memory = MemoryTextDocument("")
    let editor = DocumentEditor()
    let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1000, height: 800), styleMask: [.titled], backing: .buffered, defer: true)
    let host = NSView(frame: CGRect(x: 0, y: 0, width: 1000, height: 800)); window.contentView = host
    editor.frame = host.bounds; host.addSubview(editor)
    editor.show(document: memory, title: "T", width: 1600)
    let view = editor.textView
    window.makeFirstResponder(view)
    func set(_ s: String) { let m = Marked(s); editor.debugSetText(m.text); view.setSelectedRange(m.selection) }
    func shown() -> String { Marked(EditorEdit(text: view.string, selection: view.selectedRange())).shown }
    func key(_ s: Selector) { _ = editor.textView(view, doCommandBy: s) }
    set("Buy milk |")
    view.insertText("/", replacementRange: view.selectedRange())
    try check(!editor.debugMenu().isEmpty, "S1 (editor): typing / opens the menu; text=\(view.string.debugDescription) sel=\(view.selectedRange())")
    view.insertText("to", replacementRange: view.selectedRange())
    try check(editor.debugMenu().first == "To-do", "S19 (editor): To-do first")
    key(#selector(NSResponder.cancelOperation(_:)))
    try check(editor.debugMenu().isEmpty && shown() == "Buy milk /to|", "Escape closes and leaves the token")
    view.insertText("d", replacementRange: view.selectedRange())
    try check(editor.debugMenu().isEmpty, "S16 (editor): after Escape it does not reopen for that token")
    view.insertText("o", replacementRange: view.selectedRange())
    try expect(shown(), "Buy milk /todo|", "S16 text")
    set("x |")
    view.insertText("/", replacementRange: view.selectedRange()); view.insertText("t", replacementRange: view.selectedRange()); view.insertText("o", replacementRange: view.selectedRange())
    key(#selector(NSResponder.insertNewline(_:)))
    try expect(shown(), "- [ ] x|", "S2 (editor): Enter runs the first row")
    try check(editor.debugMenu().isEmpty, "the menu closes after running")
    set("/zz|")
    view.insertText("z", replacementRange: view.selectedRange())
    try check(editor.debugMenu().isEmpty && view.string == "/zzz", "S15 (editor)")
    set("- one|"); key(#selector(NSResponder.insertNewline(_:)))
    try expect(shown(), "- one\n- |", "T1 (editor)")
    key(#selector(NSResponder.insertNewline(_:)))
    try expect(shown(), "- one\n|", "T5 (editor)")
    set("1. a\n1. b\n5. c|"); view.insertText("x", replacementRange: view.selectedRange())
    try expect(shown(), "1. a\n2. b\n3. cx|", "T9 (editor)")
    set("«word»"); view.insertText("(", replacementRange: view.selectedRange())
    try expect(shown(), "(«word»)", "T13 (editor)")
    set("(|)"); key(#selector(NSResponder.deleteBackward(_:)))
    try expect(shown(), "|", "T14 (editor)")
    set("```|"); key(#selector(NSResponder.insertNewline(_:)))
    try expect(shown(), "```\n|\n```", "T16 (editor)")
    // A task box click: flips, and the caret stays.
    set("- [ ] a\nmore|")
    view.onTask?(0)
    try expect(shown(), "- [x] a\nmore|", "T18 (editor): the caret does not move")
    // Menu rows are chosen with the arrow keys, which wrap.
    set("|"); view.insertText("/", replacementRange: view.selectedRange())
    let first = editor.debugMenu()
    key(#selector(NSResponder.moveUp(_:)))
    key(#selector(NSResponder.moveDown(_:)))
    try check(first.count == 23 && first.first == "Text", "menu lists every command with an empty token (\(first.count))")
    key(#selector(NSResponder.cancelOperation(_:)))
}

/// Part R: one table of durations, and Reduce motion: no dissolve, no wait.
@MainActor private func motionChecks() throws {
    try check(abs(Motion.leave - Motion.reveal * 2 / 3) < 1e-9 && Motion.menu == 0.15 && Motion.reveal == Dither.revealSeconds, "Motion: leaving takes two thirds of arriving; the menu fade is 150 ms")
    for (name, seconds) in [("quick", Motion.quick), ("standard", Motion.standard), ("slow", Motion.slow), ("dissolve", Motion.dissolve),
                            ("title", Motion.title), ("menu", Motion.menu), ("hover", Motion.hover), ("textFade", Motion.textFade)] {
        try check(seconds >= 0.15 && seconds <= 0.28, "Motion.\(name) is within 150 to 280 ms")
    }
    let saved = AppPreferences.shared.values.reduceMotion
    try AppPreferences.shared.update { $0.reduceMotion = true }
    defer { try? AppPreferences.shared.update { $0.reduceMotion = saved } }
    let view = NSView(frame: CGRect(x: 0, y: 0, width: 200, height: 100)); view.wantsLayer = true
    var done = false
    Dither.dissolveOut(view) { done = true }
    try check(done && view.layer?.mask == nil, "Reduce motion: a card leaves at once, with no mask and no animation")
    Dither.reveal(view)
    try check(view.layer?.mask == nil && view.layer?.animationKeys() == nil, "Reduce motion: a card arrives at once")
    let panel = CommandPanel(frame: CGRect(x: 0, y: 0, width: 300, height: 100))
    panel.fade(in: true)
    try check(!panel.isHidden && panel.layer?.animationKeys() == nil, "Reduce motion: the menu appears without a fade")
}

/// Stands for the note view, which says whether the pen is writing on it.
private final class PenPage: NSView, PenHost { var penBusy = false }

/// §8: nothing dissolves on the page while the pen is down or was active in the last 150 ms.
@MainActor private func penRuleChecks() throws {
    try check(Dither.pen(strokeOpen: true, idleNs: nil) && Dither.pen(strokeOpen: false, idleNs: 100_000_000)
              && !Dither.pen(strokeOpen: false, idleNs: 200_000_000) && !Dither.pen(strokeOpen: false, idleNs: nil), "pen rule: open stroke, or active within 150 ms")
    let view = NSView(frame: CGRect(x: 0, y: 0, width: 200, height: 100)); view.wantsLayer = true
    let page = PenPage(frame: view.frame); page.addSubview(view)
    Dither.reveal(view)
    // The system's Reduce Motion setting (on in hosted CI machines) rightly lands the card finished.
    try check(view.layer?.mask != nil || AppPreferences.shared.reducedMotion, "pen rule: with the pen up a card dissolves in (mask on)")
    view.layer?.mask = nil; view.layer?.removeAllAnimations()
    page.penBusy = true
    Dither.reveal(view)
    try check(view.layer?.mask == nil && view.layer?.animationKeys() == nil, "pen rule: with the pen down a card lands finished")
    var done = false
    Dither.dissolveOut(view) { done = true }
    try check(done && view.layer?.mask == nil, "pen rule: with the pen down a card leaves at once")
    Dither.fade(view)
    try check(view.layer?.animationKeys() == nil, "pen rule: no text fade under the pen either")
    // The real wiring: a frame from the phone makes the pen busy, and it quiets again.
    if let device = MTLCreateSystemDefaultDevice() {
        let engine = LiveInk(device: device)
        try check(!Dither.busy(engine), "pen rule: idle engine is not busy")
        engine.receive(Data([0]), at: monotonicNs())
        try check(Dither.busy(engine), "pen rule: a live frame just arrived is busy")
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.25))
        try check(!Dither.busy(engine), "pen rule: quiet again after 150 ms")
    }
}

/// T15 through the real Paste path (a private pasteboard, the general one is never touched).
@MainActor private func pasteChecks() throws {
    let memory = MemoryTextDocument("")
    let editor = DocumentEditor()
    let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1000, height: 800), styleMask: [.titled], backing: .buffered, defer: true)
    let host = NSView(frame: CGRect(x: 0, y: 0, width: 1000, height: 800)); window.contentView = host
    editor.frame = host.bounds; host.addSubview(editor)
    editor.show(document: memory, title: "T", width: 1600)
    let view = editor.textView
    window.makeFirstResponder(view)
    let board = NSPasteboard(name: NSPasteboard.Name("dev.syncr.mac.checks.paste"))
    defer { board.clearContents() }
    view.pasteboard = board
    func set(_ s: String) { let m = Marked(s); editor.debugSetText(m.text); view.setSelectedRange(m.selection) }
    func shown() -> String { Marked(EditorEdit(text: view.string, selection: view.selectedRange())).shown }
    board.clearContents(); board.setString("https://a.b/c", forType: .string)
    set("«word»"); view.paste(nil)
    try expect(shown(), "[word](https://a.b/c)|", "T15 (editor, real paste)")
    try check(memory.text == "[word](https://a.b/c)" || view.string == "[word](https://a.b/c)", "T15: the text is the link")
    set("see |")
    board.clearContents(); board.setString("https://a.b/c", forType: .string)
    view.paste(nil)
    try check(view.string == "see https://a.b/c", "T15: with nothing selected the address is pasted as it is (from the same pasteboard)")
    // Text wins over a picture unless the board holds an image file.
    let png = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!.representation(using: .png, properties: [:])!
    board.clearContents(); board.setData(png, forType: .png)
    try check(NoteImages.pasted(board) == png, "paste: a picture alone is a picture")
    board.clearContents(); board.setData(png, forType: .png); board.setString("a\tb", forType: .string)
    try check(NoteImages.pasted(board) == nil, "paste: cells with a picture are the text")
    let from = "https://example.com/a%20cat.png"
    board.clearContents(); board.setData(png, forType: .png); board.setString(from, forType: .URL); board.setString(from, forType: .string)
    try check(NoteImages.pasted(board) == png, "paste: a picture copied in Safari comes with its address, and is the picture")
    board.clearContents(); board.setString(from, forType: .URL); board.setString(from, forType: .string)
    try check(NoteImages.pasted(board) == nil, "paste: an address alone is an address")
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
    try png.write(to: file); defer { try? FileManager.default.removeItem(at: file) }
    board.clearContents(); board.writeObjects([file as NSURL]); board.setString(file.lastPathComponent, forType: .string)
    try check(NoteImages.pasted(board) == png, "paste: an image file is the picture even with its name beside it")
}

/// Every letter on the page is the one its own font has: words that turn into code change font, and a letter kept from the old one is drawn as
/// another. In the app's own window, where AppKit tells of the caret from inside each edit.
@MainActor private func letterChecks() throws {
    let library = FileManager.default.temporaryDirectory.appendingPathComponent("syncr-letters-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: library) }
    let model = LibraryModel(folder: library), workspace = Workspace(model: model)
    let controller = MainWindowController(model: model, workspace: workspace) { _ in NSMenu() }
    defer { controller.quit(); controller.window.close() }
    _ = try workspace.newNote()
    let type = NSMenuItem(); type.representedObject = AppCommand.toggleDrawType.rawValue
    controller.runMenu(type) // a note opens in Draw, which takes no typing
    func all(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap { all($0) } }
    let content = controller.window.contentView!
    var shown: MarkdownTextView?
    try spinMainLoop("the note's page", timeout: 10) {
        content.layoutSubtreeIfNeeded()
        shown = all(content).compactMap { $0 as? MarkdownTextView }.first { $0.isEditable && !$0.isHiddenOrHasHiddenAncestor }
        return shown != nil
    }
    let view = shown!
    func wrong() -> String {
        let text = view.string as NSString, manager = view.layoutManager!, storage = view.textStorage!
        return (0..<text.length).filter { i in
            var unit = text.character(at: i), glyph = CGGlyph()
            guard unit > 32, let font = storage.attribute(.font, at: i, effectiveRange: nil) as? NSFont, CTFontGetGlyphsForCharacters(font, &unit, &glyph, 1) else { return false }
            return manager.cgGlyph(at: manager.glyphIndexForCharacter(at: i)) != glyph
        }.map { text.substring(with: NSRange(location: $0, length: 1)) }.joined()
    }
    // The text replacements a person has in macOS stay out of code, and one made elsewhere is not a typed `~`, which would wrap what is there.
    let written = "Plain words here.\nSome `code` too.\n```\nlet x\n```\n"
    view.insertText(written, replacementRange: NSRange(location: 0, length: 0))
    settle(0.8)  // macOS checks what came in a moment later
    try check(view.string == written, "code is kept as written (\(view.string.debugDescription))")
    let lines = "I saw teh cat. Then run `ls` there.\nAnd teh dog.\n```\nls\n```\n" as NSString
    view.setSelectedRange(NSRange(location: 0, length: view.string.utf16.count)); view.insertText(lines as String, replacementRange: view.selectedRange())
    /// Where the changes that are let through go, of those macOS offers for `range`: it counts them from the start of the range's first paragraph.
    func kept(_ range: NSRange, _ wanted: [NSRange]) -> [NSRange] {
        let start = lines.paragraphRange(for: NSRange(location: range.location, length: 0)).location
        let found = wanted.map { NSTextCheckingResult.replacementCheckingResult(range: NSRange(location: $0.location - start, length: $0.length), replacementString: "x") }
        let left = view.delegate?.textView?(view, didCheckTextIn: range, types: 0, options: [:], results: found, orthography: .defaultOrthography(forLanguage: "en"), wordCount: 1) ?? []
        return left.map { NSRange(location: $0.range.location + start, length: $0.range.length) }
    }
    let cat = lines.range(of: "teh"), dog = lines.range(of: "teh dog"), span = lines.range(of: "ls"), block = lines.range(of: "ls", options: .backwards), whole = NSRange(location: 0, length: lines.length)
    try check(kept(whole, [cat, span, dog, block]) == [cat, dog], "words are replaced as the person set it up, beside code too, and code is not")
    let tail = NSRange(location: dog.location + 4, length: lines.length - dog.location - 4)
    try check(kept(tail, [dog, block]) == [dog], "also when macOS checks from the middle of a line on")
    let before = view.string
    try check(view.delegate?.textView?(view, shouldChangeTextIn: NSRange(location: 6, length: 5), replacementString: "~") == true && view.string == before, "a replacement goes in as it is")
    view.setSelectedRange(NSRange(location: 0, length: before.utf16.count)); view.insertText("", replacementRange: view.selectedRange())
    let page = "# Inline code\n\nRun `pip install syncr` and then `./syncr check` today.\n\nA **bold** word, `x = y`, and a [link](https://example.com).\n"
    view.insertText(page, replacementRange: NSRange(location: 0, length: 0))
    try check(view.string == page && wrong().isEmpty, "pasted: \(wrong())")
    for offset in stride(from: 0, to: page.utf16.count, by: 9) {
        view.setSelectedRange(NSRange(location: offset, length: 0))
        try check(wrong().isEmpty, "caret at \(offset): \(wrong())")
    }
    view.setSelectedRange(NSRange(location: 0, length: page.utf16.count)); view.insertText("", replacementRange: view.selectedRange())
    for (i, letter) in "Say `a b` now".enumerated() {
        view.insertText(String(letter), replacementRange: view.selectedRange())
        try check(wrong().isEmpty, "typed \(i): \(wrong())")
    }
}

/// The panel under a pointer: hover, click, scroll past eight rows, and flipping above near the bottom.
@MainActor private func panelPointerChecks() throws {
    let memory = MemoryTextDocument("")
    let editor = DocumentEditor()
    let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1000, height: 800), styleMask: [.titled], backing: .buffered, defer: true)
    let host = NSView(frame: CGRect(x: 0, y: 0, width: 1000, height: 800)); window.contentView = host
    editor.frame = host.bounds; host.addSubview(editor)
    editor.show(document: memory, title: "T", width: 1600)
    let view = editor.textView
    window.makeFirstResponder(view)
    func set(_ s: String) { let m = Marked(s); editor.debugSetText(m.text); view.setSelectedRange(m.selection) }
    func lineRect(_ char: Int) -> CGRect {
        let manager = view.layoutManager!
        let glyph = manager.glyphIndexForCharacter(at: char)
        return view.convert(manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil), to: host)
    }
    func event(_ type: NSEvent.EventType, at point: CGPoint) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
    }
    func inWindow(_ panel: CommandPanel, _ rect: CGRect) -> CGPoint { panel.convert(CGPoint(x: rect.midX, y: rect.midY), to: nil) }
    func key(_ s: Selector) { _ = editor.textView(view, doCommandBy: s) }

    // Below the line, with room.
    set("|"); view.insertText("/", replacementRange: view.selectedRange())
    let panel = editor.debugPanel
    try check(!panel.isHidden && panel.superview === host, "panel: open, in the unscaled host")
    var line = lineRect(0)
    let below = host.isFlipped ? panel.frame.minY >= line.maxY : panel.frame.maxY <= line.minY
    try check(below, "panel: under the caret line when there is room (panel \(panel.frame), line \(line))")
    try check(abs(panel.frame.width - CommandPanel.width) < 0.5 && abs(panel.frame.minX - line.minX) < 2, "panel: 320 wide, left edge at the slash")

    // Hover selects.
    let r3 = panel.debugRowRect(3)
    panel.mouseMoved(with: event(.mouseMoved, at: inWindow(panel, r3)))
    try check(panel.debugSelected == 3, "panel: hovering row 3 selects it (selected \(panel.debugSelected))")

    // Scroll with the wheel: the list moves, the selection does not.
    let before = panel.debugScroll, selected = panel.debugSelected
    if let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -60, wheel2: 0, wheel3: 0), let wheel = NSEvent(cgEvent: cg) {
        panel.scrollWheel(with: wheel)
        try check(panel.debugScroll != before && panel.debugSelected == selected, "panel: the wheel scrolls the list, not the selection (scroll \(before) -> \(panel.debugScroll))")
        if let up = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 5000, wheel2: 0, wheel3: 0), let e = NSEvent(cgEvent: up) {
            panel.scrollWheel(with: e)
            try check(panel.debugScroll == 0, "panel: scrolling past the top stops at the top")
        }
    } else { throw CheckFailure(description: "no scroll event") }

    // Arrow keys past eight rows: the chosen row stays in view, and it wraps.
    for _ in 0..<14 { key(#selector(NSResponder.moveDown(_:))) }
    var rect = panel.debugRowRect(panel.debugSelected)
    try check(panel.debugSelected == 17 && rect.minY >= 0 && rect.maxY <= panel.bounds.height, "panel: row 17 of 23 is in view after 14 Downs (\(rect), height \(panel.bounds.height))")
    for _ in 0..<6 { key(#selector(NSResponder.moveDown(_:))) }
    try check(panel.debugSelected == 23 % 23 && panel.debugRowRect(panel.debugSelected).minY >= 0, "panel: wraps to the first row and scrolls back to it")
    for _ in 0..<2 { key(#selector(NSResponder.moveUp(_:))) }
    rect = panel.debugRowRect(panel.debugSelected)
    try check(panel.debugSelected == 21 && rect.maxY <= panel.bounds.height && rect.minY >= 0, "panel: Up from the top wraps to the last row, in view")

    // A real click on a row runs it (the list is scrolled back to the top first, by wrapping Down).
    for _ in 0..<2 { key(#selector(NSResponder.moveDown(_:))) }
    let h1 = panel.debugRowRect(1)
    let point = inWindow(panel, h1)
    // An offscreen window does not route events, so the window's own hit test finds the view and the event goes to it.
    guard let frameView = window.contentView?.superview, let hit = frameView.hitTest(point) else { throw CheckFailure(description: "panel: nothing under the pointer: point \(point) panel in window \(panel.convert(panel.bounds, to: nil)) hidden \(panel.isHidden) frameView \(String(describing: window.contentView?.superview?.frame))") }
    try check(hit === panel, "panel: the pointer over a row hits the panel, not the page (\(type(of: hit)))")
    hit.mouseDown(with: event(.leftMouseDown, at: point))
    hit.mouseUp(with: event(.leftMouseUp, at: point))
    try check(view.string == "# ", "panel: clicking Heading 1 ran it (text \(view.string.debugDescription))")
    try check(editor.debugMenu().isEmpty, "panel: closed after the click")

    // Near the bottom of the view it flips above the line.
    set("\n\n\n\n\n|"); view.insertText("/", replacementRange: view.selectedRange())
    line = lineRect(5)
    let above = host.isFlipped ? panel.frame.maxY <= line.minY : panel.frame.minY >= line.maxY
    try check(!panel.isHidden && above, "panel: above the line near the bottom (panel \(panel.frame), line \(line))")
    try check(panel.frame.minY >= 0 && panel.frame.maxY <= host.bounds.height, "panel: stays inside the view")
    key(#selector(NSResponder.cancelOperation(_:)))
}

/// Structure and latency C1: a pattern compiles once, whatever the note's length, and the shown text is parsed once per revision
/// across styling and both drawing passes.
@MainActor private func markdownCostChecks() throws {
    let kinds = ["# Heading", "- a **bold** bullet with `code`", "1. a [[Link]] item #tag", "- [ ] task at https://a.b/c",
                 "> a *quoted* ~~line~~", "```swift", "let x = 1", "```", "plain ==marked== [words](https://a.b)", "---"]
    let text = (0..<200).map { kinds[$0 % kinds.count] }.joined(separator: "\n") + "\nlast"
    let memory = MemoryTextDocument(text)
    let editor = DocumentEditor()
    let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1000, height: 800), styleMask: [.titled], backing: .buffered, defer: true)
    let host = NSView(frame: CGRect(x: 0, y: 0, width: 1000, height: 800)); window.contentView = host
    editor.frame = host.bounds; host.addSubview(editor)
    editor.show(document: memory, title: "T", width: 1600)
    let view = editor.textView
    window.makeFirstResponder(view)
    func draw() throws {
        let rect = CGRect(x: 0, y: 0, width: 800, height: 600)
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: rect) else { throw CheckFailure(description: "no bitmap to draw into") }
        view.cacheDisplay(in: rect, to: bitmap)
    }
    view.setSelectedRange(NSRange(location: view.string.utf16.count, length: 0))
    try draw()
    let compiled = Markdown.compilations, parsed = view.parses
    try check(compiled > 0 && compiled <= 20, "a 200-line note compiles at most one regex per pattern (\(compiled))")
    let styled = editor.styles
    view.insertText("a", replacementRange: view.selectedRange()); try draw()
    try check(editor.styles == styled + 1, "one keystroke styles the text once (\(editor.styles - styled))")
    let afterOne = Markdown.compilations
    view.insertText("b", replacementRange: view.selectedRange()); try draw()
    try check(view.string.hasSuffix("lastab"), "both keys typed")
    try check(Markdown.compilations == afterOne && afterOne <= 20, "two keystrokes compile only what each pattern's first use needs (\(compiled), \(afterOne), \(Markdown.compilations))")
    try check(view.parses == parsed + 2, "each keystroke parses the text once, for styling and drawing together (\(view.parses - parsed))")
    view.setSelectedRange(NSRange(location: 0, length: 0)); try draw()
    try check(view.parses == parsed + 2, "a caret move parses nothing")
    view.setSelectedRange(NSRange(location: 9, length: 0))  // the end of "# Heading"
    view.insertText("x", replacementRange: view.selectedRange())
    let sizes = [2, 9].map { (view.textStorage?.attribute(.font, at: $0, effectiveRange: nil) as? NSFont)?.pointSize }
    try check(sizes[0] != nil && sizes[0] == sizes[1], "a character typed into a heading takes its type (\(sizes))")
    // Canonically equal text with other UTF-16 offsets is another revision.
    view.string = "\u{e9}"; _ = view.markdownLines
    view.string = "e\u{301}"
    try check(view.markdownLines.first?.range.length == 2, "the cache tells composed from decomposed text")
}

@MainActor let editorSuite: [Check] = [
    Check("editor.markdown-cost", "editor") { try markdownCostChecks() },
    Check("editor.markdown-vectors", "editor") { try markdownVectorChecks() },
    Check("editor.slash-catalog", "editor") { try slashCatalogChecks() },
    Check("editor.typing-examples", "editor") { try typingExampleChecks() },
    Check("editor.shared-numbers", "editor") { try sharedNumberChecks() },
    Check("editor.surface", "editor") { try editorSurfaceChecks() },
    Check("editor.motion", "editor") { try motionChecks() },
    Check("editor.pen-rules", "editor") { try penRuleChecks() },
    Check("editor.paste", "editor") { try pasteChecks() },
    Check("editor.letters", "editor") { try letterChecks() },
    Check("editor.panel-pointer", "editor") { try panelPointerChecks() },
]
