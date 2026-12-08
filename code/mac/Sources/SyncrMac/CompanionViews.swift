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
         pinned: Bool, dismiss: @escaping () -> Void, add: @escaping () -> Void, read: @escaping () -> Void, discuss: @escaping () -> Void) {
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

/// A sketch's caption under it, in the companion's serif, with its two quiet controls (slice 3; the real ones come with slice 7).
/// The sketch being drawn shows its step's caption and no controls.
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
        return text + 48
    }
    init(_ caption: String, width: CGFloat, replay: (() -> Void)?, remove: (() -> Void)?) {
        super.init(frame: .zero)
        fittedHeight = Self.height(caption, width: width)
        let label = NSTextField(wrappingLabelWithString: caption)
        label.font = Self.font; label.textColor = Theme.ink; label.preferredMaxLayoutWidth = width
        label.frame = CGRect(x: 0, y: 0, width: width, height: fittedHeight - 48)
        addSubview(label)
        let controls = NSStackView(views: [replay.map { ActionButton(link: "Replay", size: 30, action: $0) }, remove.map { ActionButton(link: "Remove", size: 30, action: $0) }].compactMap { $0 })
        controls.spacing = 32
        controls.frame = CGRect(x: 0, y: fittedHeight - 44, width: width, height: 44)
        addSubview(controls)
    }
    required init?(coder: NSCoder) { fatalError("not used") }
}
