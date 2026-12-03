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

/// A drawing stored by the first companion. Read-only: nothing writes one any more, and the core checked its bounds when it was
/// stored.
package struct StoredDrawing {
    package let title: String
    package let width: Double, height: Double
    package let steps: [CompanionDrawingStep]
    package init?(_ body: CompanionBody) {
        guard case .drawing(_, let title, let width, let height, let steps) = body else { return nil }
        self.title = title; self.width = width; self.height = height; self.steps = steps
    }
    /// The first `step` steps at `scale` pixels to a unit: thin lines, serif labels from 13 units up and quieter small ones.
    @MainActor package func image(through step: Int, scale: Double = 2, ink: CGColor, secondary: CGColor) -> CGImage? {
        let pixelWidth = Int(width * scale), pixelHeight = Int(height * scale)
        guard pixelWidth > 0, pixelHeight > 0, pixelWidth <= 3200, pixelHeight <= 3200,
              let context = CGContext(data: nil, width: pixelWidth, height: pixelHeight, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.translateBy(x: 0, y: CGFloat(pixelHeight)); context.scaleBy(x: scale, y: -scale)
        context.setStrokeColor(ink); context.setFillColor(ink)
        context.setLineCap(.round); context.setLineJoin(.round)
        var index = 0
        /// A line through the points, with a small deterministic wobble that never changes the stored geometry.
        func trace(_ points: [DrawingPoint]) {
            guard let first = points.first else { return }
            context.beginPath(); context.move(to: CGPoint(x: first.x, y: first.y))
            for (i, point) in points.dropFirst().enumerated() {
                let previous = points[i]
                context.addQuadCurve(to: CGPoint(x: point.x, y: point.y), control: CGPoint(x: (previous.x + point.x) / 2 + sin(Double(index + i)) * 0.7, y: (previous.y + point.y) / 2 + cos(Double(index + i)) * 0.7))
            }
        }
        for shown in steps.prefix(max(0, min(step, steps.count))) {
            for primitive in shown.primitives {
                index += 1; context.setLineWidth(1.1 + Double(index % 4) * 1.1 / 15)
                switch primitive {
                case .line(let from, let to): trace([from, to]); context.strokePath()
                case .polyline(let points): trace(points); context.strokePath()
                case .shadedRegion(let points):
                    trace(points); context.closePath(); context.saveGState(); context.setAlpha(0.14); context.drawPath(using: .fillStroke); context.restoreGState()
                case .arrow(let from, let to):
                    trace([from, to]); context.strokePath()
                    let a = atan2(to.y - from.y, to.x - from.x)
                    context.move(to: CGPoint(x: to.x - 10 * cos(a - 0.4), y: to.y - 10 * sin(a - 0.4)))
                    context.addLine(to: CGPoint(x: to.x, y: to.y)); context.addLine(to: CGPoint(x: to.x - 10 * cos(a + 0.4), y: to.y - 10 * sin(a + 0.4))); context.strokePath()
                case .rectangle(let x, let y, let w, let h): context.stroke(CGRect(x: x, y: y, width: w, height: h))
                case .ellipse(let x, let y, let w, let h): context.strokeEllipse(in: CGRect(x: x, y: y, width: w, height: h))
                case .dot(let x, let y, let size): context.fillEllipse(in: CGRect(x: x - size / 2, y: y - size / 2, width: size, height: size))
                case .label(let x, let y, let text, let size):
                    let primary = size >= 13
                    let attributes: [NSAttributedString.Key: Any] = [.font: primary ? Theme.serif(size) : NSFont.systemFont(ofSize: size),
                                                                     .foregroundColor: NSColor(cgColor: primary ? ink : secondary) ?? .black]
                    NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
                    text.draw(in: CGRect(x: x, y: y, width: max(0, width - x), height: max(0, height - y)), withAttributes: attributes)
                    NSGraphicsContext.restoreGraphicsState()
                }
            }
        }
        return context.makeImage()
    }
}

/// A step-by-step companion drawing set on the page under its passage, in canvas units: thin ink lines,
/// serif labels, a serif caption for the current step left of a quiet stepper, "See it larger" beneath.
@MainActor final class DrawingCard: NSView {
    let drawing: StoredDrawing
    private let image = NSImageView()
    private let caption = NSTextField(labelWithString: "")
    private let counter = NSTextField(labelWithString: "")
    private var step = 0
    private var timer: Timer?
    private var larger: NSWindow?
    override var isFlipped: Bool { true }
    /// Extra height under the picture for the caption, stepper and "See it larger".
    static let chrome: CGFloat = 180

    init(_ drawing: StoredDrawing) {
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
    /// In the Ink token on the page itself.
    private func render() {
        var ink = Theme.ink.cgColor, muted = Theme.muted.cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance { ink = Theme.ink.cgColor; muted = Theme.muted.cgColor }
        if let cg = drawing.image(through: step, ink: ink, secondary: muted) {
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
