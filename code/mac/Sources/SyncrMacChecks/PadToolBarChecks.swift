import AppKit
import Foundation
import SyncrCore
import SyncrMacKit

// Tablet tools v1, part B: the pad's tool bar as it draws. Each key chip sits clear of its glyph; the bar and a tool's options are the
// window's own raised surface in both themes (never system popover chrome); the options open beside the bar and close again; a rebind
// changes the chip.

@MainActor func padToolBarChecks() throws {
    var count = 0
    func ok(_ condition: @autoclosure () throws -> Bool, _ message: String) throws { count += 1; try check(condition(), message) }

    // Geometry: whatever the key, the chip is inside the cell and never touches the glyph.
    for key in ["P", "1", "⌥E", "⇧⌘Z", "⌃⌥⇧⌘W"] {
        let place = PadToolCell.layout(key: key)
        guard let chip = place.chip else { throw CheckFailure(description: "\(key): a chip") }
        try ok(!chip.insetBy(dx: -1, dy: -1).intersects(place.glyph), "the \(key) chip keeps a point clear of the glyph")
        try ok(CGRect(x: 0, y: 0, width: PadToolCell.size, height: PadToolCell.size).contains(chip), "the \(key) chip stays in its cell")
    }
    let bare = PadToolCell.layout(key: "")
    try ok(bare.chip == nil && abs(bare.glyph.midY - PadToolCell.size / 2) < 0.01, "without a key the glyph is centred")

    // Pixels: a cell drawn with its chip has ink in the glyph and in the chip, and none in the rows between them.
    let cell = PadToolCell(label: "Pen")
    cell.appearance = NSAppearance(named: .aqua)
    cell.art = PenArtData.fountain
    cell.key = "⌥P"
    guard let bitmap = cell.bitmapImageRepForCachingDisplay(in: cell.bounds) else { throw CheckFailure(description: "cell bitmap") }
    cell.cacheDisplay(in: cell.bounds, to: bitmap)
    let scale = CGFloat(bitmap.pixelsWide) / cell.bounds.width
    func inked(_ rect: CGRect) -> Int {
        var n = 0
        for y in Int(rect.minY * scale)..<Int(rect.maxY * scale) {
            for x in Int(rect.minX * scale)..<Int(rect.maxX * scale) where (bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.2 { n += 1 }
        }
        return n
    }
    let place = PadToolCell.layout(key: "⌥P")
    try ok(inked(place.glyph) > 20 && inked(place.chip!) > 10, "the glyph and its chip are drawn")
    try ok(inked(CGRect(x: place.chip!.minX, y: place.glyph.maxY + 0.5, width: place.chip!.width, height: place.chip!.minY - place.glyph.maxY - 1)) == 0,
           "nothing is drawn between the glyph and the chip")

    // The bar in a window-sized host: shown, its options beside it on the raised surface, closed again, and a rebind on the chip.
    let tools = PadTools()
    var sent: [PadToolMessage] = []
    tools.onLocalChange = { sent.append($0) }
    let host = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 700))
    let bar = PadToolBarView()
    bar.attach(tools)
    host.addSubview(bar)
    bar.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([bar.leadingAnchor.constraint(equalTo: host.leadingAnchor, constant: 14), bar.centerYAnchor.constraint(equalTo: host.centerYAnchor)])
    host.layoutSubtreeIfNeeded()
    bar.setShown(true, reducedMotion: true)
    try ok(!bar.isHidden && bar.alphaValue == 1, "the bar shows (at once with reduced motion)")
    func cells(_ view: NSView) -> [PadToolCell] { view.subviews.flatMap { ($0 as? PadToolCell).map { [$0] } ?? cells($0) } }
    func named(_ label: String) -> PadToolCell? { cells(bar).first { $0.accessibilityLabel() == label } }
    try ok(cells(bar).count == 8, "Pen, Highlighter, Eraser, Lasso, Typing, Undo, Redo, More")
    try ok(named("Eraser")?.key == "E" && named("Undo")?.key == "⌘Z", "each cell shows its key, the bare tool letters and the existing Undo")
    bar.bindings = { $0 == .toolEraser ? KeyBinding("e", [.option]) : KeyBinding.defaultBinding(for: $0) }
    bar.refresh()
    try ok(named("Eraser")?.key == "⌥E", "a rebind changes the chip")

    _ = named("Pen")?.accessibilityPerformPress()
    try ok(bar.optionsShown, "a second click on the chosen Pen opens its options")
    guard let panel = host.subviews.compactMap({ $0 as? RaisedSurface }).first else { throw CheckFailure(description: "options on a raised surface") }
    try ok(abs(panel.frame.minX - (bar.frame.maxX + 8)) < 0.5 && panel.frame.height > 60 && host.bounds.contains(panel.frame), "beside the bar, inside the editor")
    for (name, dark) in [("aqua", false), ("darkAqua", true)] {
        host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        var surface: CGColor?, expected: CGColor?
        host.effectiveAppearance.performAsCurrentDrawingAppearance {
            panel.updateLayer(); bar.updateLayer()
            surface = panel.layer?.backgroundColor
            expected = Theme.lifted.cgColor
        }
        try ok(surface != nil && surface == expected, "the options are the theme's floating colour in \(name)")
        let luminance: CGFloat = NSColor(cgColor: surface!)?.usingColorSpace(.sRGB).map { (c: NSColor) -> CGFloat in 0.2126 * c.redComponent + 0.7152 * c.greenComponent + 0.0722 * c.blueComponent } ?? -1
        try ok(dark ? luminance < 0.3 : luminance > 0.7, "and read as \(dark ? "dark" : "light") (\(luminance))")
    }
    _ = named("Pen")?.accessibilityPerformPress()
    try ok(!bar.optionsShown && !host.subviews.contains { $0 is RaisedSurface }, "a third click closes them")
    _ = named("Pen")?.accessibilityPerformPress()
    _ = named("Eraser")?.accessibilityPerformPress()
    try ok(!bar.optionsShown && tools.tool == .eraser && sent.last?.tool == .eraser, "choosing another tool closes them and sends the tool")
    _ = named("Lasso")?.accessibilityPerformPress(); _ = named("Lasso")?.accessibilityPerformPress()
    try ok(bar.optionsShown, "the Lasso has options too")
    tools.adopt(PadToolMessage(tool: .pen, pen: .fountain, sizes: [:], inks: [:], lassoBox: false, n: 1))
    bar.refresh()
    try ok(!bar.optionsShown, "the phone choosing another tool closes them")
    bar.setShown(false, reducedMotion: true)
    try ok(bar.isHidden, "the bar leaves")
    print("Pad tool bar checks: OK (\(count) checks)")
}
