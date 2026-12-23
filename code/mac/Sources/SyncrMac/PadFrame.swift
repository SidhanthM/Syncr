import CoreGraphics
import Foundation

// The pad's Local mode (rework-v1 §V, as built 2026-11-16). Pure: no sockets, no views.

/// The pen frame: the rectangle of the note's canvas that the phone's pad covers in Local mode. It starts as a share of
/// the Mac's visible view and is then pinned to the canvas: scrolling or zooming on the Mac does not move it, only the
/// phone does, asking for a rectangle in canvas units that the Mac answers with the one it settled on.
package struct PadFrame: Equatable, Sendable {
    package static let minWidth: CGFloat = 400
    static let canvasWidth: CGFloat = LinkLimits.referenceWidth
    /// Pad width over height.
    package var aspect: CGFloat
    /// Where the frame is pinned, in canvas units; nil until it has been shown once.
    package var pinned: CGRect?
    /// A canvas has no edges: the frame is limited to the visible view only. A page keeps 0...4800 across and 0 down.
    package var unbounded = false
    /// The note's paper (its pages' bounds) in canvas units: the frame stays inside it across and below its top. Nil: the old
    /// 0...4800 across and 0 down.
    package var paper: CGRect?

    package init(aspect: CGFloat) { self.aspect = Self.cleanAspect(aspect) }

    package static func cleanAspect(_ a: CGFloat) -> CGFloat { a.isFinite ? min(4, max(0.25, a)) : 1.6 }

    /// The part of the view that is paper: `paper` across and below its top, or else 0...4800 across and from 0 down.
    package static func usable(_ view: CGRect, unbounded: Bool = false, paper: CGRect? = nil) -> CGRect {
        if unbounded { return CGRect(x: view.minX, y: view.minY, width: max(1, view.width), height: max(1, view.height)) }
        let edges = across(paper)
        let left = max(edges.lowerBound, view.minX), top = max(paper?.minY ?? 0, view.minY)
        return CGRect(x: left, y: top, width: max(1, min(view.maxX, edges.upperBound) - left), height: max(1, view.maxY - top))
    }
    private static func across(_ paper: CGRect?) -> ClosedRange<CGFloat> {
        guard let paper, paper.width > 0, paper.minX.isFinite, paper.maxX.isFinite else { return 0...canvasWidth }
        return paper.minX...paper.maxX
    }
    private func usable(_ view: CGRect) -> CGRect { Self.usable(view, unbounded: unbounded, paper: paper) }

    private func width(in usable: CGRect, wanted: CGFloat) -> CGFloat {
        let most = min(usable.width, usable.height * aspect)
        return max(min(Self.minWidth, most), min(most, wanted))
    }

    /// The frame in canvas units: where it is pinned, or else where it starts in this visible view.
    package func rect(in view: CGRect) -> CGRect {
        if let pinned { return CGRect(x: pinned.minX, y: pinned.minY, width: pinned.width, height: pinned.width / aspect) }
        let u = usable(view)
        let w = width(in: u, wanted: 0.4 * view.width), h = w / aspect
        return CGRect(x: u.minX + (u.width - w) / 2, y: u.minY, width: w, height: h)
    }

    /// The size the phone's request gets in this view, keeping its centre.
    package func sized(_ wanted: CGRect, view: CGRect) -> CGRect {
        guard wanted.width.isFinite, wanted.midX.isFinite, wanted.midY.isFinite else { return rect(in: view) }
        let w = width(in: usable(view), wanted: wanted.width), h = w / aspect
        if unbounded { return CGRect(x: wanted.midX - w / 2, y: wanted.midY - h / 2, width: w, height: h) }
        let edges = Self.across(paper)
        let x = min(max(edges.lowerBound, wanted.midX - w / 2), max(edges.lowerBound, edges.upperBound - w))
        return CGRect(x: x, y: max(paper?.minY ?? 0, wanted.midY - h / 2), width: w, height: h)
    }

    /// How far the view has to scroll, in canvas units, for `rect` to be inside it. A frame larger than the view cannot be: the view then
    /// goes inside the frame, and once it is there nothing moves, so the two never chase each other.
    package static func scroll(toShow rect: CGRect, view: CGRect, unbounded: Bool = false, paper: CGRect? = nil) -> CGVector {
        let u = usable(view, unbounded: unbounded, paper: paper)
        func shift(_ lo: CGFloat, _ hi: CGFloat, _ from: CGFloat, _ to: CGFloat) -> CGFloat {
            if hi - lo > to - from { return lo > from ? lo - from : (hi < to ? hi - to : 0) }
            return lo < from ? lo - from : (hi > to ? hi - to : 0)
        }
        return CGVector(dx: shift(rect.minX, rect.maxX, u.minX, u.maxX), dy: shift(rect.minY, rect.maxY, u.minY, u.maxY))
    }
}
