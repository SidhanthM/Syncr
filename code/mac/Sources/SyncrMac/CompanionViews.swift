import AppKit
import SyncrCore
import SyncrCompanion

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

/// A margin note beside its passage, in canvas units: one small dot, then the companion's words in large
/// serif. No card and no border. Its actions appear in quiet sans beneath on hover.
@MainActor package final class MarginCard: NSView {
    package static let width: CGFloat = 1000
    var hover: ((Bool) -> Void)?
    private(set) var fittedHeight: CGFloat = 0
    private let actions: NSStackView
    package override var isFlipped: Bool { true }

    init(text: String, caption: String, sources: [CompanionSource], colour: NSColor, pin: @escaping () -> Void,
         pinned: Bool, dismiss: @escaping () -> Void, add: @escaping () -> Void, read: @escaping () -> Void, discuss: @escaping () -> Void, footnote: String? = nil) {
        actions = NSStackView(views: [
            ActionButton(link: pinned ? "Unpin" : "Pin", size: 34, action: pin),
            ActionButton(link: "Add to note", size: 34, action: add),
            ActionButton(link: "Dismiss", size: 34, action: dismiss),
            ActionButton(link: "Read aloud", size: 34, action: read),
            ActionButton(link: "Discuss", size: 34, action: discuss)
        ])
        super.init(frame: .zero)
        let inner = Self.width - 56
        let dot = ThemedView()
        dot.fill = colour
        dot.radius = 10
        dot.frame = CGRect(x: 0, y: 26, width: 20, height: 20)
        addSubview(dot)
        let label = RichTextView()
        let labelHeight = label.show(text, size: 50, width: inner)
        label.translatesAutoresizingMaskIntoConstraints = false
        label.widthAnchor.constraint(equalToConstant: inner).isActive = true
        label.heightAnchor.constraint(equalToConstant: labelHeight).isActive = true
        var views: [NSView] = [label]
        if !sources.isEmpty {
            let list = NSTextField(wrappingLabelWithString: sources.map { "↗ \($0.title) — \(URL(string: $0.url)?.host ?? $0.url)" }.joined(separator: "\n"))
            list.font = .systemFont(ofSize: 32)
            list.textColor = Theme.muted
            list.isSelectable = true
            list.preferredMaxLayoutWidth = inner
            list.toolTip = sources.map(\.url).joined(separator: "\n")
            views.append(list)
        }
        if let footnote {
            let line = NSTextField(wrappingLabelWithString: footnote)
            line.font = .systemFont(ofSize: 30); line.textColor = Theme.muted; line.preferredMaxLayoutWidth = inner
            views.append(line)
        }
        if !caption.isEmpty {
            let who = NSTextField(labelWithString: caption)
            who.font = .systemFont(ofSize: 34)
            who.textColor = Theme.muted
            actions.insertArrangedSubview(who, at: 0)
        }
        actions.spacing = 40
        actions.alphaValue = 0
        views.append(actions)
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 16
        stack.setCustomSpacing(26, after: views[views.count - 2])
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 56), stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor)
        ])
        fittedHeight = ceil(stack.fittingSize.height)
        toolTip = caption
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    package override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow], owner: self))
    }
    package override func mouseEntered(with event: NSEvent) {
        if AppPreferences.shared.reducedMotion { actions.alphaValue = 1 } else { NSAnimationContext.runAnimationGroup { $0.duration = Motion.hover; $0.timingFunction = Motion.easeOut; actions.animator().alphaValue = 1 } }
        hover?(true)
    }
    package override func mouseExited(with event: NSEvent) {
        if AppPreferences.shared.reducedMotion { actions.alphaValue = 0 } else { NSAnimationContext.runAnimationGroup { $0.duration = Motion.hover; $0.timingFunction = Motion.easeOut; actions.animator().alphaValue = 0 } }
        hover?(false)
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

/// A step-by-step companion drawing set on the page under its passage, in canvas units: thin ink lines,
/// serif labels, a serif caption for the current step left of a quiet stepper, "See it larger" beneath.
@MainActor final class DrawingCard: NSView {
    let drawing: SyncrCompanion.Drawing
    private let image = NSImageView()
    private let caption = NSTextField(labelWithString: "")
    private let counter = NSTextField(labelWithString: "")
    private var step = 0
    private var timer: Timer?
    private var larger: NSWindow?
    override var isFlipped: Bool { true }
    /// Extra height under the picture for the caption, stepper and "See it larger".
    static let chrome: CGFloat = 180

    init(_ drawing: SyncrCompanion.Drawing) {
        self.drawing = drawing
        super.init(frame: .zero)
        caption.font = Theme.serif(38)
        caption.textColor = Theme.soft
        caption.lineBreakMode = .byTruncatingTail
        caption.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        counter.font = .monospacedDigitSystemFont(ofSize: 32, weight: .regular)
        counter.textColor = Theme.muted
        let stepper = NSStackView(views: [
            caption,
            ActionButton(link: "‹", size: 36) { [weak self] in self?.advance(-1) },
            counter,
            ActionButton(link: "›", size: 36) { [weak self] in self?.advance(1) },
            ActionButton(link: "↻", size: 34) { [weak self] in self?.replay() }
        ])
        stepper.spacing = 36
        let larger = ActionButton(link: "See it larger", size: 32) { [weak self] in self?.enlarge() }
        image.imageScaling = .scaleProportionallyUpOrDown
        image.imageAlignment = .alignTopLeft
        let stack = NSStackView(views: [image, stepper, larger])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 18
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            image.widthAnchor.constraint(equalTo: widthAnchor), image.heightAnchor.constraint(equalToConstant: drawing.height),
            stepper.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor)
        ])
        step = drawing.steps.count
        render()
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); render() }

    func debug(_ action: String) {
        switch action {
        case "previous": advance(-1)
        case "next": advance(1)
        case "replay": replay()
        case "larger": enlarge()
        default: break
        }
    }
    private func advance(_ n: Int) {
        timer?.invalidate()
        step = max(0, min(drawing.steps.count, step + n))
        render()
    }
    /// Thinner than handwriting, in the Ink token on the page itself.
    private var style: SketchRenderer.Style {
        var ink = Theme.ink.cgColor, muted = Theme.muted.cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance { ink = Theme.ink.cgColor; muted = Theme.muted.cgColor }
        return SketchRenderer.Style(background: nil, ink: ink, secondary: muted, lineWidth: 1.1,
                                    labelFont: { Theme.serif($0) }, serifLabelSize: 13)
    }
    private func render() {
        if let cg = SketchRenderer.image(drawing, through: step, scale: 2, style: style) {
            image.image = NSImage(cgImage: cg, size: NSSize(width: drawing.width, height: drawing.height))
        }
        counter.stringValue = "\(step)/\(drawing.steps.count)"
        caption.stringValue = step > 0 ? drawing.steps[step - 1].caption : drawing.title
    }
    private func replay() {
        timer?.invalidate()
        step = 0
        render()
        timer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.step += 1
                self.render()
                if self.step >= self.drawing.steps.count { self.timer?.invalidate() }
            }
        }
    }
    private func enlarge() {
        let view = DrawingCard(drawing)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: min(1100, drawing.width), height: min(850, drawing.height + 160)),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = drawing.title
        window.backgroundColor = Theme.page
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.drawsBackground = false
        view.frame = CGRect(x: 0, y: 0, width: max(1100, drawing.width), height: drawing.height + Self.chrome)
        scroll.documentView = view
        window.contentView = scroll
        window.isReleasedWhenClosed = false
        window.center()
        window.makeKeyAndOrderFront(nil)
        larger = window
    }
}
