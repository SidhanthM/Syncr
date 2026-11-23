import Foundation
import Metal
import SyncrCore

// The Mac's wet builder as it was before deepen-link I.3, kept in the checks target only: the comparison check feeds one
// recorded stroke through it and through the core's (`InkIn.wetTake`) and requires the same mesh bytes. Not part of the app.

/// Incremental tessellation of one live stroke. The core tessellates a whole stroke from a blob, so
/// the stroke is cut into windows: a tail window is re-tessellated when samples arrive, and once it
/// reaches `maxTail` samples it is frozen as a finished piece and a new tail starts `overlap`
/// samples back. The overlap spans the start and end tapers, so each piece's tapered ends lie under
/// its neighbour's full-width body and the union looks like one stroke. Cost per update is bounded
/// by the window size plus the new samples, not by the stroke length. The committed stroke is later
/// tessellated whole from disk, as when the note is reopened; the live joins are only a preview.
final class LegacyWetBuilder {
    static let maxTail = 64
    static let maxOverlap = 32
    let id: String
    let brush: Brush
    let highlighter: Bool
    private let view: Viewport?
    private let style: StrokeStyle
    private let device: MTLDevice
    private let overlapDistance: Float
    private var x: [Float] = [], y: [Float] = [], pressure: [Float] = [], elapsed: [UInt32] = []
    private var frozen: [WetPiece] = []
    private var tail: WetPiece?
    /// Every piece frozen so far and the last tail, as the meshes they were made from (for the comparison).
    private(set) var frozenMeshes: [StrokeMesh] = []
    private(set) var tailMesh: StrokeMesh?
    private var anchor = 0
    private var work = 0
    var ended = false
    private(set) var lastWork = 0
    private(set) var totalWork = 0
    var count: Int { x.count }

    init(id: String, brush: Brush, space: CoordinateSpace, view: Viewport, device: MTLDevice) {
        self.id = id; self.brush = brush; self.device = device
        self.view = space == .viewRelative ? view : nil
        style = defaultStrokeStyle(brush: brush)
        highlighter = style.discardSelfOverlap
        overlapDistance = style.size * (style.taperStartSizes + style.taperEndSizes) * 1.5 + style.size * 2
    }

    func append(_ c: SampleChannels) {
        let n = min(c.x.count, c.y.count, c.pressure.count, c.elapsedMs.count)
        for i in 0..<n {
            if let view {
                let (px, py) = view.canvasPoint(c.x[i], c.y[i]); x.append(px); y.append(py)
            } else { x.append(c.x[i]); y.append(c.y[i]) }
            pressure.append(c.pressure[i]); elapsed.append(c.elapsedMs[i])
        }
    }

    private func tessellate(_ range: Range<Int>) throws -> StrokeMesh {
        let channels = SampleChannels(x: Array(x[range]), y: Array(y[range]), pressure: Array(pressure[range]),
                                      elapsedMs: Array(elapsed[range]), tilt: nil, orientation: nil)
        let mesh = try tessellateStroke(samples: encodeSamples(channels: channels), style: style,
                                        transform: Affine(a: 1, b: 0, c: 0, d: 1, tx: 0, ty: 0))
        work += range.count
        return mesh
    }

    private func lookBack(from end: Int) -> Int {
        var i = end - 1, distance: Float = 0, steps = 0
        while i > 0, steps < Self.maxOverlap, distance < overlapDistance {
            distance += hypot(x[i] - x[i - 1], y[i] - y[i - 1]); i -= 1; steps += 1
        }
        return max(0, i)
    }

    /// Tessellates whatever is new. Throws on a core error; the caller drops the stroke.
    func rebuild() throws {
        guard !x.isEmpty else { return }
        work = 0
        while x.count - anchor > Self.maxTail {
            let end = anchor + Self.maxTail
            let mesh = try tessellate(anchor..<end)
            frozenMeshes.append(mesh)
            if let piece = WetPiece(mesh: mesh, device: device) { frozen.append(piece) }
            anchor = lookBack(from: end)
        }
        let mesh = try tessellate(anchor..<x.count)
        tailMesh = mesh
        tail = WetPiece(mesh: mesh, device: device)
        lastWork = work; totalWork += work
    }

    var stroke: WetStroke {
        WetStroke(id: id, colour: brush.colour, highlighter: highlighter, pieces: frozen + (tail.map { [$0] } ?? []),
                  custom: brush.customInk)
    }
}

