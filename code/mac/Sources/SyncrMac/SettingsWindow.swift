import AppKit

/// Settings, as a panel laid over the main window (`SettingsOverlay`): not a window of its own.
@MainActor package final class SettingsWindow: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    package typealias Page = SettingsCategory
    private enum Filter: String, CaseIterable { case all = "All", assigned = "With keys", customized = "Changed", unassigned = "No keys" }
    private let store: HotkeyStore
    private unowned let host: NSWindow
    package let overlay = SettingsOverlay()
    package var isShown: Bool { overlay.superview != nil }
    /// The panel came up or went away.
    var onVisibility: ((Bool) -> Void)?
    private var focusWatch: NSKeyValueObservation?
    private weak var returnFocus: NSResponder?
    private let search = NSSearchField()
    private let table = NSTableView()
    private let count = NSTextField(labelWithString: "")
    private let hotkeysPage = ThemedView()
    private let generalPage = ThemedView()
    private var filter: Filter = .all
    private var rows: [AppCommand] = []
    private var chips: [FilterChip] = []
    private let highlight = SettingsHighlight()
    private var highlightTop: NSLayoutConstraint?
    private var recorder: HotkeyRecorder?
    private var nav: [SettingsNavButton] = []
    private let globalSearch = NSSearchField()
    private let contentStack = NSStackView()
    private let contentScroll = NSScrollView()
    private let preferences: AppPreferences
    private let themes: ThemeStore
    /// The theme of a person's own that is open in the editor.
    private var editingTheme: String?
    private var pasteFailure: String?
    /// Where Copy theme writes and Paste a theme reads; checks use one of their own.
    package var pasteboard = NSPasteboard.general
    private var selectedPage: Page = .connection
    private let hotkeysScroll = NSScrollView()
    /// Where the page showing at the last close was scrolled; kept while the app runs.
    private var leftAt: (page: Page, at: NSPoint)?
    var onCommand: ((AppCommand) -> Void)?
    var libraryFolder: (() -> URL)?
    package var companionContent: (() -> CompanionSettingsView?)?
    private var companionPage: CompanionSettingsView?
    /// The phone link, for the Connection page.
    var link: (() -> LinkController?)?
    private lazy var connection = ConnectionRows { [weak self] in self?.link?() }

    package init(store: HotkeyStore, preferences: AppPreferences = .shared, host: NSWindow) {
        self.store = store; self.preferences = preferences; self.host = host
        themes = preferences === AppPreferences.shared ? .shared : ThemeStore(preferences: preferences)
        super.init()
        let root = overlay.card
        let sidebar = ThemedView(); sidebar.fill = Theme.well; sidebar.rightLine = true
        let heading = label("Settings", size: 26)
        globalSearch.placeholderString = "Search settings…"
        globalSearch.controlSize = .large; globalSearch.delegate = self
        globalSearch.sendsSearchStringImmediately = true
        globalSearch.target = self; globalSearch.action = #selector(globalSearchChanged)
        globalSearch.setAccessibilityLabel("Search all settings")
        nav = Page.allCases.map { category in
            let button = SettingsNavButton(category)
            button.onClick = { [weak self] in self?.select(category) }
            return button
        }
        let searchBox = SettingsFieldBox(globalSearch, height: 32)
        let navStack = NSStackView(views: [heading, searchBox] + nav)
        navStack.orientation = .vertical; navStack.alignment = .leading; navStack.spacing = 6
        navStack.setCustomSpacing(18, after: heading)
        navStack.setCustomSpacing(18, after: searchBox)
        highlight.translatesAutoresizingMaskIntoConstraints = false; sidebar.addSubview(highlight)
        navStack.translatesAutoresizingMaskIntoConstraints = false; sidebar.addSubview(navStack)
        let close = ChromeIconButton(PenArtData.close, label: "Close Settings")
        close.toolTip = "Close Settings (Esc)"
        close.onClick = { [weak self] in self?.close() }
        overlay.onDismiss = { [weak self] in self?.close() }
        for view in [sidebar, hotkeysPage, generalPage, close] {
            view.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(view)
        }
        NSLayoutConstraint.activate([
            sidebar.leadingAnchor.constraint(equalTo: root.leadingAnchor), sidebar.topAnchor.constraint(equalTo: root.topAnchor),
            sidebar.bottomAnchor.constraint(equalTo: root.bottomAnchor), sidebar.widthAnchor.constraint(equalToConstant: 224),
            navStack.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 16), navStack.topAnchor.constraint(equalTo: sidebar.topAnchor, constant: 24),
            navStack.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -16),
            searchBox.widthAnchor.constraint(equalTo: navStack.widthAnchor),
            close.topAnchor.constraint(equalTo: root.topAnchor, constant: 10), close.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -10),
            close.widthAnchor.constraint(equalToConstant: 30), close.heightAnchor.constraint(equalToConstant: 28)
        ])
        for button in nav { button.widthAnchor.constraint(equalTo: navStack.widthAnchor).isActive = true }
        highlightTop = highlight.topAnchor.constraint(equalTo: nav[0].topAnchor)
        NSLayoutConstraint.activate([
            highlightTop!, highlight.leadingAnchor.constraint(equalTo: nav[0].leadingAnchor),
            highlight.trailingAnchor.constraint(equalTo: nav[0].trailingAnchor), highlight.heightAnchor.constraint(equalTo: nav[0].heightAnchor)
        ])
        for page in [hotkeysPage, generalPage] {
            page.fill = Theme.panel; page.wantsLayer = true
            NSLayoutConstraint.activate([
                page.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor), page.trailingAnchor.constraint(equalTo: root.trailingAnchor),
                page.topAnchor.constraint(equalTo: close.bottomAnchor), page.bottomAnchor.constraint(equalTo: root.bottomAnchor)
            ])
        }
        buildHotkeys(); buildContentScroll()
        globalSearchChanged()
    }
    /// One header on every page, at the same place.
    private func pageHeader(_ text: String) -> NSTextField {
        let title = SettingsUI.label(text, size: 28, weight: .semibold)
        title.setContentCompressionResistancePriority(.required, for: .horizontal)
        return title
    }
    private static let pageSide: CGFloat = 32, pageTop: CGFloat = 6
    private func label(_ text: String, size: CGFloat, colour: NSColor = Theme.ink) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = .systemFont(ofSize: size, weight: size >= 20 ? .semibold : .regular)
        field.textColor = colour
        return field
    }
    private func buildContentScroll() {
        contentScroll.drawsBackground = false; contentScroll.hasVerticalScroller = true; contentScroll.autohidesScrollers = true
        contentScroll.translatesAutoresizingMaskIntoConstraints = false; generalPage.addSubview(contentScroll)
        let document = ThemedView(); document.translatesAutoresizingMaskIntoConstraints = false
        contentStack.orientation = .vertical; contentStack.alignment = .leading; contentStack.spacing = 22
        contentStack.translatesAutoresizingMaskIntoConstraints = false; document.addSubview(contentStack)
        contentScroll.documentView = document
        NSLayoutConstraint.activate([
            contentScroll.leadingAnchor.constraint(equalTo: generalPage.leadingAnchor), contentScroll.trailingAnchor.constraint(equalTo: generalPage.trailingAnchor),
            contentScroll.topAnchor.constraint(equalTo: generalPage.topAnchor), contentScroll.bottomAnchor.constraint(equalTo: generalPage.bottomAnchor),
            document.widthAnchor.constraint(equalTo: contentScroll.contentView.widthAnchor),
            contentStack.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: Self.pageSide),
            contentStack.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -Self.pageSide),
            contentStack.topAnchor.constraint(equalTo: document.topAnchor, constant: Self.pageTop), contentStack.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -32)
        ])
    }
    private func addContent(_ view: NSView) {
        contentStack.addArrangedSubview(view)
        if !contentStack.constraints.contains(where: { $0.firstItem as? NSView === view && $0.firstAttribute == .width && $0.secondItem as? NSView === contentStack }) {
            view.widthAnchor.constraint(equalTo: contentStack.widthAnchor).isActive = true
        }
    }
    private var query: String { globalSearch.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) }
    private func renderContent() {
        closeList()
        for view in contentStack.arrangedSubviews { contentStack.removeArrangedSubview(view); view.removeFromSuperview() }
        let searching = !query.isEmpty
        if !searching, selectedPage == .appearance, let theme = themes.own.first(where: { $0.id == editingTheme }) {
            addContent(pageHeader("Edit theme"))
            addContent(editor(theme))
            contentStack.needsLayout = true
            return
        }
        // The permission row is only there while macOS has not allowed it; on its page it hides itself (`ConnectionRows`).
        let matches = searching ? SettingsCatalog.results(query).filter { $0.id != .trackpadAccess || connection.blocksTrackpad }
            : SettingsCatalog.items.filter { $0.category == selectedPage }
        let commands = searching ? HotkeyStore.commands.filter { SettingsCatalog.matches(query, in: "Shortcuts Hotkeys keyboard shortcuts \($0.title) \($0.category) \(store.binding(for: $0)?.display ?? "")") } : []
        let heading = searching ? "Search results" : selectedPage.title
        addContent(pageHeader(heading))
        if searching {
            let resultCount = matches.count + commands.count
            addContent(SettingsUI.label("\(resultCount) \(resultCount == 1 ? "result" : "results") for “\(query)”", size: 13, colour: Theme.muted))
        }
        if let warning = preferences.loadWarning { addContent(SettingsUI.label(warning, size: 12, colour: Theme.needsYou)) }
        for category in Page.allCases {
            let items = matches.filter { $0.category == category }
            guard !items.isEmpty else { continue }
            if category == .companion {
                if companionPage == nil { companionPage = companionContent?() }
                if let companionPage {
                    companionPage.present(sections: Set(items.map(\.id)))
                    addContent(companionPage)
                }
                continue
            }
            var caption: String? = searching ? category.title : nil
            // The rows go in cards; the theme grids stand between them.
            var waiting: [SettingItem] = []
            func flush() {
                guard !waiting.isEmpty else { return }
                let group = NSStackView(); group.orientation = .vertical; group.alignment = .leading; group.spacing = 10
                if let text = caption { group.addArrangedSubview(SettingsUI.label(text, size: 10, colour: Theme.muted, weight: .medium)); caption = nil }
                let rows = waiting.enumerated().map { index, item in
                    // The permission row can hide, so it carries the rule above itself.
                    let separator = index < waiting.count - 1 && waiting[index + 1].id != .trackpadAccess
                    let row = connection.row(item, separator: separator)
                        ?? (item.id == .libraryFolder ? libraryRow(item, separator: separator) : nil)
                        ?? SettingsUI.row(title: item.title, detail: item.detail, control: settingControl(item), separator: separator)
                    if item.id == .trackpadAccess, index > 0 { (row as? ThemedView)?.topLine = true }
                    return row
                }
                let card = SettingsCard(rows: rows); group.addArrangedSubview(card)
                card.widthAnchor.constraint(equalTo: group.widthAnchor).isActive = true
                addContent(group); waiting = []
            }
            for item in items {
                if item.id == .themes { flush(); addThemeGrids(item) } else { waiting.append(item) }
            }
            flush()
        }
        if !commands.isEmpty {
            let caption = SettingsUI.label("Shortcuts", size: 10, colour: Theme.muted, weight: .medium); addContent(caption)
            let rows = commands.sorted { $0.title < $1.title }.enumerated().map { index, command in
                let button = SettingsButton(store.binding(for: command)?.display ?? "Set shortcut", size: 11.5) { [weak self] in
                    self?.select(.hotkeys); self?.filter = .all; self?.search.stringValue = command.title; self?.reload()
                }
                button.setAccessibilityLabel("Edit shortcut for \(command.title)")
                return SettingsUI.row(title: command.title, detail: command.category, control: button, separator: index < commands.count - 1)
            }
            addContent(SettingsCard(rows: rows))
        }
        if searching, matches.isEmpty && commands.isEmpty {
            addContent(SettingsCard(rows: [SettingsUI.row(title: "No settings found", detail: "Try “dark”, “font”, “shortcuts” or “models”. To search your notes, close Settings.", control: NSView(), separator: false)]))
        }
        contentStack.needsLayout = true
    }
    // MARK: Themes

    private func addThemeGrids(_ item: SettingItem) {
        let words = NSStackView(views: [SettingsUI.label(item.title, weight: .medium), SettingsUI.label(item.detail, size: 11.5, colour: Theme.muted)])
        words.orientation = .vertical; words.alignment = .leading; words.spacing = 5
        addContent(words)
        for dark in [true, false] {
            let chosen = themes.chosen(dark: dark), kind = dark ? "Dark" : "Light"
            let edit = SettingsButton("Edit \(chosen.name)…") { [weak self] in self?.edit(themes: dark) }
            edit.setAccessibilityLabel("Edit the \(kind.lowercased()) theme, \(chosen.name)")
            let new = SettingsButton("Add custom \(kind.lowercased()) theme") { [weak self] in self?.addTheme(dark: dark) }
            let spacer = NSView(); spacer.setContentHuggingPriority(.init(1), for: .horizontal)
            let head = NSStackView(views: [SettingsUI.label(kind, size: 10, colour: Theme.muted, weight: .medium), spacer, edit, new])
            let grid = ThemeGrid(themes.themes(dark: dark), chosen: chosen.id, label: "\(kind) themes") { [weak self] in self?.choose($0) }
            let group = NSStackView(views: [head, grid]); group.orientation = .vertical; group.alignment = .leading; group.spacing = 8
            for view in [head, grid] { view.widthAnchor.constraint(equalTo: group.widthAnchor).isActive = true }
            addContent(group)
        }
        let paste = SettingsButton("Paste a theme") { [weak self] in self?.pasteTheme() }
        let row = NSStackView(views: [paste]); row.orientation = .vertical; row.alignment = .leading; row.spacing = 6
        if let pasteFailure { row.addArrangedSubview(SettingsUI.label(pasteFailure, size: 11.5, colour: Theme.needsYou)) }
        addContent(row)
    }
    /// Draws the page again where it was, with the keys on the tile they were on.
    private func renderKeeping(tile: String? = nil) {
        let at = contentScroll.contentView.bounds.origin
        renderContent()
        overlay.layoutSubtreeIfNeeded()
        contentScroll.contentView.scroll(to: at); contentScroll.reflectScrolledClipView(contentScroll.contentView)
        func find(_ view: NSView) -> ThemeTile? {
            if let found = view as? ThemeTile, found.theme.id == tile { return found }
            return view.subviews.lazy.compactMap(find).first
        }
        if tile != nil, let found = find(contentStack) { host.makeFirstResponder(found) }
    }
    private func choose(_ theme: CoreTheme) {
        pasteFailure = nil
        do { try themes.choose(theme) } catch { SheetDialog.error(error, over: host) }
        renderKeeping(tile: theme.id)
    }
    /// Edit: a preset is copied first and never changed. Either way it is chosen, so changes are seen.
    private func edit(themes dark: Bool) {
        openEditor {
            let theme = themes.chosen(dark: dark)
            return themes.isOwn(theme.id) ? theme : try themes.copy(of: theme)
        }
    }
    private func addTheme(dark: Bool) { openEditor { try themes.new(dark: dark) } }
    private func openEditor(_ make: () throws -> CoreTheme) {
        pasteFailure = nil
        do {
            let theme = try make()
            try themes.choose(theme)
            editingTheme = theme.id
        } catch { SheetDialog.error(error, over: host); return }
        renderContent()
        contentScroll.contentView.scroll(to: .zero); contentScroll.reflectScrolledClipView(contentScroll.contentView)
    }
    private func pasteTheme() {
        pasteFailure = nil
        do { try themes.paste(pasteboard.string(forType: .string) ?? "") } catch { pasteFailure = ThemeStore.message(error) }
        renderKeeping()
    }
    private func editor(_ theme: CoreTheme) -> ThemeEditor {
        ThemeEditor(theme, store: themes, pasteboard: pasteboard,
                    rekind: { [weak self] in self?.renderKeeping() },
                    remove: { [weak self] in
                        guard let self, let name = themes.own.first(where: { $0.id == theme.id })?.name else { return }
                        SheetDialog.confirm(over: host, title: "Delete “\(name)”?", detail: "This theme is removed from this Mac.", ok: "Delete", destructive: true) { [weak self] ok in
                            guard ok, let self else { return }
                            do { try themes.delete(theme.id); editingTheme = nil; renderContent() }
                            catch { SheetDialog.error(error, over: host) }
                        }
                    },
                    done: { [weak self] in self?.editingTheme = nil; self?.renderContent() })
    }

    /// Checks only: the Connection page as it is with `state`.
    package func showConnection(_ state: ConnectionState?) { connection.shown = state }
    /// The phone link's state changed.
    func linkChanged() { if isShown { connection.refresh() } }
    private func settingControl(_ item: SettingItem) -> NSView {
        let values = preferences.values
        switch item.id {
        case .restoreSession: return toggle(item, value: values.restoreSession) { $0.restoreSession = $1 }
        case .reduceMotion: return toggle(item, value: values.reduceMotion) { $0.reduceMotion = $1 }
        case .spellCheck: return toggle(item, value: values.spellCheck) { $0.spellCheck = $1 }
        case .inkInMargins:
            let picture = SettingsDrawing(size: 48, label: "", on: values.inkInMargins) { SettingsDrawing.edges(on: $1, in: $0, progress: $2) }
            picture.setAccessibilityElement(false)
            return buttons([picture, toggle(item, value: values.inkInMargins) { [weak picture] in $0.inkInMargins = $1; picture?.on = $1 }])
        case .readableLineLength: return toggle(item, value: values.readableLineLength) { $0.readableLineLength = $1 }
        case .naturalScroll: return toggle(item, value: values.naturalScroll) { $0.naturalScroll = $1 }
        case .appearance:
            let picture = SettingsDrawing(size: 48, label: "") { rect, _, _ in SettingsDrawing.dayNight(in: rect) }
            picture.setAccessibilityElement(false)
            return buttons([picture, segments(item, AppPreferenceValues.Appearance.allCases, values.appearance, \.title) { $0.appearance = $1 }])
        case .textSize:
            return segments(item, AppPreferenceValues.TextSize.allCases, values.textSize, \.title) { $0.textSize = $1 }
        case .lineSpacing:
            return segments(item, AppPreferenceValues.LineSpacing.allCases, values.lineSpacing, \.title) { $0.lineSpacing = $1 }
        case .pairPhone:
            return buttons([connection.pairDrawing(), button("Show code…", spoken: "Show a pairing code") { [weak self] in self?.onCommand?(.pairPhone) }])
        case .importNote:
            return buttons([button("Syncr file…", spoken: "Import a Syncr file") { [weak self] in self?.onCommand?(.importExport) },
                            button("Markdown…", spoken: "Import Markdown") { [weak self] in self?.onCommand?(.importMarkdown) }])
        default:
            return button("Open", spoken: "Open \(item.title)") { [weak self] in self?.select(item.category) }
        }
    }
    private func button(_ title: String, spoken: String, run: @escaping () -> Void) -> SettingsButton {
        let button = SettingsButton(title, run: run)
        button.setAccessibilityLabel(spoken)
        return button
    }
    private func buttons(_ views: [NSView]) -> NSStackView {
        let stack = NSStackView(views: views); stack.spacing = 8
        stack.setHuggingPriority(.required, for: .horizontal)
        return stack
    }
    /// The folder's path is the line under the title, on one line with the middle left out.
    private func libraryRow(_ item: SettingItem, separator: Bool) -> NSView {
        let folder = libraryFolder?()
        let path = NSTextField(labelWithString: (folder?.path as NSString?)?.abbreviatingWithTildeInPath ?? "")
        path.font = .systemFont(ofSize: 11.5); path.textColor = Theme.muted
        path.lineBreakMode = .byTruncatingMiddle; path.toolTip = folder?.path
        path.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let control = buttons([button("Show in Finder", spoken: "Show the library folder in Finder") {
            if let folder { NSWorkspace.shared.open(folder) }
        }, button("Change…", spoken: "Change the library folder") { [weak self] in self?.onCommand?(.chooseFolder) }])
        return SettingsUI.row(title: item.title, hint: path, control: control, separator: separator)
    }
    private func toggle(_ item: SettingItem, value: Bool, change: @escaping (inout AppPreferenceValues, Bool) -> Void) -> NSView {
        SettingsSwitch(value: value, label: item.title) { [weak self] value in self?.changePreference { change(&$0, value) } }
    }
    private func segments<Value: Equatable>(_ item: SettingItem, _ all: [Value], _ value: Value, _ title: (Value) -> String,
                                            change: @escaping (inout AppPreferenceValues, Value) -> Void) -> NSView {
        SettingsSegments(titles: all.map(title), selected: all.firstIndex(of: value)!, label: item.title) { [weak self] index in
            self?.changePreference { change(&$0, all[index]) }
        }
    }
    private func changePreference(_ change: (inout AppPreferenceValues) -> Void) {
        do { try preferences.update(change); preferences.applyAppearance() }
        catch { renderContent(); SheetDialog.error(error, over: host) }
    }
    @objc private func globalSearchChanged() { showPage(slide: false) }
    private func showPage(slide: Bool) {
        closeList()
        hotkeysPage.isHidden = !query.isEmpty || selectedPage != .hotkeys
        generalPage.isHidden = query.isEmpty && selectedPage == .hotkeys
        for button in nav { button.selected = query.isEmpty && button.category == selectedPage }
        placeHighlight(slide: slide)
        if !generalPage.isHidden { renderContent(); contentScroll.contentView.scroll(to: .zero); contentScroll.reflectScrolledClipView(contentScroll.contentView) }
    }
    private func placeHighlight(slide: Bool) {
        guard let button = nav.first(where: \.selected), let index = nav.firstIndex(of: button), let top = highlightTop else {
            highlight.isHidden = true; return
        }
        let offset = CGFloat(index) * (36 + 6)
        // Coming back from search results there is no row to slide from.
        if slide, !highlight.isHidden {
            settingsAnimate(highlight, duration: Motion.standard) { animated in
                if animated { top.animator().constant = offset } else { top.constant = offset }
            }
        } else { top.constant = offset }
        highlight.isHidden = false
    }
    private func buildHotkeys() {
        let title = pageHeader(Page.hotkeys.title)
        let resetAll = SettingsButton("Restore all") { [weak self] in self?.resetAll() }
        let header = NSStackView(views: [title, NSView(), resetAll]); header.spacing = 12
        search.placeholderString = "Search commands…"
        search.controlSize = .large
        search.delegate = self
        search.sendsSearchStringImmediately = true
        search.target = self; search.action = #selector(searchChanged)
        search.setAccessibilityLabel("Search shortcuts")
        chips = Filter.allCases.map { value in
            let chip = FilterChip(title: value.rawValue)
            chip.onClick = { [weak self] in self?.filter = value; self?.reload() }
            return chip
        }
        let filters = NSStackView(views: chips); filters.spacing = 8
        count.font = Theme.smallFont; count.textColor = Theme.muted
        let searchBox = SettingsFieldBox(search, height: 34)
        let toolbar = NSStackView(views: [header, searchBox, filters, count])
        toolbar.orientation = .vertical; toolbar.alignment = .leading; toolbar.spacing = 12
        toolbar.setCustomSpacing(20, after: header)
        toolbar.translatesAutoresizingMaskIntoConstraints = false
        hotkeysPage.addSubview(toolbar)
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("command"))
        table.addTableColumn(column); table.headerView = nil
        table.style = .plain; table.backgroundColor = .clear
        table.rowHeight = 68; table.intercellSpacing = .zero
        table.selectionHighlightStyle = .none
        table.dataSource = self; table.delegate = self
        let scroll = hotkeysScroll; scroll.drawsBackground = false
        scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true
        scroll.documentView = table
        scroll.translatesAutoresizingMaskIntoConstraints = false
        hotkeysPage.addSubview(scroll)
        let footer = NSTextField(wrappingLabelWithString: "Click a shortcut to change it. × removes it, ↶ brings back the usual one. macOS keeps a few for itself.")
        footer.font = Theme.smallFont; footer.textColor = Theme.muted
        footer.translatesAutoresizingMaskIntoConstraints = false; hotkeysPage.addSubview(footer)
        NSLayoutConstraint.activate([
            toolbar.topAnchor.constraint(equalTo: hotkeysPage.topAnchor, constant: Self.pageTop),
            toolbar.leadingAnchor.constraint(equalTo: hotkeysPage.leadingAnchor, constant: Self.pageSide),
            toolbar.trailingAnchor.constraint(equalTo: hotkeysPage.trailingAnchor, constant: -Self.pageSide),
            header.widthAnchor.constraint(equalTo: toolbar.widthAnchor), searchBox.widthAnchor.constraint(equalTo: toolbar.widthAnchor),
            scroll.leadingAnchor.constraint(equalTo: toolbar.leadingAnchor), scroll.trailingAnchor.constraint(equalTo: toolbar.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: toolbar.bottomAnchor, constant: 8), scroll.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -12),
            footer.leadingAnchor.constraint(equalTo: toolbar.leadingAnchor), footer.trailingAnchor.constraint(equalTo: toolbar.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: hotkeysPage.bottomAnchor, constant: -18)
        ])
        reload()
    }
    /// With no page named: the page that was open last, scrolled as it was left. A named page opens at its top.
    package func show(page named: Page? = nil) {
        guard let content = host.contentView else { return }
        let opening = !isShown
        let page = named ?? preferences.values.settingsPage.flatMap(Page.init(rawValue:)) ?? .connection
        if opening {
            dropGhosts()
            // A field editor goes away with its field: remember the field.
            let first = host.firstResponder
            returnFocus = (first as? NSTextView).flatMap { $0.isFieldEditor ? $0.delegate as? NSView : nil } ?? first
            overlay.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(overlay)
            NSLayoutConstraint.activate([
                overlay.leadingAnchor.constraint(equalTo: content.leadingAnchor), overlay.trailingAnchor.constraint(equalTo: content.trailingAnchor),
                overlay.topAnchor.constraint(equalTo: content.topAnchor), overlay.bottomAnchor.constraint(equalTo: content.bottomAnchor)
            ])
        }
        if opening || named != nil { select(page, animated: !opening) }
        if opening {
            if named == nil, let leftAt, leftAt.page == page {
                content.layoutSubtreeIfNeeded()
                let scroll = scroll(of: page)
                scroll.contentView.scroll(to: leftAt.at); scroll.reflectScrolledClipView(scroll.contentView)
            }
            if page != .hotkeys { host.makeFirstResponder(globalSearch) }
            // Nothing behind the panel takes the keys while it is up: not by Tab, and not by a note that opens under it.
            focusWatch = host.observe(\.firstResponder, options: [.old, .new]) { [weak self] _, change in
                let changed = [change.oldValue ?? nil, change.newValue ?? nil]
                MainActor.assumeIsolated { for case let view as NSView in changed { view.needsDisplay = true } }
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.holdFocus() } }
            }
            onVisibility?(true)
            host.resetCursorRects() // what the panel covers gives the hand up
            // The scrim fades in and the panel rises a little onto it.
            Dither.fade(overlay)
            rise(overlay.card, by: 12)
        }
        host.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }
    /// ×, Escape, Cmd-W and a click on the dimmed window. A key typed but not saved is cleared.
    package func close() {
        guard isShown else { return }
        // Search results are not a place to come back to.
        leftAt = query.isEmpty ? (selectedPage, scroll(of: selectedPage).contentView.bounds.origin) : nil
        globalSearch.stringValue = ""
        editingTheme = nil; pasteFailure = nil
        focusWatch = nil
        closeList()
        recorder?.finish()
        host.makeFirstResponder(nil)
        // Before the picture that fades out is taken.
        companionPage?.clearSensitiveInput()
        dropGhosts()
        let leaving = AppPreferences.shared.reducedMotion ? nil : picture(of: overlay)
        overlay.removeFromSuperview()
        if let leaving, let content = host.contentView {
            leaving.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(leaving)
            NSLayoutConstraint.activate([
                leaving.leadingAnchor.constraint(equalTo: content.leadingAnchor), leaving.trailingAnchor.constraint(equalTo: content.trailingAnchor),
                leaving.topAnchor.constraint(equalTo: content.topAnchor), leaving.bottomAnchor.constraint(equalTo: content.bottomAnchor)
            ])
            fadeAway(leaving)
        }
        if let view = returnFocus as? NSView, view.window === host { host.makeFirstResponder(view) }
        onVisibility?(false)
        host.resetCursorRects()
    }
    private func scroll(of page: Page) -> NSScrollView { page == .hotkeys ? hotkeysScroll : contentScroll }
    private func holdFocus() {
        guard isShown, let first = host.firstResponder as? NSView else { return }
        let view = (first as? NSTextView).flatMap { $0.isFieldEditor ? $0.delegate as? NSView : nil } ?? first
        if !view.isDescendant(of: overlay) { host.makeFirstResponder(overlay) }
    }
    private func select(_ page: Page, animated: Bool = true) {
        closeList()
        let moving = animated && isShown && !AppPreferences.shared.reducedMotion && (page != selectedPage || !query.isEmpty)
        // A typed key does not go along to another page, nor into the picture of this one.
        if page != selectedPage { companionPage?.clearSensitiveInput(); editingTheme = nil; pasteFailure = nil }
        dropGhosts()
        let leaving = moving ? picture(of: generalPage.isHidden ? hotkeysPage : generalPage) : nil
        selectedPage = page; globalSearch.stringValue = ""
        // Going to a page must not write over a preferences file that could not be read.
        if preferences.loadWarning == nil { try? preferences.update(quietly: true) { $0.settingsPage = page.rawValue } }
        showPage(slide: animated)
        if page == .hotkeys { reload(); if isShown { host.makeFirstResponder(search) } }
        if let leaving {
            let arriving = page == .hotkeys ? hotkeysPage : generalPage
            overlay.card.addSubview(leaving, positioned: .above, relativeTo: arriving)
            fadeAway(leaving)
            Dither.fade(arriving)
            rise(arriving, by: 8)
        }
    }

    // MARK: Keys

    /// The keys Settings takes before the window's own handling: Tab walks the panel, Space presses the focused button
    /// (AppKit does that only with the Mac's keyboard navigation on), and Escape closes an open list only.
    package func handleKey(_ event: NSEvent) -> Bool {
        guard isShown, (host.firstResponder as? NSTextView)?.hasMarkedText() != true else { return false }
        let list = overlay.subviews.compactMap { $0 as? SettingsList }.first
        if event.keyCode == 53, let list { list.close(); return true }
        if event.keyCode == 49, let button = host.firstResponder as? NSButton { button.performClick(nil); return true }
        guard event.keyCode == 48, event.modifierFlags.isDisjoint(with: [.command, .control, .option]) else { return false }
        if let list { list.close(); host.makeFirstResponder(list.picker) }
        moveFocus(forward: !event.modifierFlags.contains(.shift))
        return true
    }
    private func closeList() { for case let list as SettingsList in overlay.subviews { list.close() } }
    /// The controls under `view` the keyboard stops at, in reading order. The hotkey table is one entry here: its rows
    /// are made as they are reached (`moveFocus`).
    private func stops(in view: NSView) -> [NSView] {
        if view.isHidden { return [] }
        if view === table { return rows.isEmpty ? [] : [table] }
        if let grid = view as? ThemeGrid { return grid.tabStop.map { [$0] } ?? [] }
        let stop: Bool = switch view {
        case let field as NSTextField: field.isEditable && field.isEnabled
        case let text as NSTextView: text.isEditable
        case let button as NSButton: button.isEnabled
        case let slider as NSSlider: slider.isEnabled
        case let toggle as SettingsSwitch: toggle.isEnabled
        case let picker as SettingsPicker: picker.isEnabled
        case is SettingsSegments: true
        default: false
        }
        return stop ? [view] : view.subviews.flatMap { stops(in: $0) }
    }
    private func rowStops(_ row: Int) -> [NSView] {
        table.scrollRowToVisible(row)
        return table.view(atColumn: 0, row: row, makeIfNecessary: true).map { stops(in: $0) } ?? []
    }
    private func moveFocus(forward: Bool) {
        let first = host.firstResponder
        let held = (first as? NSTextView).flatMap { $0.isFieldEditor ? $0.delegate as? NSView : nil } ?? first as? NSView
        let step = forward ? 1 : -1
        let list = stops(in: overlay.card)
        var target: NSView?
        var from = held.flatMap { held in list.firstIndex { $0 === held } }
        if let held, held !== table, held.isDescendant(of: table) {
            let row = table.row(for: held)
            if row >= 0 {
                let mine = rowStops(row)
                if let at = mine.firstIndex(where: { $0 === held }), mine.indices.contains(at + step) { target = mine[at + step] }
                else if rows.indices.contains(row + step) { target = forward ? rowStops(row + step).first : rowStops(row + step).last }
                from = list.firstIndex { $0 === table }
            }
        }
        if target == nil, !list.isEmpty {
            let next = from.map { ($0 + step + list.count) % list.count } ?? (forward ? 0 : list.count - 1)
            target = list[next] === table ? (forward ? rowStops(0).first : rowStops(rows.count - 1).last) : list[next]
        }
        guard let target else { return }
        host.makeFirstResponder(target)
        target.scrollToVisible(target.bounds)
    }

    // MARK: Motion

    /// A picture of `view` that takes no clicks, to fade out where the view was. State has already moved on.
    private func picture(of view: NSView) -> SettingsGhost? {
        guard view.bounds.width > 1, view.bounds.height > 1, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)
        let image = NSImage(size: view.bounds.size); image.addRepresentation(rep)
        let ghost = SettingsGhost(frame: view.frame)
        ghost.image = image; ghost.imageScaling = .scaleAxesIndependently; ghost.wantsLayer = true
        ghost.setAccessibilityElement(false); ghost.cell?.setAccessibilityElement(false)
        return ghost
    }
    private func fadeAway(_ ghost: SettingsGhost) {
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1; fade.toValue = 0; fade.duration = Motion.quick; fade.timingFunction = Motion.easeOut
        fade.fillMode = .forwards; fade.isRemovedOnCompletion = false
        ghost.layer?.add(fade, forKey: "leave")
        DispatchQueue.main.asyncAfter(deadline: .now() + Motion.quick) { [weak ghost] in ghost?.removeFromSuperview() }
    }
    private func dropGhosts() {
        for view in (host.contentView?.subviews ?? []) + overlay.card.subviews where view is SettingsGhost { view.removeFromSuperview() }
    }
    private func rise(_ view: NSView, by distance: CGFloat) {
        guard !AppPreferences.shared.reducedMotion, view.window != nil else { return }
        let move = CABasicAnimation(keyPath: "transform.translation.y")
        move.fromValue = -distance; move.toValue = 0; move.duration = Motion.standard; move.timingFunction = Motion.easeOut
        view.layer?.add(move, forKey: "rise")
    }
    func reload() {
        let query = search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        rows = HotkeyStore.commands.filter { command in
            let binding = store.binding(for: command)
            let matches = query.isEmpty || "\(command.title) \(command.category) \(binding?.display ?? "")".localizedCaseInsensitiveContains(query)
            let visible: Bool = switch filter {
            case .all: true
            case .assigned: binding != nil
            case .customized: store.isCustomized(command)
            case .unassigned: binding == nil
            }
            return matches && visible
        }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        for (index, chip) in chips.enumerated() { chip.selected = Filter.allCases[index] == filter }
        count.stringValue = store.loadWarning ?? (rows.isEmpty ? "No matching commands" : "\(rows.count) \(rows.count == 1 ? "command" : "commands")")
        count.textColor = store.loadWarning == nil ? Theme.muted : Theme.needsYou
        table.reloadData()
    }
    package func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    package func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }
    package func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let command = rows[row]
        let view = ThemedView(); view.bottomLine = true
        let title = label(command.title, size: 12.5)
        title.lineBreakMode = .byTruncatingTail
        title.toolTip = command.title
        let category = label(command.category + (store.isCustomized(command) ? " · Changed" : ""), size: 10.5, colour: Theme.muted)
        let names = NSStackView(views: [title, category]); names.orientation = .vertical; names.alignment = .leading; names.spacing = 5
        let binding = BindingButton(binding: store.binding(for: command))
        binding.setContentHuggingPriority(.required, for: .horizontal)
        binding.setContentCompressionResistancePriority(.required, for: .horizontal)
        binding.onClick = { [weak self] in self?.record(command) }
        let clear = ChromeIconButton(PenArtData.close, label: "Remove the shortcut for \(command.title)", points: 13)
        clear.isEnabled = store.binding(for: command) != nil
        clear.onClick = { [weak self] in self?.change { try self?.store.set(nil, for: command) } }
        let reset = ChromeIconButton(PenArtData.restore, label: "Usual shortcut for \(command.title)", points: 15)
        reset.isEnabled = store.isCustomized(command)
        reset.onClick = { [weak self] in self?.change { try self?.store.reset(command) } }
        for child in [names, binding, clear, reset] as [NSView] { child.translatesAutoresizingMaskIntoConstraints = false; view.addSubview(child) }
        NSLayoutConstraint.activate([
            names.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 2), names.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            names.trailingAnchor.constraint(lessThanOrEqualTo: binding.leadingAnchor, constant: -12),
            binding.centerYAnchor.constraint(equalTo: view.centerYAnchor), binding.heightAnchor.constraint(equalToConstant: 36),
            clear.leadingAnchor.constraint(equalTo: binding.trailingAnchor, constant: 8), clear.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            clear.widthAnchor.constraint(equalToConstant: 26), clear.heightAnchor.constraint(equalToConstant: 28),
            reset.leadingAnchor.constraint(equalTo: clear.trailingAnchor, constant: 4), reset.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            reset.widthAnchor.constraint(equalToConstant: 26), reset.heightAnchor.constraint(equalToConstant: 28), reset.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -2)
        ])
        return view
    }
    private func record(_ command: AppCommand) {
        guard recorder == nil else { return }
        let recorder = HotkeyRecorder(command: command, store: store)
        self.recorder = recorder
        recorder.onFinish = { [weak self] in self?.recorder = nil; self?.reload() }
        recorder.show(over: host)
    }
    private func change(_ action: () throws -> Void) {
        do { try action(); reload() }
        catch { SheetDialog.error(error, over: host) }
    }
    private func resetAll() {
        SheetDialog.confirm(over: host, title: "Bring back all the usual shortcuts?",
                            detail: "Every shortcut you changed or removed goes back to Syncr’s own.", ok: "Restore All") { [weak self] ok in
            if ok { self?.change { try self?.store.resetAll() } }
        }
    }
    @objc private func searchChanged() { reload() }
    package func controlTextDidChange(_ obj: Notification) {
        if obj.object as? NSSearchField === globalSearch { globalSearchChanged() } else { reload() }
    }
}

/// The dimmed cover over the main window and the panel on it. It takes every click and scroll that misses the panel;
/// a click there closes it.
package final class SettingsOverlay: NSView {
    fileprivate let card: NSView = SettingsPanelView()
    var onDismiss: (() -> Void)?
    package var panelFrame: NSRect { card.frame }
    package override var acceptsFirstResponder: Bool { true }

    package override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        // A file or picture dragged over the panel must not land in the note behind it.
        registerForDraggedTypes([.fileURL, .png, .tiff, .string])
        card.translatesAutoresizingMaskIntoConstraints = false
        addSubview(card)
        let wide = card.widthAnchor.constraint(equalToConstant: 1120), tall = card.heightAnchor.constraint(equalToConstant: 820)
        // Strong enough to beat the contents' own hugging, too weak to make the window grow.
        wide.priority = .dragThatCannotResizeWindow; tall.priority = .dragThatCannotResizeWindow
        NSLayoutConstraint.activate([
            card.centerXAnchor.constraint(equalTo: centerXAnchor), card.centerYAnchor.constraint(equalTo: centerYAnchor),
            card.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 40),
            card.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: 28),
            wide, tall
        ])
        setAccessibilityLabel("Settings")
        setAccessibilityModal(true)
    }
    package required init?(coder: NSCoder) { fatalError("not used") }

    package override func draw(_ dirtyRect: NSRect) { Theme.scrim.setFill(); bounds.fill() }
    package override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
    package override func mouseDown(with event: NSEvent) {
        if !card.frame.contains(convert(event.locationInWindow, from: nil)) { onDismiss?() }
    }
    package override func rightMouseDown(with event: NSEvent) {}
    package override func scrollWheel(with event: NSEvent) {}
}

private final class SettingsPanelView: NSView {
    override var wantsUpdateLayer: Bool { true }
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 12; layer?.borderWidth = 1; layer?.masksToBounds = true
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    override func updateLayer() { layer?.backgroundColor = Theme.panel.cgColor; layer?.borderColor = Theme.hairlineStrong.cgColor }
}

private final class SettingsGhost: NSImageView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private final class FilterChip: HandButton {
    private var hovering = false { didSet { needsDisplay = true } }
    var selected = false { didSet { needsDisplay = true; setAccessibilityValue(selected ? "Selected" : "Not selected") } }
    var onClick: (() -> Void)?
    init(title: String) {
        super.init(frame: .zero)
        self.title = title; isBordered = false; target = self; action = #selector(clicked)
        setAccessibilityLabel(title)
        heightAnchor.constraint(equalToConstant: 28).isActive = true
        widthAnchor.constraint(equalToConstant: (title as NSString).size(withAttributes: [.font: Theme.font]).width + 24).isActive = true
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    override var acceptsFirstResponder: Bool { true }
    override func updateTrackingAreas() { super.updateTrackingAreas(); trackHover() }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 13, yRadius: 13)
        if selected || hovering || isHighlighted { (selected ? Theme.selected : Theme.hover).setFill(); path.fill() }
        defer { drawFocusRing(bounds.insetBy(dx: 1, dy: 1), radius: 13) }
        (selected ? Theme.hairlineStrong : Theme.hairline).setStroke(); path.stroke()
        let attrs: [NSAttributedString.Key: Any] = [.font: Theme.font, .foregroundColor: selected ? Theme.ink : Theme.muted]
        let size = (title as NSString).size(withAttributes: attrs)
        (title as NSString).draw(at: NSPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2), withAttributes: attrs)
    }
    @objc private func clicked() { onClick?() }
}
