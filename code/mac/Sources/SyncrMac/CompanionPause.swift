import AppKit
import Network
import SyncrCore
import SyncrCompanion

/// Writing on this Mac in one note since last read, for `PauseRule`: keys, mouse pen, phone pen on the pad. Synced changes do
/// not count.
struct Written {
    /// The newest, and no more than one read can use.
    var strokes: [String] = []
    /// The samples of the last few, for `written_sign`.
    var recent: [Data] = []
    var letters = 0
    var typed = PauseRule.Sign.none
    /// The last thing written was a stroke, not a key.
    var byPen = false
    var at = -TimeInterval.infinity
    var nothingToSay = 0

    mutating func key(_ text: String, at time: TimeInterval) {
        byPen = false; at = time
        letters += text.filter { !$0.isWhitespace }.count
        if let last = text.last(where: { !$0.isWhitespace }) { typed = "?？".contains(last) ? .question : "=＝".contains(last) ? .equals : .none }
        else if text.isEmpty { typed = .none }  // the sign may be what was just deleted
    }
    mutating func stroke(_ id: String, samples: Data, at time: TimeInterval) {
        byPen = true; at = time
        strokes = strokes.suffix(299) + [id]; recent = recent.suffix(5) + [samples]
    }
    var sign: PauseRule.Sign {
        guard byPen else { return typed }
        return switch writtenSign(strokes: recent) { case .question: .question; case .equals: .equals; case nil: .none }
    }
    /// A read has it all: what is new starts again.
    mutating func read() { self = Written(at: at, nothingToSay: nothingToSay) }
}

extension CompanionController {
    /// The rule's reason as the note keeps it.
    static func stored(_ began: PauseRule.Began) -> Began {
        switch began { case .question: .question; case .sum: .sum; case .noticed: .noticed }
    }
    /// Whether there is a network, from the system.
    static let network: NWPathMonitor = { let monitor = NWPathMonitor(); monitor.start(queue: .global(qos: .utility)); return monitor }()

    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    /// Writing is kept only where "when I pause" will read it.
    private var pauses: Bool { snapshot.map { CompanionStore.settings($0).mode == .thinksWithYou } ?? false }

    /// A key, or what was pasted, in the shown note. `activity` follows it.
    func typed(_ text: String) {
        guard let id = noteID, pauses else { return }
        written[id, default: Written()].key(text, at: now)
    }

    /// A stroke made on this Mac is in its note.
    func wrote(_ commit: StrokeCommit) {
        guard commit.noteId == noteID else { return }
        if pauses { written[commit.noteId, default: Written()].stroke(commit.strokeId, samples: commit.samples, at: now) }
        lastActivity = now; pendingChange = true
        dropRead()
    }

    /// Writing drops what Syncr began by itself and has not started to write; an ask, the switch to "when I ask" and the like
    /// drop it whatever it has written. What was asked for is never dropped here.
    func dropRead(evenWriting: Bool = false) {
        // Only that pass and what it was drawing: an asked sketch may be waiting beside it.
        if let pass, pass.reading, evenWriting || !pass.writing { end(pass, commit: false, cancelEngine: true) }
    }

    /// The rule's question about `note`, now. The sign of a stroke is worked out only once the pen has rested long enough for one.
    private func moment(_ note: Written) -> PauseRule.Moment {
        let still = now - note.at, editor = detail.documentEditor.textView
        return PauseRule.Moment(
            still: still, sinceRead: now - lastRead, nothingToSay: note.nothingToSay,
            sign: still >= PauseRule.questionStill ? note.sign : .none, strokes: note.strokes.count, letters: note.letters,
            busy: !inFront() || !online() || NSEvent.pressedMouseButtons != 0 || detail.penNear || editor.hasMarkedText(),
            // `unopened` is asked by `readAlong`, last: it takes every item of the note through the core.
            shareUsed: shownMeter.reached(byItself: true))
    }

    /// Asked twice a second while a note is shown: "when I pause" is silent until `PauseRule` says otherwise.
    func readAlong() {
        guard let id = noteID, let s = snapshot, let engine = engines[id] else { return }
        reportActivity(to: engine)
        guard CompanionStore.settings(s).mode == .thinksWithYou, pass == nil, heldAt != s.localSequence,
              let note = written[id], !note.strokes.isEmpty || note.letters > 0, let began = PauseRule.due(moment(note)),
              CompanionStore.unpinned(s) < 3 else { return }
        // Held back by a noticed line: not asked again until the note has changed.
        guard !CompanionStore.unopenedNoticed(s.companionItems) else { heldAt = s.localSequence; return }
        startPass(.pause, began: began)
    }

    /// What was asked about moved with the words typed above it: the room kept for its drawing, and the answer coming in, move too.
    func carryPlaces() {
        guard sketchRun != nil || pass?.askThread != nil else { return }
        let text = detail.documentEditor.textView.string
        func end(_ span: ByteSpan, of old: String) -> Int? { CompanionStore.moved(span, from: old, to: text).map { CompanionRequestBuilder.passageEnd($0, in: text) } }
        if let run = sketchRun, run.crop == nil, let at = end(run.span, of: run.text) {
            run.passageEnd = at
            showLive()
        }
        if let pass, pass.askThread != nil, let span = pass.selection, let at = end(span, of: pass.text) { pass.passageEnd = at }
    }

    /// Under the title: the choice, and why Syncr is quiet once its share of the day is used.
    func showAnswers() {
        guard let s = snapshot, let id = noteID, model.isWritable(id), CompanionStore.settings(s).mode != .off else { detail.answers.show(nil); return }
        let mode = CompanionStore.settings(s).mode
        detail.answers.who = !preferences.linkedAgent ? AnswersControl.syncr : agentLink.linkedName(note: id).map { "\($0) answers" } ?? "No agent linked"
        detail.answers.show(mode, spent: mode == .thinksWithYou && shownMeter.reached(byItself: true) && !shownMeter.reached)
    }
    func choose(_ mode: SyncrCore.CompanionMode) {
        guard let s = snapshot else { return }
        var settings = CompanionStore.settings(s)
        guard settings.mode != mode else { return }
        settings.mode = mode
        saveNoteSettings(settings)
        detail.answers.show(mode, spent: mode == .thinksWithYou && shownMeter.reached(byItself: true) && !shownMeter.reached)
    }
}

/// "Syncr answers: When I ask" (or the linked agent, in Syncr's place) beside the note's title, and under it the one grey line of a used share.
@MainActor package final class AnswersControl: NSView {
    package static let spentLine = "Syncr won’t answer by itself again today. Asking still works."
    private static let choices: [(mode: SyncrCore.CompanionMode, title: String, line: String)] = [
        (.whenAsked, "When I ask", "Only when you press Ask or Draw."),
        (.thinksWithYou, "When I pause", "When you write a ? or an =, and sometimes when you stop for a while."),
    ]
    package private(set) var mode: SyncrCore.CompanionMode?
    package private(set) var spent = false
    static let syncr = "Syncr answers"
    /// Who the choice is about.
    package var who = AnswersControl.syncr { didSet { if who != oldValue { label.stringValue = who; speak(); onChange?() } } }
    var onChoose: ((SyncrCore.CompanionMode) -> Void)?
    var onChange: (() -> Void)?
    private let label = NSTextField(labelWithString: AnswersControl.syncr)
    private let note = NSTextField(labelWithString: AnswersControl.spentLine)
    private let button = SheetButton("When I ask", small: true)
    /// Without the words before the choice, where they would run into the title.
    var compact = false { didSet { if compact != oldValue { label.isHidden = compact; needsLayout = true } } }

    init() {
        super.init(frame: .zero)
        for field in [label, note] { field.font = .systemFont(ofSize: 13); field.textColor = Paper.muted; addSubview(field) }
        button.translatesAutoresizingMaskIntoConstraints = true
        button.run = { [weak self] in self?.open() }
        addSubview(button)
        isHidden = true
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    package override var isFlipped: Bool { true }

    /// Nil hides it: no note, one that cannot be changed, or the companion off.
    func show(_ mode: SyncrCore.CompanionMode?, spent: Bool = false) {
        guard mode != self.mode || spent != self.spent else { return }
        self.mode = mode; self.spent = spent
        if let choice = Self.choices.first(where: { $0.mode == mode }) {
            button.title = choice.title
            speak()
        }
        note.isHidden = !spent
        onChange?()
    }
    private func speak() { button.setAccessibilityLabel(who + ": " + button.title) }
    /// Its own size on screen: it does not zoom with the page.
    var size: NSSize { size(compact: compact) }
    func size(compact: Bool) -> NSSize {
        let row = (compact ? 0 : labelRoom) + button.intrinsicContentSize.width + 2 * PenEdge.ring
        return NSSize(width: ceil(max(row, spent ? note.intrinsicContentSize.width : 0)), height: spent ? 48 : 30)
    }
    var labelRoom: CGFloat { labelSize.width + 8 }
    /// Whole points and a little over: a width in between cuts the last letter.
    private var labelSize: NSSize { NSSize(width: ceil(label.intrinsicContentSize.width) + 2, height: label.intrinsicContentSize.height) }
    package override func layout() {
        super.layout()
        let words = labelSize, face = button.intrinsicContentSize
        let edge = NSRect(x: bounds.width - face.width - PenEdge.ring, y: (30 - face.height) / 2, width: face.width, height: face.height)
        button.frame = button.frame(forAlignmentRect: edge)
        label.frame = NSRect(x: floor(edge.minX - 8 - words.width), y: (30 - words.height) / 2, width: words.width, height: words.height)
        note.frame = NSRect(x: bounds.width - note.intrinsicContentSize.width, y: 30, width: note.intrinsicContentSize.width, height: 18)
    }
    private func open() {
        let menu = NSMenu()
        for (index, choice) in Self.choices.enumerated() {
            let item = NSMenuItem(title: choice.title, action: #selector(picked(_:)), keyEquivalent: "")
            let words = NSMutableAttributedString(string: choice.title + "\n", attributes: [.font: NSFont.menuFont(ofSize: 0)])
            words.append(NSAttributedString(string: choice.line, attributes: [.font: NSFont.menuFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor]))
            item.attributedTitle = words
            item.target = self; item.tag = index; item.state = choice.mode == mode ? .on : .off
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 4), in: button)
    }
    @objc private func picked(_ item: NSMenuItem) { onChoose?(Self.choices[item.tag].mode) }
}
