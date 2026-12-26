import AppKit
import SyncrCore

/// One answer as its card shows it: the words and the room for the drawing under them, or a note in the margin.
package struct CompanionThreadContent: Equatable {
    package struct Message: Equatable {
        package let companion: Bool, text: String
        package init(companion: Bool, text: String) { self.companion = companion; self.text = text }
    }
    /// The thread's root item, or the drawing of an answer that has no thread.
    package let id: String
    /// The anchor that the words and the drawing of one answer share: what x takes out.
    package var anchor = ""
    package var meta = ""
    package var messages: [Message] = []
    package var sources: [CompanionSource] = []
    package var folded = false
    /// Dragged out of the text, and whether the mouse or a named action may move it.
    package var aside = false, movable = false
    /// Why Syncr began it by itself, nil when the owner asked; `unopened` while the owner has not opened what it noticed.
    package var began: Began?
    package var unopened = false
    /// The model is writing or drawing it, and `typing` while its letters are still coming.
    package var writing = false
    package var typing = false
    /// Stopped by the owner: "Stopped" and Ask again, until they write on.
    package var stopped = false
    /// Why the answer did not come, in place of "Stopped".
    package var why: String?
    /// The stored drawings under the words, and the height they take, in canvas units.
    package var sketches: [String] = []
    package var drawing: CGFloat = 0
    /// A drawing's one line, shown only when there are no words; a screen reader gets it either way.
    package var caption = ""
    /// Arrived since the owner last wrote: its buttons stand without the mouse.
    package var fresh = false
    package var replying = false
    package init(id: String) { self.id = id }
    package var words: String { messages.filter(\.companion).map(\.text).joined(separator: "\n\n") }
    /// The one line a folded answer shows: its own first words.
    package var summary: String {
        // Plain: the line is not formatted, so the marks of code would show.
        let first = (words.isEmpty ? caption : words).split(separator: "\n").first.map { $0.replacingOccurrences(of: "`", with: "") }
        return first ?? "A drawing"
    }
}

/// A thread's own reply line, kept by the card layer so that what is typed survives the cards being rebuilt.
@MainActor package final class ReplyField: NSTextField {
    /// Sends the words; false keeps them in the field.
    var send: ((String) -> Bool)?
    /// Esc on an empty line puts it away.
    var leave: (() -> Void)?
    init(width: CGFloat, size: CGFloat) {
        super.init(frame: CGRect(x: 0, y: 0, width: width, height: size * 1.5))
        isBordered = false; drawsBackground = false; focusRingType = .none
        font = Theme.serif(size); textColor = Paper.ink
        placeholderAttributedString = NSAttributedString(string: "Reply…", attributes: [.font: Theme.serif(size), .foregroundColor: Paper.muted])
        cell?.isScrollable = true; cell?.wraps = false
        (cell as? NSTextFieldCell)?.sendsActionOnEndEditing = false
        target = self; action = #selector(submit)
        setAccessibilityLabel("Reply to Syncr")
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    package override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok { dressPageEditor() }
        return ok
    }
    package override func cancelOperation(_ sender: Any?) { if stringValue.isEmpty { leave?() } else { super.cancelOperation(sender) } }
    @objc package func submit() {
        let words = stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if !words.isEmpty, send?(words) == true { stringValue = "" }
    }
}

/// The row under an answer. Its buttons keep their size in points on a page measured in canvas units, three of which are a point.
@MainActor package final class AnswerRow: NSView {
    static let unit: CGFloat = 3
    /// What the row holds, by name: the check's and the card's way to tell whether it must be made again.
    package private(set) var titles: [String] = []
    /// Faded, it keeps its room and cannot be pressed; a screen reader still reaches it.
    var shows = true { didSet { alphaValue = shows ? 1 : 0 } }
    package override var isFlipped: Bool { true }

    init() { super.init(frame: .zero) }
    required init?(coder: NSCoder) { fatalError("not used") }

    /// Words with a closure are buttons; words without one are grey text.
    func set(_ items: [(title: String, label: String, run: (() -> Void)?)]) {
        let next = items.map { $0.run == nil ? $0.title : $0.label }
        if next == titles {
            for (view, item) in zip(subviews, items) { (view as? SheetButton)?.run = item.run }
            return
        }
        titles = next
        subviews.forEach { $0.removeFromSuperview() }
        var x: CGFloat = 0
        let height = 24 + PenEdge.ring * 2
        for item in items {
            if let run = item.run {
                let button = SheetButton(item.title, small: true, run: run)
                button.setAccessibilityLabel(item.label)
                button.translatesAutoresizingMaskIntoConstraints = true
                button.frame = NSRect(x: x, y: 0, width: button.intrinsicContentSize.width + PenEdge.ring * 2, height: height)
                addSubview(button); x = button.frame.maxX + 6
            } else {
                let text = NSTextField(labelWithString: item.title)
                text.font = .systemFont(ofSize: 12); text.textColor = Paper.muted
                text.sizeToFit()
                text.setFrameOrigin(NSPoint(x: x + PenEdge.ring, y: (height - text.frame.height) / 2))
                addSubview(text); x = text.frame.maxX + 8
            }
        }
        setFrameSize(NSSize(width: x * Self.unit, height: height * Self.unit))
        bounds = NSRect(x: 0, y: 0, width: x, height: height)
    }
    package override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = shows ? super.hitTest(point) : nil
        return hit === self ? nil : hit
    }
}

/// An answer in canvas units: serif words, drawing room, row. No card or border; folds to one line. One view, updated in place.
@MainActor package final class ThreadCard: NSView {
    /// The width of a card in a margin lane.
    package static let marginWidth: CGFloat = 1000
    /// An answer's serif is the size of the note's words; a margin lane's is smaller.
    private var textSize: CGFloat { width == Self.marginWidth ? 42 : 48 * AppPreferences.shared.textScale }
    /// The room the waiting line takes until the first letter or stroke: 32 points.
    static let waitingRoom: CGFloat = 96

    /// What the card's buttons and menu ask for. One with no closure is not shown.
    struct Controls {
        var reply, fold, remove, stop, askAgain: (() -> Void)?
        var readAloud, replay, quiet: (() -> Void)?
        var moveLeft, moveRight, putBack: (() -> Void)?
    }

    package private(set) var content: CompanionThreadContent
    package private(set) var fittedHeight: CGFloat = 0
    /// Where the drawing's room begins, in the card's units.
    package private(set) var drawingTop: CGFloat = 0
    package let row = AnswerRow()
    package var buttons: [String] { row.titles }
    var hover: ((Bool) -> Void)?
    private var controls: Controls
    private let width: CGFloat
    private var mini: NSBezierPath?
    /// The drawing while the answer is in the hand, in the card's units.
    var carried: NSBezierPath? { didSet { needsDisplay = true } }
    private let words = FlippedView()
    private var texts: [RichTextView] = []
    private var others: [NSView] = []
    private weak var reply: ReplyField?
    private var hovering = false { didSet { showRow() } }
    private let caret = CALayer()
    private var caretGoes: DispatchWorkItem?
    package override var isFlipped: Bool { true }

    init(_ content: CompanionThreadContent, width: CGFloat, mini: NSBezierPath? = nil, reply: ReplyField? = nil, controls: Controls = Controls()) {
        self.content = content; self.width = width; self.controls = controls
        super.init(frame: .zero)
        words.wantsLayer = true
        addSubview(words); addSubview(row)
        setAccessibilityElement(true); setAccessibilityRole(.group)
        set(content, mini: mini, reply: reply, controls: controls)
    }
    package required init?(coder: NSCoder) { fatalError("not used") }

    /// Shows `next` in this same view.
    func set(_ next: CompanionThreadContent, mini: NSBezierPath? = nil, reply field: ReplyField? = nil, controls: Controls) {
        let wasTyping = content.typing
        content = next; self.controls = controls; self.mini = mini
        others.forEach { $0.removeFromSuperview() }; others = []
        if reply !== field { if reply?.superview === self { reply?.removeFromSuperview() }; reply = field }
        words.isHidden = content.folded
        var y: CGFloat = 0
        drawingTop = 0
        if content.folded { y = layFolded() }
        else {
            if !content.meta.isEmpty, !content.writing {
                let meta = label(content.meta, font: .systemFont(ofSize: 30), colour: Paper.muted)
                meta.frame = CGRect(x: 0, y: y, width: width, height: 40); y += 48
            }
            var messages = content.messages
            if messages.isEmpty, !content.writing, !content.stopped, content.drawing == 0, content.sketches.isEmpty, content.caption.isEmpty { messages = [.init(companion: true, text: "No answer yet.")] }
            while texts.count > messages.count { texts.removeLast().removeFromSuperview() }
            var h: CGFloat = 0
            for (i, message) in messages.enumerated() {
                if i == texts.count { let view = RichTextView(); words.addSubview(view); texts.append(view) }
                let view = texts[i], indent: CGFloat = message.companion ? 0 : 36
                let size = message.companion ? textSize : textSize * 0.9
                let height = view.show(message.text, size: size, width: width - indent, colour: message.companion ? Paper.ink : Paper.soft,
                                       font: message.companion ? nil : .systemFont(ofSize: size))
                if h > 0 { h += 22 }
                view.frame = CGRect(x: indent, y: h, width: width - indent, height: height)
                view.menu = actionMenu()
                h += height
            }
            words.frame = CGRect(x: 0, y: y, width: width, height: h)
            y += h
            if !content.sources.isEmpty {
                let list = NSTextField(wrappingLabelWithString: content.sources.map { "↗ \($0.title) — \(URL(string: $0.url)?.host ?? $0.url)" }.joined(separator: "\n"))
                list.font = .systemFont(ofSize: 32); list.textColor = Paper.muted; list.isSelectable = true
                list.preferredMaxLayoutWidth = width; list.toolTip = content.sources.map(\.url).joined(separator: "\n")
                let height = ceil(list.sizeThatFits(NSSize(width: width, height: 10_000)).height)
                list.frame = CGRect(x: 0, y: y + 8, width: width, height: height); addSubview(list); others.append(list); y += height + 16
            }
            if content.drawing > 0 {
                if y > 0 { y += 12 }
                drawingTop = y; y += content.drawing
            } else { drawingTop = y }
            if content.writing, messages.isEmpty, content.drawing == 0 { y += Self.waitingRoom }
            if messages.isEmpty, !content.writing, !content.caption.isEmpty {
                let caption = NSTextField(wrappingLabelWithString: content.caption)
                caption.font = Theme.serif(textSize); caption.textColor = Paper.ink; caption.preferredMaxLayoutWidth = width
                let height = ceil(caption.sizeThatFits(NSSize(width: width, height: 10_000)).height)
                caption.frame = CGRect(x: 0, y: y + 8, width: width, height: height); addSubview(caption); others.append(caption); y += height + 8
            }
            if content.stopped, let why = content.why {
                let line = NSTextField(wrappingLabelWithString: why)
                line.font = Theme.serif(textSize); line.textColor = Paper.muted; line.preferredMaxLayoutWidth = width
                let height = ceil(line.sizeThatFits(NSSize(width: width, height: 10_000)).height)
                line.frame = CGRect(x: 0, y: y + 8, width: width, height: height); addSubview(line); others.append(line); y += height + 8
            }
            if content.replying, let reply, !content.writing {
                reply.frame = CGRect(x: 0, y: y + 12, width: width, height: reply.frame.height)
                if reply.superview !== self { addSubview(reply) }
                let rule = ThemedView()
                rule.fill = Paper.hairlineStrong
                rule.frame = CGRect(x: 0, y: reply.frame.maxY + 6, width: width, height: 3); addSubview(rule); others.append(rule)
                y = rule.frame.maxY
            } else { reply?.removeFromSuperview() }
            row.set(rowItems())
            row.setFrameOrigin(CGPoint(x: -PenEdge.ring * AnswerRow.unit, y: y + 8))
            if !row.titles.isEmpty { y = row.frame.maxY }
        }
        fittedHeight = y + 8
        setFrameSize(CGSize(width: width, height: fittedHeight))
        setAccessibilityLabel("Syncr’s answer: " + [content.words, content.caption, content.why ?? ""].filter { !$0.isEmpty }.joined(separator: ". "))
        setAccessibilityCustomActions(actions().map { item in NSAccessibilityCustomAction(name: item.name) { item.run(); return true } })
        menu = actionMenu()
        showCaret(wasTyping: wasTyping)
        showRow()
        needsDisplay = true
    }

    private func layFolded() -> CGFloat {
        texts.forEach { $0.removeFromSuperview() }; texts = []
        reply?.removeFromSuperview()
        row.set([("Open", "Open", controls.fold)])
        let height = row.frame.height
        row.setFrameOrigin(CGPoint(x: width - row.frame.width + PenEdge.ring * AnswerRow.unit, y: 0))
        var x: CGFloat = mini == nil ? 0 : (mini?.bounds.width ?? 0) + 24
        if content.unopened {
            let tag = label("Syncr noticed", font: .systemFont(ofSize: 12 * AnswerRow.unit), colour: Paper.muted)
            tag.sizeToFit()
            tag.setFrameOrigin(CGPoint(x: x, y: (height - tag.frame.height) / 2))
            x = tag.frame.maxX + 24
        }
        let lead = Theme.serif(textSize)
        let line = label(content.summary, font: lead, colour: Paper.soft)
        let tall = ceil(lead.boundingRectForFont.height)
        line.frame = CGRect(x: x, y: (height - tall) / 2, width: max(0, row.frame.minX - x - 16), height: tall)
        return height
    }
    private func label(_ text: String, font: NSFont, colour: NSColor) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = font; field.textColor = colour; field.lineBreakMode = .byTruncatingTail
        addSubview(field); others.append(field)
        return field
    }

    private func rowItems() -> [(title: String, label: String, run: (() -> Void)?)] {
        if content.writing { return controls.stop.map { [("Stop", "Stop", $0), ("or press esc", "", nil)] } ?? [] }
        if content.stopped { return (content.why == nil ? [("Stopped", "", nil)] : []) + [("Ask again", "Ask again", controls.askAgain)] }
        // A dragged answer has no buttons.
        if content.aside { return [] }
        var items: [(title: String, label: String, run: (() -> Void)?)] = []
        if let reply = controls.reply { items.append(("Reply", "Reply", reply)) }
        if let fold = controls.fold { items.append(("Fold", "Fold", fold)) }
        if let remove = controls.remove { items.append(("×", "Remove", remove)) }
        if let why = content.began, why != .noticed { items.append((why == .question ? "Saw your question" : "Saw your = and worked it out", "", nil)) }
        if let quiet = controls.quiet { items.append(("Only when I ask", "Only when I ask", quiet)) }
        return items
    }
    /// What can be done by name: a screen reader's actions, and with them the right-click menu's.
    private func actions() -> [(name: String, run: () -> Void)] {
        if content.writing { return controls.stop.map { [("Stop", $0)] } ?? [] }
        var list: [(name: String, run: () -> Void)] = []
        if let reply = controls.reply { list.append(("Reply", reply)) }
        if let quiet = controls.quiet { list.append(("Only when I ask", quiet)) }
        if let fold = controls.fold { list.append((content.folded ? "Open" : "Fold", fold)) }
        let text = content.words.isEmpty ? content.caption : content.words
        if !text.isEmpty { list.append(("Copy", { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string) })) }
        if let replay = controls.replay { list.append(("Replay", replay)) }
        if let read = controls.readAloud { list.append(("Read Aloud", read)) }
        if let remove = controls.remove { list.append(("Remove", remove)) }
        if let move = controls.moveLeft { list.append(("Move to the left side", move)) }
        if let move = controls.moveRight { list.append(("Move to the right side", move)) }
        if let back = controls.putBack { list.append(("Put back in the text", back)) }
        return list
    }
    package func actionMenu() -> NSMenu {
        let menu = NSMenu()
        let names = ["Copy", "Replay", "Read Aloud"] + (content.aside ? ["Remove"] : [])
        for action in actions() where names.contains(action.name) { menu.addItem(MenuAction(action.name, action.run)) }
        return menu
    }

    /// The hand's places: the drawing's room, the empty rest of each line, and the row under the answer.
    func addGrips(_ wire: @escaping (GripView) -> Void) {
        func grip(_ frame: CGRect, below: NSView? = nil) {
            guard frame.width > 1, frame.height > 1 else { return }
            let view = GripView(frame: frame)
            wire(view); view.menu = actionMenu(); others.append(view)
            if let below { addSubview(view, positioned: .below, relativeTo: below) } else { addSubview(view) }
        }
        if content.drawing > 0 { grip(CGRect(x: 0, y: drawingTop, width: width, height: content.drawing)) }
        grip(CGRect(x: 0, y: row.titles.isEmpty ? fittedHeight - 8 : row.frame.minY, width: width, height: row.titles.isEmpty ? 8 : row.frame.height), below: row)
        for text in texts {
            guard let layout = text.layoutManager else { continue }
            layout.enumerateLineFragments(forGlyphRange: NSRange(location: 0, length: layout.numberOfGlyphs)) { [self] _, used, _, _, _ in
                let x = words.frame.minX + text.frame.minX + used.maxX + 12
                grip(CGRect(x: x, y: words.frame.minY + text.frame.minY + used.minY, width: width - x, height: used.height))
            }
        }
    }

    /// The buttons stand under a new answer, while it is worked on, and under the mouse.
    private func showRow() {
        row.shows = content.fresh || content.writing || content.stopped || content.folded || content.replying || hovering
    }
    /// A steady salmon bar where the next letter comes, which leaves half a second after the last one.
    private func showCaret(wasTyping: Bool) {
        if content.typing || wasTyping, !content.folded, let view = texts.last, let layout = view.layoutManager, let container = view.textContainer, layout.numberOfGlyphs > 0 {
            caretGoes?.cancel(); caretGoes = nil
            let end = layout.boundingRect(forGlyphRange: NSRange(location: layout.numberOfGlyphs - 1, length: 1), in: container)
            CATransaction.begin(); CATransaction.setDisableActions(true)
            effectiveAppearance.performAsCurrentDrawingAppearance { caret.backgroundColor = Paper.accent.cgColor }
            caret.frame = CGRect(x: view.frame.minX + end.maxX + 3, y: view.frame.minY + end.minY + (end.height - 57) / 2, width: 6, height: 57)
            if caret.superlayer == nil { words.layer?.addSublayer(caret) }
            CATransaction.commit()
            if !content.typing {
                let goes = DispatchWorkItem { [weak self] in self?.caret.removeFromSuperlayer() }
                caretGoes = goes
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: goes)
            }
        } else if caretGoes == nil { caret.removeFromSuperlayer() }
    }

    /// The first words of the answer dissolve in.
    func revealWords(elapsed: CFTimeInterval = 0) { Dither.reveal(words, elapsed: elapsed) }

    /// Clicks between the words and the buttons go on to the page; a folded line is one button.
    package override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        if content.folded { return hit == nil ? nil : hit is SheetButton ? hit : self }
        return hit === self || hit === words || hit === row ? nil : hit
    }
    package override func mouseDown(with event: NSEvent) { if !content.folded { super.mouseDown(with: event) } }
    package override func mouseUp(with event: NSEvent) {
        if content.folded, bounds.contains(convert(event.locationInWindow, from: nil)) { controls.fold?() } else { super.mouseUp(with: event) }
    }
    package override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow], owner: self))
    }
    package override func mouseEntered(with event: NSEvent) { hovering = true; hover?(true) }
    package override func mouseExited(with event: NSEvent) { hovering = false; hover?(false) }
    package override func draw(_ dirtyRect: NSRect) {
        if let carried {
            carried.lineWidth = 5; carried.lineCapStyle = .round; carried.lineJoinStyle = .round
            Paper.ink.setStroke(); carried.stroke()
        }
        guard content.folded, let mini else { return }
        let path = mini.copy() as! NSBezierPath
        path.transform(using: AffineTransform(translationByX: -mini.bounds.minX, byY: row.frame.midY - mini.bounds.midY))
        path.lineWidth = 2.5; path.lineCapStyle = .round; path.lineJoinStyle = .round
        Paper.soft.setStroke(); path.stroke()
    }
    package override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}
