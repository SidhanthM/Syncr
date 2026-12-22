import AppKit
import SyncrCore

/// One thread as its card shows it: an answer under its passage, or a note in the margin.
package struct CompanionThreadContent: Equatable {
    package struct Message: Equatable {
        package let companion: Bool, text: String
        package init(companion: Bool, text: String) { self.companion = companion; self.text = text }
    }
    package let id: String
    package var meta = ""
    package var messages: [Message] = []
    package var sources: [CompanionSource] = []
    /// A margin note's own words, without its replies; nil for an answer, which may come in several messages.
    package var note: String?
    package var pinned = false
    package var folded = false
    /// The named step while the model writes; nil once the words are final.
    package var step: String?
    package var writing = false
    package init(id: String) { self.id = id }
    /// The companion's own words, for Add to Note and Read Aloud.
    package var words: String { messages.filter(\.companion).map(\.text).joined(separator: "\n\n") }
    /// The one line a folded thread shows.
    package var summary: String {
        // Plain: the line is not formatted, so the marks of code would show.
        let first = messages.first?.text.split(separator: "\n").first.map { $0.replacingOccurrences(of: "`", with: "") } ?? "No answer yet."
        return messages.count > 1 ? "\(first)  · \(messages.count - 1) more" : first
    }
}

/// A thread's own reply line, kept by the card layer so that what is typed survives the cards being rebuilt.
@MainActor package final class ReplyField: NSTextField {
    /// Sends the words; false keeps them in the field.
    var send: ((String) -> Bool)?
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
    @objc package func submit() {
        let words = stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if !words.isEmpty, send?(words) == true { stringValue = "" }
    }
}

/// A thread on the page, in canvas units: a rule in the companion's colour, its words in serif, and a few feathered glyphs. No card
/// and no border. It folds to one line; a reply is typed in it.
@MainActor package final class ThreadCard: NSView {
    /// The width of a card in a margin lane.
    package static let marginWidth: CGFloat = 1000
    /// A control's side: 44 points where the page shows 48 units as 16 points.
    static let control: CGFloat = 132
    private static let glyph: CGFloat = 72, textSize: CGFloat = 42, inset: CGFloat = 40, nameHeight: CGFloat = 88

    /// What the card's controls ask for. A control with no closure is not shown.
    struct Controls {
        var stop, pin, fold, dismiss: (() -> Void)?
        var addToNote, readAloud: (() -> Void)?
    }

    package let content: CompanionThreadContent
    package private(set) var fittedHeight: CGFloat = 0
    package private(set) var buttons: [String] = []
    var hover: ((Bool) -> Void)?
    private let controls: Controls
    private let rule: NSColor
    private let words = FlippedView()
    private var head: NSTextField?
    package override var isFlipped: Bool { true }

    init(_ content: CompanionThreadContent, width: CGFloat, rule: NSColor = Paper.accent, reply: ReplyField? = nil, controls: Controls = Controls()) {
        self.content = content; self.controls = controls; self.rule = rule
        super.init(frame: .zero)
        let inner = max(200, width - Self.inset)
        // The head: who speaks, the folded line, and the glyphs from the right.
        var right = width
        func button(_ art: PenArtData.Art, _ label: String, selected: Bool = false, tint: NSColor = Paper.ink, run: @escaping () -> Void) {
            right -= Self.control
            let b = InkGlyphButton(art, label: label, tint: tint, cell: Self.control, glyph: Self.glyph, onPaper: true, run: run)
            b.selected = selected
            b.frame.origin = CGPoint(x: right, y: 0)
            addSubview(b); buttons.insert(label, at: 0)
        }
        if let stop = controls.stop, content.writing { button(PenArtData.page_stop, "Stop writing", tint: Paper.needsYou, run: stop) }
        if !content.writing {
            if let dismiss = controls.dismiss { button(PenArtData.page_close, "Dismiss", run: dismiss) }
            if !content.folded, controls.addToNote != nil || controls.readAloud != nil {
                button(PenArtData.page_more, "More") { [weak self] in self?.showMore() }
            }
            if let fold = controls.fold { button(content.folded ? PenArtData.page_open : PenArtData.page_fold, content.folded ? "Open" : "Fold", run: fold) }
            if let pin = controls.pin, !content.folded { button(PenArtData.page_pin, content.pinned ? "Unpin" : "Pin to the margin", selected: content.pinned, run: pin) }
        }
        // The name in the owner's hand (the wordmark's signature), then the step while it writes.
        let name = WordmarkView(height: Self.nameHeight, ink: Paper.accent, accent: Paper.accent)
        name.frame = CGRect(origin: CGPoint(x: Self.inset, y: (Self.control - Self.nameHeight) / 2), size: name.intrinsicContentSize)
        addSubview(name)
        var nameWidth = name.frame.width
        let nameHeight = ceil(Theme.serif(Self.textSize).boundingRectForFont.height)
        if let step = content.step {
            let label = NSTextField(labelWithString: "· " + step)
            label.font = Theme.serif(Self.textSize); label.textColor = Paper.ink; label.lineBreakMode = .byTruncatingTail
            let x = name.frame.maxX + 16
            label.frame = CGRect(x: x, y: (Self.control - nameHeight) / 2, width: min(ceil(label.intrinsicContentSize.width) + 8, max(0, right - x)), height: nameHeight)
            addSubview(label); head = label
            nameWidth = label.frame.maxX - Self.inset
        }
        var y = Self.control
        if content.folded {
            let line = NSTextField(labelWithString: content.summary)
            line.font = NSFontManager.shared.convert(Theme.serif(Self.textSize), toHaveTrait: .italicFontMask); line.textColor = Paper.soft
            line.lineBreakMode = .byTruncatingTail
            let x = Self.inset + nameWidth + 24
            line.frame = CGRect(x: x, y: (Self.control - nameHeight) / 2, width: max(0, right - x - 12), height: nameHeight)
            addSubview(line)
        } else {
            if !content.meta.isEmpty {
                let meta = NSTextField(labelWithString: content.meta)
                meta.font = .systemFont(ofSize: 30); meta.textColor = Paper.muted; meta.lineBreakMode = .byTruncatingTail
                meta.frame = CGRect(x: Self.inset, y: y - 16, width: inner, height: 40); addSubview(meta); y += 32
            }
            words.frame = CGRect(x: Self.inset, y: y, width: inner, height: 0)
            addSubview(words)
            var h: CGFloat = 0
            func add(_ message: CompanionThreadContent.Message) {
                let view = RichTextView(), indent: CGFloat = message.companion ? 0 : 36
                let size = message.companion ? Self.textSize : Self.textSize * 0.9
                let height = view.show(message.text, size: size, width: inner - indent, colour: message.companion ? Paper.ink : Paper.soft,
                                       font: message.companion ? nil : .systemFont(ofSize: size))
                if h > 0 { h += 22 }
                view.frame = CGRect(x: indent, y: h, width: inner - indent, height: height)
                words.addSubview(view); h += height
            }
            content.messages.forEach(add)
            if content.messages.isEmpty, content.writing {
                // Nothing written yet: stipple lines hold the place where the words will be.
                let waiting = DitherLines(width: min(inner, 900), lines: 3, lineHeight: 26, gap: 32)
                waiting.frame.origin = CGPoint(x: 0, y: 16)
                words.addSubview(waiting); h = waiting.frame.height + 36
            } else if content.messages.isEmpty { add(.init(companion: true, text: "No answer yet.")) }
            words.frame.size.height = h
            y += h + 8
            if !content.sources.isEmpty {
                let list = NSTextField(wrappingLabelWithString: content.sources.map { "↗ \($0.title) — \(URL(string: $0.url)?.host ?? $0.url)" }.joined(separator: "\n"))
                list.font = .systemFont(ofSize: 32); list.textColor = Paper.muted; list.isSelectable = true
                list.preferredMaxLayoutWidth = inner; list.toolTip = content.sources.map(\.url).joined(separator: "\n")
                let height = ceil(list.sizeThatFits(NSSize(width: inner, height: 10_000)).height)
                list.frame = CGRect(x: Self.inset, y: y + 8, width: inner, height: height); addSubview(list); y += height + 16
            }
            if let reply, !content.writing {
                let line = reply.frame.height
                reply.frame = CGRect(x: Self.inset, y: y + (Self.control - line) / 2, width: width - Self.inset - Self.control - 16, height: line)
                addSubview(reply)
                let rule = ThemedView()
                rule.fill = Paper.hairlineStrong
                rule.frame = CGRect(x: Self.inset, y: reply.frame.maxY + 6, width: reply.frame.width, height: 3); addSubview(rule)
                let send = InkGlyphButton(PenArtData.page_send, label: "Send", cell: Self.control, glyph: Self.glyph, onPaper: true) { [weak reply] in reply?.submit() }
                send.frame.origin = CGPoint(x: width - Self.control, y: y); addSubview(send)
                y += Self.control
            }
        }
        fittedHeight = y + 8
        frame.size = CGSize(width: width, height: fittedHeight)
    }
    package required init?(coder: NSCoder) { fatalError("not used") }

    /// The actions that have no glyph of their own.
    package func moreMenu() -> NSMenu {
        let menu = NSMenu()
        if let add = controls.addToNote { menu.addItem(MenuAction("Add to Note", symbol: nil, add)) }
        if let read = controls.readAloud { menu.addItem(MenuAction("Read Aloud", symbol: nil, read)) }
        return menu
    }
    private func showMore() {
        let at = window.map { convert($0.mouseLocationOutsideOfEventStream, from: nil) } ?? .zero
        moreMenu().popUp(positioning: nil, at: at, in: self)
    }

    /// The first words of the answer dissolve in.
    func revealWords(elapsed: CFTimeInterval = 0) { Dither.reveal(words, elapsed: elapsed) }
    /// The step's name changed.
    func fadeStep() { if let head { Dither.fade(head) } }

    package override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow], owner: self))
    }
    package override func mouseEntered(with event: NSEvent) { hover?(true) }
    package override func mouseExited(with event: NSEvent) { hover?(false) }
    package override func draw(_ dirtyRect: NSRect) {
        rule.setFill()
        NSBezierPath(roundedRect: CGRect(x: 8, y: 24, width: 6, height: max(0, bounds.height - 32)), xRadius: 3, yRadius: 3).fill()
    }
    package override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}
