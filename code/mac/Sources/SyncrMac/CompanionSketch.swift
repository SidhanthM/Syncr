import Foundation
import SyncrCore
import SyncrCompanion

// Companion ink on the Mac (slice 3): a sketch from its bytes to strokes in the note, without AppKit, so the checks run it whole.

/// Made-up items for the checks and the debug control: one for each frame.
package enum CannedSketch {
    /// The ticket's example: a call tree in three steps and a brace.
    package static let item = #"""
    {"frame":"graph","skeleton":{"shape":"tree","nodes":["f(3)","f(2)","f(1)","f(1)","f(0)"],"edges":[[0,1],[0,2],[1,3],[1,4]]},"steps":[{"show":["n0"],"caption":"Start at f(3)."},{"show":["e0","n1","e1","n2"],"caption":"It asks for f(2) and f(1)."},{"show":["e2","n3","e3","n4"],"caption":"f(2) asks again."}],"callouts":[{"kind":"brace","of":["n3","n4"],"label":"base cases","step":3}]}
    """#
    /// The same item with a callout on a node it does not have: refused after its steps were drawn.
    package static let refused = item.replacingOccurrences(of: #""of":["n3","n4"]"#, with: #""of":["n3","n9"]"#)
    package static let table = #"""
    {"frame":"grid","skeleton":{"cols":3,"rows":3,"cells":["","stack","queue","takes","newest","oldest","used for","undo","printing"]},"steps":[{"show":["n1","n2"],"caption":"Two ways to hold things that are waiting."},{"show":["n3","n4","n5"],"caption":"They differ only in which one comes out next."},{"show":["n6","n7","n8"],"caption":"That one difference decides what each is good for."}],"callouts":[]}
    """#
    package static let sequence = #"""
    {"frame":"grid","skeleton":{"lanes":["browser","server","database"],"messages":[{"from":0,"to":1,"label":"password"},{"from":1,"to":2,"label":"find user"},{"from":2,"to":1,"label":"stored hash"},{"from":1,"to":1,"label":"compare"},{"from":1,"to":0,"label":"session"}]},"steps":[{"show":["n0","n1","e0"],"caption":"The browser sends the password to the server."},{"show":["n2","e1","e2"],"caption":"The server fetches what it stored, never the password itself."},{"show":["e3","e4"],"caption":"If they match, a session comes back."}],"callouts":[]}
    """#
    package static let axes = #"""
    {"frame":"axes","skeleton":{"x":"items n","y":"work","curves":[{"kind":"line","params":[0,0.35],"points":[]},{"kind":"parabola","params":[0,0,0.95],"points":[]}],"points":[{"x":0.37,"y":0.13,"label":"cross"}],"regions":[{"x0":0.37,"x1":1,"under":1,"label":"too slow"}]},"steps":[{"show":["c0"],"caption":"Linear work grows in step with the input."},{"show":["c1","n0"],"caption":"Quadratic work starts lower, then overtakes it."},{"show":["r0"],"caption":"Past that point the quadratic method costs more every time."}],"callouts":[{"kind":"note","of":["c0"],"label":"n","step":1},{"kind":"note","of":["c1"],"label":"n^2","step":2}]}
    """#
    /// Marks on handwriting: needs a request that carries clusters 1 and 2.
    package static let marks = #"""
    {"frame":"canvas_anchor","skeleton":{"marks":[1,2]},"steps":[{"show":["m1"],"caption":"Start here."},{"show":["m2"],"caption":"This one is the slip."}],"callouts":[{"kind":"circle","of":["m1"],"label":"","step":1},{"kind":"strike","of":["m2"],"label":"","step":2},{"kind":"note","of":["m2"],"label":"4","step":2}]}
    """#
}

/// Where a sketch's bytes come from: a canned item now, the engine's reader session once slice 2 is in.
@MainActor package protocol SketchSource: AnyObject {
    /// Feeds the item to `stage` as it arrives, handing each batch of events to `deliver`, and returns when the item is whole or refused.
    func run(_ stage: SketchStage, deliver: @escaping @MainActor ([SketchEvent]) -> Void) async
}

/// A canned item fed in small chunks with a pause between them, as a stream would arrive.
@MainActor package final class CannedSketchSource: SketchSource {
    let bytes: Data, chunk: Int, delay: Duration
    package init(_ item: String, chunk: Int = 24, delayMs: Int = 30) { bytes = Data(item.utf8); self.chunk = max(1, chunk); delay = .milliseconds(delayMs) }
    package func run(_ stage: SketchStage, deliver: @escaping @MainActor ([SketchEvent]) -> Void) async {
        var at = 0
        while at < bytes.count, stage.refusal == nil {
            if Task.isCancelled { return }
            let end = min(bytes.count, at + chunk)
            deliver(stage.feed(bytes.subdata(in: at..<end)))
            at = end
            try? await Task.sleep(for: delay)
        }
        if stage.refusal == nil { deliver(stage.finish()) }
    }
}

/// One sketch from its bytes to the one command that stores it (M1). The core's `InkSketcher` reads, lays out and pens the item;
/// its strokes are staged here and stored only when the item is whole. A refusal drops them all.
@MainActor package final class SketchStage {
    package let request: SketchRequest
    /// The ID the sketch's record will be stored under.
    package let recordID = newId()
    /// Fed here for a canned item, or by the engine through `CoreInkReader`; its events are then staged with `take`.
    package let sketcher: InkSketcher
    package private(set) var bounds: SketchRect?
    package private(set) var strokes: [SketchStroke] = []
    package private(set) var record: CompanionBody?
    package private(set) var refusal: String?
    package init(request: SketchRequest) throws { self.request = request; sketcher = try InkSketcher(request: request) }

    package func feed(_ bytes: Data) -> [SketchEvent] { take(sketcher.feed(bytes: bytes)) }
    package func finish() -> [SketchEvent] { take(sketcher.finish()) }
    package func take(_ events: [SketchEvent]) -> [SketchEvent] {
        for event in events {
            switch event {
            case .skeletonReady(let b): bounds = b
            case .step(_, _, let s), .callout(_, let s): strokes += s
            case .done(let s, let r): strokes += s; record = r
            case .refused(let reason): strokes = []; record = nil; refusal = reason
            }
        }
        return events
    }

    /// What is kept once the item is whole; nil before, or after a refusal.
    package var staged: StagedSketch? {
        guard let record, refusal == nil else { return nil }
        return StagedSketch(anchorID: request.anchorId, recordID: recordID, strokes: strokes, record: record)
    }
}

/// The core's reader behind the engine's `InkReader`: the engine feeds it the ink model's bytes on its own actor, and each event carries
/// the core's `SketchEvent` (with its strokes) back to the app untouched.
package struct CoreInkReader: InkReader {
    let sketcher: InkSketcher
    package init(_ sketcher: InkSketcher) { self.sketcher = sketcher }
    package func feed(_ bytes: Data) -> [SyncrCompanion.InkEvent] { sketcher.feed(bytes: bytes).map(Self.event) }
    package func finish() -> [SyncrCompanion.InkEvent] { sketcher.finish().map(Self.event) }
    static func event(_ e: SketchEvent) -> SyncrCompanion.InkEvent {
        let kind: SyncrCompanion.InkEvent.Kind = switch e {
        case .skeletonReady: .skeletonReady
        case .step: .step
        case .callout: .callout
        case .done: .done
        case .refused(let reason): .refused(reason)
        }
        return SyncrCompanion.InkEvent(kind, payload: e)
    }
    /// What the engine needs to draw into `sketcher`: the core's frozen prompt and schema, unchanged, and this reader.
    package static func support(_ sketcher: InkSketcher) -> InkSupport {
        InkSupport(prompt: inkPrompt().bytes, schema: inkSchema().bytes, reader: { _ in CoreInkReader(sketcher) })
    }
}

/// A whole sketch, ready to store.
package struct StagedSketch: Sendable {
    package let anchorID: String, recordID: String
    package let strokes: [SketchStroke]
    package let record: CompanionBody
    /// The whole sketch in one `Marks` command, so one undo takes it back: its anchor on the passage, every stroke, then the record.
    package func command(block: TextBlockView, span: ByteSpan, sheet: SheetView) -> Command {
        command(target: .text(blockId: block.id, start: UInt32(span.start), end: UInt32(span.end), detached: false), after: [block.head.operationId], sheet: sheet)
    }
    func command(target: AnchorTarget, after: [String], sheet: SheetView) -> Command {
        var mutations: [MarkMutation] = [.setCompanionItem(mutation: CompanionMutation(id: anchorID, base: .absent, tombstone: false,
            body: .anchor(target: target)))]
        mutations += strokes.map { .addStroke(markId: $0.markId, sheetId: sheet.id, samples: $0.samples, brush: $0.brush) }
        mutations.append(.setCompanionItem(mutation: CompanionMutation(id: recordID, base: .absent, tombstone: false, body: record)))
        return Command(operationId: newId(), dependencies: after + [sheet.creationOperationId], body: .marks(mutations: mutations))
    }
}

extension CompanionStore {
    /// Stores a finished sketch as the companion, if the passage still reads as it did when it was asked. Returns whether it did.
    @discardableResult
    package static func storeSketch(_ sketch: StagedSketch, span: ByteSpan, expectedText: String, note: Note) throws -> Bool {
        let s = try note.snapshot()
        guard settings(s).mode != .off, let block = s.textBlocks.first(where: { $0.role == .document && !$0.tombstone }),
              block.text == expectedText, let sheet = s.sheets.first else { return false }
        _ = try note.submitAgent(command: sketch.command(block: block, span: span, sheet: sheet))
        return true
    }
    /// Stores marks on handwriting, hung from the place on the canvas that was chosen, if every stroke of the picture's clusters is
    /// still as it was. Returns whether it did.
    @discardableResult
    package static func storeMarks(_ sketch: StagedSketch, over crop: TaggedCrop, note: Note) throws -> Bool {
        let s = try note.snapshot()
        let now = Dictionary(s.strokes.filter { !$0.tombstone }.map { ($0.id, $0.head.operationId) }, uniquingKeysWith: { a, _ in a })
        guard settings(s).mode != .off, let sheet = s.sheets.first(where: { $0.id == crop.sheetID }),
              crop.clusters.flatMap(\.strokes).allSatisfy({ now[$0] != nil && now[$0] == crop.heads[$0] }) else { return false }
        let box = crop.chosen
        _ = try note.submitAgent(command: sketch.command(target: .canvas(sheetId: sheet.id, x: Double(box.minX), y: Double(box.minY), width: Double(box.width), height: Double(box.height)),
                                                         after: [], sheet: sheet))
        return true
    }
    /// Removes a sketch as the owner, in one undoable step: its strokes still in the note, then the record.
    package static func removeSketch(_ id: String, note: Note) throws {
        let s = try note.snapshot()
        guard let item = s.companionItems.first(where: { $0.id == id && !$0.tombstone }), case .sketch(let anchorID, _, _, _, _, let parts, _) = item.body,
              let anchor = s.companionItems.first(where: { $0.id == anchorID }) else { return }
        let named = Set(parts.flatMap(\.strokes))
        let strokes = s.strokes.filter { named.contains($0.id) && !$0.tombstone }
        var mutations: [MarkMutation] = strokes.map { .deleteStroke(markId: $0.id, base: .operation(operationId: $0.head.operationId)) }
        mutations.append(.setCompanionItem(mutation: CompanionMutation(id: id, base: .operation(operationId: item.head.operationId), tombstone: true, body: item.body)))
        _ = try note.submit(command: Command(operationId: newId(), dependencies: [item.head.operationId, anchor.head.operationId] + strokes.map(\.head.operationId), body: .marks(mutations: mutations)))
    }
}

/// One stroke as the pen plays it: SYNS samples (times from 0) drawn through `transform`, after `delayMs` off the paper.
package struct PenStroke: Sendable {
    package let id: String
    package let samples: Data
    package let channels: SampleChannels
    package let brush: Brush
    package let transform: Affine
    package let delayMs: Double
    package var durationMs: Double { Double(channels.elapsedMs.last ?? 0) }
    package func point(_ i: Int) -> CGPoint {
        let x = Double(channels.x[i]), y = Double(channels.y[i]), m = transform
        return CGPoint(x: m.a * x + m.c * y + m.tx, y: m.b * x + m.d * y + m.ty)
    }
    package var start: CGPoint { point(0) }
    package var end: CGPoint { point(channels.x.count - 1) }
    package init?(id: String, samples: Data, brush: Brush, transform: Affine, delayMs: Double) {
        guard let channels = try? decodeSamples(blob: samples), !channels.x.isEmpty, channels.x.count == channels.y.count else { return nil }
        self.id = id; self.samples = samples; self.channels = channels; self.brush = brush; self.transform = transform; self.delayMs = delayMs
    }
    /// A copy with another pause before it.
    package func waiting(_ ms: Double) -> PenStroke { PenStroke(id: id, samples: samples, brush: brush, transform: transform, delayMs: ms)! }
    /// How many samples are down `ms` into the stroke (at least one).
    package func drawn(at ms: Double) -> Int { max(1, channels.elapsedMs.firstIndex { Double($0) > ms } ?? channels.elapsedMs.count) }
}

/// When each stroke of a sketch is drawn (M2): one after another, each at its own sample times and after the pause the core gave it.
/// A stroke that has not arrived holds the pen where it is; when it comes, its pause starts then. Times in ms on the pen's own clock.
package struct SketchTimeline: Equatable {
    package struct Entry: Equatable { package let delay: Double, duration: Double, start: Double }
    package enum Pen: Equatable {
        /// Off the paper with nothing to draw: `after` strokes are down.
        case waiting(after: Int)
        /// Travelling to stroke `index`, `fraction` of the way.
        case lifting(index: Int, fraction: Double)
        /// `ms` into stroke `index`.
        case drawing(index: Int, ms: Double)
    }
    package private(set) var entries: [Entry] = []
    package init() {}
    package var end: Double { entries.last.map { $0.start + $0.delay + $0.duration } ?? 0 }
    package mutating func append(delay: Double, duration: Double, now: Double) {
        entries.append(Entry(delay: delay, duration: duration, start: entries.isEmpty ? now : max(end, now)))
    }
    /// What the pen is doing at `t`, and how many strokes are whole.
    package func at(_ t: Double) -> (done: Int, pen: Pen) {
        for (i, e) in entries.enumerated() {
            if t < e.start { return (i, .waiting(after: i)) }
            if t < e.start + e.delay { return (i, .lifting(index: i, fraction: (t - e.start) / e.delay)) }
            if t < e.start + e.delay + e.duration { return (i, .drawing(index: i, ms: t - e.start - e.delay)) }
        }
        return (entries.count, .waiting(after: entries.count))
    }
}

package enum SketchReplay {
    /// A stored sketch's strokes in playing order (M6): steps, their parts, their strokes, skipping what was erased, with the core's
    /// pauses worked out again from where each stroke now starts. `stroke` reads a stroke still in the note (nil when erased).
    package static func strokes(_ record: CompanionBody, stroke: (String) -> (samples: Data, brush: Brush, transform: Affine)?) -> [PenStroke] {
        guard case .sketch(_, _, _, _, _, let parts, let steps) = record else { return [] }
        var out: [PenStroke] = []
        for step in steps {
            for (n, index) in step.parts.enumerated() where Int(index) < parts.count {
                let part = parts[Int(index)]
                for (i, id) in part.strokes.enumerated() {
                    guard let s = stroke(id), let pen = PenStroke(id: id, samples: s.samples, brush: s.brush, transform: s.transform, delayMs: 0) else { continue }
                    guard let last = out.last else { out.append(pen); continue }
                    let ms = inkPauseMs(fromX: Float(last.end.x), fromY: Float(last.end.y), toX: Float(pen.start.x), toY: Float(pen.start.y),
                                        sameLabel: part.kind == .label && i > 0, newStep: n == 0 && i == 0)
                    out.append(pen.waiting(Double(ms)))
                }
            }
        }
        return out
    }
}
