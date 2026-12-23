import Foundation
import SyncrCore

// Stored strokes made into meshes on the model's serial `worker`: a note's whole drawing, batch by batch as it opens or all at once
// on a reload, and one live stroke read back after its write.

/// Stops a load or a reload that nothing will use any more.
final class LoadToken: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    func cancel() { lock.lock(); stopped = true; lock.unlock() }
    var cancelled: Bool { lock.lock(); defer { lock.unlock() }; return stopped }
}

extension LibraryModel {
    nonisolated static func stroke(_ mark: StrokeView, note: Note, sheets: [String: SheetView]) throws -> DrawStroke {
        guard sheets[mark.sheetId] != nil else { throw ViewerError.invalidSource }
        let blob = try note.getSamples(markId: mark.id)
        let mesh = try tessellateStroke(samples: blob, style: defaultStrokeStyle(brush: mark.brush), transform: mark.transform)
        guard mesh.rendererVersion == meshRendererVersion() else { throw ViewerError.invalidSource }
        return DrawStroke(mesh: mesh, colour: mark.brush.colour, highlighter: mesh.discardSelfOverlap, custom: mark.brush.customInk,
                          markId: mark.id, head: mark.head.operationId, sheetId: mark.sheetId,
                          samples: (try? decodeSamples(blob: blob)).map(InkSamples.init), transform: mark.transform, brush: mark.brush)
    }

    /// The live strokes of `snapshot` in order, handed to `deliver` in batches (32 strokes or 25 ms) so a large note appears as it
    /// is built. Returns the last batch, or nil once `token` is cancelled.
    nonisolated static func tessellate(_ snapshot: NoteSnapshot, of note: Note, sheets: [String: SheetView], token: LoadToken,
                                       deliver: ([DrawStroke]) -> Void) throws -> [DrawStroke]? {
        var batch: [DrawStroke] = []
        var lastDelivery = Date()
        for mark in snapshot.strokes where !mark.tombstone {
            if token.cancelled { return nil }
            batch.append(try stroke(mark, note: note, sheets: sheets))
            if batch.count >= 32 || Date().timeIntervalSince(lastDelivery) >= 0.025 {
                deliver(batch); batch = []; lastDelivery = Date()
            }
        }
        return batch
    }

    /// Every live stroke of `snapshot`, with the mesh in `kept` for each one nothing has edited. Throws once `token` is cancelled,
    /// so whoever drains the worker does not wait for a drawing nobody will take.
    nonisolated static func rebuild(_ snapshot: NoteSnapshot, of note: Note, sheets: [String: SheetView], keeping kept: [String: DrawStroke],
                                    token: LoadToken) throws -> [DrawStroke] {
        try snapshot.strokes.filter { !$0.tombstone }.map { mark in
            if token.cancelled { throw CancellationError() }
            if let old = kept[mark.id], old.head == mark.head.operationId { return old }
            return try stroke(mark, note: note, sheets: sheets)
        }
    }

    /// Synthesizes and tessellates every live parametric sketch in `snapshot`, reusing cached entries whose head is unchanged.
    nonisolated static func sketches(_ snapshot: NoteSnapshot, keeping kept: [String: CachedSketch] = [:]) -> [String: CachedSketch] {
        let sheetId = snapshot.sheets.first?.id ?? ""
        let identity = Affine(a: 1, b: 0, c: 0, d: 1, tx: 0, ty: 0)
        var out: [String: CachedSketch] = [:]
        for item in snapshot.companionItems where !item.tombstone {
            guard case .sketch(_, _, _, _, _, let pinned, _) = item.body else { continue }
            if let old = kept[item.id], old.head == item.head.operationId { out[item.id] = old; continue }
            guard let synth = try? synthesizeSketch(body: item.body, columnX: 0, anchorY: 0) else { continue }
            let strokes: [DrawStroke] = synth.strokes.compactMap { s in
                guard let mesh = try? tessellateStroke(samples: s.samples, style: defaultStrokeStyle(brush: s.brush), transform: identity),
                      mesh.rendererVersion == meshRendererVersion(),
                      !mesh.vertices.isEmpty, !mesh.indices.isEmpty, let channels = try? decodeSamples(blob: s.samples) else { return nil }
                return DrawStroke(mesh: mesh, colour: s.brush.colour, highlighter: mesh.discardSelfOverlap, custom: s.brush.customInk,
                                  markId: SketchInk.id(item.id, s), head: item.head.operationId, sheetId: sheetId, samples: InkSamples(channels), brush: s.brush)
            }
            out[item.id] = CachedSketch(id: item.id, head: item.head.operationId, bounds: synth.bounds, pinned: pinned, captions: synth.captions, strokes: strokes)
        }
        return out
    }

    /// What a live stroke is made into once it is stored: read back and tessellated exactly as a reopen would.
    nonisolated static func readBackStroke(_ note: Note, _ commit: StrokeCommit, _ sheet: SheetView, _ channels: SampleChannels) throws -> DrawStroke {
        let mesh = try tessellateStroke(samples: note.getSamples(markId: commit.strokeId),
            style: defaultStrokeStyle(brush: commit.brush), transform: Affine(a: 1, b: 0, c: 0, d: 1, tx: 0, ty: 0))
        guard mesh.rendererVersion == meshRendererVersion() else { throw ViewerError.invalidSource }
        return DrawStroke(mesh: mesh, colour: commit.brush.colour, highlighter: mesh.discardSelfOverlap, custom: commit.brush.customInk,
                          markId: commit.strokeId, sheetId: sheet.id, samples: InkSamples(channels), brush: commit.brush)
    }
}
