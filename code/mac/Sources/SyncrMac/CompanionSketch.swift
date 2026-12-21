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
    /// An explicit refusal item.
    package static let refused = #"{"frame":"none","skeleton":null,"steps":[],"callouts":[]}"#
    package static let table = #"""
    {"frame":"grid","skeleton":{"cols":3,"rows":3,"cells":["","stack","queue","takes","newest","oldest","used for","undo","printing"]},"steps":[{"show":["n1","n2"],"caption":"Two ways to hold things that are waiting."},{"show":["n3","n4","n5"],"caption":"They differ only in which one comes out next."},{"show":["n6","n7","n8"],"caption":"That one difference decides what each is good for."}],"callouts":[]}
    """#
    package static let sequence = #"""
    {"frame":"grid","skeleton":{"lanes":["browser","server","database"],"messages":[{"from":0,"to":1,"label":"password"},{"from":1,"to":2,"label":"find user"},{"from":2,"to":1,"label":"stored hash"},{"from":1,"to":1,"label":"compare"},{"from":1,"to":0,"label":"session"}]},"steps":[{"show":["n0","n1","e0"],"caption":"The browser sends the password to the server."},{"show":["n2","e1","e2"],"caption":"The server fetches what it stored, never the password itself."},{"show":["e3","e4"],"caption":"If they match, a session comes back."}],"callouts":[]}
    """#
    package static let axes = #"""
    {"frame":"axes","skeleton":{"x":"items n","y":"work","curves":[{"kind":"line","params":[0,0.35],"points":[]},{"kind":"parabola","params":[0,0,0.95],"points":[]}],"points":[{"x":0.37,"y":0.13,"label":"cross"}],"regions":[{"x0":0.37,"x1":1,"under":1,"label":"too slow"}]},"steps":[{"show":["c0"],"caption":"Linear work grows in step with the input."},{"show":["c1","n0"],"caption":"Quadratic work starts lower, then overtakes it."},{"show":["r0"],"caption":"Past that point the quadratic method costs more every time."}],"callouts":[{"kind":"note","of":["c0"],"label":"n","step":1},{"kind":"note","of":["c1"],"label":"n^2","step":2}]}
    """#
    /// A drawing of a thing, as a model wrote it.
    package static let freehand = #"""
    {"frame":"freehand","skeleton":{"parts":["head and body","long tail","legs","dewlap","dorsal crest","eye and cheek"]},"steps":[{"show":["p0","p1"],"caption":"Heavy body tapering into a long whip-like tail."},{"show":["p2"],"caption":"Sturdy splayed legs with long clawed toes."},{"show":["p3","p4"],"caption":"Signature throat dewlap and spiky dorsal crest."},{"show":["p5"],"caption":"Eye, mouth, and large round subtympanic cheek scale."}],"strokes":[{"part":0,"pts":[24,42,15,41,9,37,7,33,9,29,15,26,22,26,28,30,38,32,50,34,62,40,68,46]},{"part":0,"pts":[24,42,30,45,35,47,48,50,58,49,66,49]},{"part":1,"pts":[68,46,78,53,88,61,93,69,92,76,84,82,72,85,58,85,46,83,58,87,73,88,86,85,95,78,96,68,90,59,78,50,66,49]},{"part":1,"pts":[74,50,72,53]},{"part":1,"pts":[82,56,79,59]},{"part":1,"pts":[89,63,86,66]},{"part":1,"pts":[93,72,89,73]},{"part":2,"pts":[30,43,27,53,22,60,16,62]},{"part":2,"pts":[22,60,18,65]},{"part":2,"pts":[22,60,23,66]},{"part":2,"pts":[25,60,28,64]},{"part":2,"pts":[25,60,31,52,35,46]},{"part":2,"pts":[54,47,50,56,43,63,37,64]},{"part":2,"pts":[43,63,39,68]},{"part":2,"pts":[43,63,44,69]},{"part":2,"pts":[46,63,49,67]},{"part":2,"pts":[46,63,54,56,60,48]},{"part":3,"pts":[12,39,13,46,16,52,21,54,25,51,27,44]},{"part":3,"pts":[12,42,10,44,13,46,11,49,15,50,14,53,18,53]},{"part":4,"pts":[24,27,25,21,27,28,29,21,31,29,34,22,36,30,39,23,41,31,44,25,46,32,49,26,51,34,54,29,56,36,59,32,61,39,64,36,66,43]},{"part":5,"pts":[7,34,13,35,19,35]},{"part":5,"pts":[14,30,16,29,18,30,18,32,16,33,14,32,14,30]},{"part":5,"pts":[16,31,16,32]},{"part":5,"pts":[21,35,23,34,25,35,26,37,25,39,23,40,21,39,20,37,21,35]}]}
    """#
    /// Marks on handwriting: needs a request that carries clusters 1 and 2.
    package static let marks = #"""
    {"frame":"canvas_anchor","skeleton":{"marks":[1,2]},"steps":[{"show":["m1"],"caption":"Start here."},{"show":["m2"],"caption":"This one is the slip."}],"callouts":[{"kind":"circle","of":["m1"],"label":"","step":1},{"kind":"strike","of":["m2"],"label":"","step":2},{"kind":"note","of":["m2"],"label":"4","step":2}]}
    """#
}

/// Where a sketch's bytes come from: a canned item now, the engine's reader session once slice 2 is in.
@MainActor package protocol SketchSource: AnyObject {
    /// Feeds the item to `stage` as it arrives, handing each batch of events to `deliver`, and returns when the item is whole or refused.
    /// `restart`: the item is being made again from the start; what was delivered is to be dropped.
    func run(_ stage: SketchStage, deliver: @escaping @MainActor ([SketchEvent]) -> Void, restart: @escaping @MainActor () -> Void) async
}

/// A canned item fed in small chunks with a pause between them, as a stream would arrive.
@MainActor package final class CannedSketchSource: SketchSource {
    let bytes: Data, chunk: Int, delay: Duration
    /// Starts over, once, as soon as this many strokes have been given: a stalled request that is made again.
    let restartAfter: Int?
    package init(_ item: String, chunk: Int = 24, delayMs: Int = 30, restartAfter: Int? = nil) {
        bytes = Data(item.utf8); self.chunk = max(1, chunk); delay = .milliseconds(delayMs); self.restartAfter = restartAfter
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

/// One sketch from its bytes to the one command that stores it (M1). The core's `InkSketcher` reads, lays out and pens the item;
/// its strokes are staged here and stored only when the item is whole. A refusal drops them all.
@MainActor package final class SketchStage {
    package let request: SketchRequest
    /// The ID the sketch's record will be stored under.
    package let recordID = newId()
    /// Reads a canned item. The engine's bytes have readers of their own (`CoreInkReader`), whose events are staged with `take`.
    package private(set) var sketcher: InkSketcher
    package private(set) var bounds: SketchRect?
    package private(set) var strokes: [SketchStroke] = []
    package private(set) var record: CompanionBody?
    package private(set) var refusal: String?
    package init(request: SketchRequest) throws { self.request = request; sketcher = try InkSketcher(request: request) }

    /// The item is being made again: nothing given so far is kept, and it is read from its first byte.
    package func restart() throws {
        sketcher = try InkSketcher(request: request)
        bounds = nil; strokes = []; record = nil; refusal = nil
    }
    package func feed(_ bytes: Data) -> [SketchEvent] { take(sketcher.feed(bytes: bytes)) }
    package func finish() -> [SketchEvent] { take(sketcher.finish()) }
    package func take(_ events: [SketchEvent]) -> [SketchEvent] {
        for event in events {
            switch event {
            case .skeletonReady(let b): bounds = b
            case .step(_, _, let s), .callout(_, let s): strokes += s
            case .done(let s, let r): strokes += s; record = r
            case .refused(let reason): strokes = []; record = nil; refusal = reason
            case .header: break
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
        case .header: .header
        case .skeletonReady: .skeletonReady
        case .step: .step
        case .callout: .callout
        case .done: .done
        case .refused(let reason): .refused(reason)
        }
        return SyncrCompanion.InkEvent(kind, payload: e)
    }
    /// What the engine needs to draw where `request` says: the core's split diagram and marks prompts/schemas, its builder of the
    /// user message, and a new reader for each attempt, since a used one cannot read an item from the start.
    package static func support(_ request: SketchRequest) -> InkSupport {
        InkSupport(prompt: inkPrompt().bytes, schema: inkSchema().bytes,
                   marksPrompt: inkMarksPrompt().bytes, marksSchema: inkMarksSchema().bytes,
                   queryBuilder: { try query($0) },
                   reader: { _ in CoreInkReader(try InkSketcher(request: request)) })
    }
    private static func query(_ q: SketchQueryRequest) throws -> (context: String, changed: String) {
        let built = try buildSketchQuery(input: SketchQueryInput(
            title: q.title, markdown: q.markdown, selectionStart: UInt32(q.selection?.start ?? 0), selectionEnd: UInt32(q.selection?.end ?? 0),
            clusters: q.clusters.map { UInt32($0) }, instruction: q.instruction, preferredFrame: q.preferredFrame))
        return (built.context, built.changed)
    }
}

/// A whole sketch, ready to store.
package struct StagedSketch: Sendable {
    package let anchorID: String, recordID: String
    package let strokes: [SketchStroke]
    package let record: CompanionBody
    /// The whole parametric sketch in one `Marks` command (2 companion items, zero `AddStroke` rows), so one undo takes it back.
    package func command(block: TextBlockView, span: ByteSpan, sheet: SheetView) -> Command {
        command(target: .text(blockId: block.id, start: UInt32(span.start), end: UInt32(span.end), detached: false), after: [block.head.operationId], sheet: sheet)
    }
    func command(target: AnchorTarget, after: [String], sheet: SheetView) -> Command {
        let mutations: [MarkMutation] = [
            .setCompanionItem(mutation: CompanionMutation(id: anchorID, base: .absent, tombstone: false, body: .anchor(target: target))),
            .setCompanionItem(mutation: CompanionMutation(id: recordID, base: .absent, tombstone: false, body: record)),
        ]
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
    /// Removes a parametric sketch as the owner, in one single-mutation undoable step.
    package static func removeSketch(_ id: String, note: Note) throws {
        let s = try note.snapshot()
        guard let item = s.companionItems.first(where: { $0.id == id && !$0.tombstone }), case .sketch(let anchorID, _, _, _, _, _, _, _, _, _, _, _) = item.body,
              let anchor = s.companionItems.first(where: { $0.id == anchorID }) else { return }
        let mutation = MarkMutation.setCompanionItem(mutation: CompanionMutation(id: id, base: .operation(operationId: item.head.operationId), tombstone: true, body: item.body))
        _ = try note.submit(command: Command(operationId: newId(), dependencies: [item.head.operationId, anchor.head.operationId], body: .marks(mutations: [mutation])))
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
            guard case .sketch(let anchorID, _, _, _, _, _, _, _, _, _, _, _) = item.body,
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
    package let pace: SketchPace
    private var beats: [SketchBeat] = []
    package private(set) var starts: [Double] = []
    /// When the last stroke given so far is whole.
    package private(set) var end: Double = 0
    package init(pace: SketchPace = sketchPace(frame: "")) { self.pace = SketchPace(pens: max(1, pace.pens), byStep: pace.byStep) }
    /// Strokes that arrived at `now`. None of them starts before that, and earlier starts do not move.
    package mutating func append(_ strokes: [PenStroke], now: Double) {
        beats += strokes.map { SketchBeat(lane: $0.lane, step: $0.step, delayMs: $0.delayMs, durationMs: UInt32($0.durationMs), arrivedMs: UInt32(now.rounded(.up))) }
        starts = sketchStarts(beats: beats, pace: pace).map(Double.init)
        end = zip(starts, beats).map { $0 + Double($1.delayMs) + Double($1.durationMs) }.max() ?? 0
    }
    /// Which hand draws stroke `i`.
    package func hand(_ i: Int) -> Int { Int(beats[i].lane % pace.pens) }
    package func at(_ i: Int, _ t: Double) -> State {
        let delay = Double(beats[i].delayMs), into = t - starts[i]
        if into < 0 { return .waiting }
        if into < delay { return .lifting(fraction: into / delay) }
        if into < delay + Double(beats[i].durationMs) { return .drawing(ms: into - delay) }
        return .done
    }
}

package enum SketchReplay {
    /// Synthesizes a stored parametric sketch's strokes in playing order at `(place.x, place.y)` + `sheetOrigin`, with zero SQLite reads.
    package static func strokes(_ record: CompanionBody, at place: CGPoint, sheetOrigin: CGPoint = .zero) -> [PenStroke] {
        guard let synth = try? synthesizeSketch(body: record, columnX: Float(place.x), anchorY: Float(place.y)) else { return [] }
        let transform = InkAffine.translation(Double(sheetOrigin.x), Double(sheetOrigin.y))
        return synth.strokes.compactMap { PenStroke($0, transform: transform) }
    }
}
