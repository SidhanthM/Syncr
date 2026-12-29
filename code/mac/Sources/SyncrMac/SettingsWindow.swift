import AppKit
import SyncrCore

/// Settings, a panel over the main window (`SettingsOverlay`): sections in a sidebar, each a page of grouped rows; arrow rows open sub-pages.
@MainActor package final class SettingsWindow: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    package typealias Page = SettingsCategory
    /// The rows that open a page of their own.
    package static let pages: Set<SettingItem.ID> = [.linkedAgent, .limits, .readers, .phone, .lightTheme, .darkTheme, .hotkeys, .libraryFolder]
    private enum Filter: String, CaseIterable { case all = "All", assigned = "With keys", customized = "Changed", unassigned = "No keys" }
    private let store: HotkeyStore
    private unowned let host: NSWindow
    package let overlay = SettingsOverlay()
    package var isShown: Bool { overlay.superview != nil }
    /// The panel came up or went away.
    var onVisibility: ((Bool) -> Void)?
    private var focusWatch: NSKeyValueObservation?
    private weak var returnFocus: NSResponder?
    package private(set) var category: Page = .providers
    /// The page behind a row that is open; nil for the section's own rows. Shortcuts is always its page.
    package private(set) var opened: SettingItem.ID?
    private let heading = NSTextField(labelWithString: "Settings")
    private let pageTitle = NSTextField(labelWithString: "")
    private let backButton = SheetButton("Back", small: true), closeButton = ChromeIconButton(PenArtData.close, label: "Close Settings", points: 16)
    private var nav: [SettingsNavButton] = []
    private let globalSearch = NSSearchField()
    /// The rows shown are a search's.
    private var searching = false
    private let search = NSSearchField()
    private let table = NSTableView()
    private let count = NSTextField(labelWithString: "")
    private let hotkeysPage = ThemedView()
    private let generalPage = ThemedView()
    private var filter: Filter = .all
    private var filters: SettingsSegments!
    private var rows: [AppCommand] = []
    private var recorder: HotkeyRecorder?
    private let contentStack = NSStackView()
    private let contentScroll = NSScrollView()
    /// The phone's name and whether it is still to be paired, as the rows were last made.
    private var shownPhone = ""
    private let preferences: AppPreferences
    private let themes: ThemeStore
    /// The theme of a person's own that is open in the editor.
    private var editingTheme: String?
    private var pasteFailure: String?
    /// Where Copy theme writes and Paste a theme reads; checks use one of their own.
    package var pasteboard = NSPasteboard.general
    private let hotkeysScroll = NSScrollView()
    /// Where the section was scrolled when a row was opened.
    private var listAt = NSPoint.zero
    /// What was showing at the last close and where it was scrolled; kept while the app runs.
    private var leftAt: (category: Page, page: SettingItem.ID?, at: NSPoint)?
    var onCommand: ((AppCommand) -> Void)?
    var onImport: (() -> Void)?
    package var libraryFolder: (() -> URL)?
    package var companionContent: (() -> CompanionSettingsView?)?
    private var companionPage: CompanionSettingsView?
    /// Whether `companionPage?.opened()` has already run during this Settings session.
    private var companionOpened = false
    /// The phone link, for the Phone rows.
    var link: (() -> LinkController?)?
    private lazy var connection = ConnectionRows { [weak self] in self?.link?() }

    package init(store: HotkeyStore, preferences: AppPreferences = .shared, host: NSWindow) {
        self.store = store; self.preferences = preferences; self.host = host
        themes = preferences === AppPreferences.shared ? .shared : ThemeStore(preferences: preferences)
        super.init()
        let root = overlay.card
        heading.font = .systemFont(ofSize: 22, weight: .semibold); heading.textColor = Theme.ink
        globalSearch.placeholderString = "Find a setting"
        globalSearch.sendsSearchStringImmediately = true
        globalSearch.target = self; globalSearch.action = #selector(globalSearchChanged)
        globalSearch.setAccessibilityLabel("Search all settings")
        nav = Page.allCases.map { category in
            let button = SettingsNavButton(category)
            button.run = { [weak self] in self?.go(to: category, nil) }
            return button
        }
        backButton.run = { [weak self] in self?.back() }
        closeButton.onClick = { [weak self] in self?.close() }
        closeButton.toolTip = "Close Settings (Esc)"
        overlay.onDismiss = { [weak self] in self?.close() }
        let line = ThemedView(); line.topLine = true
        let sidebar = ThemedView(); sidebar.rightLine = true
        let navStack = SettingsUI.column([SettingsFieldBox(globalSearch, height: 30)] + nav, spacing: 4)
        navStack.setCustomSpacing(12, after: navStack.arrangedSubviews[0])
        navStack.translatesAutoresizingMaskIntoConstraints = false; sidebar.addSubview(navStack)
        for view in [heading, closeButton, line, sidebar, pageTitle, backButton, hotkeysPage, generalPage] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(view)
        }
        NSLayoutConstraint.activate([
            heading.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 24), heading.topAnchor.constraint(equalTo: root.topAnchor, constant: 18),
            closeButton.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16), closeButton.centerYAnchor.constraint(equalTo: heading.centerYAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: 32), closeButton.heightAnchor.constraint(equalToConstant: 28),
            line.topAnchor.constraint(equalTo: heading.bottomAnchor, constant: 16), line.heightAnchor.constraint(equalToConstant: 1),
            line.leadingAnchor.constraint(equalTo: root.leadingAnchor), line.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            sidebar.leadingAnchor.constraint(equalTo: root.leadingAnchor), sidebar.widthAnchor.constraint(equalToConstant: 204),
            sidebar.topAnchor.constraint(equalTo: line.bottomAnchor), sidebar.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            navStack.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 12), navStack.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -12),
            navStack.topAnchor.constraint(equalTo: sidebar.topAnchor, constant: 14),
            pageTitle.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: Self.side), pageTitle.topAnchor.constraint(equalTo: line.bottomAnchor, constant: 22),
            backButton.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -Self.side), backButton.centerYAnchor.constraint(equalTo: pageTitle.centerYAnchor)
        ])
        for page in [hotkeysPage, generalPage] {
            page.fill = Theme.panel; page.wantsLayer = true
            NSLayoutConstraint.activate([
                page.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor), page.trailingAnchor.constraint(equalTo: root.trailingAnchor),
                page.topAnchor.constraint(equalTo: pageTitle.bottomAnchor, constant: 10), page.bottomAnchor.constraint(equalTo: root.bottomAnchor)
            ])
        }
        buildHotkeys(); buildContentScroll()
        render()
    }
    private static let side: CGFloat = 28
    private func label(_ text: String, size: CGFloat, colour: NSColor = Theme.ink) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = .systemFont(ofSize: size); field.textColor = colour
        return field
    }
    private func buildContentScroll() {
        contentScroll.drawsBackground = false; contentScroll.hasVerticalScroller = true; contentScroll.autohidesScrollers = true
        contentScroll.translatesAutoresizingMaskIntoConstraints = false; generalPage.addSubview(contentScroll)
        let document = ThemedView(); document.translatesAutoresizingMaskIntoConstraints = false
        contentStack.orientation = .vertical; contentStack.alignment = .leading
        contentStack.translatesAutoresizingMaskIntoConstraints = false; document.addSubview(contentStack)
        contentScroll.documentView = document
        NSLayoutConstraint.activate([
            contentScroll.leadingAnchor.constraint(equalTo: generalPage.leadingAnchor), contentScroll.trailingAnchor.constraint(equalTo: generalPage.trailingAnchor),
            contentScroll.topAnchor.constraint(equalTo: generalPage.topAnchor), contentScroll.bottomAnchor.constraint(equalTo: generalPage.bottomAnchor),
            document.widthAnchor.constraint(equalTo: contentScroll.contentView.widthAnchor),
            contentStack.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: Self.side),
            contentStack.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -Self.side),
            contentStack.topAnchor.constraint(equalTo: document.topAnchor), contentStack.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -28)
        ])
    }
    private func addContent(_ view: NSView) {
        contentStack.addArrangedSubview(view)
        view.widthAnchor.constraint(equalTo: contentStack.widthAnchor).isActive = true
    }
    private var query: String { globalSearch.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) }

    // MARK: The page

    private func render() {
        closeList()
        for view in contentStack.arrangedSubviews { contentStack.removeArrangedSubview(view); view.removeFromSuperview() }
        makeCompanion()
        hotkeysPage.isHidden = opened != .hotkeys
        generalPage.isHidden = opened == .hotkeys
        backButton.isHidden = opened == nil || opened == .hotkeys
        for button in nav { button.selected = button.category == category && !searching }
        _ = SettingsUI.heading(title, in: pageTitle, size: 13, colour: Theme.ink)
        contentStack.spacing = opened == nil ? 0 : 14
        contentStack.edgeInsets = NSEdgeInsets(top: opened == nil ? 0 : 16, left: 0, bottom: 0, right: 0)
        if let opened { renderPage(opened) } else { renderList() }
        contentStack.needsLayout = true
    }
    private var title: String {
        if searching { return "Search results" }
        guard let opened else { return category.title }
        if editingTheme != nil { return "Edit theme" }
        if opened == .hotkeys { return Page.hotkeys.title }
        if opened == .phone, let phone = connection.state.phone { return phone }
        return SettingsCatalog.items.first { $0.id == opened }?.title ?? category.title
    }
    private func makeCompanion() {
        guard companionPage == nil, let view = companionContent?() else { return }
        companionPage = view
        view.onChange = { [weak self] in
            guard let self, isShown, opened == nil, category == .agent || searching else { return }
            renderKeeping()
        }
    }
    private func ensureCompanionOpened() {
        guard isShown, !companionOpened, category == .providers || category == .agent || searching else { return }
        companionOpened = true
        companionPage?.opened()
    }
    private func renderList() {
        let phone = connection.state
        shownPhone = "\(phone.phone ?? "")|\(phone.needsPairing)"
        if let warning = preferences.loadWarning { addContent(SettingsUI.label(warning, size: 12, colour: Theme.needsYou)) }
        if searching {
            let found = SettingsCatalog.results(query), before = contentStack.arrangedSubviews.count
            for category in Page.allCases {
                addGroup(category.title, found.filter { $0.category == category }.compactMap(row) + (category == .hotkeys ? commandRows() : []))
            }
            if contentStack.arrangedSubviews.count == before {
                addContent(SettingsUI.row(title: "No settings found", detail: "Try “dark”, “font”, “keys” or “model”. To search your notes, close Settings.", control: NSView()))
            }
        } else if category == .agent, companionPage?.needsProvider == true {
            // Before there is anything to set up, a section is its first step. Search still reaches every row.
            let button = SheetButton("Open Providers", key: "\r") { [weak self] in self?.go(to: .providers, nil) }
            addGroup("Models", [SettingsUI.row(title: "Syncr needs a provider before it can answer", control: button)])
            addGroup("Or", SettingsCatalog.items.filter { $0.id == .linkedAgent }.compactMap(row))
        } else if category == .connection, phone.needsPairing {
            addGroup("Pairing", [SettingsUI.row(title: "No phone yet", control: connection.pairButton { [weak self] in self?.onCommand?(.pairPhone) })])
        } else {
            var groups: [(name: String, rows: [NSView])] = []
            for item in SettingsCatalog.items where item.category == category {
                guard let row = row(item) else { continue }
                if groups.last?.name == item.id.group { groups[groups.count - 1].rows.append(row) } else { groups.append((item.id.group, [row])) }
            }
            for group in groups { addGroup(group.name, group.rows) }
        }
    }
    /// Rows under a small heading, with a line above every group but the first.
    private func addGroup(_ name: String, _ rows: [NSView]) {
        guard !rows.isEmpty else { return }
        let view = ThemedView(); view.topLine = !contentStack.arrangedSubviews.isEmpty
        let column = SettingsUI.column([SettingsUI.heading(name)] + rows)
        column.setCustomSpacing(6, after: column.arrangedSubviews[0])
        column.translatesAutoresizingMaskIntoConstraints = false; view.addSubview(column)
        NSLayoutConstraint.activate([
            column.leadingAnchor.constraint(equalTo: view.leadingAnchor), column.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            column.topAnchor.constraint(equalTo: view.topAnchor, constant: view.topLine ? 20 : 8), column.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -18)
        ])
        addContent(view)
    }
    /// The words and arrow at the end of a row that opens a page.
    private func opens(_ item: SettingItem, _ value: String) -> SheetButton {
        let button = SheetButton(value, opens: true) { [weak self] in self?.open(item.id) }
        button.setAccessibilityLabel("\(item.title): \(value)")
        button.identifier = NSUserInterfaceItemIdentifier(item.id.rawValue)
        return button
    }
    private func row(_ item: SettingItem) -> NSView? {
        let values = preferences.values, companion = companionPage
        let control: NSView
        switch item.id {
        case .apiKeys: return companion?.providers.apiKeys
        case .subscriptions: return companion?.providers.subscriptions
        case .claudeCode: return companion?.providers.claudeCode
        case .modelCatalog:
            guard let companion, !companion.linkedAgent else { return nil }
            control = SheetButton("Refresh") { [weak companion] in companion?.refresh() }
        case .linkedAgent:
            guard let companion else { return nil }
            let own = SettingsSwitch(value: companion.linkedAgent, label: item.title) { [weak companion] in companion?.setLinkedAgent($0) }
            let both = NSStackView(views: [opens(item, "Set up"), own]); both.spacing = 12
            control = both
        case .model:
            guard let companion, !companion.linkedAgent else { return nil }
            control = companion.modelRow
        case .drawingModel:
            guard let companion, !companion.linkedAgent else { return nil }
            control = companion.drawingRow
        case .readingModel:
            guard let companion, !companion.linkedAgent else { return nil }
            control = companion.readingRow
        case .newNotes:
            control = segments(item, AppPreferenceValues.NewNoteAnswers.allCases, values.newNoteAnswers, \.title) { $0.newNoteAnswers = $1 }
        case .limits:
            guard let companion, let answers = companion.answers else { return nil }
            let unlimited = companion.unlimited
            let button = opens(item, unlimited ? "No limit" : "About \(answers.limit) \(answers.limit == 1 ? "answer" : "answers")")
            button.isEnabled = !unlimited
            return SettingsUI.row(title: item.title, detail: "\(answers.used) used today" + (unlimited ? "" : ". After \(answers.limit) it asks first."), control: button)
        case .unlimited:
            guard let companion else { return nil }
            control = SettingsSwitch(value: companion.unlimited, label: item.title) { [weak companion] in companion?.setUnlimited($0) }
        case .readers:
            guard let companion else { return nil }
            control = opens(item, "\(companion.readerCount) \(companion.readerCount == 1 ? "reader" : "readers")")
        case .phone, .phoneLink, .bluetoothInk, .trackpadAccess, .pairPhone:
            return connection.row(item, open: { [weak self] in self?.open(.phone) }, pair: { [weak self] in self?.onCommand?(.pairPhone) })
        case .appearance:
            control = segments(item, AppPreferenceValues.Appearance.allCases, values.appearance, \.title) { $0.appearance = $1 }
        case .lightTheme: control = opens(item, themes.chosen(dark: false).name)
        case .darkTheme: control = opens(item, themes.chosen(dark: true).name)
        case .reduceMotion: control = toggle(item, value: values.reduceMotion) { $0.reduceMotion = $1 }
        case .textSize: control = segments(item, AppPreferenceValues.TextSize.allCases, values.textSize, \.title) { $0.textSize = $1 }
        case .lineSpacing: control = segments(item, AppPreferenceValues.LineSpacing.allCases, values.lineSpacing, \.title) { $0.lineSpacing = $1 }
        case .readableLineLength: control = toggle(item, value: values.readableLineLength) { $0.readableLineLength = $1 }
        case .inkInMargins: control = toggle(item, value: values.inkInMargins) { $0.inkInMargins = $1 }
        case .spellCheck: control = toggle(item, value: values.spellCheck) { $0.spellCheck = $1 }
        case .naturalScroll: control = toggle(item, value: values.naturalScroll) { $0.naturalScroll = $1 }
        case .restoreSession: control = toggle(item, value: values.restoreSession) { $0.restoreSession = $1 }
        case .hotkeys:
            let change = SheetButton("Change keys") { [weak self] in self?.showKeys("") }
            change.identifier = NSUserInterfaceItemIdentifier(item.id.rawValue)
            return SettingsUI.row(title: "\(HotkeyStore.commands.count) \(item.title.lowercased())", control: change)
        case .libraryFolder: control = opens(item, libraryFolder?().lastPathComponent ?? "")
        case .importNote:
            let button = SheetButton("Import…") { [weak self] in self?.onImport?() }
            button.setAccessibilityLabel("Import notes")
            control = button
        }
        return SettingsUI.row(title: item.title, detail: item.detail, control: control)
    }
    /// Find also reaches each command by its name or keys.
    private func commandRows() -> [NSView] {
        HotkeyStore.commands.filter { SettingsCatalog.matches(query, in: "Shortcuts Hotkeys keyboard shortcuts \($0.title) \($0.category) \(store.binding(for: $0)?.display ?? "")") }
            .sorted { $0.title < $1.title }.map { command in
                let button = SheetButton(store.binding(for: command)?.display ?? "Set shortcut", small: true) { [weak self] in self?.showKeys(command.title) }
                button.setAccessibilityLabel("Edit shortcut for \(command.title)")
                return SettingsUI.row(title: command.title, detail: command.category, control: button)
            }
    }
    private func showKeys(_ named: String) {
        filter = .all; search.stringValue = named
        open(.hotkeys)
    }

    // MARK: The pages behind rows

    private func renderPage(_ page: SettingItem.ID) {
        switch page {
        case .lightTheme, .darkTheme:
            if let theme = themes.own.first(where: { $0.id == editingTheme }) { addContent(editor(theme)) }
            else { addThemeGrid(dark: page == .darkTheme) }
        case .linkedAgent, .limits, .readers:
            guard let companionPage else { return }
            companionPage.present(page)
            addContent(companionPage)
        case .phone: addContent(connection.page())
        case .libraryFolder: addLibraryFolder()
        default: break
        }
    }
    private func addLibraryFolder() {
        let folder = libraryFolder?()
        let path = SettingsUI.label((folder?.path as NSString?)?.abbreviatingWithTildeInPath ?? "", colour: Theme.soft)
        path.isSelectable = true; path.toolTip = folder?.path
        let show = SheetButton("Show in Finder") { if let folder { NSWorkspace.shared.open(folder) } }
        show.setAccessibilityLabel("Show the library folder in Finder")
        let change = SheetButton("Change…") { [weak self] in self?.onCommand?(.chooseFolder) }
        change.setAccessibilityLabel("Change the library folder")
        addContent(path); addContent(NSStackView(views: [show, change]))
    }

    // MARK: Themes

    private func addThemeGrid(dark: Bool) {
        let chosen = themes.chosen(dark: dark), kind = dark ? "Dark" : "Light"
        let edit = SheetButton("Edit \(chosen.name)…") { [weak self] in self?.edit(themes: dark) }
        edit.setAccessibilityLabel("Edit the \(kind.lowercased()) theme, \(chosen.name)")
        let new = SheetButton("Add custom \(kind.lowercased()) theme") { [weak self] in self?.addTheme(dark: dark) }
        let paste = SheetButton("Paste a theme") { [weak self] in self?.pasteTheme() }
        addContent(NSStackView(views: [edit, new, paste]))
        if let pasteFailure { addContent(SettingsUI.label(pasteFailure, size: 12, colour: Theme.needsYou)) }
        addContent(ThemeGrid(themes.themes(dark: dark), chosen: chosen.id, label: "\(kind) themes") { [weak self] in self?.choose($0) })
    }
    /// Draws the page again where it was, with the keys where they were.
    private func renderKeeping() {
        let at = contentScroll.contentView.bounds.origin
        let held = (host.firstResponder as? NSView).flatMap { $0.isDescendant(of: contentStack) ? Self.key($0) : nil }
        render()
        scroll(to: at)
        if let held, let view = control(held) { host.makeFirstResponder(view) }
    }
    private static func key(_ view: NSView) -> String? { view.identifier?.rawValue ?? view.accessibilityLabel() }
    private func control(_ key: String) -> NSView? { stops(in: contentStack).first { Self.key($0) == key } }
    private func scroll(to at: NSPoint) {
        overlay.layoutSubtreeIfNeeded()
        contentScroll.contentView.scroll(to: at); contentScroll.reflectScrolledClipView(contentScroll.contentView)
    }
    private func choose(_ theme: CoreTheme) {
        pasteFailure = nil
        do { try themes.choose(theme) } catch { SheetDialog.error(error, over: host) }
        renderKeeping()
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
        render()
        scroll(to: .zero)
    }
    /// A pasted theme may be of the other kind: its own grid is where it shows.
    private func pasteTheme() {
        pasteFailure = nil
        do { opened = try themes.paste(pasteboard.string(forType: .string) ?? "").dark ? .darkTheme : .lightTheme }
        catch { pasteFailure = ThemeStore.message(error) }
        renderKeeping()
    }
    private func editor(_ theme: CoreTheme) -> ThemeEditor {
        ThemeEditor(theme, store: themes, pasteboard: pasteboard,
                    rekind: { [weak self] in self?.renderKeeping() },
                    remove: { [weak self] in
                        guard let self, let name = themes.own.first(where: { $0.id == theme.id })?.name else { return }
                        SheetDialog.confirm(over: host, title: "Delete “\(name)” for good?", detail: "This theme is removed from this Mac. Nothing can bring it back.",
                                            ok: "Delete for good", destructive: true, keeps: true, cancel: "Keep it") { [weak self] ok in
                            guard ok, let self else { return }
                            do { try themes.delete(theme.id); editingTheme = nil; render() }
                            catch { SheetDialog.error(error, over: host) }
                        }
                    })
    }

    // MARK: Phone and preferences

    /// Checks only: the Phone rows as they are with `state`.
    package func showConnection(_ state: ConnectionState?) { connection.shown = state; linkChanged() }
    /// The phone link's state changed.
    func linkChanged() {
        guard isShown else { return }
        let phone = connection.state
        if opened == nil, !searching, shownPhone != "\(phone.phone ?? "")|\(phone.needsPairing)" { renderKeeping() }
        else { connection.refresh() }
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
        catch { render(); SheetDialog.error(error, over: host) }
    }

    // MARK: Opening and closing

    /// Typing in the sidebar's field shows what matches in every section; emptied, the section is back.
    @objc private func globalSearchChanged() {
        // The field also calls when it is left, with nothing typed.
        guard searching || !query.isEmpty else { return }
        if !searching { editingTheme = nil; pasteFailure = nil }
        searching = !query.isEmpty
        opened = !searching && category == .hotkeys ? .hotkeys : nil
        render(); scroll(to: .zero)
        ensureCompanionOpened()
    }
    private func back() {
        guard editingTheme != nil else { open(nil); return }
        host.makeFirstResponder(overlay)
        editingTheme = nil; render(); scroll(to: .zero)
    }
    /// Opens the page behind a row, or with nil goes back to its section.
    package func open(_ page: SettingItem.ID?, animated: Bool = true) {
        go(to: SettingsCatalog.items.first { $0.id == page }?.category ?? category, page, animated: animated)
    }
    /// A section, or with `page` the page behind one of its rows.
    private func go(to section: Page, _ page: SettingItem.ID?, animated: Bool = true) {
        let page = section == .hotkeys ? .hotkeys : page
        let from = opened, same = section == category && !searching
        closeList()
        // A field that has the keys is left, which keeps what is in it; then nothing typed goes along.
        if isShown { host.makeFirstResponder(overlay) }
        if from == nil, page != nil { listAt = same ? contentScroll.contentView.bounds.origin : .zero }
        if page != from { editingTheme = nil; pasteFailure = nil }
        dropGhosts()
        let moving = animated && isShown && !AppPreferences.shared.reducedMotion && (page != from || !same)
        let leaving = moving ? picture(of: generalPage.isHidden ? hotkeysPage : generalPage) : nil
        category = section; opened = page; searching = false; globalSearch.stringValue = ""
        // Going to a page must not write over a preferences file that could not be read.
        if preferences.loadWarning == nil { try? preferences.update(quietly: true) { $0.settingsPage = page?.rawValue ?? section.rawValue } }
        render()
        ensureCompanionOpened()
        scroll(to: page == nil && from != nil && same ? listAt : .zero)
        if page == .hotkeys { reload(); if isShown { host.makeFirstResponder(search) } }
        else if page == nil, same, let from, isShown, let row = control(from.rawValue) { host.makeFirstResponder(row) }
        if let leaving {
            let arriving = page == .hotkeys ? hotkeysPage : generalPage
            overlay.card.addSubview(leaving, positioned: .above, relativeTo: arriving)
            fadeAway(leaving)
            Dither.fade(arriving)
            rise(arriving, by: 8)
        }
    }
    /// With no page named: what was showing last, scrolled as it was left. A named section opens at its top.
    package func show(page named: Page? = nil) {
        guard let content = host.contentView else { return }
        let opening = !isShown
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
            content.layoutSubtreeIfNeeded()
        }
        if named == .hotkeys {
            showKeys("")
        } else if let named {
            go(to: named, nil, animated: !opening)
        } else if opening {
            let left = leftAt, saved = preferences.values.settingsPage ?? ""
            let behind = SettingItem.ID(rawValue: saved).flatMap { id in SettingsCatalog.items.first { $0.id == id && Self.pages.contains(id) } }
            go(to: left?.category ?? Page(rawValue: saved) ?? behind?.category ?? .providers, left.map(\.page) ?? behind?.id, animated: false)
            if let left {
                let scroll = scroll(of: left.page)
                scroll.contentView.scroll(to: left.at); scroll.reflectScrolledClipView(scroll.contentView)
            }
        }
        if opening {
            if opened != .hotkeys { host.makeFirstResponder(overlay) }
            // Nothing behind the panel takes the keys while it is up: not by Tab, and not by a note that opens under it.
            focusWatch = host.observe(\.firstResponder, options: [.old, .new]) { [weak self] _, change in
                let changed = [change.oldValue ?? nil, change.newValue ?? nil]
                MainActor.assumeIsolated { for case let view as NSView in changed { view.needsDisplay = true } }
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.holdFocus() } }
            }
            onVisibility?(true)
            ensureCompanionOpened()
            host.resetCursorRects() // what the panel covers gives the hand up
            // The scrim fades in and the panel rises a little onto it.
            Dither.fade(overlay)
            rise(overlay.card, by: 12)
        }
        host.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }
    /// Close, Escape, Cmd-W and a click on the dimmed window.
    package func close() {
        guard isShown else { return }
        focusWatch = nil
        companionOpened = false
        closeList()
        recorder?.finish()
        // A field that has the keys is left, which keeps what is in it.
        host.makeFirstResponder(nil)
        // Search results are not a place to come back to.
        leftAt = !searching ? (category, opened, scroll(of: opened).contentView.bounds.origin) : nil
        searching = false; globalSearch.stringValue = ""
        editingTheme = nil; pasteFailure = nil
        // Before the picture that fades out is taken.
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
    private func scroll(of page: SettingItem.ID?) -> NSScrollView { page == .hotkeys ? hotkeysScroll : contentScroll }
    private func holdFocus() {
        guard isShown, let first = host.firstResponder as? NSView else { return }
        let view = (first as? NSTextView).flatMap { $0.isFieldEditor ? $0.delegate as? NSView : nil } ?? first
        if !view.isDescendant(of: overlay) { host.makeFirstResponder(overlay) }
    }

    // MARK: Keys

    /// Keys taken before the window: Tab walks the panel, Space presses the focused button (AppKit needs keyboard navigation
    /// on), Escape only closes an open list.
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
    /// Keyboard stops under `view`, in reading order. The hotkey table is one entry; its rows are made as reached
    /// (`moveFocus`).
    private func stops(in view: NSView) -> [NSView] {
        if view.isHidden { return [] }
        if view === table { return rows.isEmpty ? [] : [table] }
        if let grid = view as? ThemeGrid { return grid.tabStop.map { [$0] } ?? [] }
        let stop: Bool = switch view {
        case let field as NSTextField: field.isEditable && field.isEnabled
        case let text as NSTextView: text.isEditable
        case let button as NSButton: button.isEnabled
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
    private func buildHotkeys() {
        let resetAll = SheetButton("Restore all") { [weak self] in self?.resetAll() }
        search.placeholderString = "Search commands…"
        search.controlSize = .large
        search.sendsSearchStringImmediately = true
        search.target = self; search.action = #selector(searchChanged)
        search.setAccessibilityLabel("Search shortcuts")
        filters = SettingsSegments(titles: Filter.allCases.map(\.rawValue), selected: 0, label: "Which commands") { [weak self] index in
            self?.filter = Filter.allCases[index]; self?.reload()
        }
        count.font = Theme.smallFont; count.textColor = Theme.muted
        let searchBox = SettingsFieldBox(search, height: 30)
        let top = NSStackView(views: [searchBox, resetAll]); top.spacing = 12
        let toolbar = NSStackView(views: [top, filters, count])
        toolbar.orientation = .vertical; toolbar.alignment = .leading; toolbar.spacing = 12
        toolbar.translatesAutoresizingMaskIntoConstraints = false
        hotkeysPage.addSubview(toolbar)
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("command"))
        table.addTableColumn(column); table.headerView = nil
        table.style = .plain; table.backgroundColor = .clear
        table.rowHeight = 48; table.intercellSpacing = .zero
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
            toolbar.topAnchor.constraint(equalTo: hotkeysPage.topAnchor, constant: 14),
            toolbar.leadingAnchor.constraint(equalTo: hotkeysPage.leadingAnchor, constant: Self.side),
            toolbar.trailingAnchor.constraint(equalTo: hotkeysPage.trailingAnchor, constant: -Self.side),
            top.widthAnchor.constraint(equalTo: toolbar.widthAnchor),
            scroll.leadingAnchor.constraint(equalTo: toolbar.leadingAnchor), scroll.trailingAnchor.constraint(equalTo: toolbar.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: toolbar.bottomAnchor, constant: 8), scroll.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -12),
            footer.leadingAnchor.constraint(equalTo: toolbar.leadingAnchor), footer.trailingAnchor.constraint(equalTo: toolbar.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: hotkeysPage.bottomAnchor, constant: -18)
        ])
        reload()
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
        filters.select(Filter.allCases.firstIndex(of: filter)!)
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
        let bound = store.binding(for: command)
        let binding = SheetButton(bound?.display ?? "Click to set", small: true) { [weak self] in self?.record(command) }
        binding.setAccessibilityLabel(bound?.display ?? "No shortcut. Click to set one.")
        binding.toolTip = "Click to change the shortcut"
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
            binding.centerYAnchor.constraint(equalTo: view.centerYAnchor),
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
}

/// Dimmed cover plus panel. Takes every click and scroll missing the panel; a click there closes it.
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
        let wide = card.widthAnchor.constraint(equalToConstant: 980), tall = card.heightAnchor.constraint(equalToConstant: 680)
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
