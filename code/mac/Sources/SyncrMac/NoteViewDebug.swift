#if SYNCR_DEBUG_CONTROL
import AppKit
import Metal
import SyncrCore

/// What the debug driver needs of the note view.
@MainActor package protocol NoteViewDebugHost: AnyObject {
    var renderer: MeshRenderer? { get }
    var device: MTLDevice? { get }
    var shownDrawing: Drawing? { get }
    var wetFrame: WetFrame? { get }
    var textLayerSize: CGSize { get }
    var documentShown: Bool { get }
    var freeTextEditors: [(x: CGFloat, y: CGFloat, width: CGFloat, editor: DocumentEditor)] { get }
    var presentationName: String { get }
    func requestRedraw()
    /// A scroll gesture's deltas (points), the fingers still down, and the fingers coming off.
    func scrollGesture(x: Float, y: Float)
    func scrollGestureEnded()
    func openInkStylePanel()
}

/// The debug control's and the latency harness's way into the note view: reading and setting where it is, drawing it offscreen,
/// dumping its text layout, and the pan tests. The frame loop tells it of each frame it draws; nothing else calls it.
@MainActor package final class NoteViewDebug {
    private weak var host: NoteViewDebugHost?
    private let mover: NoteViewportController
    private let canvasSession: CanvasSession
    private let cards: CompanionCardLayer
    private let documentEditor: DocumentEditor
    package init(host: NoteViewDebugHost, mover: NoteViewportController, canvasSession: CanvasSession, cards: CompanionCardLayer, editor: DocumentEditor) {
        self.host = host; self.mover = mover; self.canvasSession = canvasSession; self.cards = cards; documentEditor = editor
    }

    package var viewport: Viewport {
        get { mover.viewport }
        set { mover.stopCentring(); mover.viewport = newValue; host?.requestRedraw() }
    }
    /// What the canvas camera is (nil on a Note).
    package var camera: CanvasCamera? { canvasSession.active ? canvasSession.camera : nil }
    func setCamera(_ camera: CanvasCamera) { canvasSession.set(camera) }
    func canvasPanels(_ name: String) {
        if name == "waypoints" { canvasSession.showWaypoints(from: canvasSession.controls) }
        else if name == "minimap" { canvasSession.showsMinimap.toggle() }
    }
    package func scroll(x: Float, y: Float) { host?.scrollGesture(x: x, y: y) }
    package func scrollEnd() { host?.scrollGestureEnded() }
    package func openStylePanel() { host?.openInkStylePanel() }
    func companionDrawing(_ action: String) { cards.debugDrawing(action) }
    func dragFree(_ index: Int, dx: CGFloat, dy: CGFloat) {
        let free = host?.freeTextEditors ?? []
        if free.indices.contains(index) { free[index].editor.debugDragFree(dx: dx, dy: dy) }
    }
    func editFree(_ index: Int, text: String) {
        let free = host?.freeTextEditors ?? []
        guard free.indices.contains(index) else { return }
        free[index].editor.debugSetText(text); free[index].editor.flush()
    }

    /// Draws the shown note and the live layer into a small offscreen texture and counts the pixels that are
    /// not paper: what "the note renders" means without looking at the screen. Nil without a GPU.
    package func inkPixels() -> Int? {
        guard let host, let renderer = host.renderer, let device = host.device else { return nil }
        let w = 960, h = 600
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
        desc.usage = [.renderTarget, .shaderRead]; desc.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: desc) else { return nil }
        let view = Viewport(left: viewport.left, top: viewport.top, zoom: viewport.zoom)
        do { try renderer.render(host.shownDrawing, wet: host.wetFrame, viewport: view, dark: false, target: texture, paperless: true) }
        catch { return nil }
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        texture.getBytes(&bytes, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        let paper = Array(bytes[0..<4])
        var n = 0
        for i in stride(from: 0, to: bytes.count, by: 4) where Array(bytes[i..<i + 4]) != paper { n += 1 }
        return n
    }

    /// Measurement only (native pad N.0): the shown note's text layout as this view draws it, in canvas units, as JSON: every visual line of the
    /// document and of each free block (UTF-16 range, fragment top, the baseline and first glyph's x that the pad's layout message sends, and the
    /// x of each character from the line's left), the column, and every companion card with the rectangle `positionText` gives it. Read by the
    /// joined test; never used by the app.
    package func layoutJSON() -> String {
        func fragments(_ editor: DocumentEditor, origin: CGPoint) -> [[String: Any]] {
            guard let manager = editor.textView.layoutManager, let container = editor.textView.textContainer else { return [] }
            manager.ensureLayout(for: container)
            return editor.visualLines(origin: origin).map { line in
                var xs: [Double] = []
                var i = line.chars.location
                while i < NSMaxRange(line.chars) { xs.append(Double(manager.location(forGlyphAt: manager.glyphIndexForCharacter(at: i)).x)); i += 1 }
                return ["start": line.chars.location, "end": NSMaxRange(line.chars), "x": Double(line.used.minX), "top": Double(line.rect.minY),
                        "h": Double(line.rect.height), "usedTop": Double(line.used.minY), "usedH": Double(line.used.height), "usedW": Double(line.used.width),
                        "gx": Double(line.x), "baseline": Double(line.baseline), "xs": xs]
            }
        }
        let placed = cards.identified.map { (id, view, x, y, w, h) -> [String: Any] in
            ["id": id ?? "", "kind": String(describing: type(of: view)), "x": Double(x), "y": Double(y), "w": Double(w), "h": Double(h)]
        }
        let free = (host?.freeTextEditors ?? []).map { b -> [String: Any] in
            ["x": Double(b.x), "y": Double(b.y), "width": Double(b.width), "text": b.editor.textView.string, "lines": fragments(b.editor, origin: CGPoint(x: b.x, y: b.y))]
        }
        // The lines `showCompanion` hands the core's margin layout, measured again now by the same call.
        var page = DocumentPage(title: "", text: documentEditor.textView.string)
        page.drawingHeights = documentEditor.drawingHeights; page.imageGaps = documentEditor.imageGaps
        let marginLines = DocumentLayout.lines(note: page, width: documentEditor.textWidth).map { ["start": $0.range.location, "end": NSMaxRange($0.range), "top": Double($0.rect.minY)] as [String: Any] }
        let root: [String: Any] = [
            "marginLines": marginLines,
            "text": documentEditor.textView.string, "columnLeft": Double(documentEditor.columnLeft), "columnRight": Double(documentEditor.columnRight),
            "textWidth": Double(documentEditor.textWidth), "pageWidth": Double(documentEditor.pageWidth),
            "textScale": Double(AppPreferences.shared.textScale), "lineSpacing": Double(AppPreferences.shared.values.lineSpacing.multiplier),
            "lines": fragments(documentEditor, origin: .zero), "free": free, "cards": placed,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys]) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }
    // MARK: Debug pan trace (debug flag only)

    /// One presented frame while the pan test runs: the viewport the ink was drawn at, the viewport the text layer's
    /// frame says it is at right after the same present call, and how the frame was presented.
    private struct PanFrame { var ink: Viewport; var text: Viewport; var transaction: Bool; var moved: Bool }
    private var panTrace: [PanFrame]?
    private var panLast: Viewport?

    /// The frame loop's note of a presented frame: nothing unless a pan test is being traced.
    package func framePresented(ink: Viewport, transaction: Bool) {
        guard panTrace != nil, let host, host.documentShown, host.textLayerSize.width > 0 else { return }
        let scale = host.textLayerSize.width / CGFloat(ink.visibleSize(host.textLayerSize).x)
        let origin = documentEditor.frame.origin
        let text = Viewport(left: Float(-origin.x / scale), top: Float(-origin.y / scale), zoom: ink.zoom)
        panTrace?.append(PanFrame(ink: ink, text: text, transaction: transaction, moved: panLast.map { $0 != ink } ?? false))
        panLast = ink
    }

    /// Pans the view programmatically for `seconds` (a sweep of the page, 120 steps a second) while the caller
    /// replays ink, and traces every presented frame. `debugPanReport` reads the result.
    package func panStart(seconds: Double) {
        panTrace = []; panLast = nil
        let start = CACurrentMediaTime(), base = mover.viewport
        let timer = Timer(timeInterval: 1.0 / 120, repeats: true) { [weak self] timer in
            let finished = MainActor.assumeIsolated {
                guard let self else { return true }
                let t = CACurrentMediaTime() - start
                if t >= seconds { return true }
                var next = base
                next.top = base.top + Float(400 * (1 - cos(t * 6)) / 2)
                next.left = base.left + Float(60 * sin(t * 9))
                self.mover.stopCentring()
                self.mover.viewport = next; self.host?.requestRedraw()
                return false
            }
            if finished { timer.invalidate() }
        }
        RunLoop.main.add(timer, forMode: .common)
    }
    /// Frames traced, frames where text and ink viewports differ, frames that moved and were not presented through the
    /// transaction (both must be 0), and how many frames each way.
    package func panReport() -> String? {
        guard let trace = panTrace else { return nil }
        panTrace = nil
        func differs(_ a: Viewport, _ b: Viewport) -> Bool { abs(a.left - b.left) > 0.05 || abs(a.top - b.top) > 0.05 }
        let split = trace.filter { differs($0.ink, $0.text) }.count
        let moving = trace.filter { $0.moved }
        let unsynced = moving.filter { !$0.transaction }.count
        return "pan-sync [\(host?.presentationName ?? "-")]: \(trace.count) frames, \(split) with text and ink at different viewports, \(moving.count) moved, \(unsynced) moved without the transaction, \(trace.filter { $0.transaction }.count) transaction, \(trace.filter { !$0.transaction }.count) arrival"
    }

    // MARK: Debug pan bench (debug flag only; `code/shared/latency/run.sh pan`)

    /// Frame times while the view pans: when each frame was presented, and its CPU encode and GPU time.
    private final class PanBench: @unchecked Sendable {
        let lock = NSLock()
        var presented: [UInt64] = [], encode: [Double] = [], gpu: [Double] = [], fallback = 0, frames = 0
        func add(_ body: (PanBench) -> Void) { lock.lock(); body(self); lock.unlock() }
    }
    private var panBench: PanBench?

    /// The frame loop's stage callback: while a pan bench runs, wrapped so the frame is counted and timed.
    package func frameStage(_ stage: inout (@Sendable (String, UInt64) -> Void)?) {
        guard let bench = panBench else { return }
        let inner = stage
        bench.add { $0.frames += 1 }
        stage = { name, ns in
            inner?(name, ns)
            if name.hasPrefix("presented") { bench.add { $0.presented.append(ns); if name != "presented" { $0.fallback += 1 } } }
        }
    }

    /// Pans the shown note or canvas programmatically for `seconds` (a sweep, moved 120 times a second, as a trackpad does)
    /// and reports one line: presented-to-presented frame intervals, encode and GPU time per frame (ms).
    package func panBench(seconds: Double, report: @escaping @MainActor (String) -> Void) {
        let bench = PanBench()
        panBench = bench
        host?.renderer?.frameTimes = { encode, gpu, _ in bench.add { $0.encode.append(encode); $0.gpu.append(gpu) } }
        let start = CACurrentMediaTime(), baseView = mover.viewport, baseCamera = camera
        let timer = Timer(timeInterval: 1.0 / 120, repeats: true) { [weak self] timer in
            let finished = MainActor.assumeIsolated { () -> Bool in
                guard let self else { return true }
                let t = CACurrentMediaTime() - start
                if t >= seconds { return true }
                let dx = 1500 * sin(t * 2.1), dy = 900 * (1 - cos(t * 1.3)) / 2
                if let c = baseCamera {
                    self.canvasSession.set(CanvasCamera(left: c.left + dx, top: c.top + dy, zoom: c.zoom))
                } else {
                    var next = baseView
                    next.left = baseView.left + Float(dx / 4); next.top = baseView.top + Float(dy)
                    self.mover.stopCentring()
                    self.mover.viewport = next
                }
                self.host?.requestRedraw()
                return false
            }
            if finished {
                timer.invalidate()
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.panBench = nil; self.host?.renderer?.frameTimes = nil
                    // Late presented handlers and GPU completions land within a frame or two.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { report(Self.benchReport(bench, strokes: self.host?.shownDrawing?.strokes.count ?? 0)) }
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
    }

    private static func benchReport(_ b: PanBench, strokes: Int) -> String {
        b.lock.lock(); defer { b.lock.unlock() }
        let p = b.presented.sorted()
        let gaps = zip(p.dropFirst(), p).map { Double($0 &- $1) / 1e6 }.sorted()
        func q(_ v: [Double], _ x: Double) -> Double { v.isEmpty ? -1 : v[min(v.count - 1, Int(Double(v.count) * x))] }
        let e = b.encode.sorted(), g = b.gpu.sorted()
        return String(format: "pan-bench strokes=%d frames=%d interval p50 %.2f p95 %.2f max %.2f ms; encode p50 %.2f p95 %.2f ms; gpu p50 %.2f p95 %.2f max %.2f ms; over-16.7ms=%d presented-fallback=%d",
                      strokes, b.frames, q(gaps, 0.5), q(gaps, 0.95), gaps.last ?? -1, q(e, 0.5), q(e, 0.95), q(g, 0.5), q(g, 0.95), g.last ?? -1,
                      gaps.filter { $0 > 16.7 }.count, b.fallback)
    }
}
#endif
