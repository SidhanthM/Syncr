import AppKit
import SyncrCore

/// One of the owner's strokes as the page's tools see it: its box in canvas units.
package struct PageStroke {
    package let id: String
    package let box: CGRect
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

    /// The core's numbered clusters of owner writing inside `chosen`. Pure, no note read or locks; strokes given are the
    /// owner's only.
    static func clusters(_ strokes: [ClusterStroke], chosen: CGRect) -> [StrokeCluster] {
        strokeClusters(strokes: strokes, companion: "companion", region: SketchRect(chosen))
    }
}

extension SketchRect {
    init(_ r: CGRect) { self.init(x: Float(r.minX), y: Float(r.minY), width: Float(r.width), height: Float(r.height)) }
}
