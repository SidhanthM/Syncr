import Foundation
import SyncrCore
import SyncrCompanion

// Companion ink on the Mac (slice 3): a sketch from its bytes to strokes in the note, without AppKit, so the checks run it whole.

/// Made-up drawings, in the core's language, for the checks and the debug control.
package enum CannedSketch {
    /// A tree told in three stages.
    package static let diagram = """
    SAY Start at f(3).
    T 500 40 28 f(3)
    O 500 40 62 34
    SAY It asks for f(2) and f(1).
    L 468 72 330 160
    L 532 72 670 160
    T 320 200 28 f(2)
    T 680 200 28 f(1)
    SAY f(2) asks again.
    L 290 232 240 320
    L 350 232 400 320
    T 230 360 28 f(1)
    T 410 360 28 f(0)

    """
    /// A thing, with curves, an oval and a dot.
    package static let thing = """
    SAY A kite on its string.
    L 500 20 700 200 500 420 300 200 500 20
    L 500 20 500 420
    C 500 420 560 480 480 520 540 560 600 600 500 620 520 700
    O 500 200 12 12
    D 520 705

    """
    /// Marks on handwriting: needs a request that carries clusters 1 and 2.
    package static let marks = """
    SAY Start here.
    AT 1
    O 30 45 45 60
    SAY This one is the slip.
    AT 2
    L 0 100 60 100
    T 30 -40 34 4

    """
    /// The model's refusal.
    package static let refused = "NONE\n"
}

/// Where a sketch's bytes come from: a canned drawing in the engine's place.
@MainActor package protocol SketchSource: AnyObject {
    /// Feeds the drawing to `stage` as it arrives, handing each batch of events to `deliver`, and returns when it is whole or refused.
    /// `restart`: it is being made again from the start; what was delivered is to be dropped.
    func run(_ stage: SketchStage, deliver: @escaping @MainActor ([SketchEvent]) -> Void, restart: @escaping @MainActor () -> Void) async
}

/// A canned drawing fed in small chunks with a pause between them, as a stream would arrive.
@MainActor package final class CannedSketchSource: SketchSource {
    let bytes: Data, chunk: Int, delay: Duration
    /// Starts over, once, as soon as this many strokes have been given: a stalled request that is made again.
    let restartAfter: Int?
    package init(_ lines: String, chunk: Int = 24, delayMs: Int = 30, restartAfter: Int? = nil) {
        bytes = Data(lines.utf8); self.chunk = max(1, chunk); delay = .milliseconds(delayMs); self.restartAfter = restartAfter
    }
    package func run(_ stage: SketchStage, deliver: @escaping @MainActor ([SketchEvent]) -> Void, restart: @escaping @MainActor () -> Void) async {
        var at = 0, again = restartAfter
        while at < bytes.count, stage.refusal == nil {
            if Task.isCancelled { return }
            let end = min(bytes.count, at + chunk)
            deliver(stage.feed(bytes.subdata(in: at..<end)))
            at = end
            try? await Task.sleep(for: delay)
            if let strokes = again, stage.strokes.count >= strokes { again = nil; at = 0; restart() }
        }
        if stage.refusal == nil { deliver(stage.finish()) }
    }
}

/// One sketch from its bytes to the one command that stores it (M1). The core's `InkSketcher` reads and pens the drawing;
/// its strokes are staged here and stored only when the drawing is whole. A refusal drops them all.
@MainActor package final class SketchStage {
    package let request: SketchRequest
    /// The ID the sketch's record will be stored under.
    package let recordID = newId()
    /// Reads a canned drawing. The engine's bytes have readers of their own (`CoreInkReader`), whose events are staged with `take`.
    package private(set) var sketcher: InkSketcher
    package private(set) var bounds: SketchRect?
    /// What has arrived, in the drawing language: what a redirect changes.
    package private(set) var lines: [String] = []
    package private(set) var strokes: [SketchStroke] = []
    package private(set) var record: CompanionBody?
    package private(set) var refusal: String?
    package init(request: SketchRequest) throws { self.request = request; sketcher = try InkSketcher(request: request) }

    /// The drawing is being made again: nothing given so far is kept, and it is read from its first byte.
    package func restart() throws {
        sketcher = try InkSketcher(request: request)
        bounds = nil; lines = []; strokes = []; record = nil; refusal = nil
    }
    package func feed(_ bytes: Data) -> [SketchEvent] { take(sketcher.feed(bytes: bytes)) }
    package func finish() -> [SketchEvent] { take(sketcher.finish()) }
    package func take(_ events: [SketchEvent]) -> [SketchEvent] {
        for event in events {
            switch event {
            case .say(_, let caption): lines.append("SAY " + caption)
            case .drawn(let line, let s): lines.append(line); strokes += s
            case .room(let b): bounds = b
            case .done(let r): record = r
            case .refused(let reason): strokes = []; record = nil; refusal = reason
            }
        }
        return events
    }

    /// What is kept once the drawing is whole; nil before, or after a refusal.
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
        case .say: .say
        case .drawn: .drawn
        case .room: .room
        case .done: .done
        case .refused(let reason): .refused(reason)
        }
        return SyncrCompanion.InkEvent(kind, payload: e)
    }
    /// What the engine needs to draw where `request` says: the core's prompt, its builder of the user message, and a new reader
    /// for each attempt, since a used one cannot read a drawing from the start.
    package static func support(_ request: SketchRequest) -> InkSupport {
        InkSupport(prompt: inkPrompt(), queryBuilder: { try query($0, request) },
                   reader: { _ in CoreInkReader(try InkSketcher(request: request)) })
    }
    private static func query(_ q: SketchQueryRequest, _ request: SketchRequest) throws -> (context: String, changed: String) {
        let built = try buildSketchQuery(input: SketchQueryInput(
            title: q.title, markdown: q.markdown, selectionStart: UInt32(q.selection?.start ?? 0), selectionEnd: UInt32(q.selection?.end ?? 0),
            instruction: q.instruction, earlier: q.earlier), request: request)
        return (built.context, built.changed)
    }
}

/// A whole sketch, ready to store.
package struct StagedSketch: Sendable {
    package let anchorID: String, recordID: String
    package let strokes: [SketchStroke]
    package let record: CompanionBody
    /// The head of the anchor the answer's words already stand on; nil when the drawing brings its own.
    var joins: String?
    /// The same drawing on the anchor of the words it follows: one answer, one anchor.
    package func onto(_ anchor: CompanionItemView) -> StagedSketch {
        guard case .sketch(_, let lines, let seed, let x, let y, let pinned, let edits) = record else { return self }
        return StagedSketch(anchorID: anchor.id, recordID: recordID, strokes: strokes,
                            record: .sketch(anchorId: anchor.id, lines: lines, seed: seed, offsetX: x, offsetY: y, pinned: pinned, edits: edits), joins: anchor.head.operationId)
    }
    /// The whole parametric sketch in one `Marks` command (2 companion items, zero `AddStroke` rows), so one undo takes it back.
    package func command(block: TextBlockView, span: ByteSpan, sheet: SheetView, began: Began? = nil) -> Command {
        command(anchor: CompanionStore.anchorMutations(anchorID, .text(blockId: block.id, start: UInt32(span.start), end: UInt32(span.end), detached: false), began: began), after: [block.head.operationId], sheet: sheet)
    }
    func command(anchor: [CompanionMutation], after: [String], sheet: SheetView) -> Command {
        let record = CompanionMutation(id: recordID, base: .absent, tombstone: false, body: record)
        // A drawing that joins words stands on their anchor.
        let mutations = ((joins == nil ? anchor : []) + [record]).map { MarkMutation.setCompanionItem(mutation: $0) }
        return Command(operationId: newId(), dependencies: after + [sheet.creationOperationId] + (joins.map { [$0] } ?? []), body: .marks(mutations: mutations))
    }
}

extension CompanionStore {
    /// Stores a finished sketch as the companion, if the passage still reads as it did when it was asked. Returns whether it did.
    @discardableResult
    package static func storeSketch(_ sketch: StagedSketch, span: ByteSpan, expectedText: String, note: Note, began: Began? = nil) throws -> Bool {
        let s = try note.snapshot()
        guard settings(s).mode != .off, let block = s.textBlocks.first(where: { $0.role == .document && !$0.tombstone }),
              let here = moved(span, from: expectedText, to: block.text), let sheet = s.sheets.first else { return false }
        _ = try note.submitAgent(command: sketch.command(block: block, span: here, sheet: sheet, began: began))
        return true
    }
    /// Stores marks on handwriting, hung from the place on the canvas that was chosen, if every stroke of the picture's clusters is
    /// still as it was. Returns whether it did.
    @discardableResult
    package static func storeMarks(_ sketch: StagedSketch, over crop: TaggedCrop, note: Note, began: Began? = nil) throws -> Bool {
        let s = try note.snapshot()
        let now = Dictionary(s.strokes.filter { !$0.tombstone }.map { ($0.id, $0.head.operationId) }, uniquingKeysWith: { a, _ in a })
        guard settings(s).mode != .off, let sheet = s.sheets.first(where: { $0.id == crop.sheetID }),
              crop.clusters.flatMap(\.strokes).allSatisfy({ now[$0] != nil && now[$0] == crop.heads[$0] }) else { return false }
        let box = crop.chosen
        // Marks stay on the handwriting, so nothing of them arrives folded.
        let anchor = CompanionMutation(id: sketch.anchorID, base: .absent, tombstone: false, body: .anchor(target: .canvas(sheetId: sheet.id, x: Double(box.minX), y: Double(box.minY), width: Double(box.width), height: Double(box.height)), began: began))
        _ = try note.submitAgent(command: sketch.command(anchor: [anchor], after: [], sheet: sheet))
        return true
    }
    /// x: takes a whole answer out as the owner, whoever began it, in one step Undo brings back. An answer is everything on one anchor:
    /// the words and their replies, and the drawing.
    package static func removeAnswer(_ anchor: String, note: Note) throws {
        let s = try note.snapshot()
        let live = s.companionItems.filter { !$0.tombstone }
        let threads = live.filter { if case .marginNote(anchor, _, _, _, _, _) = $0.body { return true }; return false }
        let roots = Set(threads.map(\.id))
        let messages = live.filter { if case .threadMessage(let thread, _, _, _, _) = $0.body { return roots.contains(thread) }; return false }
        let drawings = live.filter { if case .sketch(anchor, _, _, _, _, _, _) = $0.body { return true }; return false }
        // Each goes while what it hangs from is still there: the replies, the thread and the drawing, then the anchor.
        let gone = messages + threads + drawings + live.filter { $0.id == anchor }
        guard !gone.isEmpty else { return }
        let under = s.textBlocks.filter { $0.role == .document && !$0.tombstone }.map(\.head.operationId) + s.sheets.map(\.creationOperationId)
        _ = try note.submit(command: Command(operationId: newId(), dependencies: Set(gone.map(\.head.operationId) + under).sorted(), body: .marks(mutations: gone.map {
            .setCompanionItem(mutation: CompanionMutation(id: $0.id, base: .operation(operationId: $0.head.operationId), tombstone: true, body: $0.body))
        })))
    }
}

/// The strokes of sketches as ink an edit can work on, under the IDs the drawing shows them by. A sketch is stored as its recipe, so no
/// stroke command can name one: `commands` writes an edit of one into the sketch's record, and it stays one companion item.
package struct SketchInk {
    /// To be read beside the note's own strokes, with their samples.
    package private(set) var strokes: [StrokeView] = []
    package private(set) var samples: [String: Data] = [:]
    private var sketches: [(item: CompanionItemView, anchorHead: String, place: CGPoint, drawn: [(id: String, stroke: SketchStroke)])] = []

    /// `item:index`, or `item:index.piece` for what the eraser left of a stroke.
    static func id(_ item: String, _ s: SketchStroke) -> String { "\(item):\(s.index)" + (s.piece.map { ".\($0)" } ?? "") }

    /// The sketches that `ids` name strokes of, drawn where `places` has each one.
    package init(_ snapshot: NoteSnapshot, ids: Set<String>, places: [String: CGPoint]) throws {
        guard let sheet = snapshot.sheets.first else { return }
        let named = Set(ids.compactMap { id in id.firstIndex(of: ":").map { String(id[..<$0]) } })
        for item in snapshot.companionItems where named.contains(item.id) && !item.tombstone {
            guard case .sketch(let anchorID, _, _, _, _, _, _) = item.body,
                  let anchor = snapshot.companionItems.first(where: { $0.id == anchorID }) else { continue }
            let place = places[item.id] ?? .zero
            let synth = try synthesizeSketch(body: item.body, columnX: Float(place.x), anchorY: Float(place.y))
            let drawn = synth.strokes.map { (id: Self.id(item.id, $0), stroke: $0) }
            for (id, s) in drawn {
                strokes.append(StrokeView(id: id, sheetId: sheet.id, authorId: item.authorId, head: item.head, transform: InkAffine.identity, brush: s.brush, tombstone: false))
                samples[id] = s.samples
            }
            sketches.append((item, anchor.head.operationId, place, drawn))
        }
    }

    /// The one command for an edit (none for an empty one): stroke changes as they are, and for each sketch with an edited stroke one
    /// change to its record. A sketch left drawing nothing is removed.
    package func commands(_ mutations: [MarkMutation], after: Set<String>) throws -> [Command] {
        var out: [MarkMutation] = [], edits: [String: MarkMutation] = [:], deps = after
        for m in mutations {
            switch m {
            case .deleteStroke(let id, _) where samples[id] != nil: edits[id] = m
            case .transformStroke(let id, _, _) where samples[id] != nil: edits[id] = m
            case .restyleStroke(let id, _, _) where samples[id] != nil: edits[id] = m
            default: out.append(m)
            }
        }
        for sketch in sketches {
            var changes: [SketchChange] = []
            for (id, s) in sketch.drawn {
                switch edits[id] {
                case .deleteStroke: changes.append(.replace(index: s.index, piece: s.piece, pieces: []))
                case .restyleStroke(_, _, let brush): changes.append(.restyle(index: s.index, piece: s.piece, brush: brush))
                case .transformStroke(_, _, let m):
                    changes.append(.transform(index: s.index, piece: s.piece, transform: m))
                    // A sketch's transform moves the line but does not widen it: a resize steps between the three brush sizes.
                    var brush = s.brush
                    brush.size = Thickness.sizeFor(brush.size, Float(abs(m.a * m.d - m.b * m.c).squareRoot()))
                    if brush != s.brush { changes.append(.restyle(index: s.index, piece: s.piece, brush: brush)) }
                default: break
                }
            }
            if changes.isEmpty { continue }
            let x = Float(sketch.place.x), y = Float(sketch.place.y), item = sketch.item
            let body = try editSketch(body: item.body, columnX: x, anchorY: y, changes: changes)
            let empty = try synthesizeSketch(body: body, columnX: x, anchorY: y).strokes.isEmpty
            out.append(.setCompanionItem(mutation: CompanionMutation(id: item.id, base: .operation(operationId: item.head.operationId), tombstone: empty, body: empty ? item.body : body)))
            deps.formUnion([item.head.operationId, sketch.anchorHead])
        }
        if out.isEmpty { return [] }
        return [Command(operationId: newId(), dependencies: deps.sorted(), body: .marks(mutations: out))]
    }
}

/// One stroke as the pen plays it: SYNS samples (times from 0) drawn through `transform`, by the hand of its `lane`, after `delayMs`
/// off the paper, as part of `step`.
package struct PenStroke: Sendable {
    package let id: String
    package let samples: Data
    package let channels: SampleChannels
    package let brush: Brush
    package let transform: Affine
    package let lane: UInt32, step: UInt32
    package var delayMs: UInt32
    package var durationMs: Double { Double(channels.elapsedMs.last ?? 0) }
    package func point(_ i: Int) -> CGPoint {
        let x = Double(channels.x[i]), y = Double(channels.y[i]), m = transform
        return CGPoint(x: m.a * x + m.c * y + m.tx, y: m.b * x + m.d * y + m.ty)
    }
    package var start: CGPoint { point(0) }
    package var end: CGPoint { point(channels.x.count - 1) }
    package init?(_ s: SketchStroke, transform: Affine) {
        guard let channels = try? decodeSamples(blob: s.samples), !channels.x.isEmpty, channels.x.count == channels.y.count else { return nil }
        id = s.markId; samples = s.samples; self.channels = channels; brush = s.brush; self.transform = transform
        lane = s.lane; step = s.step; delayMs = s.delayMs
    }
    /// How many samples are down `ms` into the stroke (at least one).
    package func drawn(at ms: Double) -> Int { max(1, channels.elapsedMs.firstIndex { Double($0) > ms } ?? channels.elapsedMs.count) }
}

/// When each stroke of a sketch is drawn (M2). The core says when each stroke's pause begins (`sketchStarts`): the strokes of one
/// hand follow each other, and several hands draw at once. Times in ms on the pen's own clock.
package struct SketchTimeline {
    /// Where one stroke is at a time: not begun, the hand on its way to it, partly down, or whole.
    package enum State: Equatable { case waiting, lifting(fraction: Double), drawing(ms: Double), done }
    /// The hands that share the drawing.
    package let pens: UInt32
    private var beats: [SketchBeat] = []
    package private(set) var starts: [Double] = []
    /// When the last stroke given so far is whole.
    package private(set) var end: Double = 0
    package init(pens: UInt32 = sketchPens()) { self.pens = max(1, pens) }
    /// Strokes that arrived at `now`. None of them starts before that, and earlier starts do not move.
    package mutating func append(_ strokes: [PenStroke], now: Double) {
        beats += strokes.map { SketchBeat(lane: $0.lane, step: $0.step, delayMs: $0.delayMs, durationMs: UInt32($0.durationMs), arrivedMs: UInt32(now.rounded(.up))) }
        starts = sketchStarts(beats: beats, pens: pens).map(Double.init)
        end = zip(starts, beats).map { $0 + Double($1.delayMs) + Double($1.durationMs) }.max() ?? 0
    }
    /// Which hand draws stroke `i`.
    package func hand(_ i: Int) -> Int { Int(beats[i].lane % pens) }
    package func at(_ i: Int, _ t: Double) -> State {
        let delay = Double(beats[i].delayMs), into = t - starts[i]
        if into < 0 { return .waiting }
        if into < delay { return .lifting(fraction: into / delay) }
        if into < delay + Double(beats[i].durationMs) { return .drawing(ms: into - delay) }
        return .done
    }
}

package enum SketchReplay {
    /// Synthesizes a stored parametric sketch's strokes in playing order at `(place.x, place.y)`, with zero SQLite reads.
    package static func strokes(_ record: CompanionBody, at place: CGPoint) -> [PenStroke] {
        guard let synth = try? synthesizeSketch(body: record, columnX: Float(place.x), anchorY: Float(place.y)) else { return [] }
        return synth.strokes.compactMap { PenStroke($0, transform: InkAffine.identity) }
    }
}
