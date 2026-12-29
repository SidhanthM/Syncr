import AppKit

@MainActor package protocol SidebarDelegate: AnyObject {
    func sidebarOpen(note id: String)
    func sidebarSelectNotebook(_ name: String?)
    func sidebarFilterChanged(_ text: String)
    func sidebarExpanded(_ key: String, _ expanded: Bool)
    func sidebarNewNote()
    func sidebarNewNotebook()
    func sidebarRename(note id: String, to title: String)
    func sidebarRename(notebook name: String, to new: String)
    func sidebarMove(note id: String, to notebook: String?)
    func sidebarDelete(note id: String)
    func sidebarDelete(notebook name: String)
    func sidebarPutAway(note id: String)
    func sidebarNotebookNames() -> [String]
}

private final class Item: NSObject {
    let section: SidebarSection
    let note: SidebarNote?
    init(section: SidebarSection, note: SidebarNote?) { self.section = section; self.note = note }
}

/// Selection is a light tint of the theme's accent with ink text, never the system accent.
private final class RowView: NSTableRowView {
    private let group: Bool
    init(group: Bool) { self.group = group; super.init(frame: .zero) }
    required init?(coder: NSCoder) { fatalError("not used") }
    private var hovering = false { didSet { if hovering != oldValue { needsDisplay = true } } }
    /// A folder's row has room above it to part it from the one before, which the face leaves out.
    private var face: NSRect {
        let whole = bounds.insetBy(dx: SidebarView.edge, dy: 1)
        return group ? NSRect(x: whole.minX, y: whole.maxY - SidebarView.face, width: whole.width, height: SidebarView.face) : whole
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackHover()
        // A scroll moves rows under a still pointer without saying it left.
        hovering = window.map { bounds.contains(convert($0.mouseLocationOutsideOfEventStream, from: nil)) } ?? false
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func drawBackground(in dirtyRect: NSRect) {
        super.drawBackground(in: dirtyRect)
        if hovering, !isSelected { Theme.highlight(face) }
    }
    override var isEmphasized: Bool { get { false } set {} }
    override var isSelected: Bool { didSet { tint() } }
    override func drawSelection(in dirtyRect: NSRect) {
        Theme.selected.setFill()
        NSBezierPath(roundedRect: face, xRadius: SheetKit.radius, yRadius: SheetKit.radius).fill()
    }
    override func didAddSubview(_ subview: NSView) { super.didAddSubview(subview); tint() }
    private func tint() {
        for case let cell as NSTableCellView in subviews where cell.identifier?.rawValue == "note" {
            cell.textField?.textColor = isSelected ? Theme.ink : Theme.soft
        }
    }
}

private final class Outline: NSOutlineView {
    var menuFor: ((Int) -> NSMenu?)?
    /// Rows span the sidebar, so every left and right edge is measured from its sides.
    override func frameOfCell(atColumn column: Int, row: Int) -> NSRect { rect(ofRow: row) }
    override func frameOfOutlineCell(atRow row: Int) -> NSRect {
        var frame = super.frameOfOutlineCell(atRow: row)
        // Level with the group's label, in the middle of its highlight.
        if !frame.isEmpty { frame.origin = NSPoint(x: SidebarView.inner, y: rect(ofRow: row).maxY - SidebarView.middle - frame.height / 2) }
        return frame
    }
    /// The disclosure triangle is a drawn chevron, like every other glyph.
    override func makeView(withIdentifier identifier: NSUserInterfaceItemIdentifier, owner: Any?) -> NSView? {
        let view = super.makeView(withIdentifier: identifier, owner: owner)
        if identifier == NSOutlineView.disclosureButtonIdentifier, let button = view as? NSButton {
            button.image = PenGlyphView.image(PenArtData.chevron, points: 13)
            button.alternateImage = PenGlyphView.image(PenArtData.page_open, points: 13)
            button.contentTintColor = Theme.muted
            button.toolTip = "Show or hide notes"
        }
        return view
    }
    override func menu(for event: NSEvent) -> NSMenu? {
        menuFor?(row(at: convert(event.locationInWindow, from: nil)))
    }
    override func resetCursorRects() {
        super.resetCursorRects()
        let shown = rows(in: visibleRect)
        for row in shown.location..<NSMaxRange(shown) { addHand(rect(ofRow: row)) }
    }
}

/// File tree: title filter, Inbox, notebooks as groups with their notes, tags, Deleted. Notes from the phone,
/// and the note the phone is writing in, carry a small tablet glyph.
@MainActor package final class SidebarView: ThemedView, NSOutlineViewDataSource, NSOutlineViewDelegate, NSTextFieldDelegate {
    /// From the sidebar's sides: boxes and highlights start at `edge`, what stands inside them at `inner`, titles at `title`.
    static let edge: CGFloat = 10, inner: CGFloat = 18, title: CGFloat = 38
    /// The height of a highlighted row, and how far its middle is from the row's bottom.
    static let face: CGFloat = 24, middle: CGFloat = 1 + face / 2
    package weak var delegate: SidebarDelegate?
    private let outline = Outline()
    private let search = NSSearchField()
    private var items: [Item] = []
    private var children: [ObjectIdentifier: [Item]] = [:]
    private var quiet = false // programmatic reloads must not look like clicks
    /// The field of the row being renamed, and what came for the list meanwhile: a reload would take the field and its words away.
    private weak var renaming: NSTextField?
    private var waiting: (sections: [SidebarSection], active: String?, live: String?)?
    private var liveNote: String?
    private var lastSections: [SidebarSection] = []
    private var lastLive: String?
    private var newNoteButton: NSButton?
    private var newNotebookButton: NSButton?
    private let emptyArt = PenGlyphView(height: 64)
    private let emptyCaption = NSTextField(labelWithString: "")

    package override init(frame: NSRect) {
        super.init(frame: frame)
        fill = Theme.well
        rightLine = true
        search.placeholderAttributedString = NSAttributedString(string: "Filter notes", attributes: [.font: Theme.font, .foregroundColor: Theme.muted])
        search.sendsSearchStringImmediately = true
        search.target = self
        search.action = #selector(filterChanged)
        search.controlSize = .small
        let filter = SettingsFieldBox(search, height: 28, side: Self.inner - Self.edge)
        let newNote = ChromeIconButton(PenArtData.nibplus, label: "New note", points: 22)
        let newNotebook = ChromeIconButton(PenArtData.folderplus, label: "New notebook")
        newNote.onClick = { [weak self] in self?.delegate?.sidebarNewNote() }
        newNotebook.onClick = { [weak self] in self?.delegate?.sidebarNewNotebook() }
        for button in [newNote, newNotebook] {
            button.widthAnchor.constraint(equalToConstant: 28).isActive = true
            button.heightAnchor.constraint(equalToConstant: 28).isActive = true
        }
        newNoteButton = newNote; newNotebookButton = newNotebook
        let header = NSStackView(views: [filter, newNote, newNotebook])
        header.spacing = 2
        header.edgeInsets = NSEdgeInsets(top: 0, left: Self.edge, bottom: 0, right: Self.edge)
        header.translatesAutoresizingMaskIntoConstraints = false

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("tree"))
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.headerView = nil
        outline.style = .plain
        outline.backgroundColor = .clear
        outline.rowHeight = 24
        outline.indentationPerLevel = 0
        outline.intercellSpacing = NSSize(width: 0, height: 2)
        outline.floatsGroupRows = false
        outline.dataSource = self
        outline.delegate = self
        outline.menuFor = { [weak self] row in self?.menu(row: row) }
        let scroll = NSScrollView()
        scroll.documentView = outline
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        let wordmark = WordmarkView()
        wordmark.translatesAutoresizingMaskIntoConstraints = false
        addSubview(wordmark); addSubview(header); addSubview(scroll)
        emptyCaption.font = Theme.smallFont; emptyCaption.textColor = Theme.muted; emptyCaption.alignment = .center
        emptyArt.tint = Theme.muted; emptyArt.show(PenArtData.book)
        for view in [emptyArt, emptyCaption] { view.translatesAutoresizingMaskIntoConstraints = false; view.isHidden = true; addSubview(view) }
        NSLayoutConstraint.activate([
            wordmark.topAnchor.constraint(equalTo: topAnchor, constant: 12), wordmark.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.inner),
            header.topAnchor.constraint(equalTo: wordmark.bottomAnchor, constant: 10), header.heightAnchor.constraint(equalToConstant: 28),
            header.leadingAnchor.constraint(equalTo: leadingAnchor), header.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor), scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            emptyArt.centerXAnchor.constraint(equalTo: centerXAnchor), emptyArt.centerYAnchor.constraint(equalTo: scroll.centerYAnchor, constant: 40),
            emptyCaption.centerXAnchor.constraint(equalTo: centerXAnchor), emptyCaption.topAnchor.constraint(equalTo: emptyArt.bottomAnchor, constant: 10)
        ])
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    func updateHotkeys(_ store: HotkeyStore) {
        newNoteButton?.toolTip = store.hint(.newNote)
        newNotebookButton?.toolTip = store.hint(.newNotebook)
    }

    /// Rebuild from the workspace's sections and show `active` selected.
    package func update(_ sections: [SidebarSection], active: String?, live: String? = nil) {
        if renaming?.currentEditor() != nil { waiting = (sections, active, live); return }
        waiting = nil
        quiet = true
        defer { quiet = false }
        if sections == lastSections && live == lastLive {
            selectActive(active)
            return
        }
        lastSections = sections
        lastLive = live
        liveNote = live
        children = [:]
        items = sections.map { section in
            let parent = Item(section: section, note: nil)
            children[ObjectIdentifier(parent)] = section.notes.map { Item(section: section, note: $0) }
            return parent
        }
        outline.reloadData()
        for item in items where item.section.expanded { outline.expandItem(item) }
        selectActive(active)
        showEmpty(items.allSatisfy { $0.section.notes.isEmpty })
    }

    /// An empty library or a filter that matches nothing gets a small drawing and a line, in place of a bare list.
    private func showEmpty(_ empty: Bool) {
        let filtering = !search.stringValue.trimmingCharacters(in: .whitespaces).isEmpty
        emptyCaption.stringValue = filtering ? "No notes match" : "No notes yet"
        emptyArt.isHidden = !empty; emptyCaption.isHidden = !empty
    }

    private func selectActive(_ id: String?) {
        guard let id else { outline.deselectAll(nil); return }
        for item in items {
            if let child = children[ObjectIdentifier(item)]?.first(where: { $0.note?.id == id }) {
                let row = outline.row(forItem: child)
                if row >= 0 { outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false) }
                return
            }
        }
        outline.deselectAll(nil)
    }

    // MARK: Data source

    package func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        guard let item = item as? Item else { return items.count }
        return children[ObjectIdentifier(item)]?.count ?? 0
    }
    package func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        guard let item = item as? Item else { return items[index] }
        return children[ObjectIdentifier(item)]![index]
    }
    package func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool { (item as? Item)?.note == nil }

    package func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? { RowView(group: (item as? Item)?.note == nil) }

    package func outlineView(_ outlineView: NSOutlineView, heightOfRowByItem item: Any) -> CGFloat {
        guard let note = (item as? Item)?.note else { return 30 }
        return note.kept ? Self.keptRowHeight : 24
    }

    private static let groupCellID = NSUserInterfaceItemIdentifier("group")
    private static let noteCellID = NSUserInterfaceItemIdentifier("note-reusable")

    package func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let item = item as? Item else { return nil }
        guard let note = item.note else {
            let cell: NSTableCellView
            let field: NSTextField
            if let reused = outlineView.makeView(withIdentifier: Self.groupCellID, owner: self) as? NSTableCellView, let existing = reused.textField {
                cell = reused; field = existing
                field.isEditable = false
            } else {
                cell = NSTableCellView()
                cell.identifier = Self.groupCellID
                field = NSTextField(labelWithString: "")
                field.lineBreakMode = .byTruncatingTail
                field.delegate = self
                field.translatesAutoresizingMaskIntoConstraints = false
                cell.addSubview(field)
                cell.textField = field
                NSLayoutConstraint.activate([
                    field.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: Self.title),
                    field.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -8),
                    field.centerYAnchor.constraint(equalTo: cell.bottomAnchor, constant: -Self.middle)
                ])
            }
            // Group label: small caps style, aligned with the notes' titles, its chevron with their glyphs.
            field.attributedStringValue = Theme.groupLabel(item.section.title)
            field.identifier = NSUserInterfaceItemIdentifier("")
            return cell
        }
        let cell = NSTableCellView()
        let field = NSTextField(labelWithString: "")
        field.lineBreakMode = .byTruncatingTail
        field.delegate = self
        field.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(field)
        cell.textField = field
        cell.identifier = NSUserInterfaceItemIdentifier("note")
        field.stringValue = note.title
        field.font = Theme.font
        // A small note or canvas glyph before the title (the kind comes from the library, never from the file name).
        var titleLeading = Self.inner
        if let kind = note.kind {
            let glyph = NSImageView(image: PenGlyphView.image(kind == .canvas ? PenArtData.canvas : PenArtData.note, points: 15))
            glyph.toolTip = kind == .canvas ? "Canvas" : "Note"
            glyph.setAccessibilityLabel(glyph.toolTip)
            glyph.contentTintColor = Theme.soft
            glyph.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(glyph)
            NSLayoutConstraint.activate([
                glyph.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: Self.inner), glyph.centerYAnchor.constraint(equalTo: field.centerYAnchor),
                glyph.widthAnchor.constraint(equalToConstant: 15)
            ])
            titleLeading = Self.title
        }
        field.textColor = Theme.soft
        field.identifier = NSUserInterfaceItemIdentifier(note.id)
        let mark = phoneMark(live: note.id == liveNote, readOnly: note.readOnly) ?? {
            let count = NSTextField(labelWithString: note.detail ?? "")
            count.font = .systemFont(ofSize: 10); count.textColor = Theme.muted
            return count
        }()
        mark.setContentCompressionResistancePriority(.required, for: .horizontal)
        mark.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(mark)
        NSLayoutConstraint.activate([
            field.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: titleLeading),
            note.kept ? field.topAnchor.constraint(equalTo: cell.topAnchor, constant: 4) : field.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            mark.leadingAnchor.constraint(greaterThanOrEqualTo: field.trailingAnchor, constant: 6),
            mark.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -Self.inner),
            mark.centerYAnchor.constraint(equalTo: field.centerYAnchor)
        ])
        if note.kept { addKeptLine(to: cell, under: field, note: note) }
        return cell
    }

    /// Under the title: why a note deleted here is back, until it is opened or put away.
    private static let keptRowHeight: CGFloat = 96
    package static let keptLine = "Kept: written on your phone after you deleted it here."
    private func addKeptLine(to cell: NSView, under title: NSView, note: SidebarNote) {
        let line = NSTextField(wrappingLabelWithString: Self.keptLine)
        line.font = .systemFont(ofSize: 10); line.textColor = Theme.muted; line.maximumNumberOfLines = 3; line.isSelectable = false
        let away = SheetButton("Put away", small: true) { [weak self] in self?.delegate?.sidebarPutAway(note: note.id) }
        away.setAccessibilityLabel("Put away the line on \(note.title)")
        for view in [line, away] { view.translatesAutoresizingMaskIntoConstraints = false; cell.addSubview(view) }
        NSLayoutConstraint.activate([
            line.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 2),
            line.leadingAnchor.constraint(equalTo: title.leadingAnchor), line.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -Self.inner),
            away.topAnchor.constraint(equalTo: line.bottomAnchor, constant: 2), away.leadingAnchor.constraint(equalTo: title.leadingAnchor),
        ])
    }

    // MARK: Selection and expansion

    package func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !quiet, outline.selectedRow >= 0, let item = outline.item(atRow: outline.selectedRow) as? Item else { return }
        if let note = item.note {
            delegate?.sidebarOpen(note: note.id)
            return
        }
        // A folder row toggles on click, like the Obsidian file tree. First: selecting a notebook may rebuild the rows, and `item` with them.
        if outline.isItemExpanded(item) { outline.collapseItem(item) } else { outline.expandItem(item) }
        switch item.section.kind {
        case .inbox: delegate?.sidebarSelectNotebook(nil)
        case .notebook(let name): delegate?.sidebarSelectNotebook(name)
        case .tags: break
        }
    }
    package func outlineViewItemDidExpand(_ notification: Notification) { expansion(notification, true) }
    package func outlineViewItemDidCollapse(_ notification: Notification) { expansion(notification, false) }
    private func expansion(_ notification: Notification, _ expanded: Bool) {
        guard !quiet, let item = notification.userInfo?["NSObject"] as? Item else { return }
        delegate?.sidebarExpanded(item.section.key, expanded)
    }

    @objc private func filterChanged() { delegate?.sidebarFilterChanged(search.stringValue) }

    // MARK: Inline rename

    package func beginRename(note id: String) {
        for parent in items {
            guard let child = children[ObjectIdentifier(parent)]?.first(where: { $0.note?.id == id }) else { continue }
            if !outline.isExpandedOrExpand(parent) { return }
            edit(child)
            return
        }
    }
    func beginRename(notebook name: String) {
        guard let item = items.first(where: { $0.section.kind == .notebook(name) }) else { return }
        edit(item)
    }
    private func edit(_ item: Item) {
        let row = outline.row(forItem: item)
        guard row >= 0, let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: true) as? NSTableCellView,
              let field = cell.textField else { return }
        outline.scrollRowToVisible(row)
        renaming = field
        field.isEditable = true
        window?.makeFirstResponder(field)
        if let editor = field.currentEditor() as? NSTextView {
            editor.insertionPointColor = Theme.ink
            editor.selectedTextAttributes = [.backgroundColor: Theme.accent.withAlphaComponent(0.34), .foregroundColor: Theme.ink]
        }
        // Not `selectText`, which ends this edit and starts one on the field made read-only again.
        field.currentEditor()?.selectAll(nil)
    }

    package func controlTextDidEndEditing(_ obj: Notification) {
        guard let field = obj.object as? NSTextField, field.isEditable else { return }
        field.isEditable = false
        renaming = nil
        // A rename that reaches the workspace brings a newer list; otherwise the one that waited is shown now.
        defer { if let next = waiting { update(next.sections, active: next.active, live: next.live) } }
        let cancelled = (obj.userInfo?["NSTextMovement"] as? Int) == NSTextMovement.cancel.rawValue
        let row = outline.row(for: field)
        guard !cancelled, row >= 0, let item = outline.item(atRow: row) as? Item else { delegateRefresh(); return }
        if let note = item.note { delegate?.sidebarRename(note: note.id, to: field.stringValue) }
        else if case .notebook(let name) = item.section.kind { delegate?.sidebarRename(notebook: name, to: field.stringValue) }
        else { delegateRefresh() }
    }
    private func delegateRefresh() { delegate?.sidebarFilterChanged(search.stringValue) }

    // MARK: Context menu

    private func menu(row: Int) -> NSMenu? {
        guard let d = delegate else { return nil }
        let menu = NSMenu()
        guard row >= 0, let item = outline.item(atRow: row) as? Item else {
            menu.addItem(MenuAction("New Notebook") { d.sidebarNewNotebook() })
            return menu
        }
        if let note = item.note {
            if item.section.kind == .tags { return nil }
            menu.addItem(MenuAction("Open") { d.sidebarOpen(note: note.id) })
            if note.kept { menu.addItem(MenuAction("Put Away") { d.sidebarPutAway(note: note.id) }) }
            menu.addItem(.separator())
            menu.addItem(MenuAction("Rename", enabled: !note.readOnly) { [weak self] in self?.beginRename(note: note.id) })
            let move = NSMenuItem(title: "Move to", action: nil, keyEquivalent: "")
            let submenu = NSMenu()
            submenu.addItem(MenuAction("Inbox", enabled: !note.readOnly && item.section.kind != .inbox) { d.sidebarMove(note: note.id, to: nil) })
            for name in d.sidebarNotebookNames() {
                submenu.addItem(MenuAction(name, enabled: !note.readOnly && item.section.kind != .notebook(name)) { d.sidebarMove(note: note.id, to: name) })
            }
            move.submenu = submenu
            move.isEnabled = !note.readOnly
            menu.addItem(move)
            menu.addItem(.separator())
            menu.addItem(MenuAction("Delete") { d.sidebarDelete(note: note.id) })
            return menu
        }
        switch item.section.kind {
        case .inbox: break
        case .notebook(let name):
            menu.addItem(MenuAction("Rename Notebook") { [weak self] in self?.beginRename(notebook: name) })
            menu.addItem(MenuAction("Delete Notebook") { d.sidebarDelete(notebook: name) })
            menu.addItem(.separator())
        case .tags: return nil
        }
        menu.addItem(MenuAction("New Notebook") { d.sidebarNewNotebook() })
        return menu
    }
}

private extension NSOutlineView {
    func isExpandedOrExpand(_ item: Any) -> Bool {
        if !isItemExpanded(item) { expandItem(item) }
        return isItemExpanded(item)
    }
}

/// Lit while the phone writes in the note, quiet if it came from it; also in words (tooltip, VoiceOver).
@MainActor package func phoneMark(live: Bool, readOnly: Bool) -> NSImageView? {
    guard live || readOnly else { return nil }
    let words = live ? "Your phone is writing in this note" : "From your phone"
    let glyph = NSImageView(image: PenGlyphView.image(PenArtData.tablet, points: 14))
    glyph.contentTintColor = live ? Theme.connected : Theme.muted
    glyph.toolTip = words
    glyph.setAccessibilityElement(true)
    glyph.setAccessibilityLabel(words)
    return glyph
}
