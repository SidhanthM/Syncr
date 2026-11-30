import AppKit
import Metal
import SyncrCore
import SyncrMacKit

@MainActor private final class FakeDebugHost: NoteViewDebugHost {
    var renderer: MeshRenderer?
    var device: MTLDevice?
    var shownDrawing: Drawing?
    var wetFrame: WetFrame?
    var textLayerSize = CGSize(width: 1200, height: 800)
    var documentShown = true
    var freeTextEditors: [(x: CGFloat, y: CGFloat, width: CGFloat, editor: DocumentEditor)] = []
    var presentationName = "test"
    var redraws = 0, gestures: [String] = []
    func requestRedraw() { redraws += 1 }
    func scrollGesture(x: Float, y: Float) { gestures.append("scroll \(x),\(y)") }
    func scrollGestureEnded() { gestures.append("end") }
    func openInkStylePanel() { gestures.append("style") }
}

/// The pan tests' counting, fed frames by hand: no view and no display.
@MainActor func noteViewDebugChecks() throws {
    let host = FakeDebugHost()
    let canvas = CanvasSession(), editor = DocumentEditor()
    let mover = NoteViewportController(canvasSession: canvas)
    let debug = NoteViewDebug(host: host, mover: mover, canvasSession: canvas, cards: CompanionCardLayer(editor: editor), editor: editor)
    /// Where the editor sits when the text is at `v`, as the view places it.
    func place(_ v: Viewport) {
        let scale = host.textLayerSize.width / CGFloat(v.visibleSize(host.textLayerSize).x)
        editor.setFrameOrigin(CGPoint(x: -CGFloat(v.left) * scale, y: -CGFloat(v.top) * scale))
    }
    debug.framePresented(ink: Viewport(), transaction: false)
    try check(debug.panReport() == nil, "debug driver: frames outside a pan test are not traced")
    debug.panStart(seconds: 0)
    let a = Viewport(left: 10, top: 20, zoom: 1.5), b = Viewport(left: 10, top: 90, zoom: 1.5)
    place(a); debug.framePresented(ink: a, transaction: true)
    place(b); debug.framePresented(ink: b, transaction: true)        // moved, in step
    place(a); debug.framePresented(ink: a, transaction: false)       // moved, without the transaction
    debug.framePresented(ink: b, transaction: true)                  // moved, the text left behind
    let report = debug.panReport() ?? ""
    try check(report == "pan-sync [test]: 4 frames, 1 with text and ink at different viewports, 3 moved, 1 moved without the transaction, 3 transaction, 1 arrival", "debug driver: \(report)")
    // The bench times what the frame loop's stage callback reports, and passes every stage on.
    var untouched: (@Sendable (String, UInt64) -> Void)?
    debug.frameStage(&untouched)
    try check(untouched == nil, "debug driver: with no bench the stage callback is left alone")
    var line: String?
    debug.panBench(seconds: 0.05) { line = $0 }
    final class Seen: @unchecked Sendable { var names: [String] = [] }
    let seen = Seen()
    for i in 0..<4 {
        var stage: (@Sendable (String, UInt64) -> Void)? = { name, _ in seen.names.append(name) }
        debug.frameStage(&stage)
        stage?("encoded", 0); stage?(i == 3 ? "presented (handler time)" : "presented", UInt64(i) * 20_000_000)
    }
    try spinMainLoop("bench report", timeout: 5) { line != nil }
    try check(seen.names.count == 8, "debug driver: every stage reaches the callback underneath")
    try check(line!.hasPrefix("pan-bench strokes=0 frames=4 interval p50 20.00 p95 20.00 max 20.00 ms") && line!.hasSuffix("over-16.7ms=3 presented-fallback=1"), "debug driver: \(line!)")
    debug.viewport = Viewport(left: 1, top: 2, zoom: 3)
    debug.scroll(x: 4, y: 5); debug.scrollEnd(); debug.openStylePanel()
    try check(mover.viewport == Viewport(left: 1, top: 2, zoom: 3) && host.redraws > 0 && host.gestures == ["scroll 4.0,5.0", "end", "style"], "debug driver: it sets the view and passes gestures to it")
    try check(debug.camera == nil && debug.inkPixels() == nil, "debug driver: no camera on a note, and nothing to draw with no GPU")
}
