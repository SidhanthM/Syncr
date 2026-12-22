import AppKit
import SyncrCore

/// What is known of a sketch being waited for, and so all the plan strip may say: every word of it is true when it shows.
package struct SketchPlan: Equatable {
    /// What an Ask said it is about to draw.
    package var brief: String?
    /// What the arriving item says it is, and the names in it so far.
    package var label: String?
    package var parts: [String] = []
    package var hedging = false, restarting = false
    /// Marks on handwriting: it is the writing that is read.
    package var handwriting = false
    /// The drawing was refused and the pass is answering in words instead: only Stop is left.
    package var inWords = false
    /// The owner is typing a redirect: nothing new is drawn.
    package var held = false
    /// A redirect waiting for the answer in flight to be written: nothing is being read yet, and only Stop is left.
    package var queued = false
    /// False once the sketch is being stored.
    package var stoppable = true

    /// Shared core projection so Mac and phone never drift on strip copy or button visibility.
    package var view: SketchWaitView {
        sketchWaitView(input: SketchWaitInput(
            brief: brief, label: label, hedging: hedging, restarting: restarting,
            handwriting: handwriting, inWords: inWords, held: held, queued: queued, stoppable: stoppable))
    }
    package var message: String { view.message }
    package var note: String? { view.note }
}

/// The sketch being waited for or drawn, as the page overlay shows it.
package struct SketchWait: Equatable {
    package let id: String
    /// The typed passage it is of; nil for marks on handwriting, which `box` (canvas units) places.
    package let passage: NSRange?
    package let box: CGRect?
    package let plan: SketchPlan
}

/// The plan strip at the sketch's place: what is known so far, its names as chips, Stop, Change… and the redirect's one line.
@MainActor package final class SketchStrip: RaisedSurface, NSTextFieldDelegate {
    var stop: () -> Void = {}
    /// The redirect field opened or closed.
    var hold: (Bool) -> Void = { _ in }
    var redirect: (String) -> Void = { _ in }
    private let message = NSTextField(wrappingLabelWithString: "")
    private let note = NSTextField(wrappingLabelWithString: "")
    private let chips = SketchChips()
    private var stopButton: SheetButton!
    private var changeButton: SheetButton!
    private let field = SheetField(placeholder: "Draw it another way…")
    /// What the chips show: they stand still while the field is open, so it does not move under the owner's typing.
    private var parts: [String] = []
    private var fitted: (plan: SketchPlan, width: CGFloat)?

    package var shownMessage: String { message.stringValue }
    package var shownNote: String? { note.isHidden ? nil : note.stringValue }
    package var shownParts: [String] { chips.isHidden ? [] : chips.words }
    package var redirecting: Bool { !field.isHidden }
    package var redirectField: NSTextField { field.field }
    /// Stop and Change…, while they are offered.
    package var buttons: [NSButton] { [stopButton, changeButton].filter { !$0.isHidden } }

    package init() {
        super.init(radius: 12)
        message.font = .systemFont(ofSize: 13); message.textColor = Theme.ink
        note.font = .systemFont(ofSize: 12); note.textColor = Theme.muted
        stopButton = SheetButton("Stop") { [weak self] in self?.stop() }
        changeButton = SheetButton("Change…") { [weak self] in
            guard let self else { return }
            self.hold(!self.redirecting)
        }
        field.translatesAutoresizingMaskIntoConstraints = true
        field.isHidden = true
        field.field.delegate = self
        field.field.setAccessibilityLabel("Change the sketch")
        for button in [stopButton!, changeButton!] { button.translatesAutoresizingMaskIntoConstraints = true }
        for view in [message, note, chips, stopButton!, changeButton!, field] as [NSView] { addSubview(view) }
        setAccessibilityLabel("Sketch plan")
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    /// Shows `plan` across `width` points.
    func fit(_ plan: SketchPlan, width: CGFloat) {
        if let fitted, fitted.plan == plan, fitted.width == width { return }
        fitted = (plan, width)
        let pad: CGFloat = 12, inner = width - 2 * pad
        var y = pad
        func put(_ view: NSView, _ height: CGFloat, after gap: CGFloat = 0) {
            view.isHidden = false
            y += gap
            view.frame = CGRect(x: pad, y: y, width: inner, height: height)
            y += height
        }
        func tall(_ label: NSTextField) -> CGFloat { ceil(label.cell!.cellSize(forBounds: CGRect(x: 0, y: 0, width: inner, height: 10_000)).height) }
        if !plan.held { parts = plan.parts }
        let view = plan.view
        message.stringValue = view.message
        put(message, tall(message))
        note.stringValue = view.note ?? ""
        if view.note == nil { note.isHidden = true } else { put(note, tall(note), after: 2) }
        chips.words = parts
        if parts.isEmpty { chips.isHidden = true } else { put(chips, chips.height(for: inner), after: 6) }
        let opening = plan.held && field.isHidden
        if plan.held { put(field, SheetKit.controlHeight, after: 8) } else { closeField() }
        stopButton.isHidden = !view.canStop; changeButton.isHidden = !view.canChange
        if view.canStop || view.canChange {
            y += 8
            var x = pad
            for button in [stopButton!, changeButton!] where !button.isHidden {
                button.frame = CGRect(x: x, y: y, width: button.intrinsicContentSize.width, height: SheetKit.controlHeight)
                x = button.frame.maxX + 6
            }
            y += SheetKit.controlHeight
        }
        setFrameSize(NSSize(width: width, height: y + pad))
        if opening { window?.makeFirstResponder(field.field) }
    }

    /// The field goes, and the keys with it: a hidden field would still take them.
    func closeField() {
        if field.field.currentEditor() != nil { window?.makeFirstResponder(nil) }
        field.isHidden = true; field.stringValue = ""
    }

    /// Return redirects with what was typed (nothing typed just carries on); Escape carries on.
    package func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
        switch command {
        case #selector(NSResponder.insertNewline(_:)): redirect(field.stringValue)
        case #selector(NSResponder.cancelOperation(_:)): hold(false)
        default: return false
        }
        return true
    }
}

/// The sketch's names, wrapped within the strip.
@MainActor private final class SketchChips: NSView {
    var words: [String] = [] {
        didSet { if words != oldValue { needsDisplay = true; setAccessibilityLabel(words.joined(separator: ", ")) } }
    }
    private static let font = NSFont.systemFont(ofSize: 11.5)
    private static let row: CGFloat = 20, gap: CGFloat = 5
    override var isFlipped: Bool { true }

    private func boxes(for width: CGFloat) -> [CGRect] {
        var x: CGFloat = 0, y: CGFloat = 0
        return words.map { word in
            let w = min(width, ceil((word as NSString).size(withAttributes: [.font: Self.font]).width) + 14)
            if x > 0, x + w > width { x = 0; y += Self.row + Self.gap }
            defer { x += w + Self.gap }
            return CGRect(x: x, y: y, width: w, height: Self.row)
        }
    }
    func height(for width: CGFloat) -> CGFloat { boxes(for: width).last?.maxY ?? 0 }
    override func draw(_ dirtyRect: NSRect) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        for (word, box) in zip(words, boxes(for: bounds.width)) {
            let shape = NSBezierPath(roundedRect: box.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6)
            Theme.raised.setFill(); shape.fill()
            Theme.hairline.setStroke(); shape.stroke()
            (word as NSString).draw(in: box.insetBy(dx: 7, dy: 3), withAttributes: [.font: Self.font, .foregroundColor: Theme.soft, .paragraphStyle: paragraph])
        }
    }
}

/// One slow rose line under the passage being sketched, drawn once.
@MainActor package final class PassageUnderline: NSView {
    private let line = CAShapeLayer()
    private var drawn: String?
    package override var isFlipped: Bool { true }
    init() {
        super.init(frame: .zero)
        wantsLayer = true
        line.fillColor = nil; line.lineWidth = 1.5; line.lineCap = .round
        line.actions = ["path": NSNull(), "strokeColor": NSNull()]
        layer?.addSublayer(line)
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    package override func hitTest(_ point: NSPoint) -> NSView? { nil }
    /// Under each of `rects` for the sketch `id`; the line draws itself only when that sketch is new, and not with Reduce Motion.
    func show(_ rects: [CGRect], for id: String) {
        let path = CGMutablePath()
        for rect in rects {
            path.move(to: CGPoint(x: rect.minX, y: rect.maxY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        }
        line.path = path
        effectiveAppearance.performAsCurrentDrawingAppearance { line.strokeColor = Paper.accent.cgColor }
        isHidden = false
        guard id != drawn else { return }
        drawn = id
        line.removeAllAnimations()
        if AppPreferences.shared.reducedMotion { return }
        let draw = CABasicAnimation(keyPath: "strokeEnd")
        draw.fromValue = 0; draw.toValue = 1; draw.duration = 1
        draw.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        line.add(draw, forKey: "draw")
    }
    package var lineShown: CGRect { isHidden ? .null : line.path?.boundingBox ?? .null }
    /// Which sketch's line this is: a new one draws itself again.
    package var lineID: String? { isHidden ? nil : drawn }
}
