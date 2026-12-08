import AppKit
import SyncrCore

/// Canvas-space layer for margin notes and drawings. Clicks that miss them fall through to the canvas.
@MainActor package final class CompanionOverlay: NSView {
    static func colour(_ value: InkColour) -> NSColor {
        // Plain ink is the quiet default: a muted mark, since colour means state.
        switch value { case .ink: Theme.muted; case .red: .systemRed; case .green: .systemGreen; case .blue: .systemBlue; case .orange: .systemOrange }
    }
    package override var isFlipped: Bool { true }
    package override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === self ? nil : hit
    }
}

/// Holds an action closure for controls that only offer target/action.
@MainActor final class ClosureTarget: NSObject {
    private static var key = 0
    private let run: () -> Void
    private init(_ run: @escaping () -> Void) { self.run = run }
    static func attach(to object: NSObject, _ run: @escaping () -> Void) -> ClosureTarget {
        let target = ClosureTarget(run)
        objc_setAssociatedObject(object, &key, target, .OBJC_ASSOCIATION_RETAIN)
        return target
    }
    @objc func fire() { run() }
}

/// A sketch's caption under it, in the companion's serif, with its two glyphs. The sketch being drawn shows its step's caption and
/// no controls.
@MainActor final class SketchCaption: NSView {
    /// Between the sketch's reach and its caption, and under the caption.
    static let gap: CGFloat = 16
    private static let font = Theme.serif(44)
    private(set) var fittedHeight: CGFloat = 0
    override var isFlipped: Bool { true }
    /// The room a caption takes under its sketch.
    static func room(_ caption: String, width: CGFloat) -> CGFloat { gap * 2 + height(caption, width: width) }
    private static func height(_ caption: String, width: CGFloat) -> CGFloat {
        let text = caption.isEmpty ? 0 : ceil(NSAttributedString(string: caption, attributes: [.font: font])
            .boundingRect(with: CGSize(width: width, height: 10_000), options: [.usesLineFragmentOrigin]).height)
        return text + ThreadCard.control
    }
    init(_ caption: String, width: CGFloat, replay: (() -> Void)?, remove: (() -> Void)?) {
        super.init(frame: .zero)
        fittedHeight = Self.height(caption, width: width)
        let label = NSTextField(wrappingLabelWithString: caption)
        label.font = Self.font; label.textColor = Theme.ink; label.preferredMaxLayoutWidth = width
        label.frame = CGRect(x: 0, y: 0, width: width, height: fittedHeight - ThreadCard.control)
        addSubview(label)
        var x: CGFloat = 0
        for (art, name, run) in [(PenArtData.page_replay, "Replay the drawing", replay), (PenArtData.page_bin, "Remove the drawing", remove)] {
            guard let run else { continue }
            let b = InkGlyphButton(art, label: name, cell: ThreadCard.control, glyph: 72, run: run)
            b.frame.origin = CGPoint(x: x, y: fittedHeight - ThreadCard.control); x += ThreadCard.control
            addSubview(b)
        }
    }
    required init?(coder: NSCoder) { fatalError("not used") }
}
