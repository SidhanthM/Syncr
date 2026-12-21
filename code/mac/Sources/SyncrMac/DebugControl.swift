#if SYNCR_DEBUG_CONTROL
import AppKit
import Foundation
import SyncrCore

/// Unattended driving and inspection of the running app, for the joined test (`code/shared/link-v0/join-test.sh`).
/// Only with the debug flag (`SYNCR_MAC_DEBUG_REPLAY=1`) and `SYNCR_MAC_DEBUG_CONTROL=<file>`: the file is polled for
/// appended command lines, every answer is one greppable `link: ...` line on stderr. Use a disposable library.
///
///   report                   what the Mac holds and shows right now (one line, see below)
///   stamp <command...>       log `link: stamp epoch=<ms>`, then run the command (times a Mac edit, native pad N.0)
///   layout-dump <path>       the shown note's text lines and cards as drawn, JSON (native pad N.0)
///   text-size <85|100|115|130>  the Text size setting (native pad N.3)
///   reflow                   the companion's cards placed again from the text as it is now (native pad N.0)
///   open <note id>           open the note (as clicking it in the sidebar does)
///   reading <on|off>         Reading view for the open note (Cmd-E)
///   view <left> <top> <zoom> set the viewport exactly (no clamping), as scrolling and zooming would
///   newnote                  Cmd-N
///   forget-phones            Forget Phone, for every paired phone
///   link <on|off>            the Phone link switch
///   padtool                  `link: pad-tool tool=<t> pen=<p> lassobox=<b>`: the pad's tool state
///   padtool-set <tool>       choose a pad tool as the bar does (sends `tool`)
///   padbar-press <label>     click the pad bar's cell with that label (Pen, Eraser, Lasso, Undo, More, ...)
///   pointer-arm              the connected phone's Trackpad session starts with no consent sheet; events are built, never posted
///   pointer-reset            clear the pointer stage times
///   pointer-report           `link: pointer-report packets=<n> events=<n> late=<n> dropped=<n> gaps=<n> without-ts=<n> clock-offset=<ms>
///                            | from-read (ms): decoded/injector/built p50 p95 max n | from-send (ms): read/decoded/injector/built ...`
///   pointer-disarm           end the session, release everything
///
/// `link: report shown=<id|none> seq=<n|-> loading=<bool> strokes=<n> wet=<n> ink-pixels=<n|-> view=<l>,<t>,<z>
///  last-stroke=<minX>,<minY>,<maxX>,<maxY>|none notes=<id>@<seq>[:mac],… connected=<n>`
/// `strokes` is what the renderer is given for the shown note, `wet` the live layer's strokes (previews not yet
/// replaced by saved ink), `last-stroke` the canvas-space bounds of the last saved stroke.
@MainActor final class DebugControl {
    private let path: String
    private let model: LibraryModel
    private let workspace: Workspace
    private let live: LiveInkCoordinator
    private let link: LinkController
    private let detail: NoteDetailView
    private let notebook: NotebookController
    private let companion: CompanionController
    private let forgetPhones: () -> Void
    private let notebookAction: (String, String) -> Void
    private var offset: UInt64 = 0
    private var partial = ""
    private var timer: Timer?
    private var napGuard: NSObjectProtocol?
    private lazy var sync = DebugSync(model: model, closeNote: { [weak self] in self?.workspace.closeNote() }, say: { [weak self] in self?.say($0) })

    init(path: String, model: LibraryModel, workspace: Workspace, live: LiveInkCoordinator, link: LinkController,
         detail: NoteDetailView, notebook: NotebookController, companion: CompanionController, notebookAction: @escaping (String, String) -> Void, forgetPhones: @escaping () -> Void) {
        self.path = path; self.model = model; self.workspace = workspace; self.live = live
        self.link = link; self.detail = detail; self.notebook = notebook; self.companion = companion; self.notebookAction = notebookAction; self.forgetPhones = forgetPhones
        timer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        // Unattended runs are timed: keep App Nap from stretching timers while the window is behind others.
        napGuard = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "debug control")
        companion.trace = { [weak self] in self?.say("ai-out " + $0) }
        DocumentEditor.onTextReplaced = { [weak self] length in self?.say("editor-text len=\(length) epoch=\(Self.epochMs())") }
        say("control ready")
    }

    private static func epochMs() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    /// `type-burst <count> <interval-ms>`: `count` letters typed at the end of the shown text through the field, one every
    /// interval; each logs `link: typed i=<n> epoch=<ms>` as it goes in (the joined test's keystroke-to-visible timing).
    private func typeBurst(count: Int, intervalMs: Int) {
        let view = detail.documentEditor.textView
        view.setSelectedRange(NSRange(location: view.string.utf16.count, length: 0))
        let start = DispatchTime.now()
        func letter(_ i: Int) {
            guard i <= count else { say("ack type-burst"); return }
            view.insertText("k", replacementRange: view.selectedRange())
            say("typed i=\(i) epoch=\(Self.epochMs())")
            let next = DispatchWorkItem { MainActor.assumeIsolated { letter(i + 1) } }
            StrictTimer.run(after: max(0.0005, Double(start.uptimeNanoseconds) / 1e9 + Double(i * intervalMs) / 1000 - Double(DispatchTime.now().uptimeNanoseconds) / 1e9), next)
        }
        letter(1)
    }

    private func say(_ line: String) { FileHandle.standardError.write(Data(("link: " + line + "\n").utf8)) }

    private func poll() {
        guard let handle = FileHandle(forReadingAtPath: path) else { return }
        defer { try? handle.close() }
        do {
            try handle.seek(toOffset: offset)
            guard let data = try handle.readToEnd(), !data.isEmpty else { return }
            offset += UInt64(data.count)
            partial += String(decoding: data, as: UTF8.self)
        } catch { return }
        while let newline = partial.firstIndex(of: "\n") {
            let line = String(partial[..<newline]).trimmingCharacters(in: .whitespaces)
            partial = String(partial[partial.index(after: newline)...])
            if !line.isEmpty { run(line) }
        }
    }

    private func run(_ line: String) {
        let words = line.split(separator: " ").map(String.init)
        switch words.first {
        case .some(let name) where DebugSync.commands.contains(name): sync.handle(words)
        case "padtool":
            // The pad's tool state as the Mac holds it (joined test, tablet-tools-v1 W.4).
            let s = link.tools.state
            say("pad-tool tool=\(s.tool.rawValue) pen=\(s.pen.rawValue) lassobox=\(s.lassoBox)")
        case "padtool-set":
            // padtool-set <pen|highlighter|eraser|lasso|typing>: what a click on the bar does, so `tool` goes to the phone
            if words.count == 2, let tool = PadTool(rawValue: words[1]) { link.tools.choose(tool); say("ack padtool-set") }
        case "padbar-press":
            if words.count >= 2, detail.padBar.press(words.dropFirst().joined(separator: " ")) { say("ack padbar-press") }
        case "pad-local":
            // pad-local <aspect> [x y w h]: what the phone's padmode and frame messages do, without a phone
            let n = words.dropFirst().compactMap { Double($0) }
            if n.count == 1 || n.count == 5 {
                link.debugPad(local: true, aspect: n[0], frame: n.count == 5 ? CGRect(x: n[1], y: n[2], width: n[3], height: n[4]) : nil)
                let f = link.padFrame?.rect(in: detail.visibleCanvasRect) ?? .zero, v = detail.visibleCanvasRect
                say(String(format: "pad-frame %.1f,%.1f,%.1f,%.1f view=%.1f,%.1f,%.1f,%.1f", f.minX, f.minY, f.width, f.height, v.minX, v.minY, v.width, v.height))
            }
        case "pad-read":
            // pad-read [dx dy zoom]: the phone's padmode read, then optionally its scroll message, without a phone
            link.debugPad(local: false, aspect: 1.6, frame: nil, read: true)
            let n = words.dropFirst().compactMap { Double($0) }
            if n.count == 3 { link.debugScroll(dx: n[0], dy: n[1], zoom: n[2]) }
            let v = detail.visibleCanvasRect
            say(String(format: "pad-read view=%.1f,%.1f,%.1f,%.1f", v.minX, v.minY, v.width, v.height))
        case "pad-whole": link.debugPad(local: false, aspect: 1.6, frame: nil); say("ack pad-whole")
        case "dictation-status": say(CompanionVoice.dictationAvailability)
        case "image-file": if words.count == 2, let data = try? Data(contentsOf: URL(fileURLWithPath: words[1])) { detail.documentEditor.textView.onImage?(data, detail.documentEditor.textView.selectedRange().location); say("ack image-file") }
        case "ai-mode": if words.count == 2, let mode = Int(words[1]), (0...2).contains(mode) { companion.debugMode(mode); say("ack ai-mode") }
        case "ai-script", "ai-record", "ai-all":
            // Recorded provider text, one pass per `-----` line, streamed in small chunks: `ai-script <file> [chunk] [delay-ms]`.
            if words.count >= 2, let script = try? String(contentsOfFile: words[1], encoding: .utf8) {
                companion.debugScript(script, chunk: words.count > 2 ? Int(words[2]) ?? 24 : 24, delayMs: words.count > 3 ? Int(words[3]) ?? 12 : 12, askNow: words[0] != "ai-record", all: words[0] == "ai-all"); say("ack \(words[0])")
            }
        case "stamp":
            // `stamp <command...>`: the command, with the time it started logged first (native pad N.0 times a Mac edit from here)
            say("stamp epoch=\(Self.epochMs())"); run(words.dropFirst().joined(separator: " "))
        case "reflow": companion.refreshPresentation(); say("ack reflow")
        case "layout-dump":
            // `layout-dump <path>`: the shown note's text layout and cards as this Mac draws them, JSON (native pad N.0)
            if words.count == 2 {
                do { try detail.debug.layoutJSON().write(toFile: words[1], atomically: true, encoding: .utf8); say("ack layout-dump") } catch { say("layout-dump failed=\(error.localizedDescription)") }
            }
        case "type-burst": if words.count == 3, let n = Int(words[1]), let ms = Int(words[2]) { typeBurst(count: n, intervalMs: ms) }
        case "typing-latency":
            // `typing-latency <n>`: n inserted characters, each timed through TextKit insert and the redraw that follows (ms).
            let n = words.count > 1 ? Int(words[1]) ?? 60 : 60
            let view = detail.documentEditor.textView
            var insert: [Double] = [], draw: [Double] = []
            func ms(_ a: UInt64, _ b: UInt64) -> Double { Double(b - a) / 1e6 }
            for _ in 0..<n {
                let t0 = DispatchTime.now().uptimeNanoseconds
                view.insertText("a", replacementRange: view.selectedRange())
                let t1 = DispatchTime.now().uptimeNanoseconds
                detail.window?.displayIfNeeded()
                let t2 = DispatchTime.now().uptimeNanoseconds
                insert.append(ms(t0, t1)); draw.append(ms(t1, t2))
                RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.03))
            }
            func q(_ v: [Double], _ p: Double) -> Double { v.sorted()[min(v.count - 1, Int(Double(v.count) * p))] }
            say(String(format: "typing-latency n=%d insert p50 %.2f p95 %.2f max %.2f ms; redraw p50 %.2f p95 %.2f max %.2f ms", n, q(insert, 0.5), q(insert, 0.95), insert.max() ?? 0, q(draw, 0.5), q(draw, 0.95), draw.max() ?? 0))
        case "ai-canvas-card":
            // ai-canvas-card <x> <y> <w> <h> <question|explanation|flag> <text...>
            let n = words.dropFirst().prefix(4).compactMap { Double($0) }
            if n.count == 4, words.count >= 7 { companion.debugCanvasCard(x: n[0], y: n[1], width: n[2], height: n[3], kind: words[5], text: words.dropFirst(6).joined(separator: " ")); say("ack ai-canvas-card") }
        case "ai-cancel": companion.debugCancel(); say("ack ai-cancel")
        case "page-ring":
            // page-ring <offset>: the pointer over the character at that UTF-16 offset, which shows the gutter ring
            if words.count == 2, let at = Int(words[1]), let layout = detail.documentEditor.textView.layoutManager, let container = detail.documentEditor.textView.textContainer {
                let box = layout.boundingRect(forGlyphRange: NSRange(location: layout.glyphIndexForCharacter(at: at), length: 1), in: container)
                detail.companionPage.pointer(at: detail.companionPage.convert(CGPoint(x: box.midX, y: box.midY), from: detail.documentEditor.textView)); say("ack page-ring")
            }
        case "ink-strokes":
            // ink-strokes <json file>: made-up handwriting, as the owner's: an array of strokes, each an array of [x, y] canvas points
            guard words.count == 2, let id = workspace.active, let sheet = model.drawing?.sheetId, let data = try? Data(contentsOf: URL(fileURLWithPath: words[1])),
                  let strokes = try? JSONDecoder().decode([[[Float]]].self, from: data) else { say("ink-strokes failed"); break }
            model.editNote(id: id, work: { note in
                guard let created = try note.snapshot().sheets.first?.creationOperationId else { return }
                let marks: [MarkMutation] = try strokes.map { points in
                    let samples = try encodeSamples(channels: SampleChannels(x: points.map { $0[0] }, y: points.map { $0[1] }, pressure: points.map { _ in 0.5 },
                                                                             elapsedMs: points.indices.map { UInt32($0 * 8) }, tilt: nil, orientation: nil))
                    return .addStroke(markId: newId(), sheetId: sheet, samples: samples, brush: Brush(family: .pen, size: .medium, colour: .ink))
                }
                _ = try note.submit(command: Command(operationId: newId(), dependencies: [created], body: .marks(mutations: marks)))
            }) { [weak self] result in
                guard let self else { return }
                if case .success = result { self.model.reloadInPlace(id: id); self.say("ack ink-strokes") } else { self.say("ink-strokes failed") }
            }
        case "page-lasso":
            // page-lasso <left> <top> <right> <bottom>: the AI Lasso round that rectangle of the canvas
            let n = words.dropFirst().compactMap { Double($0) }
            if n.count == 4 {
                let r = detail.companionPage.toView(CGRect(x: n[0], y: n[1], width: n[2] - n[0], height: n[3] - n[1]))
                detail.companionPage.choose(loop: [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY), CGPoint(x: r.maxX, y: r.maxY), CGPoint(x: r.minX, y: r.maxY)])
                say("ack page-lasso chosen=\(detail.companionPage.ink.map { "\($0.box)" } ?? "none")")
            }
        case "page-crop":
            // page-crop <png path>: the tagged picture of the chosen handwriting, as it would be sent
            if words.count == 2, let choice = detail.companionPage.ink {
                Task { let crop = await self.companion.debugCrop(choice); try? crop?.png.write(to: URL(fileURLWithPath: words[1])); self.say("page-crop clusters=\(crop?.clusters.count ?? 0)") }
            }
        case "press":
            // press <accessibility label>: the first shown control with that label (a card's glyph, a word of the pill)
            let label = words.dropFirst().joined(separator: " ")
            func find(_ view: NSView) -> NSView? {
                if view.isHidden { return nil }
                if view.accessibilityLabel() == label, view.accessibilityRole() == .button { return view }
                return view.subviews.lazy.compactMap(find).first
            }
            let found = detail.window?.contentView.flatMap(find)
            say(found?.accessibilityPerformPress() == true ? "ack press \(label)" : "press found nothing: \(label)")
        case "sketch-canned", "sketch-refused":
            // sketch-canned [chunk] [delay-ms] [graph|table|sequence|axes|freehand|marks]: a canned ink item fed in chunks of `chunk` bytes,
            // `delay` ms apart (marks needs handwriting chosen first); the refused one fails after its steps were drawn.
            let named = ["table": CannedSketch.table, "sequence": CannedSketch.sequence, "axes": CannedSketch.axes, "freehand": CannedSketch.freehand, "marks": CannedSketch.marks]
            let item = words[0] == "sketch-refused" ? CannedSketch.refused : words.count > 3 ? named[words[3]] ?? CannedSketch.item : CannedSketch.item
            companion.sketch(source: CannedSketchSource(item, chunk: words.count > 1 ? Int(words[1]) ?? 24 : 24, delayMs: words.count > 2 ? Int(words[2]) ?? 30 : 30)); say("ack \(words[0])")
        case "sketch-pens":
            // sketch-pens <n>: how many hands the next sketch or replay is drawn with (1 to 3; anything else is the core's number)
            if words.count == 2, let pens = Int(words[1]) { UserDefaults.standard.set(pens, forKey: "companionPens"); say("ack sketch-pens \(SketchPen.pace("").pens)") }
        case "sketch-replay", "sketch-remove":
            if words.count == 2 { if words[0] == "sketch-replay" { companion.replaySketch(words[1]) } else { companion.removeSketch(words[1]) } }
            say("ack \(words[0])")
        case "ai-hour": if words.count == 2, let script = try? String(contentsOfFile: words[1], encoding: .utf8) { Task { self.say("ai-hour " + (await self.companion.debugHour(script: script))) } }
        case "ai-web": companion.debugStrip(web:words.last == "on"); say("ack ai-web")
        case "ai-preset": if words.count == 2, let index = Int(words[1]) { companion.debugStrip(preset:index); say("ack ai-preset") }
        case "ai-reader": if words.count == 2, let index = Int(words[1]) { companion.debugStrip(reader:index); say("ack ai-reader") }
        case "ai-reply": if words.count >= 3 { companion.reply(words[1],text:words.dropFirst(2).joined(separator:" ")); say("ack ai-reply") }
        case "ai-request-file": if words.count == 2 { Task { await companion.debugRecord(at:URL(fileURLWithPath:words[1])); self.say("ack ai-request-file") } }
        case "ai-report": Task { self.say("ai-report " + (await companion.debugReport())) }
        case "ai-pin", "ai-dismiss": if words.count == 2 { companion.setState(words[1], words[0] == "ai-pin" ? .pinned : .dismissed); say("ack \(words[0])") }
        case "ai-undo": companion.undoAgent(); say("ack ai-undo")
        case "ai-redo": companion.undoAgent(redo: true); say("ack ai-redo")
        case "ai-settings": companion.showSettings(); say("ack ai-settings")
        case "ai-last": companion.lastRequest(); say("ack ai-last")
        case "command", "palette", "accept", "tag-open", "pair-shot": notebookAction(words[0], words.dropFirst().joined(separator: " ")); say("ack \(words[0])")
        case "windows":
            for window in NSApplication.shared.windows where window.isVisible { say("visible-window id=\(window.windowNumber) title=\(window.title)") }
        case "outline":
            if words.count == 2, let index = Int(words[1]) {
                let headings = NotebookIndex.outline(detail.documentEditor.textView.string)
                if headings.indices.contains(index) { detail.revealText(headings[index].offset); say("ack outline") }
            }
        case "ink-fixture":
            // ink-fixture: a few strokes in three inks and two free text blocks on the first page of the shown note (tablet-tools-v1 E)
            guard let id = workspace.active else { break }
            let origin = model.drawing?.geometry.pages.first?.rect.origin ?? .zero
            model.editNote(id: id, work: { handle in
                let sheet = try handle.snapshot().sheets[0]
                func curve(_ ox: Float, _ oy: Float, _ length: Float, _ amp: Float) throws -> Data {
                    var c = SampleChannels(x: [], y: [], pressure: [], elapsedMs: [], tilt: nil, orientation: nil)
                    for i in 0..<48 {
                        let u = Float(i) / 47
                        c.x.append(ox + length * u); c.y.append(oy + amp * sin(u * 7)); c.pressure.append(0.6); c.elapsedMs.append(UInt32(i * 6))
                    }
                    return try encodeSamples(channels: c)
                }
                var marks: [MarkMutation] = []
                let inks: [InkColour] = [.ink, .red, .blue, .green, .orange, .ink]
                for (k, ink) in inks.enumerated() {
                    let row = Float(k / 2), col = Float(k % 2)
                    marks.append(.addStroke(markId: newId(), sheetId: sheet.id, samples: try curve(220 + col * 520, 420 + row * 150, 420, 40),
                                            brush: Brush(family: k == 4 ? .highlighter : .pen, size: k == 3 ? .large : .medium, colour: ink)))
                }
                marks.append(.addText(markId: newId(), sheetId: sheet.id, role: .free, originX: 240, originY: 960, width: 520, text: "A free note on the page", style: TextStyle(size: .medium, colour: .ink)))
                marks.append(.addText(markId: newId(), sheetId: sheet.id, role: .free, originX: 800, originY: 960, width: 520, text: "and another beside it", style: TextStyle(size: .medium, colour: .blue)))
                _ = try handle.submit(command: Command(operationId: newId(), dependencies: [sheet.creationOperationId], body: .marks(mutations: marks)))
            }, completion: { [weak self] result in
                guard let self else { return }
                if case .success(let snapshot) = result { self.model.publishText(snapshot); self.model.reloadInPlace(id: id) }
                self.say("ack ink-fixture page=\(Int(origin.x)),\(Int(origin.y))")
            })
        case "ink-path":
            // ink-path <erase|select|tap> <begin|move|end|cancel> <gesture id> [x,y ...]: a pad `path` in canvas units, as the phone's pen sends it
            if words.count >= 4 {
                let kinds: [String: PadPathKind] = ["erase": .erase, "select": .select, "tap": .tap]
                let phases: [String: PadPathPhase] = ["begin": .begin, "move": .move, "end": .end, "cancel": .cancel]
                // An unknown kind or phase is not a command: ignored, as any unknown word is.
                if let kind = kinds[words[1]], let phase = phases[words[2]] {
                    let n = words.dropFirst(4).flatMap { $0.split(separator: ",").compactMap { Double($0) } }
                    detail.padPath(PadPath(kind: kind, id: words[3], note: workspace.active ?? "", sheet: "", space: .canvas, pts: n, phase: phase))
                    say("ack ink-path")
                }
            }
        case "ink-act":
            // ink-act <copy|cut|duplicate|delete|paste|clear|red|blue|ink|thick|thin|highlighter|fountain|style|preview [factor]>: what the pill and
            // the Style panel do (`preview` holds the thickness slider at a factor; without one it lets go)
            let session = detail.inkEdit
            switch words.dropFirst().first {
            case "copy": session.copySelection()
            case "cut": session.cutSelection()
            case "duplicate": session.duplicateSelection()
            case "delete": session.deleteSelection()
            case "paste": session.paste()
            case "clear": session.clearSelection()
            case "red": session.style(.ink(.named(.red)))
            case "blue": session.style(.ink(.named(.blue)))
            case "ink": session.style(.ink(.named(.ink)))
            case "thick": session.style(.scale(2))
            case "thin": session.style(.scale(0.5))
            case "highlighter": session.style(.pen(.highlighter))
            case "fountain": session.style(.pen(.fountain))
            case "style": detail.debug.openStylePanel()
            case "preview": session.previewThickness(words.count > 2 ? Float(words[2]) : nil)
            default: break
            }
            say("ack ink-act")
        case "appearance":
            // appearance <light|dark|system>: the Colour mode setting, for screenshots in both themes
            if words.count == 2, let mode = AppPreferenceValues.Appearance(rawValue: words[1]) { try? AppPreferences.shared.update { $0.appearance = mode }; AppPreferences.shared.applyAppearance(); say("ack appearance") }
        case "text-size":
            // text-size <85|100|115|130>: the Text size setting (the pad's layout message carries it; native pad N.3's proof at a non-default size)
            if words.count == 2, let n = Int(words[1]), let size = AppPreferenceValues.TextSize(rawValue: n) { try? AppPreferences.shared.update { $0.textSize = size }; say("ack text-size") }
        case "ink-state":
            let s = detail.inkEdit
            let box = s.box().map { String(format: "%.0f,%.0f,%.0f,%.0f", $0.left, $0.top, $0.right, $0.bottom) } ?? "none"
            say("ink-state selection=\(s.selection?.ids.count ?? 0) box=\(box) hidden=\(model.drawing?.overlay.hidden.count ?? 0) moving=\(model.drawing?.overlay.moving.count ?? 0) lasso=\(s.lasso.count) paste=\(s.pastePrompt.map { "\($0.x),\($0.y)" } ?? "none") strokes=\(model.drawing?.strokes.count ?? 0) busy=\(s.isBusy)")
        case "front": NSApplication.shared.unhide(nil); detail.window?.makeKeyAndOrderFront(nil); NSApplication.shared.activate(ignoringOtherApps: true); say("ack front")
        case "window": say("window id=\(detail.window?.windowNumber ?? -1)")
        case "typefile":
            if words.count == 2, let text = try? String(contentsOfFile: words[1], encoding: .utf8) { detail.documentEditor.debugSetText(text); say("ack typefile bytes=\(text.utf8.count)") }
        case "insert":
            let raw = String(line.dropFirst(7))
            if let data = raw.data(using: .utf8), let text = try? JSONDecoder().decode(String.self, from: data) { detail.documentEditor.textView.insertText(text, replacementRange: detail.documentEditor.textView.selectedRange()); say("ack insert") }
        case "click-link": if words.count >= 2, let offset = Int(words[1]) { detail.documentEditor.textView.debugClick(offset); say("ack click-link") }
        case "caret":
            if words.count == 2, let offset = Int(words[1]) { detail.revealText(offset); say("ack caret") }
        case "key":
            if words.count == 2 {
                let editor = detail.documentEditor
                switch words[1] {
                case "enter": _ = editor.textView(editor.textView, doCommandBy: #selector(NSResponder.insertNewline(_:)))
                case "tab": _ = editor.textView(editor.textView, doCommandBy: #selector(NSResponder.insertTab(_:)))
                case "backtab": _ = editor.textView(editor.textView, doCommandBy: #selector(NSResponder.insertBacktab(_:)))
                case "escape": _ = editor.textView(editor.textView, doCommandBy: #selector(NSResponder.cancelOperation(_:)))
                case "down": _ = editor.textView(editor.textView, doCommandBy: #selector(NSResponder.moveDown(_:)))
                case "up": _ = editor.textView(editor.textView, doCommandBy: #selector(NSResponder.moveUp(_:)))
                case "backspace": _ = editor.textView(editor.textView, doCommandBy: #selector(NSResponder.deleteBackward(_:)))
                case "undo", "redo": editor.flush(); if let id = workspace.active { notebook.document(note: id).history(redo: words[1] == "redo") }
                default: editor.shortcut(words[1])
                }
                say("ack key \(words[1])")
            }
        case "select":
            // `select <location> [length]`: the selection in the shown note's text, UTF-16 units.
            if words.count >= 2, let at = Int(words[1]) { detail.documentEditor.textView.setSelectedRange(NSRange(location: at, length: words.count > 2 ? Int(words[2]) ?? 0 : 0)); say("ack select") }
        case "editor-state":
            let v = detail.documentEditor.textView, r = v.selectedRange()
            say("editor-state sel=\(r.location),\(r.length) menu=\(detail.documentEditor.debugMenu().joined(separator: "|")) text=\(String(reflecting: v.string))")
        case "snapshot":
            // `snapshot <png path>`: the window's views drawn into a PNG (the Metal canvas is not part of it).
            if words.count == 2, let view = detail.window?.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                view.cacheDisplay(in: view.bounds, to: rep)
                do { try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: words[1])); say("snapshot ok") } catch { say("snapshot failed") }
            }
        case "scrollby":
            notebookAction(words[0], words.dropFirst().joined(separator: " "))
        case "save": detail.flushText(); notebook.flushAll { ok in self.say("saved ok=\(ok)") }
        case "drag-free": if words.count == 4, let index = Int(words[1]), let dx = Double(words[2]), let dy = Double(words[3]) { detail.debug.dragFree(index, dx: dx, dy: dy); say("ack drag-free") }
        case "native-export":
            if let id = workspace.active, words.count == 2 {
                detail.flushText()
                model.editNote(id: id, work: { handle in _ = try handle.exportCopy(destinationPath: words[1]) }, completion: { result in
                    switch result { case .success: self.say("native-export ok"); case .failure(let error): self.say("native-export failed=\(error.localizedDescription)") }
                })
            }
        case "width": if let id = workspace.active, words.count == 2, let width = Double(words[1]) { notebook.setWidth(note: id, width: width); say("ack width") }
        case "free":
            if let id = workspace.active, words.count >= 3, let x = Double(words[1]), let y = Double(words[2]) {
                let text = words.count == 4 ? (try? String(contentsOfFile: words[3], encoding: .utf8)) ?? "" : ""
                notebook.addFree(note: id, x: x, y: y, text: text); say("ack free")
            }
        case "free-edit":
            if words.count == 3, let index = Int(words[1]), let text = try? String(contentsOfFile: words[2], encoding: .utf8) { detail.debug.editFree(index, text: text); say("ack free-edit") }
        case "free-move":
            if words.count == 4, let index = Int(words[1]), let x = Double(words[2]), let y = Double(words[3]) {
                if let blocks = model.drawing?.shownFreeBlocks, blocks.indices.contains(index) { detail.onFreeMove?(blocks[index].id, x, y) }
                say("ack free-move")
            }
        case "page-image":
            if let id = workspace.active, words.count == 2 {
                model.readSnapshot(id: id) { result in
                    guard case .success(let snapshot) = result, let block = snapshot.textBlocks.first(where: { $0.role == .document && !$0.tombstone }),
                          let image = DocumentLayout.image(note: snapshot), let tiff = image.tiffRepresentation,
                          let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { self.say("page-image failed"); return }
                    do { try png.write(to: URL(fileURLWithPath: words[1])); self.say("page-image ok") } catch { self.say("page-image failed") }
                }
            }
        case "rename":
            if let id = workspace.active { notebook.rename(id, to: String(line.dropFirst(7))) { ok in self.say("renamed ok=\(ok)") } }
        case "wikilink": do { try notebook.openLink(String(line.dropFirst(9))); say("ack wikilink") } catch { say("error \(error.localizedDescription)") }
        case "search": say("search results=" + model.notebookIndex.search(String(line.dropFirst(7))).map { $0.title + ":" + $0.line }.joined(separator: "|"))
        case "tag": say("tag results=" + model.notebookIndex.tagged(String(line.dropFirst(4))).map(\.title).joined(separator: "|"))
        case "text-report":
            if let id = workspace.active {
                say("text-report editor-bytes=\(detail.documentEditor.textView.string.utf8.count) status=\(notebook.status(note: id)) outline=\(NotebookIndex.outline(detail.documentEditor.textView.string).count) tags=\(model.notebookIndex.tags.map { $0.0 + ":" + String($0.1) }.joined(separator: ",")) backlinks=\(model.notebookIndex.backlinks(to: workspace.title(of: id)).count)")
                model.readSnapshot(id: id) { result in
                    if case .success(let snapshot) = result { self.say("text-disk seq=\(snapshot.localSequence) blocks=\(snapshot.textBlocks.filter { !$0.tombstone }.count) document-bytes=\(snapshot.textBlocks.first { !$0.tombstone && $0.role == .document }?.text.utf8.count ?? 0) width=\(snapshot.textBlocks.first { !$0.tombstone && $0.role == .document }?.width ?? 0)") }
                }
            }
        case "mdimport": notebook.importMarkdown(URL(fileURLWithPath: String(line.dropFirst(9)))) { result in
            switch result { case .success(let mapped): self.workspace.libraryChanged(); if let last = self.model.notes.last { self.workspace.open(last.id) }; self.say("mdimport imported=\(mapped.entries.count) skipped=\(mapped.skipped.joined(separator: "|"))")
            case .failure(let error): self.say("mdimport failed=\(error.localizedDescription)") }
        }
        case "mdexport": if let id = workspace.active { notebook.exportMarkdown(note: id, to: URL(fileURLWithPath: String(line.dropFirst(9)))) { result in
            switch result { case .success: self.say("mdexport ok"); case .failure(let error): self.say("mdexport failed=\(error.localizedDescription)") }
        } }
        case "document": detail.documentView(); say("ack document")
        case "replay": live.replay(.pen); say("ack replay")
        case "pan-bench": detail.debug.panBench(seconds: words.count > 1 ? Double(words[1]) ?? 4 : 4) { [weak self] in self?.say($0) }
        case "latency-reset": live.engine.resetLatency(); say("ack latency-reset")
        case "latency-report":
            // Phone pump (the frame's sent_ms) to Mac drawable presented, since the last latency-reset (needs the clock offset from pings).
            let s = live.engine.phoneLatency.summary()
            // Frames whose drawable never reported a presented time (display asleep, screen locked, window hidden): timed at the handler.
            let fallback = live.engine.stages["presented (handler time)"]?.summary().count ?? 0
            // Then the Mac's own stages, timed from its receive time (no clock offset in them), and the offset in use: the parts the
            // figure splits into. A shift in the figure that the stages do not show is the offset's.
            // With `SYNCR_PEN_TRACE=1` every stage the drain and the renderer stamp (deepen-link-v2 L.1).
            let names = LiveInk.traceStages ? LiveInk.stageOrder.filter { !$0.hasPrefix("first") }
                : ["ingest start", "published", "gpu done", "presented", "presented (handler time)"]
            let stages = names.compactMap { name -> String? in
                guard let t = live.engine.stages[name]?.summary(), t.count > 0 else { return nil }
                return name.replacingOccurrences(of: " ", with: "-") + String(format: LiveInk.traceStages ? " %.3f/%.3f" : " %.2f/%.2f", t.p50, t.p95)
            }
            let offset = live.engine.clockOffset.map { String(format: "%.3f", $0) } ?? "none"
            say(String(format: "latency-report phone-pump-to-mac-presented p50=%.1f p95=%.1f max=%.1f ms n=%d handler-time-frames=%d", s.p50, s.p95, s.max, s.count, fallback)
                + " | from-receive (p50/p95 ms) \(stages.joined(separator: ", ")) | clock-offset=\(offset) ms")
        case "pointer-arm":
            // Trackpad through the real Mac without moving it (deepen-link-v2 H.1): the connected phone's pointer session starts with no consent
            // sheet and every event is built as in production and counted, none is posted. Arm first, then switch Trackpad on on the phone.
            say(link.debugArmPointer() ? "ack pointer-arm" : "pointer-arm refused (no connected phone, or a phone already has control)")
        case "pointer-reset": PointerTrace.recorder.reset(); say("ack pointer-reset")
        case "pointer-report": say(PointerTrace.recorder.report())
        case "pointer-disarm": link.debugDisarmPointer(); say("ack pointer-disarm")
        case "quit": NSApplication.shared.terminate(nil)
        case "report": report()
        case "open": if words.count == 2 { workspace.open(words[1]); say("ack open \(words[1])") }
        case "reading": if words.count == 2, let id = workspace.active { say("ack reading \(workspace.setReading(id, words[1] == "on"))") }
        case "view":
            if words.count == 4, let l = Float(words[1]), let t = Float(words[2]), let z = Float(words[3]) {
                detail.debug.viewport = Viewport(left: l, top: t, zoom: z); say("ack view \(l),\(t),\(z)")
            }
        case "import":
            do { let added = try model.importCopy(from: URL(fileURLWithPath: String(line.dropFirst(7)))); workspace.libraryChanged(); say("ack import \(added.id)") }
            catch { say("error \(error.localizedDescription)") }
        case "newnote": do { let id = try workspace.newNote(); say("ack newnote \(id)") } catch { say("newnote-failed \(error.localizedDescription)") }
        case "newcanvas": do { let id = try workspace.newCanvas(title: words.count > 1 ? String(line.dropFirst(10)) : "Canvas"); say("ack newcanvas \(id)") } catch { say("newcanvas-failed \(error.localizedDescription)") }
        case "camera":
            // `camera [left top zoom]`: the canvas camera (note units, xnotes zoom); with numbers it sets it.
            if words.count == 4, let l = Double(words[1]), let t = Double(words[2]), let z = Double(words[3]) { detail.debug.setCamera(CanvasCamera(left: l, top: t, zoom: z)) }
            if let c = detail.debug.camera { say("camera \(c.left),\(c.top),\(c.zoom)") } else { say("camera none") }
        case "panel": if words.count == 2 { detail.debug.canvasPanels(words[1]); say("ack panel \(words[1])") }
        case "forget-phones": forgetPhones(); say("ack forget-phones")
        case "pair-url":
            // The link the "Pair a phone" window would show as its QR code, for an emulator that opens it with an intent.
            let made = link.pairingLink(); say("pair-url \(made.link?.url ?? "none (\(made.reason))")")
        case "link": if words.count == 2 { link.setEnabled(words[1] == "on"); say("ack link \(words[1])") }
        default:
            #if SYNCR_HITCH
            if HitchControl.handle(words, say: { [weak self] in self?.say($0) }) { return }
            #endif
            say("unknown-command \(line)")
        }
    }

    private func report() {
        live.engine.waitIdle()
        let shown = model.shownNote
        let drawing = shown != nil ? model.drawing : nil
        let seq = shown.flatMap { id in model.notes.first { $0.id == id }?.localSequence }
        let v = detail.debug.viewport
        var last = "none"
        if let drawing, let s = drawing.strokes.last {
            // Where it is drawn: a sketch's stroke with its shift.
            let o = drawing.origin(of: s)
            last = String(format: "%.1f,%.1f,%.1f,%.1f", o.x + s.mesh.minX, o.y + s.mesh.minY, o.x + s.mesh.maxX, o.y + s.mesh.maxY)
        }
        let pixels = detail.debug.inkPixels().map(String.init) ?? "-"
        let notes = model.notes.map { "\($0.id)@\($0.localSequence)" + (model.owned.contains($0.id) ? ":mac" : "") }.joined(separator: ",")
        say("report shown=\(shown ?? "none") seq=\(seq.map(String.init) ?? "-") loading=\(model.loading) strokes=\(drawing?.strokes.count ?? 0) "
            + "wet=\(live.engine.currentFrame.strokes.count) ink-pixels=\(pixels) view=\(v.left),\(v.top),\(v.zoom) last-stroke=\(last) "
            + "notes=\(notes.isEmpty ? "-" : notes) connected=\(link.connectedPhones.count) conflicts=\(model.conflictFiles().count)")
        let ids = model.notes.map(\.id)
        model.syncDigests(ids) { [self] digests in
            say("sync-digests " + (ids.compactMap { id in digests[id].map { "\(id):\($0.digest.prefix(12)):\($0.operationCount)" } }.joined(separator: ",")))
        }
    }
}
#endif
