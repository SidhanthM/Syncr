import Foundation
import SyncrCore

// The phone's selection logic (Selection.kt, SelectionBox.kt, SelectionClip.kt, SelectionStyle.kt, the eraser and hit rules of
// SheetGeometry.kt and CanvasScene.kt), ported one for one and kept pure: nothing here touches AppKit, the core's handles or the
// disk, so every rule is a check. Affine convention is the core's: x' = a·x + c·y + tx, y' = b·x + d·y + ty.

typealias Pt = SIMD2<Float>

enum InkAffine {
    static let identity = Affine(a: 1, b: 0, c: 0, d: 1, tx: 0, ty: 0)

    /// outer ∘ inner: apply `inner` first, then `outer`.
    static func compose(_ outer: Affine, _ inner: Affine) -> Affine {
        Affine(a: outer.a * inner.a + outer.c * inner.b, b: outer.b * inner.a + outer.d * inner.b,
               c: outer.a * inner.c + outer.c * inner.d, d: outer.b * inner.c + outer.d * inner.d,
               tx: outer.a * inner.tx + outer.c * inner.ty + outer.tx, ty: outer.b * inner.tx + outer.d * inner.ty + outer.ty)
    }

    /// The inverse, or nil when singular or not finite (the core rejects those transforms).
    static func invert(_ m: Affine) -> Affine? {
        let det = m.a * m.d - m.b * m.c
        guard det.isFinite, abs(det) >= 1e-12 else { return nil }
        return Affine(a: m.d / det, b: -m.b / det, c: -m.c / det, d: m.a / det,
                      tx: (m.c * m.ty - m.d * m.tx) / det, ty: (m.b * m.tx - m.a * m.ty) / det)
    }

    static func isValid(_ m: Affine) -> Bool { [m.a, m.b, m.c, m.d, m.tx, m.ty].allSatisfy(\.isFinite) && invert(m) != nil }
    static func translation(_ dx: Double, _ dy: Double) -> Affine { Affine(a: 1, b: 0, c: 0, d: 1, tx: dx, ty: dy) }
    static func scaleAbout(_ s: Double, _ x: Double, _ y: Double) -> Affine { Affine(a: s, b: 0, c: 0, d: s, tx: x - s * x, ty: y - s * y) }
    static func isIdentity(_ m: Affine, epsilon: Double = 1e-9) -> Bool {
        abs(m.a - 1) < epsilon && abs(m.b) < epsilon && abs(m.c) < epsilon && abs(m.d - 1) < epsilon && abs(m.tx) < epsilon && abs(m.ty) < epsilon
    }
    static func apply(_ m: Affine, _ x: Float, _ y: Float) -> Pt {
        Pt(Float(m.a * Double(x) + m.c * Double(y) + m.tx), Float(m.b * Double(x) + m.d * Double(y) + m.ty))
    }
    static func apply(_ m: Affine, _ p: Pt) -> Pt { apply(m, p.x, p.y) }

    /// A canvas-space gesture conjugated into a sheet's local space (`origin` is the sheet's origin plus its place on the paper).
    static func local(gesture: Affine, origin: (x: Double, y: Double)) -> Affine {
        compose(translation(-origin.x, -origin.y), compose(gesture, translation(origin.x, origin.y)))
    }
    /// The transform that takes a stored stroke's samples to canvas space.
    static func canvas(stroke: Affine, origin: (x: Double, y: Double)) -> Affine { compose(translation(origin.x, origin.y), stroke) }
}

struct InkBounds: Equatable, Sendable {
    var left: Float, top: Float, right: Float, bottom: Float
    var width: Float { right - left }
    var height: Float { bottom - top }
    var centre: Pt { Pt((left + right) / 2, (top + bottom) / 2) }
    func contains(_ x: Float, _ y: Float) -> Bool { x >= left && x <= right && y >= top && y <= bottom }
    func inflated(_ by: Float) -> InkBounds { InkBounds(left: left - by, top: top - by, right: right + by, bottom: bottom + by) }
    /// Clockwise from the top left. Handle i's anchor is the opposite corner (i + 2) % 4.
    var corners: [Pt] { [Pt(left, top), Pt(right, top), Pt(right, bottom), Pt(left, bottom)] }
    var rect: CGRect { CGRect(x: CGFloat(left), y: CGFloat(top), width: CGFloat(width), height: CGFloat(height)) }
    init(left: Float, top: Float, right: Float, bottom: Float) { self.left = left; self.top = top; self.right = right; self.bottom = bottom }
    init(_ r: CGRect) { self.init(left: Float(r.minX), top: Float(r.minY), right: Float(r.maxX), bottom: Float(r.maxY)) }
    static func of(_ points: [Pt]) -> InkBounds? {
        guard var l = points.first?.x, var t = points.first?.y else { return nil }
        var r = l, b = t
        for p in points { l = min(l, p.x); t = min(t, p.y); r = max(r, p.x); b = max(b, p.y) }
        return InkBounds(left: l, top: t, right: r, bottom: b)
    }
}

/// A stroke's saved sample points (x and y only: what hit-testing needs), with their own bounds worked out once, when the stroke
/// is built. Held in memory next to the stroke's mesh, so the eraser and the lasso never read the core.
struct InkSamples: Equatable, Sendable {
    let x: [Float]
    let y: [Float]
    /// The samples' own box, not grown for the brush; nil without samples.
    let bounds: InkBounds?
    init(x: [Float], y: [Float]) {
        self.x = x; self.y = y
        guard var l = x.first, var t = y.first else { bounds = nil; return }
        var r = l, b = t
        for i in x.indices { l = min(l, x[i]); r = max(r, x[i]); t = min(t, y[i]); b = max(b, y[i]) }
        bounds = InkBounds(left: l, top: t, right: r, bottom: b)
    }
    init(_ channels: SampleChannels) { self.init(x: channels.x, y: channels.y) }
    var count: Int { min(x.count, y.count) }
}

/// The core's ink numbers, read once like `PageNumbers.rules`.
enum InkNumbersRead { static let numbers = inkNumbers() }

enum InkGeometry {
    /// Eraser reach beyond a stroke's own half-width, in canvas units (CanvasScene.ERASER_RADIUS).
    static let eraserRadius: Float = InkNumbersRead.numbers.eraserRadius
    static let maxItemsPerGesture = 1024

    /// The brush's line width in canvas units: 2, 4 and 8, five times that for the highlighter (InkBrushes.brushWidth).
    static func brushWidth(_ brush: Brush) -> Float {
        let n = InkNumbersRead.numbers
        let width: Float = switch brush.size { case .small: n.widthSmall; case .medium: n.widthMedium; case .large: n.widthLarge }
        return brush.family == .highlighter ? width * n.highlighterScale : width
    }

    /// Even-odd ray casting. Fewer than three vertices encloses nothing.
    static func pointInPolygon(_ x: Float, _ y: Float, _ polygon: [Pt]) -> Bool {
        guard polygon.count >= 3 else { return false }
        var inside = false
        var j = polygon.count - 1
        for i in polygon.indices {
            let (xi, yi, xj, yj) = (polygon[i].x, polygon[i].y, polygon[j].x, polygon[j].y)
            if (yi > y) != (yj > y) && x < (xj - xi) * (y - yi) / (yj - yi) + xi { inside.toggle() }
            j = i
        }
        return inside
    }

    /// The lasso rule: a stroke is taken when at least `threshold` of its points (after its transform) are inside.
    static func lassoSelects(_ samples: InkSamples, _ transform: Affine, _ polygon: [Pt], threshold: Float = 0.5) -> Bool {
        guard samples.count > 0, polygon.count >= 3 else { return false }
        var inside = 0
        for i in 0..<samples.count where pointInPolygon2(InkAffine.apply(transform, samples.x[i], samples.y[i]), polygon) { inside += 1 }
        return Float(inside) >= threshold * Float(samples.count)
    }
    private static func pointInPolygon2(_ p: Pt, _ polygon: [Pt]) -> Bool { pointInPolygon(p.x, p.y, polygon) }

    static func strokePoints(_ samples: InkSamples, _ transform: Affine) -> [Pt] {
        (0..<samples.count).map { InkAffine.apply(transform, samples.x[$0], samples.y[$0]) }
    }

    /// The distance from a point to the segment a-b.
    static func distanceToSegment(_ x: Float, _ y: Float, _ a: Pt, _ b: Pt) -> Float {
        let dx = b.x - a.x, dy = b.y - a.y
        let length = dx * dx + dy * dy
        let t: Float = length == 0 ? 0 : min(1, max(0, ((x - a.x) * dx + (y - a.y) * dy) / length))
        return hypot(x - a.x - t * dx, y - a.y - t * dy)
    }

    /// Whether the point is within `radius` of the stroke's line (long-press hit).
    static func hitsStroke(_ x: Float, _ y: Float, radius: Float, _ samples: InkSamples, _ affine: Affine) -> Bool {
        var previous: Pt?
        for i in 0..<samples.count {
            let p = InkAffine.apply(affine, samples.x[i], samples.y[i])
            if distanceToSegment(x, y, previous ?? p, p) <= radius { return true }
            previous = p
        }
        return false
    }

    /// Whether the eraser's sweep from `a` to `b`, with `radius`, passes within reach of the stroke's polyline placed by `affine`.
    /// On the pen's path, once per sample per nearby stroke, so it allocates nothing.
    static func hitsSweep(_ a: Pt, _ b: Pt, radius: Float, _ samples: InkSamples, _ affine: Affine) -> Bool {
        let (ma, mb, mc, md, tx, ty) = (Float(affine.a), Float(affine.b), Float(affine.c), Float(affine.d), Float(affine.tx), Float(affine.ty))
        let r2 = radius * radius
        var cx: Float = 0, cy: Float = 0
        for i in 0..<samples.count {
            let sx = samples.x[i], sy = samples.y[i]
            let dx = ma * sx + mc * sy + tx, dy = mb * sx + md * sy + ty
            if i == 0 { cx = dx; cy = dy }
            let crosses = cross(a.x, a.y, b.x, b.y, cx, cy) * cross(a.x, a.y, b.x, b.y, dx, dy) < 0
                && cross(cx, cy, dx, dy, a.x, a.y) * cross(cx, cy, dx, dy, b.x, b.y) < 0
            if crosses || squaredDistanceToSegment(a.x, a.y, cx, cy, dx, dy) <= r2 || squaredDistanceToSegment(b.x, b.y, cx, cy, dx, dy) <= r2
                || squaredDistanceToSegment(cx, cy, a.x, a.y, b.x, b.y) <= r2 || squaredDistanceToSegment(dx, dy, a.x, a.y, b.x, b.y) <= r2 { return true }
            cx = dx; cy = dy
        }
        return false
    }
    private static func cross(_ px: Float, _ py: Float, _ qx: Float, _ qy: Float, _ rx: Float, _ ry: Float) -> Float { (qx - px) * (ry - py) - (qy - py) * (rx - px) }
    private static func squaredDistanceToSegment(_ x: Float, _ y: Float, _ ax: Float, _ ay: Float, _ bx: Float, _ by: Float) -> Float {
        let dx = bx - ax, dy = by - ay
        let length = dx * dx + dy * dy
        let t: Float = length == 0 ? 0 : min(1, max(0, ((x - ax) * dx + (y - ay) * dy) / length))
        let ex = x - ax - t * dx, ey = y - ay - t * dy
        return ex * ex + ey * ey
    }

    /// Whether `local` bounds, placed by `affine`, touch the canvas-space `view` rectangle (StrokeBounds.intersects).
    static func intersects(_ local: InkBounds, _ affine: Affine, _ view: InkBounds) -> Bool {
        var l = Float.infinity, t = Float.infinity, r = -Float.infinity, b = -Float.infinity
        for corner in 0..<4 {
            let x = (corner == 0 || corner == 3) ? local.left : local.right
            let y = corner < 2 ? local.top : local.bottom
            let p = InkAffine.apply(affine, x, y)
            l = min(l, p.x); r = max(r, p.x); t = min(t, p.y); b = max(b, p.y)
        }
        return r >= view.left && l <= view.right && b >= view.top && t <= view.bottom
    }

    /// Uniform resize from a corner handle: the drag projected onto the anchor-to-handle diagonal gives the scale, clamped so a
    /// selection cannot collapse or flip.
    static func handleScale(anchor: Pt, handleStart: Pt, handleNow: Pt, minScale: Float = 0.1, maxScale: Float = 20) -> Float {
        let dx = handleStart.x - anchor.x, dy = handleStart.y - anchor.y
        let length = dx * dx + dy * dy
        guard length >= 1e-6 else { return 1 }
        let projected = ((handleNow.x - anchor.x) * dx + (handleNow.y - anchor.y) * dy) / length
        return min(maxScale, max(minScale, projected))
    }

    /// Index of the corner handle within `radius` of the point, or nil.
    static func handleAt(_ bounds: InkBounds, _ x: Float, _ y: Float, radius: Float) -> Int? {
        let near = bounds.corners.enumerated().filter { hypot($0.element.x - x, $0.element.y - y) <= radius }
        return near.min { hypot($0.element.x - x, $0.element.y - y) < hypot($1.element.x - x, $1.element.y - y) }?.offset
    }
}

// MARK: The box

/// The handles of the selection box: four corners, four edge midpoints, a rotate handle, and the inside.
enum BoxHandle: Int, CaseIterable {
    case topLeft, topRight, bottomRight, bottomLeft, top, right, bottom, left, rotate, move
    static let grips: [BoxHandle] = [.topLeft, .topRight, .bottomRight, .bottomLeft, .top, .right, .bottom, .left]
}

/// One gesture on the box: the canvas-space transform it makes so far, and whether a rotation sits on a snap angle.
struct BoxGesture: Equatable { var affine: Affine; var snapped = false }

/// The selection box's geometry, in canvas units. The box is the bounding rectangle of what was taken, padded; it is upright
/// between gestures and turns only while a gesture is in progress. Every gesture comes out as one `Affine`, which is what is committed.
enum SelectionBox {
    static let minScale: Float = 0.1, maxScale: Float = 20
    /// Rotation snaps to multiples of this, within `snapWithinDeg`.
    static let snapStepDeg = 45.0, snapWithinDeg = 4.0

    static func around(_ content: InkBounds, pad: Float) -> InkBounds { content.inflated(pad) }

    /// Where `handle` sits on `rect`; the rotate handle is `rotateOffset` above the top edge, centred.
    static func point(_ rect: InkBounds, _ handle: BoxHandle, rotateOffset: Float) -> Pt {
        let cx = (rect.left + rect.right) / 2, cy = (rect.top + rect.bottom) / 2
        switch handle {
        case .topLeft: return Pt(rect.left, rect.top)
        case .topRight: return Pt(rect.right, rect.top)
        case .bottomRight: return Pt(rect.right, rect.bottom)
        case .bottomLeft: return Pt(rect.left, rect.bottom)
        case .top: return Pt(cx, rect.top)
        case .right: return Pt(rect.right, cy)
        case .bottom: return Pt(cx, rect.bottom)
        case .left: return Pt(rect.left, cy)
        case .rotate: return Pt(cx, rect.top - rotateOffset)
        case .move: return Pt(cx, cy)
        }
    }

    /// What a touch at (x, y) takes hold of: the rotate handle, the nearest handle within `reach`, or the inside (a move); nil outside.
    /// Corners win ties against edge midpoints.
    static func hit(_ rect: InkBounds, _ x: Float, _ y: Float, reach: Float, rotateOffset: Float) -> BoxHandle? {
        let rotate = point(rect, .rotate, rotateOffset: rotateOffset)
        if abs(x - rotate.x) <= reach && abs(y - rotate.y) <= reach { return .rotate }
        var best: BoxHandle?, bestDistance = Float.greatestFiniteMagnitude
        for handle in BoxHandle.grips {
            let p = point(rect, handle, rotateOffset: rotateOffset)
            if abs(x - p.x) > reach || abs(y - p.y) > reach { continue }
            let d = hypot(x - p.x, y - p.y)
            if d < bestDistance - 1e-3 { best = handle; bestDistance = d }
        }
        if let best { return best }
        return rect.contains(x, y) ? .move : nil
    }

    /// The transform a drag from `start` to `now` makes with `handle` held: a move; a uniform scale about the opposite corner; a stretch
    /// along one axis about the opposite edge; or a turn about the centre that snaps to multiples of 45 degrees.
    static func gesture(_ rect: InkBounds, _ handle: BoxHandle, start: Pt, now: Pt) -> BoxGesture {
        let dx = now.x - start.x, dy = now.y - start.y
        switch handle {
        case .move: return BoxGesture(affine: InkAffine.translation(Double(dx), Double(dy)))
        case .topLeft, .topRight, .bottomRight, .bottomLeft:
            let corners = rect.corners
            let index = handle.rawValue
            let from = corners[index], anchor = corners[(index + 2) % 4]
            let scale = Double(InkGeometry.handleScale(anchor: anchor, handleStart: from, handleNow: Pt(from.x + dx, from.y + dy), minScale: minScale, maxScale: maxScale))
            return BoxGesture(affine: InkAffine.scaleAbout(scale, Double(anchor.x), Double(anchor.y)))
        case .left, .right:
            let anchor = handle == .left ? rect.right : rect.left
            let from = handle == .left ? rect.left : rect.right
            let s = Double(axisScale(anchor, from, from + dx))
            return BoxGesture(affine: Affine(a: s, b: 0, c: 0, d: 1, tx: Double(anchor) - s * Double(anchor), ty: 0))
        case .top, .bottom:
            let anchor = handle == .top ? rect.bottom : rect.top
            let from = handle == .top ? rect.top : rect.bottom
            let s = Double(axisScale(anchor, from, from + dy))
            return BoxGesture(affine: Affine(a: 1, b: 0, c: 0, d: s, tx: 0, ty: Double(anchor) - s * Double(anchor)))
        case .rotate:
            let cx = Double(rect.left + rect.right) / 2, cy = Double(rect.top + rect.bottom) / 2
            let turn = atan2(Double(now.y) - cy, Double(now.x) - cx) - atan2(Double(start.y) - cy, Double(start.x) - cx)
            let (angle, snapped) = snapAngle(wrap(turn))
            return BoxGesture(affine: rotateAbout(angle, cx, cy), snapped: snapped)
        }
    }

    /// `angle` in radians, pulled onto the nearest multiple of 45 degrees when within 4 degrees of it.
    static func snapAngle(_ angle: Double) -> (Double, Bool) {
        let degrees = angle * 180 / .pi
        let nearest = (degrees / snapStepDeg).rounded(.toNearestOrAwayFromZero) * snapStepDeg
        return abs(degrees - nearest) <= snapWithinDeg ? (nearest * .pi / 180, true) : (angle, false)
    }

    static func rotateAbout(_ angle: Double, _ x: Double, _ y: Double) -> Affine {
        let c = cos(angle), s = sin(angle)
        return Affine(a: c, b: s, c: -s, d: c, tx: x - (c * x - s * y), ty: y - (s * x + c * y))
    }

    /// The box's four corners after `affine`: a turned rectangle while a rotation is in progress.
    static func quad(_ rect: InkBounds, _ affine: Affine) -> [Pt] { rect.corners.map { InkAffine.apply(affine, $0) } }

    private static func axisScale(_ anchor: Float, _ from: Float, _ now: Float) -> Float {
        let length = from - anchor
        guard abs(length) >= 1e-6 else { return 1 }
        return min(maxScale, max(minScale, (now - anchor) / length))
    }
    private static func wrap(_ a: Double) -> Double {
        var r = a
        while r > .pi { r -= 2 * .pi }
        while r < -.pi { r += 2 * .pi }
        return r
    }
}

/// Where the pill of actions goes: centred above the box, below it when there is no room, inside its top edge when neither.
enum PillPlacement {
    static func place(box: InkBounds, width: Float, height: Float, screen: InkBounds, gap: Float, margin: Float, gapAbove: Float? = nil) -> Pt {
        let x = min(max((box.left + box.right) / 2 - width / 2, screen.left + margin), max(screen.left + margin, screen.right - margin - width))
        let above = box.top - (gapAbove ?? gap) - height
        let below = box.bottom + gap
        let y: Float
        if above >= screen.top + margin { y = above }
        else if below + height <= screen.bottom - margin { y = below }
        else { y = min(max(box.top + gap, screen.top + margin), max(screen.top + margin, screen.bottom - margin - height)) }
        return Pt(x, y)
    }

    /// The Paste pill: centred on the tapped point, kept on screen.
    static func pasteAt(_ point: Pt, width: Float, height: Float, screen: InkBounds, margin: Float) -> Pt {
        Pt(min(max(point.x - width / 2, screen.left + margin), max(screen.left + margin, screen.right - margin - width)),
           min(max(point.y - height / 2, screen.top + margin), max(screen.top + margin, screen.bottom - margin - height)))
    }
}

// MARK: Style

/// One change from the Style panel. Each touches only its own attribute of each mark.
enum StyleChange: Equatable {
    case ink(InkChoice)
    /// Scales every stroke's size by the factor (0.25 to 4, 1 unchanged), to the nearest of the three brush sizes.
    case scale(Float)
    case thicker, thinner
    case pen(InkTool)
}

/// The restyle rules. A rule that changes nothing returns its input, so nothing is staged for it.
enum StyleRules {
    static func brush(_ b: Brush, _ change: StyleChange) -> Brush {
        var out = b
        switch change {
        case .ink(.named(let colour)): out.colour = colour; out.customInk = nil
        case .ink(.custom(let oklch)): out.colour = .ink; out.customInk = oklch
        case .scale(let factor): out.size = Thickness.sizeFor(b.size, factor)
        case .thicker: out.size = step(b.size, +1)
        case .thinner: out.size = step(b.size, -1)
        case .pen(let tool):
            if tool == .highlighter { out.family = .highlighter; out.look = nil }
            else { out.family = .pen; out.look = tool.look }
        }
        return out
    }

    /// Text takes the five named inks only.
    static func text(_ s: TextStyle, _ change: StyleChange) -> TextStyle {
        guard case .ink(.named(let colour)) = change else { return s }
        var out = s; out.colour = colour
        return out
    }

    private static let sizes: [BrushSize] = [.small, .medium, .large]
    private static func step(_ size: BrushSize, _ by: Int) -> BrushSize {
        let at = sizes.firstIndex(of: size) ?? 1
        return sizes[min(max(at + by, 0), sizes.count - 1)]
    }
}

/// The Style panel's thickness slider: position 0...1 is a factor from 0.25 to 4 in even steps by ratio, 1 in the middle. A brush has
/// three sizes (2, 4 and 8 units), so the stored result is the size nearest the scaled width, by ratio.
enum Thickness {
    static let lower: Float = 0.25, upper: Float = 4
    static func factor(_ t: Float) -> Float { lower * Float(pow(Double(upper / lower), Double(Swift.min(1, Swift.max(0, t))))) }
    static func position(_ factor: Float) -> Float {
        Float(log(Double(Swift.min(upper, Swift.max(lower, factor)) / lower)) / log(Double(upper / lower)))
    }
    private static let widths: [Float] = [InkNumbersRead.numbers.widthSmall, InkNumbersRead.numbers.widthMedium, InkNumbersRead.numbers.widthLarge]
    private static let sizes: [BrushSize] = [.small, .medium, .large]
    static func sizeFor(_ size: BrushSize, _ factor: Float) -> BrushSize {
        let target = widths[sizes.firstIndex(of: size) ?? 1] * Swift.min(upper, Swift.max(lower, factor))
        return sizes.indices.min { abs(log(Double(widths[$0] / target))) < abs(log(Double(widths[$1] / target))) }.map { sizes[$0] } ?? size
    }
}

// MARK: Clipboard

/// One copied mark: what it is, and where it was, in canvas units.
enum ClipItem: Equatable {
    case stroke(ClipStroke)
    case text(ClipText)
    var sheetId: String { switch self { case .stroke(let s): s.sheetId; case .text(let t): t.sheetId } }
    /// Where it lies on the paper, brush radius included.
    var bounds: InkBounds { switch self { case .stroke(let s): s.bounds; case .text(let t): t.bounds } }
}

/// A stroke: its samples as stored, its brush, and its transform into canvas space (sheet origin and placement included).
struct ClipStroke: Equatable { var sheetId: String; var samples: SampleChannels; var brush: Brush; var canvas: Affine; var bounds: InkBounds }

/// A free text block: its words, width and style, the block's corner where the page shows it, and the box it fills.
struct ClipText: Equatable { var sheetId: String; var text: String; var width: Float; var style: TextStyle; var x: Float; var y: Float; var bounds: InkBounds }

struct Clip: Equatable {
    var items: [ClipItem]
    var isEmpty: Bool { items.isEmpty }
    var bounds: InkBounds? { InkBounds.of(items.flatMap { $0.bounds.corners }) }
}

/// Syncr's clipboard for ink: in the process, so it survives switching documents, and only here.
@MainActor enum InkClipboard {
    static var clip: Clip?
    static var hasContent: Bool { clip?.isEmpty == false }
}

/// What adding a clip's marks to a note stages.
struct AddPlan { var commands: [Command]; var skipped: Int }

enum SelectionCommands {
    /// Copies each item of `clip`, moved by `shift`, onto `sheetOf` (the sheet it goes on, or nil to skip it), under `ids` (one fresh id
    /// per item, in order). `placement` is each sheet's place on the paper. Strokes and text go in one Marks command; strokes that were
    /// moved, scaled or turned get a second that sets their transform (a mark cannot be added and changed in one command), so a scaled
    /// copy keeps its scaled width, as on the phone. The caller submits both as one undo step. `encode` is the core's sample codec.
    static func add(note: NoteSnapshot, clip: Clip, shift: Pt, sheetOf: (ClipItem) -> String?, placement: (String) -> CGPoint, ids: [String],
                    operation: () -> String, encode: (SampleChannels) throws -> Data) rethrows -> AddPlan {
        precondition(ids.count == clip.items.count, "One id per item")
        var adds: [MarkMutation] = [], transforms: [(String, Affine)] = []
        var deps = Set<String>()
        var skipped = 0
        for (i, item) in clip.items.enumerated() {
            guard let sheetId = sheetOf(item), let sheet = note.sheets.first(where: { $0.id == sheetId }), holdsInk(note, sheet.id) else { skipped += 1; continue }
            let place = placement(sheet.id)
            let ox = Double(sheet.originX) + Double(place.x), oy = Double(sheet.originY) + Double(place.y)
            deps.insert(sheet.creationOperationId)
            switch item {
            case .stroke(let s):
                adds.append(.addStroke(markId: ids[i], sheetId: sheet.id, samples: try encode(s.samples), brush: s.brush))
                let local = InkAffine.compose(InkAffine.translation(-ox, -oy), InkAffine.compose(InkAffine.translation(Double(shift.x), Double(shift.y)), s.canvas))
                if !InkAffine.isIdentity(local) { transforms.append((ids[i], local)) }
            case .text(let t):
                adds.append(.addText(markId: ids[i], sheetId: sheet.id, role: .free, originX: t.x + shift.x - Float(place.x), originY: t.y + shift.y - Float(place.y),
                                     width: t.width, text: t.text, style: t.style))
            }
        }
        guard !adds.isEmpty else { return AddPlan(commands: [], skipped: skipped) }
        let first = Command(operationId: operation(), dependencies: deps.sorted(), body: .marks(mutations: adds))
        guard !transforms.isEmpty else { return AddPlan(commands: [first], skipped: skipped) }
        let second = Command(operationId: operation(), dependencies: [first.operationId],
                             body: .marks(mutations: transforms.map { .transformStroke(markId: $0.0, base: .operation(operationId: first.operationId), transform: $0.1) }))
        return AddPlan(commands: [first, second], skipped: skipped)
    }

    /// Ink goes on a live page of a note that has a page list, and on the first sheet of one that has none.
    private static func holdsInk(_ note: NoteSnapshot, _ sheetId: String) -> Bool {
        note.pages.isEmpty ? note.sheets.first?.id == sheetId : note.pages.contains { $0.sheetId == sheetId && !$0.tombstone }
    }
}

// MARK: What a pen tap on the pad does

enum PadTapAction: Equatable {
    /// A selection or an open pill is dismissed; the tap does nothing else.
    case dismiss
    /// Empty paper with the Lasso tool and something on the clipboard: offer Paste at the tap.
    case paste
    /// Typing: put the caret there (a new free text block on a canvas, or empty paper of a page).
    case type
    /// A stroke is under the pen, or the tool does not type: nothing.
    case none
}

enum PadTap {
    static func route(tool: String, selection: Bool, pill: Bool, onStroke: Bool, clipboard: Bool) -> PadTapAction {
        // Typing is what the tap is for, whatever else is up; any other tool lets the tap dismiss a selection or a pill first.
        if tool == "typing" { return .type }
        if selection || pill { return .dismiss }
        if tool == "lasso" && clipboard && !onStroke { return .paste }
        return .none
    }
}
