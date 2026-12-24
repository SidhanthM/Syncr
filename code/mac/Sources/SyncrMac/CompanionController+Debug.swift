#if SYNCR_DEBUG_CONTROL
import AppKit
import SyncrCore
import SyncrCompanion

// MARK: Debug control (debug flag only)

extension CompanionController {
    package func debugMode(_ mode: Int) {
        guard let s = snapshot else { return }
        let modes: [SyncrCore.CompanionMode] = [.off, .whenAsked, .thinksWithYou]
        var settings = CompanionStore.settings(s)
        settings.mode = modes[max(0, min(2, mode))]
        saveNoteSettings(settings)
    }
    /// Replays recorded provider text, one pass per `-----` line, delivered in small chunks so streaming is visible.
    private func scriptProvider(_ script: String, chunk: Int, delayMs: Int) -> RecordedStreamProvider {
        let passes = script.components(separatedBy: "\n-----\n").map { text -> RecordedStreamPass in
            let characters = Array(text.hasSuffix("\n") ? text : text + "\n")
            var frames: [RecordedStreamFrame] = []
            for start in stride(from: 0, to: characters.count, by: max(1, chunk)) {
                frames.append(RecordedStreamFrame(.text(String(characters[start..<min(characters.count, start + chunk)])), afterNanoseconds: UInt64(delayMs) * 1_000_000))
            }
            frames.append(RecordedStreamFrame(.usage(Usage(input: 10, output: 5))))
            return RecordedStreamPass(frames: frames)
        }
        return RecordedStreamProvider(passes: Array(repeating: passes, count: 16).flatMap { $0 })
    }
    /// A recorded script may name the ask thread as `{{thread}}`; the id exists only once the ask has been stored.
    func bindScript(thread: String) {
        guard let source = debugScriptSource, source.script.contains("{{thread}}"), let id = noteID else { return }
        debugProvider = scriptProvider(source.script.replacingOccurrences(of: "{{thread}}", with: thread), chunk: source.chunk, delayMs: source.delayMs)
        closeEngines(); _ = engine(for: id)
    }
    package func debugScript(_ script: String, chunk: Int = 24, delayMs: Int = 12, askNow: Bool = true, all: Bool = false) {
        debugScriptSource = (script, chunk, delayMs)
        debugProvider = scriptProvider(script, chunk: chunk, delayMs: delayMs)
        closeEngines()
        if let id = noteID { _ = engine(for: id) }
        updateUI()
        if askNow { ask(all: all) }
    }
    func debugStrip(web: Bool? = nil, preset: Int? = nil, reader: Int? = nil) {
        guard let s = snapshot else { return }
        var settings = CompanionStore.settings(s)
        if let web { settings.web = web }
        if let preset, Reader.tellPresets.indices.contains(preset) { settings.tell = Reader.tellPresets[preset] }
        if let reader, readers.indices.contains(reader) { settings.activeReader = readers[reader].id }
        saveNoteSettings(settings)
    }
    package func debugRecord(at url: URL) async {
        guard let id = noteID, let engine = engines[id], let wire = await engine.lastRequest else { return }
        try? Data(wire.utf8).write(to: url)
    }
    func debugCancel() { discardPass() }
    package func debugCrop(_ choice: CompanionInkChoice) async -> TaggedCrop? { await taggedCrop(choice) }
    /// A recorded canvas margin note at this region (canvas units), as a handwriting pass on a canvas would add it.
    func debugCanvasCard(x: Double, y: Double, width: Double, height: Double, kind: String, text: String) {
        guard let id = noteID else { return }
        let region = CanvasRegion(x: x, y: y, width: width, height: height)
        edit(id, work: { try CompanionStore.apply([.canvasMargin(region: CanvasRegion(x: 0, y: 0, width: 1, height: 1), kind: kind, text: text)], note: $0, reader: "Editor", expectedText: "", pageRegion: region) })
    }
    /// The day's meter as if this much were spent (debug control).
    package func debugSpend(_ meter: BudgetMeter) {
        keep(meter)
        for engine in engines.values { inOrder { await engine.setMeter(meter) } }
    }
    /// Strokes and letters kept for the next read, in every note (debug control).
    package var debugKept: Int { written.values.reduce(0) { $0 + $1.strokes.count + $1.letters } }
    /// Acceptance 3: a scripted hour of typing, with the host's own pause rule and the engine's, at simulated times.
    func debugHour(script: String) async -> String {
        guard snapshot != nil else { return "no note" }
        debugScript(script, chunk: 400, delayMs: 0, askNow: false)
        try? await Task.sleep(nanoseconds: 300_000_000)
        guard let id = noteID else { return "no note" }
        let engine = self.engine(for: id)
        let text = detail.documentEditor.textView.string
        let passage = ByteSpan(start: 0, end: min(text.utf8.count, 40))
        let provider = debugProvider as? RecordedStreamProvider
        await engine.configure(mode: .thinksWithYou, unpinnedNotes: 0)
        var lastTyped = -100.0, lastPassAt = -100.0, changed = false, gates = 0, answers = 0, asked = 0
        // 60 minutes in seconds: 40 s of typing, 4 s pause, repeated; one pause in four is long enough to count.
        for second in stride(from: 0.0, to: 3600.0, by: 1) {
            let phase = second.truncatingRemainder(dividingBy: 44)
            if phase < 40 { lastTyped = second; changed = true; await engine.activity(at: second); continue }
            await engine.idleActivity(at: lastTyped)
            // Each stretch of typing ends in a question.
            guard PauseRule.due(PauseRule.Moment(still: second - lastTyped, sinceRead: second - lastPassAt, sign: .question, letters: changed ? 1 : 0)) != nil else { continue }
            lastPassAt = second; changed = false; asked += 1
            let input = CompanionRequestBuilder.scriptedPause(text: text, changed: passage)
            guard let stream = try? await engine.events(for: .pause(input), at: second) else { continue }
            for await out in stream { if case .gate(let d, _) = out { gates += 1; if d.speaks { answers += 1 } } }
        }
        let attempts = provider?.attempts ?? -1
        return "hour typing-blocks=\(Int(3600/44)) pause-attempts=\(asked) gate-decisions=\(gates) speak=\(answers) provider-calls=\(attempts) (gate+answer)"
    }
    func debugReport() async -> String {
        let attempts = (debugProvider as? RecordedStreamProvider)?.attempts ?? -1
        let items = snapshot?.companionItems.filter { !$0.tombstone } ?? []
        let margins = items.compactMap { v -> String? in
            guard case .marginNote(_, _, _, let reader, let state, _) = v.body else { return nil }
            return v.id + ":" + reader + ":" + String(describing: state)
        }.joined(separator: ",")
        let anchors = items.compactMap { v -> String? in
            guard case .anchor(.text(_, let start, let end, let detached), _) = v.body else { return nil }
            return "\(start)-\(end):\(detached)"
        }.joined(separator: ",")
        let live = Set(snapshot?.strokes.filter { !$0.tombstone }.map(\.id) ?? [])
        let sketches = items.compactMap { v -> String? in
            guard case .sketch = v.body else { return nil }
            let cached = model.drawing?.sketches[v.id], count = cached?.strokes.count ?? 0
            return "\(v.id):steps=\(cached?.captions.count ?? 0):strokes=\(count)/\(count)"
        }.joined(separator: ",")
        let imageMarks = snapshot?.images.filter { !$0.tombstone }.map { "\($0.id):\($0.pixelWidth)x\($0.pixelHeight):seen=\($0.seenByCompanion)" }.joined(separator: ",") ?? ""
        return "mode=\(snapshot.map { String(describing:CompanionStore.settings($0).mode) } ?? "none") items=\(items.count) attempts=\(attempts) engines=\(engines.count) images=[\(imageMarks)] margins=\(margins) anchors=\(anchors) sketches=[\(sketches)] pen=\(detail.sketchPen.active ? "drawing" : "idle") strokes=\(live.count) timing=(\(lastTiming)) status=\(status)"
    }
}
#endif
