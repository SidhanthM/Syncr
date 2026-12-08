import AppKit
import SyncrCore

/// One of the owner's strokes as the page's tools see it: its box in canvas units, and its points for the lasso.
package struct PageStroke {
    package let id: String
    package let box: CGRect
    let samples: InkSamples?
    let affine: Affine
}

/// Choosing handwriting on the page (companion ink v1, slice 7). It reads the strokes the view already holds, on the owner's mouse
/// moves and clicks only, never as the pen draws.
package enum Handwriting {
    /// Strokes closer down the page than this are one block of writing: more than the room between the lines of a hand.
    static let lineGap: CGFloat = 90

    /// The strokes a loop (canvas units) takes, by the ink lasso's own rule.
    static func inside(_ loop: [Pt], _ strokes: [PageStroke]) -> [PageStroke] {
        guard loop.count >= 3 else { return [] }
        return strokes.filter { s in s.samples.map { InkGeometry.lassoSelects($0, s.affine, loop) } ?? false }
    }
    /// The blocks of writing, top to bottom.
    package static func blocks(_ boxes: [CGRect]) -> [CGRect] {
        var blocks: [CGRect] = []
        for box in boxes.sorted(by: { $0.minY < $1.minY }) {
            if let last = blocks.last, box.minY - last.maxY <= lineGap { blocks[blocks.count - 1] = last.union(box) }
            else { blocks.append(box) }
        }
        return blocks
    }
}

/// What a Sketch over handwriting sends and keeps, made ahead of the tap. Everything is in the sheet's own units.
package struct TaggedCrop: Sendable {
    /// What was chosen, and what the picture shows (the choice with room for the tags).
    package let chosen: CGRect, region: CGRect
    package let sheetID: String
    package let clusters: [StrokeCluster]
    /// The boxes of the strokes that are in no cluster: the marks' labels keep off them.
    package let obstacles: [SketchRect]
    /// Each clustered stroke's head when the picture was made: a stroke changed since then stores nothing.
    package let heads: [String: String]
    package let png: Data

    /// The core's numbered clusters of the owner's writing inside `chosen`. Pure: no note is read and nothing is locked.
    /// The strokes given are the owner's alone, so no author needs reading from the note.
    static func clusters(_ strokes: [ClusterStroke], chosen: CGRect) -> [StrokeCluster] {
        strokeClusters(strokes: strokes, companion: "companion", region: SketchRect(chosen))
    }
}

extension SketchRect {
    init(_ r: CGRect) { self.init(x: Float(r.minX), y: Float(r.minY), width: Float(r.width), height: Float(r.height)) }
}
