import AppKit

@MainActor package protocol TextDocument: AnyObject {
    var text: String { get }
    var writable: Bool { get }
    /// Told when the text changes from outside the editor (a merge, undo), so that the field showing it follows. False when the
    /// field cannot take it now (an input method is composing): the document keeps it until `adoptHeld`.
    var onAdopt: ((String) -> Bool)? { get set }
    func adoptHeld()
    func replace(with text: String)
    func flush()
    func history(redo: Bool)
}
extension TextDocument { package func adoptHeld() {} }
@MainActor package final class MemoryTextDocument: TextDocument {
    package var text: String
    package var writable = true
    package var onAdopt: ((String) -> Bool)?
    package init(_ text: String = "") { self.text = text }
    package func replace(with text: String) { if writable { self.text = text } }
    package func flush() {}
    package func history(redo: Bool) {}
}

/// A normal TextKit editor in canvas coordinates. Its parent supplies the viewport transform.
@MainActor package final class DocumentEditor: NSView, NSTextViewDelegate, NSTextFieldDelegate {
    package let textView = MarkdownTextView()
    package let title = DragTextField()
    var isFree = false
    private var canEdit: Bool { document?.writable == true }
    private var canType: Bool { canEdit && !locked }
    /// Draw mode: the text shows, with no caret, and takes no typing. Ink undo still goes through (`canEdit`).
    package var locked = false {
        didSet {
            guard locked != oldValue else { return }
            if locked {
                flush()
                if window?.firstResponder === textView || title.currentEditor() != nil { window?.makeFirstResponder(nil) }
            }
            textView.isEditable = canType; title.isEditable = canType && !isFree
            textView.covered = locked
            if document != nil { style() }
        }
    }
    var onActivity: (() -> Void)?
    /// What the person typed or pasted, before `onActivity`; a deletion is empty.
    var onWritten: ((String) -> Void)?
    /// The room at the right of the title that the answers control takes, in page units.
    var titleTaken: CGFloat = 0 { didSet { if titleTaken != oldValue, !isFree { title.frame.size.width = max(0, textWidth - titleTaken) } } }
    /// A passage was selected (not a bare caret): a sketch may be asked for next.
    var onSelected: (() -> Void)?
    /// The selection or the caret moved: the pill follows it.
    var onSelectionChanged: (() -> Void)?
    package var imageGaps: [Int: CGFloat] = [:] {
        didSet { if imageGaps != oldValue { refreshPreview() } }
    }
    package var onMove: ((CGFloat, CGFloat) -> Void)?
    var onEndEditing: (() -> Void)?
    private let panel = CommandPanel(frame: .zero)
    private var menuToken: SlashToken?
    private var menuNote: Int?
    private var dismissedSlash: Int?
    private var document: (any TextDocument)?
    private var quiet = false
    private var styling = false
    /// What the storage was last styled as: the parse of the text, and which lines showed their syntax.
    private var styledAs: (parse: Int, active: Set<Int>)?
    /// Checks only: how many times the whole text was styled.
    package private(set) var styles = 0
    private var pending: DispatchWorkItem?
    /// When the oldest uncommitted keystroke arrived, and when text was last committed (seconds, `uptime`); 0 for none.
    private var dirtySince = 0.0, lastCommit = 0.0
    package var onRename: ((String) -> Void)?
    /// What the title field was filled with; ending an edit that left it so renames nothing.
    private var filledTitle = ""
    var onLink: ((String) -> Void)?
    var onReveal: ((Int) -> Void)?
    var onFind: (() -> Void)?
    /// The setting that shapes the column changed it.
    var onColumnChanged: (() -> Void)?
    /// The text was laid out again (typing, a new width, a text setting, room for an answer): the pad's `layout` may have changed.
    var onLayout: (() -> Void)?
    var onScroll: ((Float, Float) -> Void)?
    var resolve: ((String) -> Bool)?
    var complete: ((String) -> [String])?
    /// The library's own commands (`slash.json`); the built-ins are in `SlashCatalog`.
    var slashCommands: [SlashCommand] = []
    /// `/ask`: the companion asks about the paragraph the caret is in.
    var onAsk: (() -> Void)?
    var onSketch: (() -> Void)?
    /// The text column in canvas units (`DocumentLayout.columnWidth()`): the left edge stays, the setting moves the right one.
    package let columnLeft = DocumentLayout.columnLeft
    package private(set) var columnRight: CGFloat = 1500
    private var blockWidth: CGFloat = 1600
    package var pageWidth: CGFloat = 1600
    private var lastLayoutWidth: CGFloat = -1
    var textLeft: CGFloat { isFree ? 0 : columnLeft }
    package var textWidth: CGFloat { isFree ? max(200, pageWidth) : max(200, columnRight - columnLeft) }
    private func loadColumn() {
        guard !isFree else { pageWidth = blockWidth; return }
        columnRight = columnLeft + DocumentLayout.columnWidth(); pageWidth = columnRight + 100
    }
    /// The window was resized: true when that reshaped the column (readable line length off).
    func fitColumn() -> Bool {
        let old = columnRight
        loadColumn()
        guard columnRight != old else { return false }
        resizeText()
        return true
    }
    package override var isFlipped: Bool { true }

    package override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        // A separate sibling layer; never rasterize the Metal layer or an ancestor of it.
        layer?.masksToBounds = false
        title.isBordered = false; title.drawsBackground = false
        title.font = DocumentLayout.titleFont; title.textColor = Paper.ink; title.delegate = self
        title.focusRingType = .none
        title.onDrag = { [weak self] dx, dy in if self?.canEdit == true { self?.onMove?(dx, dy) } }
        textView.isRichText = false; textView.importsGraphics = false
        textView.drawsBackground = false; textView.textContainerInset = .zero
        textView.textContainer?.lineFragmentPadding = 0
        textView.isVerticallyResizable = true; textView.isHorizontallyResizable = false
        textView.autoresizingMask = []; textView.allowsUndo = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = true
        textView.isContinuousSpellCheckingEnabled = AppPreferences.shared.values.spellCheck
        // A suggestion shown ahead of the caret is text the person has not written: replacing the text under it crashed.
        if #available(macOS 14.0, *) { textView.inlinePredictionType = .no }
        textView.onComposed = { [weak self] in DispatchQueue.main.async { MainActor.assumeIsolated { self?.composed() } } }
        textView.delegate = self
        textView.registerForDraggedTypes([.png, .tiff, .fileURL])
        textView.linkTextAttributes = [.cursor: NSCursor.pointingHand]
        textView.insertionPointColor = Paper.ink
        textView.selectedTextAttributes = [.backgroundColor: Paper.accent.withAlphaComponent(0.34)]
        textView.onScroll = { [weak self] x, y in self?.onScroll?(x, y) }
        textView.onReveal = { [weak self] in self?.onReveal?($0) }
        textView.onLinkClick = { [weak self] link in self?.followLink(link) ?? false }
        textView.onHistory = { [weak self] redo in guard self?.canEdit == true else { return }; self?.flush(); self?.document?.history(redo: redo) }
        textView.onTask = { [weak self] offset in self?.flipBox(at: offset) }
        textView.onPasteLink = { [weak self] pasted in
            guard let self, self.canEdit, let edit = MarkdownEditing.pasteLink(self.textView.string, selection: self.textView.selectedRange(), pasted: pasted) else { return false }
            self.apply(edit); return true
        }
        panel.isHidden = true
        panel.onChange = { [weak self] in self?.placeMenu() }
        addSubview(title); addSubview(textView)
        postsFrameChangedNotifications = true; postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(geometryChanged), name: NSView.frameDidChangeNotification, object: self)
        NotificationCenter.default.addObserver(self, selector: #selector(geometryChanged), name: NSView.boundsDidChangeNotification, object: self)
        NotificationCenter.default.addObserver(self, selector: #selector(preferencesChanged), name: AppPreferences.didChange, object: AppPreferences.shared)
    }
    @objc private func geometryChanged() { if menuOpen { placeMenu() } }
    @objc private func preferencesChanged() {
        textView.isContinuousSpellCheckingEnabled = AppPreferences.shared.values.spellCheck
        textView.insertionPointColor = Paper.ink
        let old = columnRight
        loadColumn(); style()
        if columnRight != old { onColumnChanged?() }
    }
    package override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        textView.insertionPointColor = Paper.ink
        style()
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    #if SYNCR_DEBUG_CONTROL
    /// Debug control only: told (with the new UTF-16 length) whenever the shown text is replaced from outside the field.
    nonisolated(unsafe) static var onTextReplaced: ((Int) -> Void)?
    #endif

    package func show(document: any TextDocument, title name: String, width: CGFloat) {
        let changedDocument = self.document !== document
        if changedDocument { endComposition(); flush(); self.document?.onAdopt = nil }
        let oldWidth = textWidth
        self.document = document; blockWidth = width; loadColumn()
        if title.currentEditor() == nil { title.stringValue = name; filledTitle = name }
        let permissionChanged = textView.isEditable != canType
        title.isEditable = canType && !isFree
        textView.isEditable = canType
        textView.isSelectable = true
        document.onAdopt = { [weak self] value in
            guard let self else { return true }
            if self.textView.hasMarkedText() { return false }
            _ = self.adopt(value); return true
        }
        var styled = adopt(document.text)
        if !styled && (changedDocument || permissionChanged || textView.textStorage?.length == 0) {
            style(); styled = true
        }
        // `style()` already calls `resizeText()`. Skip redundant full TextKit layout passes when nothing changed.
        if !styled && (textWidth != oldWidth || textWidth != lastLayoutWidth) { resizeText() }
    }
    /// Replaces the field's text with the document's, without that counting as typing. False when it already held it, or while
    /// an input method composes: what it composes would be lost.
    private func adopt(_ value: String) -> Bool {
        guard !textView.hasMarkedText(), !textView.string.utf8.elementsEqual(value.utf8) else { return false }
        let old = textView.string, was = textView.selectedRange()
        closeMenu()
        quiet = true
        // A spelling bubble still up would be put away from inside the edit, over text that is no longer there.
        NSSpellChecker.shared.dismissCorrectionIndicator(for: textView)
        textView.string = value; quiet = false
        #if SYNCR_DEBUG_CONTROL
        Self.onTextReplaced?(textView.string.utf16.count)
        #endif
        if textView.window?.firstResponder === textView || !old.isEmpty { textView.setSelectedRange(Self.carry(old, value, was)) }
        style()
        return true
    }
    /// No document is shown: what was typed is saved, and nothing of that note stays in the field to be read, asked about or edited.
    package func detach() {
        guard document != nil else { return }
        commitTitle(); endComposition()
        flush()
        document?.onAdopt = nil; document = nil
        closeMenu()
        quiet = true; textView.string = ""; textView.setSelectedRange(NSRange(location: 0, length: 0)); quiet = false
        title.stringValue = ""; filledTitle = ""
        textView.isEditable = false; title.isEditable = false
        styledAs = nil
    }
    /// A half-typed title is renamed before the note goes away.
    func commitTitle() { if title.currentEditor() != nil { window?.makeFirstResponder(nil) } }
    /// An input method's composition ends here, its words kept, before the text is changed or goes away.
    private func endComposition() {
        guard textView.hasMarkedText() else { return }
        textView.inputContext?.discardMarkedText()
        textView.unmarkText()
    }
    /// After a composition: what the field holds is the document's to save, and what arrived from outside meanwhile is taken.
    private func composed() {
        guard let document, !textView.hasMarkedText() else { return }
        if canEdit, !document.text.utf8.elementsEqual(textView.string.utf8) { changed() }
        document.adoptHeld()
    }
    #if SYNCR_DEBUG_CONTROL
    func debugDragFree(dx: CGFloat, dy: CGFloat) {
        guard let window else { return }
        func event(_ type: NSEvent.EventType, x: CGFloat, y: CGFloat) -> NSEvent? {
            NSEvent.mouseEvent(with: type, location: title.convert(CGPoint(x: x, y: y), to: nil), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)
        }
        if let e = event(.leftMouseDown, x: 20, y: 20) { title.mouseDown(with: e) }
        if let e = event(.leftMouseDragged, x: 20 + dx, y: 20 + dy) { title.mouseDragged(with: e) }
        if let e = event(.leftMouseUp, x: 20 + dx, y: 20 + dy) { title.mouseUp(with: e) }
    }
    package func debugSetText(_ text: String) {
        guard canEdit else { return }
        textView.string = text; textView.setSelectedRange(NSRange(location: text.utf16.count, length: 0)); changed()
    }
    /// Debug and checks: what the panel lists right now.
    package func debugMenu() -> [String] { menuOpen ? panel.debugRowTitles() : [] }
    package var debugPanel: CommandPanel { panel }
    #endif
    /// Where a selection goes when the text under it is replaced from outside (undo, sync): left alone before the
    /// change, shifted after it, at the end of the new words when it was inside them.
    package static func carry(_ old: String, _ new: String, _ selection: NSRange) -> NSRange {
        let a = old as NSString, b = new as NSString
        var p = 0
        while p < min(a.length, b.length), a.character(at: p) == b.character(at: p) { p += 1 }
        var s = 0
        while s < min(a.length, b.length) - p, a.character(at: a.length - s - 1) == b.character(at: b.length - s - 1) { s += 1 }
        func map(_ x: Int) -> Int { x <= p ? x : x >= a.length - s ? x + b.length - a.length : b.length - s }
        let from = min(b.length, map(selection.location)), to = min(b.length, map(NSMaxRange(selection)))
        return NSRange(location: from, length: max(0, to - from))
    }
    func refreshPreview() { style() }
    func represents(_ document: any TextDocument) -> Bool { self.document === document }
    package func flush() { pending?.cancel(); pending = nil; if dirtySince != 0 { dirtySince = 0; lastCommit = Self.uptime() }; document?.replace(with: textView.string); document?.flush() }
    private static func uptime() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }
    func reveal(_ offset: Int) {
        let range = NSRange(location: min(offset, textView.string.utf16.count), length: 0)
        textView.setSelectedRange(range); window?.makeFirstResponder(textView); style()
    }
    func find() { onFind?() }
    package override func layout() { super.layout(); resizeText() }
    private func resizeText() {
        let width = textWidth
        lastLayoutWidth = width
        title.frame = isFree ? CGRect(x: 0, y: 0, width: 60, height: 42) : CGRect(x: columnLeft, y: 70, width: max(0, width - titleTaken), height: 110 * AppPreferences.shared.textScale)
        title.font = isFree ? .systemFont(ofSize: 32, weight: .medium) : DocumentLayout.titleFont
        textView.textContainer?.containerSize = CGSize(width: width, height: .greatestFiniteMagnitude)
        textView.layoutManager?.ensureLayout(for: textView.textContainer!)
        let height = max(1200, (textView.layoutManager?.usedRect(for: textView.textContainer!).height ?? 0) + 180)
        textView.frame = CGRect(x: textLeft, y: isFree ? 45 : 260, width: width, height: height)
        onLayout?()
    }
    private func style() {
        guard !styling, !textView.hasMarkedText() else { return }
        styling = true; styles += 1
        let selection = textView.selectedRange(), shown = canEdit ? selection : nil, lines = textView.markdownLines
        if let storage = textView.textStorage {
            Self.restyle(storage, as: DocumentLayout.attributed(textView.string, lines: lines, selection: shown, resolving: resolve, imageGaps: imageGaps, editor: ObjectIdentifier(self), onCodeReady: { [weak self] in self?.style() }))
        }
        styledAs = (textView.parses, DocumentLayout.activeLines(lines, selection: shown))
        textView.setSelectedRange(selection)
        setTypingAttributes()
        styling = false
        resizeText()
    }
    private func setTypingAttributes() { textView.typingAttributes = [.font: NSFont.systemFont(ofSize: DocumentLayout.bodySize), .foregroundColor: Paper.ink] }
    /// The storage is already styled for this text and selection: a caret move that shows and hides the same lines, or the second
    /// of the two notices TextKit sends for one keystroke. Styling and layout are then left as they are.
    private func alreadyStyled() -> Bool {
        let lines = textView.markdownLines  // parses again, and counts it, only when the text changed
        guard let styledAs, styledAs.parse == textView.parses else { return false }
        return DocumentLayout.activeLines(lines, selection: canEdit ? textView.selectedRange() : nil) == styledAs.active
    }
    /// Gives `storage`, which holds the same characters as `styled`, its attributes, touching only the runs that differ, so TextKit
    /// lays out again only what changed.
    private static func restyle(_ storage: NSTextStorage, as styled: NSAttributedString) {
        guard (storage.string as NSString).isEqual(to: styled.string) else { storage.setAttributedString(styled); return }
        let wanted = NSMutableAttributedString(attributedString: styled)
        // As the storage will hold them (substituted fonts, one paragraph style a paragraph), or those runs would differ every time.
        wanted.fixAttributes(in: NSRange(location: 0, length: wanted.length))
        storage.beginEditing()
        var at = 0
        while at < wanted.length {
            var held = NSRange(), next = NSRange()
            let old = storage.attributes(at: at, effectiveRange: &held), new = wanted.attributes(at: at, effectiveRange: &next)
            let end = min(NSMaxRange(held), NSMaxRange(next))
            if !(old as NSDictionary).isEqual(to: new) { storage.setAttributes(new, range: NSRange(location: at, length: end - at)) }
            at = end
        }
        storage.endEditing()
    }
    package func textDidEndEditing(_ notification: Notification) { closeMenu(); flush(); onEndEditing?() }
    package func textDidChange(_ notification: Notification) {
        guard !quiet else { return }
        // A numbered list counts on from its first number after any edit in it.
        if canEdit, !textView.hasMarkedText() {
            let before = EditorEdit(text: textView.string, selection: textView.selectedRange())
            let fixed = MarkdownEditing.renumberAround(before)
            if fixed.text != before.text { quiet = true; textView.string = fixed.text; textView.setSelectedRange(fixed.selection); quiet = false }
        }
        changed()
    }
    private func changed() {
        onActivity?()
        document?.replace(with: textView.string)
        // Throttled, not debounced: a commit already waiting keeps its time, so a long burst still commits every ~150 ms.
        let now = Self.uptime()
        if dirtySince == 0 { dirtySince = now }
        if pending == nil {
            let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.flush() } }
            pending = work
            StrictTimer.run(after: TypingThrottle.delay(now: now, dirtySince: dirtySince, lastCommit: lastCommit), work)
        }
        if !alreadyStyled() { style() }
        updateMenu(typing: true)
    }
    package func textViewDidChangeSelection(_ notification: Notification) {
        guard !styling && !quiet else { return }
        // Sent from inside an edit too, when fonts set now would not reach the layout and the old letters' shapes would stay: `textDidChange`
        // follows it, and styles.
        if textView.textStorage?.editedMask.isEmpty == false {}
        // TextKit has just taken the typing attributes from beside the caret, which may be hidden syntax.
        else if alreadyStyled() { setTypingAttributes() } else { style() }
        updateMenu(typing: false)
        if textView.selectedRange().length > 0 { onSelected?() }
        onSelectionChanged?()
    }
    package func controlTextDidEndEditing(_ obj: Notification) {
        guard canEdit, title.stringValue != filledTitle else { return }
        filledTitle = title.stringValue; onRename?(filledTitle)
    }
    package func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        followLink(link)
    }
    private func followLink(_ link: Any) -> Bool {
        let raw = String(describing: link)
        let value = raw.removingPercentEncoding ?? raw
        if value.hasPrefix("syncr-wiki:") { onLink?(String(value.dropFirst(11))); return true }
        if let url = URL(string: value), ["https", "http", "mailto"].contains(url.scheme ?? "") { NSWorkspace.shared.open(url); return true }
        return false
    }
    private func apply(_ edit: EditorEdit) {
        guard canType else { return }
        endComposition()
        if edit.text == textView.string { textView.setSelectedRange(edit.selection); return }
        quiet = true; textView.string = edit.text; textView.setSelectedRange(edit.selection); quiet = false; changed()
        onReveal?(edit.selection.location)
    }
    /// A click on a rendered task box: the box flips, the caret stays where it was, no keyboard or focus change.
    private func flipBox(at offset: Int) {
        guard document?.writable == true, let flipped = MarkdownEditing.flipBox(textView.string, lineStart: offset) else { return }
        endComposition()
        let selection = textView.selectedRange()
        quiet = true; textView.string = flipped; textView.setSelectedRange(selection); quiet = false; changed()
    }
    /// The palette's "Insert slash command": the command runs at the caret, with no token to remove.
    package func insertSlash(_ command: EditorCommand) { run(command, token: SlashToken(range: NSRange(location: textView.selectedRange().location, length: 0), query: "")) }
    package func shortcut(_ name: String) {
        let t = textView.string, s = textView.selectedRange()
        switch name {
        case "bold": apply(MarkdownEditing.toggle(t, selection: s, open: "**", close: "**"))
        case "italic": apply(MarkdownEditing.toggle(t, selection: s, open: "*", close: "*"))
        case "strike": apply(MarkdownEditing.toggle(t, selection: s, open: "~~", close: "~~"))
        case "highlight": apply(MarkdownEditing.toggle(t, selection: s, open: "==", close: "=="))
        case "inlinecode": apply(MarkdownEditing.toggle(t, selection: s, open: "`", close: "`"))
        case "link": apply(MarkdownEditing.link(t, selection: s))
        case "task": apply(MarkdownEditing.task(t, selection: s))
        case "find": find()
        default: break
        }
    }
    package func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard canEdit else { return false }
        let s = textView.selectedRange(), t = textView.string
        switch commandSelector {
        case #selector(NSResponder.insertNewline(_:)) where menuOpen: panel.runSelected()
        case #selector(NSResponder.insertTab(_:)) where menuOpen: panel.runSelected()
        case #selector(NSResponder.insertNewline(_:)): apply(MarkdownEditing.enter(t, selection: s, parsed: self.textView.markdownLines))
        case #selector(NSResponder.insertTab(_:)): apply(MarkdownEditing.indent(t, selection: s, outdent: false))
        case #selector(NSResponder.insertBacktab(_:)): apply(MarkdownEditing.indent(t, selection: s, outdent: true))
        case #selector(NSResponder.moveDown(_:)) where menuOpen: panel.move(1)
        case #selector(NSResponder.moveUp(_:)) where menuOpen: panel.move(-1)
        case #selector(NSResponder.cancelOperation(_:)) where menuOpen:
            if let token = menuToken { dismissedSlash = token.range.location }
            closeMenu()
        case #selector(NSResponder.deleteBackward(_:)):
            guard !textView.hasMarkedText(), let edit = MarkdownEditing.backspace(t, selection: s, parsed: self.textView.markdownLines) else { return false }
            apply(edit)
        default: return false
        }
        return true
    }
    /// macOS corrects and replaces words, but code must stay as written. Those changes are removed here and not refused one by
    /// one, because macOS counts a refused change as made and misplaces the next ones.
    package func textView(_ view: NSTextView, didCheckTextIn range: NSRange, types: NSTextCheckingTypes, options: [NSSpellChecker.OptionKey: Any], results: [NSTextCheckingResult], orthography: NSOrthography, wordCount: Int) -> [NSTextCheckingResult] {
        let changes: NSTextCheckingResult.CheckingType = [.replacement, .correction, .quote, .dash]
        // The results count from the start of the paragraph that `range` begins in.
        let start = (view.string as NSString).paragraphRange(for: NSRange(location: min(range.location, view.string.utf16.count), length: 0)).location
        return results.filter { changes.isDisjoint(with: $0.resultType) || !textView.isCode(NSRange(location: start + $0.range.location, length: $0.range.length)) }
    }
    package func textView(_ textView: NSTextView, shouldChangeTextIn affectedCharRange: NSRange, replacementString: String?) -> Bool {
        guard !quiet, let replacementString else { return true }
        onWritten?(replacementString)
        // The core refuses a NUL, and a text that holds one could never be saved.
        let normalized = replacementString.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n").replacingOccurrences(of: "\0", with: "")
        if !normalized.utf8.elementsEqual(replacementString.utf8) {
            apply(MarkdownEditing.replace(textView.string, affectedCharRange, normalized)); return false
        }
        // Nothing is paired while the keyboard is composing a word, or when macOS replaces one: that is not where the person types.
        guard replacementString.utf16.count == 1, affectedCharRange == textView.selectedRange(), !textView.hasMarkedText(), let edit = MarkdownEditing.type(textView.string, selection: affectedCharRange, character: replacementString) else { return true }
        apply(edit); return false
    }

    // MARK: The command panel

    var menuOpen: Bool { !panel.isHidden && (menuToken != nil || menuNote != nil) }
    private func closeMenu() {
        let wasOpen = !panel.isHidden
        menuToken = nil; menuNote = nil
        if wasOpen { panel.fade(in: false) { [weak self] in if self?.menuToken == nil && self?.menuNote == nil { self?.panel.isHidden = true } } }
    }
    /// Typing opens the menu; moving the caret only keeps it open or closes it.
    private func updateMenu(typing: Bool) {
        guard canEdit, !textView.hasMarkedText() else { closeMenu(); return }
        let t = textView.string, s = textView.selectedRange()
        if let d = dismissedSlash, (t as NSString).length <= d || (t as NSString).substring(with: NSRange(location: d, length: 1)) != "/" { dismissedSlash = nil }
        if let token = SlashEngine.token(t, selection: s, parsed: { self.textView.markdownLines }) {
            if dismissedSlash == token.range.location || (!typing && !menuOpen) { closeMenu(); return }
            let found = SlashEngine.match(token.query, in: SlashCatalog.all(user: slashCommands))
            guard !found.isEmpty else { closeMenu(); return }
            let sameToken = menuToken?.range.location == token.range.location
            menuNote = nil; menuToken = token
            let rows = found.map { cmd in PanelRow(icon: cmd.icon, title: cmd.title, trailing: "/" + cmd.name, group: cmd.group, run: { [weak self] in self?.run(cmd, token: token) }) }
            present(rows, groups: token.query.isEmpty, keepSelection: sameToken)
            return
        }
        // [[ completion shares the panel: rows are note titles.
        let range = MarkdownEditing.lineRange(t, s)
        let prefix = (t as NSString).substring(with: NSRange(location: range.location, length: max(0, s.location - range.location)))
        if s.length == 0, let start = prefix.range(of: "[[", options: .backwards), !prefix[start.upperBound...].contains("]") {
            if !typing && !menuOpen { closeMenu(); return }
            let query = String(prefix[start.upperBound...])
            let location = range.location + prefix[..<start.lowerBound].utf16.count
            let titles = Array((complete?(query) ?? []).prefix(40))
            guard !titles.isEmpty else { closeMenu(); return }
            let same = menuNote == location
            menuToken = nil; menuNote = location
            let rows = titles.map { name in PanelRow(icon: PenArtData.note, title: name, trailing: "", group: "", run: { [weak self] in
                guard let self else { return }
                let ns = self.textView.string as NSString
                var end = self.textView.selectedRange().location
                while end < ns.length && ns.substring(with: NSRange(location: end, length: 1)) == "]" { end += 1 }
                self.closeMenu()
                self.apply(MarkdownEditing.replace(self.textView.string, NSRange(location: location, length: end - location), "[[\(name)]]"))
            }) }
            present(rows, groups: false, keepSelection: same)
            return
        }
        closeMenu()
    }
    private func present(_ rows: [PanelRow], groups: Bool, keepSelection: Bool) {
        if !keepSelection { panel.resetSelection() }
        panel.set(rows: rows, showGroups: groups)
        let wasHidden = panel.isHidden
        if panel.superview == nil || panel.superview !== superview { superview?.addSubview(panel) }
        panel.frame.size = CGSize(width: CommandPanel.width, height: panel.fittedHeight)
        placeMenu()
        if wasHidden { panel.fade(in: true) } else { panel.layer?.removeAnimation(forKey: "fade"); panel.layer?.opacity = 1; panel.isHidden = false }
    }
    /// Under the caret line with its left edge at the token's `/`; above the line when there is no room below.
    private func placeMenu() {
        guard let host = superview, let manager = textView.layoutManager, manager.numberOfGlyphs > 0 else { return }
        let at = menuToken?.range.location ?? menuNote ?? textView.selectedRange().location
        let character = min(max(0, at), textView.string.utf16.count - 1)
        let glyph = manager.glyphIndexForCharacter(at: character)
        let line = manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        let location = manager.location(forGlyphAt: glyph)
        let topLeft = textView.convert(CGPoint(x: line.minX + location.x, y: line.minY), to: host)
        let bottom = textView.convert(CGPoint(x: line.minX, y: line.maxY), to: host).y
        let top = topLeft.y
        let size = CGSize(width: CommandPanel.width, height: panel.fittedHeight)
        let hostIsFlipped = host.isFlipped
        var y = hostIsFlipped ? bottom + 6 : bottom - 6 - size.height
        if hostIsFlipped ? y + size.height > host.bounds.height - 8 : y < 8 { y = hostIsFlipped ? top - 6 - size.height : top + 6 }
        let x = min(max(8, topLeft.x), max(8, host.bounds.width - size.width - 8))
        panel.frame = CGRect(x: x, y: y, width: size.width, height: size.height)
    }
    /// Removes the token and runs the command: one edit, saved on its own so undo gives the token back.
    func run(_ command: EditorCommand, token: SlashToken) {
        guard canEdit else { return }
        flush()
        let outcome = SlashEngine.run(command, text: textView.string, token: token)
        closeMenu(); dismissedSlash = nil
        apply(outcome.edit)
        flush()
        window?.makeFirstResponder(textView)
        switch outcome.action {
        case .ask?: onAsk?()
        case .sketch?: onSketch?()
        case .completeNote?: updateMenu(typing: true)
        case nil: break
        }
    }
    package override func mouseDown(with event: NSEvent) {
        if convert(event.locationInWindow, from: nil).y > 180 { window?.makeFirstResponder(textView) }
    }
    package override func scrollWheel(with event: NSEvent) {
        let (x, y) = AppPreferences.shared.canvasScroll(event)
        onScroll?(x, y)
    }
}

@MainActor package final class MarkdownTextView: NSTextView {
    /// The shown text parsed, kept until the text changes. Compared unit by unit: `==` on `String` calls canonically equal
    /// texts the same, but their UTF-16 offsets differ.
    package var markdownLines: [MarkdownLine] {
        let text = string
        if let parsed, (parsed.text as NSString).isEqual(to: text) { return parsed.lines }
        let lines = Markdown.lines(text)
        parsed = (text, lines); parses += 1
        return lines
    }
    private var parsed: (text: String, lines: [MarkdownLine])?
    /// Draw mode's pen lies over the text, which must then claim no pointer: AppKit's I-beam area would override the pen's ring.
    var covered = false { didSet { window?.invalidateCursorRects(for: self) } }
    package override func resetCursorRects() { if !covered { super.resetCursorRects() } }
    /// Whether `range` meets code: a fenced block with its fences, or a span in a line.
    func isCode(_ range: NSRange) -> Bool {
        func met(_ other: NSRange) -> Bool { NSIntersectionRange(other, range).length > 0 }
        return markdownLines.contains { line in
            guard met(line.range) else { return false }
            switch line.kind { case .code, .fence: return true; default: return line.spans.contains { $0.kind == .code && met($0.range) } }
        }
    }
    /// How many times the shown text has been parsed: it rises exactly when `markdownLines` sees new text.
    package private(set) var parses = 0
    /// An input method has finished composing, or given it up.
    var onComposed: (() -> Void)?
    private func composing(_ change: () -> Void) {
        let was = hasMarkedText()
        change()
        if was, !hasMarkedText() { onComposed?() }
    }
    package override func insertText(_ string: Any, replacementRange: NSRange) { composing { super.insertText(string, replacementRange: replacementRange) } }
    package override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        composing { super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange) }
    }
    package override func unmarkText() { composing { super.unmarkText() } }
    var onImage: ((Data, Int) -> Void)?
    var onPasteLink: ((String) -> Bool)?
    /// Where Paste reads from (the checks use a private one).
    package var pasteboard = NSPasteboard.general
    package override func paste(_ sender: Any?) {
        if isEditable, let data = NoteImages.pasted(pasteboard), let onImage { onImage(data, selectedRange().location); return }
        if isEditable, let string = pasteboard.string(forType: .string), onPasteLink?(string) == true { return }
        // NSTextView's own paste always reads the general pasteboard; honour the seam so a private one is read too.
        if pasteboard !== NSPasteboard.general { if isEditable { _ = readSelection(from: pasteboard) }; return }
        super.paste(sender)
    }
    /// Note and canvas files dropped on the editor: handed to the window, which imports them.
    var onDocuments: (([URL]) -> Void)?
    package override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        if onDocuments != nil, !DocumentFiles.urls(in: sender.draggingPasteboard).isEmpty { return .copy }
        return isEditable && onImage != nil && sender.draggingPasteboard.canReadItem(withDataConformingToTypes: ["public.image", "public.file-url"]) ? .copy : []
    }
    package override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let documents = DocumentFiles.urls(in: sender.draggingPasteboard)
        if let onDocuments, !documents.isEmpty { onDocuments(documents); return true }
        guard isEditable, let onImage, let data = NoteImages.pasted(sender.draggingPasteboard) else { return false }
        let point = convert(sender.draggingLocation, from: nil)
        let offset = characterIndexForInsertion(at: point)
        onImage(data, offset); return true
    }
    /// Passages a margin note answers: drawn with a thin muted underline, the only link to the margin.
    package var passages: [NSRange] = [] { didSet { if passages != oldValue { needsDisplay = true } } }
    var onScroll: ((Float, Float) -> Void)?
    package var onHistory: ((Bool) -> Void)?
    package var onTask: ((Int) -> Void)?
    var onLinkClick: ((Any) -> Bool)?
    /// A drag in the text started or ended (`super.mouseDown` returns when the button comes up).
    package var onSelecting: ((Bool) -> Void)?
    #if SYNCR_DEBUG_CONTROL
    func debugClick(_ offset: Int) {
        guard offset < string.utf16.count, let manager = layoutManager, let container = textContainer, let window else { return }
        let glyph = manager.glyphIndexForCharacter(at: offset)
        let rect = manager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container)
        if let event = NSEvent.mouseEvent(with: .leftMouseDown, location: convert(CGPoint(x: rect.midX, y: rect.midY), to: nil), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1) { mouseDown(with: event) }
    }
    #endif
    var onReveal: ((Int) -> Void)?
    package override func scrollRangeToVisible(_ range: NSRange) { onReveal?(range.location) }
    package override func scrollWheel(with event: NSEvent) {
        let (x, y) = AppPreferences.shared.canvasScroll(event)
        onScroll?(x, y)
    }
    // App shortcuts are dispatched by the window's binding registry before TextKit sees them.
    // Do not duplicate defaults here: doing so would keep old shortcuts alive after rebinding.
    @objc func undo(_ sender: Any?) { onHistory?(false) }
    @objc func redo(_ sender: Any?) { onHistory?(true) }
    package override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        guard let manager = layoutManager else { return }
        DocumentLayout.backgrounds(lines: markdownLines, manager: manager, width: bounds.width)
    }
    package override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let manager = layoutManager else { return }
        DocumentLayout.decorations(lines: markdownLines, manager: manager, width: bounds.width, selection: isEditable ? selectedRange() : nil)
        guard let container = textContainer else { return }
        Paper.muted.setFill()
        for passage in passages where NSMaxRange(passage) <= string.utf16.count {
            let glyphs = manager.glyphRange(forCharacterRange: passage, actualCharacterRange: nil)
            // One rule per visual line, just under the text (line spacing sits below the used rect's text).
            manager.enumerateEnclosingRects(forGlyphRange: glyphs, withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: container) { rect, _ in
                NSRect(x: rect.minX, y: rect.maxY - 14, width: rect.width, height: 3).fill()
            }
        }
    }
    /// Where the task line whose box is at `p` begins in the text.
    private func task(at p: NSPoint) -> Int? {
        guard let manager = layoutManager, let container = textContainer else { return nil }
        let glyph = manager.glyphIndex(for: p, in: container)
        guard glyph < manager.numberOfGlyphs else { return nil }
        let offset = manager.characterIndexForGlyph(at: glyph)
        guard let line = markdownLines.first(where: { NSLocationInRange(offset, $0.range) }), case .task = line.kind else { return nil }
        let indent = CGFloat(line.text.prefix(while: { $0 == " " || $0 == "\t" }).count) * 12
        return p.x >= indent && p.x <= indent + 50 ? line.range.location : nil
    }
    private func pointer(_ event: NSEvent, otherwise: () -> Void) {
        guard !covered, ownsPointer(event) else { return }
        if isEditable, task(at: convert(event.locationInWindow, from: nil)) != nil { NSCursor.pointingHand.set() } else { otherwise() }
    }
    // All three of AppKit's ways in to its I-beam.
    package override func mouseEntered(with event: NSEvent) { if !covered, ownsPointer(event) { super.mouseEntered(with: event) } }
    package override func mouseMoved(with event: NSEvent) { pointer(event) { super.mouseMoved(with: event) } }
    package override func cursorUpdate(with event: NSEvent) { pointer(event) { super.cursorUpdate(with: event) } }

    package override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if let manager = layoutManager, let container = textContainer {
            let glyph = manager.glyphIndex(for: p, in: container)
            if glyph < manager.numberOfGlyphs {
                let offset = manager.characterIndexForGlyph(at: glyph)
                let rect = manager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container)
                if rect.contains(p), let storage = textStorage, offset < storage.length, let link = storage.attribute(.link, at: offset, effectiveRange: nil), onLinkClick?(link) == true { return }
            }
        }
        if let task = task(at: p) { onTask?(task); return }
        onSelecting?(true)
        defer { onSelecting?(false) }
        super.mouseDown(with: event)
    }
}
@MainActor package final class DragTextField: NSTextField {
    package var onDrag: ((CGFloat, CGFloat) -> Void)?
    private var start: CGPoint?
    package override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok { dressPageEditor() }
        return ok
    }
    package override func mouseDown(with event: NSEvent) {
        if !isEditable { start = superview?.convert(event.locationInWindow, from: nil) }
        else { super.mouseDown(with: event) }
    }
    package override func mouseDragged(with event: NSEvent) {
        guard let start, let now = superview?.convert(event.locationInWindow, from: nil) else { return }
        // Only commit the movement on release; the editor stays responsive without disk work per pixel.
        toolTip = "Move \(Int(now.x - start.x)), \(Int(now.y - start.y))"
    }
    package override func mouseUp(with event: NSEvent) {
        if let start, let now = superview?.convert(event.locationInWindow, from: nil) { onDrag?(now.x - start.x, now.y - start.y) }
        start = nil
    }
}

extension DocumentEditor {
    /// One visual line as the layout manager has it, in canvas units: its characters (UTF-16), first glyph position (`x`,
    /// `baseline`), fragment rectangle (`top` is its minY) and used rectangle.
    struct VisualLine {
        var chars: NSRange, glyphs: NSRange
        var x: CGFloat, baseline: CGFloat
        var rect: CGRect, used: CGRect
    }
    /// The editor's lines in order, at most `limit` of them. The text is already laid out (`resizeText` ensures it after every change), so
    /// this reads what the layout manager holds; it lays nothing out itself.
    func visualLines(origin: CGPoint, limit: Int = .max) -> [VisualLine] {
        let view = textView
        guard let manager = view.layoutManager, view.textContainer != nil else { return [] }
        let at = view.convert(CGPoint.zero, to: self)
        var out: [VisualLine] = []
        manager.enumerateLineFragments(forGlyphRange: NSRange(location: 0, length: manager.numberOfGlyphs)) { rect, used, _, glyphs, stop in
            let chars = manager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
            let place = manager.location(forGlyphAt: glyphs.location)
            let dx = at.x + origin.x, dy = at.y + origin.y
            out.append(VisualLine(chars: chars, glyphs: glyphs, x: rect.minX + place.x + dx, baseline: rect.minY + place.y + dy,
                                  rect: rect.offsetBy(dx: dx, dy: dy), used: used.offsetBy(dx: dx, dy: dy)))
            if out.count >= limit { stop.pointee = true }
        }
        return out
    }
}
