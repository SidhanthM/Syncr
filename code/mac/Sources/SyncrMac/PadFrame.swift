import CoreGraphics
import Foundation

// The pad's Local mode (rework-v1 §V, as built 2026-11-16). Pure: no sockets, no views.

/// The pen frame: the rectangle of the note's canvas that the phone's pad covers in Local mode. It is kept as
/// fractions of the Mac's visible view, so it follows the Mac's scrolling and zoom and never leaves the view; the
/// phone asks for a rectangle in canvas units and the Mac answers with the one it settled on.
package struct PadFrame: Equatable, Sendable {
    package static let minWidth: CGFloat = 400
    static let canvasWidth: CGFloat = LinkLimits.referenceWidth
    /// Pad width over height.
    package var aspect: CGFloat
    /// Width as a fraction of the view's width (all of it, so panning to or from the paper's edge does not resize it).
    var widthFraction: CGFloat = 0.4
    /// Position as fractions of the room left over: 0 is the left or top edge of the view, 1 the right or bottom.
    var fx: CGFloat = 0.5
    var fy: CGFloat = 0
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

    /// The frame in canvas units for this visible view.
    package func rect(in view: CGRect) -> CGRect {
        let u = usable(view)
        let w = width(in: u, wanted: widthFraction * view.width), h = w / aspect
        return CGRect(x: u.minX + fx * (u.width - w), y: u.minY + fy * (u.height - h), width: w, height: h)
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

    /// How far the view has to scroll, in canvas units, for `rect` to be inside it.
    package static func scroll(toShow rect: CGRect, view: CGRect, unbounded: Bool = false, paper: CGRect? = nil) -> CGVector {
        let u = usable(view, unbounded: unbounded, paper: paper)
        var dx: CGFloat = 0, dy: CGFloat = 0
        if rect.minX < u.minX { dx = rect.minX - u.minX } else if rect.maxX > u.maxX { dx = rect.maxX - u.maxX }
        if rect.minY < u.minY { dy = rect.minY - u.minY } else if rect.maxY > u.maxY { dy = rect.maxY - u.maxY }
        return CGVector(dx: dx, dy: dy)
    }

    /// Adopts `rect` (already sized, the view already scrolled): the fractions that reproduce it, clamped into the view.
    package mutating func place(_ rect: CGRect, view: CGRect) {
        let u = usable(view)
        let w = width(in: u, wanted: rect.width), h = w / aspect
        widthFraction = w / max(1, view.width)
        fx = u.width - w > 0.5 ? min(1, max(0, (rect.minX - u.minX) / (u.width - w))) : 0.5
        fy = u.height - h > 0.5 ? min(1, max(0, (rect.minY - u.minY) / (u.height - h))) : 0
    }
}
