import AppKit
import SyncrCompanion

/// The Agent and Providers parts of Settings: their rows, and the *Daily limit*, *Readers* and *Your own agent* pages (one shown).
/// Owns no window; never reads credentials into controls or search metadata.
@MainActor package final class CompanionSettingsView: NSView, NSTextFieldDelegate {
    private weak var source: (any CompanionSettingsSource)?
    private let stack = NSStackView()
    private var sections: [SettingItem.ID: NSView] = [:]
    /// What the rows say may have changed.
    package var onChange: (() -> Void)?
    /// The Models rows: a model for each job, and how hard it thinks.
    package let model = SettingsPicker(label: "Answering", plain: true, search: "Search models…")
    package let drawingModel = SettingsPicker(label: "Drawing", plain: true, search: "Search models…")
    package let readingModel = SettingsPicker(label: "Reading along", plain: true, search: "Search models…")
    package let effort = SettingsPicker(label: "Answering thinking", plain: true)
    package let drawingEffort = SettingsPicker(label: "Drawing thinking", plain: true)
    package let readingEffort = SettingsPicker(label: "Reading along thinking", plain: true)
    private(set) lazy var modelRow = pair(model, effort)
    private(set) lazy var drawingRow = pair(drawingModel, drawingEffort)
    private(set) lazy var readingRow = pair(readingModel, readingEffort)
    /// The Providers section.
    package let providers: ProviderRows
    private var state = "", signedIn = false
    private let tokens = NSTextField(), requests = NSTextField()
    private let usage = SettingsUI.label("", size: 12, colour: Theme.muted)
    private var usedToday = 0.0
    private lazy var limitRing = SettingsDrawing(size: 108, label: "Share of today's limit used") { [weak self] rect, _, _ in
        SettingsDrawing.meter(self?.usedToday ?? 0, in: rect)
    }
    private let limitsState = SettingsUI.label("", size: 12, colour: Theme.needsYou)
    private let readerStack = NSStackView()
    private let readerState = SettingsUI.label("", size: 12, colour: Theme.muted)
    private var readerEditors: [CompanionReaderEditor] = []
    private var addReader: SheetButton!
    private var models: [ProviderModel] = []
    private let agentCommands = NSStackView(), agentState = SettingsUI.label("", size: 12, colour: Theme.muted)
    private var active: NSObjectProtocol?

    package init(source: any CompanionSettingsSource, pi: PiAISignInModel? = nil, claudeCode: (@Sendable () async -> ClaudeCodeStatus)? = nil) {
        self.source = source
        let probe: @Sendable (Bool) async -> ClaudeCodeStatus = if let claudeCode {
            { @Sendable _ in await claudeCode() }
        } else {
            { @Sendable fresh in await ClaudeCodeProvider().status(fresh: fresh) }
        }
        providers = ProviderRows(pi: pi ?? PiAISignInModel(), claudeCode: probe)
        super.init(frame: .zero)
        providers.accountsChanged = { [weak self] in self?.source?.refreshModels() }
        providers.onClaudeCode = { [weak self] on in self?.save { $0.setClaudeCode(on, connected: self?.providers.connected ?? []) } }
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 24
        stack.translatesAutoresizingMaskIntoConstraints = false; addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor), stack.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
        model.onChange = { [weak self] id in self?.save { $0.askingModel = id }; self?.populateModels() }
        drawingModel.onChange = { [weak self] id in self?.save { $0.drawingModel = id }; self?.populateModels() }
        readingModel.onChange = { [weak self] id in self?.save { $0.readingModel = id }; self?.populateModels() }
        effort.onChange = { [weak self] level in self?.save { $0.askingEffort = level } }
        drawingEffort.onChange = { [weak self] level in self?.save { $0.drawingEffort = level } }
        readingEffort.onChange = { [weak self] level in self?.save { $0.readingEffort = level } }
        buildAgent(); buildUsage(); buildReaders()
        reloadFromSource()
        // Claude Code is installed in Terminal, which tells nobody; coming back to Syncr is when it is looked at again.
        active = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { if let self, self.window != nil || self.model.window != nil || self.providers.claudeCode.window != nil, !self.signedIn { self.refresh() } }
        }
    }
    isolated deinit { if let active { NotificationCenter.default.removeObserver(active) } }
    package required init?(coder: NSCoder) { fatalError("not used") }

    /// Settings came up: the providers are asked again what they offer.
    func opened() { refresh() }
    func refresh() { source?.refreshModels(); providers.refresh() }
    /// The page behind the row `page`.
    package func present(_ page: SettingItem.ID) {
        if page == .linkedAgent { renderAgentCommands() }
        for (id, section) in sections { section.isHidden = id != page }
    }

    // MARK: What the rows say

    /// Nothing is connected yet that could answer.
    var needsProvider: Bool { !linkedAgent && !signedIn && !state.isEmpty && state != CompanionModelCatalog.checking }
    var linkedAgent: Bool { source?.preferences.linkedAgent ?? false }
    func setLinkedAgent(_ on: Bool) { save { $0.setLinkedAgent(on) }; onChange?() }
    var readerCount: Int { source?.readers.count ?? 0 }
    var unlimited: Bool { source?.preferences.unlimited ?? false }
    var answers: DailyAnswers? {
        guard let source else { return nil }
        let preferences = source.preferences
        return DailyAnswers(tokenLimit: preferences.tokenLimit, requestLimit: preferences.requestLimit, meter: source.settingsMeter)
    }
    func setUnlimited(_ on: Bool) { save { $0.unlimited = on }; onChange?() }

    /// Library changes reset this form; ordinary async catalog updates do not discard drafts.
    package func reloadFromSource() {
        guard let source else { return }
        providers.cancel()
        reloadPreferences()
        rebuildReaders(source.readers)
        readerState.stringValue = ""; showLimits("")
        update(models: source.settingsModels, state: source.settingsProviderState)
    }
    package func reloadPreferences() {
        guard let source else { return }
        let p = source.preferences
        tokens.stringValue = String(p.tokenLimit); requests.stringValue = String(p.requestLimit)
        providers.show(claudeCode: p.claudeCode)
        populateModels()
        updateUsage()
    }
    package func update(models: [ProviderModel], state: String) {
        let wasNeeds = needsProvider
        self.models = models
        self.state = state
        if state != CompanionModelCatalog.checking { signedIn = state.hasPrefix("Signed in") }
        providers.show(state: linkedAgent ? "" : state)
        agentState.stringValue = linkedAgent ? state : "Off. Claude Code under Providers needs none of this."
        populateModels()
        if needsProvider != wasNeeds { onChange?() }
    }
    private var lastAnswers: (DailyAnswers?, Bool)?
    func updateUsage() {
        guard let meter = source?.settingsMeter else { return }
        let line = "Today: \(meter.tokens.formatted()) tokens, \(meter.requests.formatted()) requests"
            + (meter.unmeteredRequests > 0 ? ", \(meter.unmeteredRequests.formatted()) without a token count" : "")
        if usage.stringValue != line { usage.stringValue = line }
        // The same two counts that stop the companion (`BudgetMeter.reached`).
        let limits = source?.preferences
        let nextUsed = max(Double(meter.tokens) / Double(max(1, limits?.tokenLimit ?? meter.tokenLimit)),
                           Double(meter.unmeteredRequests) / Double(max(1, limits?.requestLimit ?? meter.requestLimit)))
        if nextUsed != usedToday {
            usedToday = nextUsed
            limitRing.setAccessibilityValue("\(Int((min(1, usedToday) * 100).rounded())) percent")
            limitRing.needsDisplay = true
        }
        if limitRing.isHidden != unlimited { limitRing.isHidden = unlimited }
        let summary = (answers, unlimited)
        if lastAnswers?.0 != summary.0 || lastAnswers?.1 != summary.1 {
            lastAnswers = summary
            onChange?()
        }
    }
    private func buildAgent() {
        agentCommands.orientation = .vertical; agentCommands.alignment = .leading; agentCommands.spacing = 6
        let words = SettingsUI.label("The Claude Code on this Mac, or another agent, answers in your notes in place of the models. Nothing to sign in to here.", size: 12, colour: Theme.muted)
        agentState.setAccessibilityLabel("Agent status")
        addSection(.linkedAgent, rows: [padded([words, agentState, agentCommands])])
    }
    /// The setup as lines to copy: Claude Code's plugin, then the one command any other program needs.
    private func renderAgentCommands() {
        for view in agentCommands.arrangedSubviews { agentCommands.removeArrangedSubview(view); view.removeFromSuperview() }
        let socket = source?.settingsAgentSocket ?? ""
        func row(_ command: String) -> NSView {
            let words = SettingsUI.label(command, size: 11.5)
            words.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular); words.isSelectable = true
            words.lineBreakMode = .byTruncatingMiddle
            words.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let copy = SheetButton("Copy", small: true) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(command, forType: .string) }
            copy.setAccessibilityLabel("Copy \(command)")
            let line = horizontal([words, NSView(), copy])
            return line
        }
        let steps: [(String, [String])] = [
            ("1. In Claude Code, add Syncr. Once is enough.", ["/plugin marketplace add SidhanthM/syncr-plugin", "/plugin install syncr@syncr"]),
            ("2. Start it answering, and leave that window open.", ["/syncr:link"]),
            ("Codex or another agent instead? Add this as an MCP server, then tell it to call wait_for_request. It answers with every tool it has, so give it few.", ["/usr/bin/nc -U \"\(socket)\""])
        ]
        for (title, commands) in steps {
            let words = SettingsUI.label(title, size: 11.5, weight: .medium)
            if let above = agentCommands.arrangedSubviews.last { agentCommands.setCustomSpacing(18, after: above) }
            agentCommands.addArrangedSubview(words)
            words.widthAnchor.constraint(equalTo: agentCommands.widthAnchor).isActive = true
            for command in commands {
                let line = row(command)
                agentCommands.addArrangedSubview(line)
                line.widthAnchor.constraint(equalTo: agentCommands.widthAnchor).isActive = true
            }
        }
    }
    private func buildUsage() {
        for (field, name) in [(tokens, "Daily token limit"), (requests, "Daily request limit")] {
            field.alignment = .right
            field.delegate = self; field.target = self; field.action = #selector(limitsChanged)
            field.setAccessibilityLabel(name)
        }
        let boxes = [tokens, requests].map { field in
            let box = SettingsFieldBox(field)
            box.widthAnchor.constraint(equalToConstant: 120).isActive = true
            return box
        }
        addSection(.limits, rows: [
            SettingsUI.row(title: "Tokens", detail: "Syncr stops and asks first once it has used this many in a day.", control: boxes[0], separator: true),
            SettingsUI.row(title: "Requests", detail: "Counted instead when tokens aren’t reported.", control: boxes[1], separator: true),
            padded([horizontal([limitRing, usage, NSView()]), limitsState])
        ])
    }
    private func buildReaders() {
        readerStack.orientation = .vertical; readerStack.alignment = .leading; readerStack.spacing = 12
        addReader = SheetButton("Add reader") { [weak self] in self?.appendReader() }
        let actions = horizontal([addReader, NSView()])
        let content = padded([
            SettingsUI.label("The points of view that Ask All Readers uses.", size: 12, colour: Theme.muted),
            readerStack, actions, readerState
        ])
        readerStack.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
        actions.widthAnchor.constraint(equalTo: readerStack.widthAnchor).isActive = true
        addSection(.readers, rows: [content])
    }
    private func addSection(_ id: SettingItem.ID, rows: [NSView]) {
        let section = SettingsUI.column(rows)
        stack.addArrangedSubview(section); sections[id] = section
        section.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }
    private func horizontal(_ views: [NSView]) -> NSStackView {
        let result = NSStackView(views: views); result.spacing = 10; result.alignment = .centerY
        return result
    }
    private func padded(_ views: [NSView], separator: Bool = false) -> NSView {
        let row = ThemedView(); row.bottomLine = separator
        let content = NSStackView(views: views); content.orientation = .vertical; content.alignment = .leading; content.spacing = 10
        content.translatesAutoresizingMaskIntoConstraints = false; row.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: row.leadingAnchor), content.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            content.topAnchor.constraint(equalTo: row.topAnchor, constant: 14), content.bottomAnchor.constraint(equalTo: row.bottomAnchor, constant: -14)
        ])
        for view in views where view is NSStackView { view.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true }
        return row
    }
    private func pair(_ model: SettingsPicker, _ effort: SettingsPicker) -> NSView {
        model.widthAnchor.constraint(equalToConstant: 236).isActive = true
        effort.widthAnchor.constraint(equalToConstant: 112).isActive = true
        return horizontal([model, effort])
    }
    private static let levels = ["off": "Off", "minimal": "Minimal", "low": "Low", "medium": "Medium", "high": "High", "xhigh": "Extra high", "max": "Max"]
    private func populateModels() {
        guard let source else { return }
        let chosen = source.preferences
        let offered = models.map { SettingsPicker.Item(id: $0.id, title: $0.name.isEmpty ? $0.id : $0.name, detail: $0.name.isEmpty || $0.name == $0.id ? "" : $0.id) }
        for (picker, id) in [(model, chosen.askingModel), (drawingModel, chosen.drawingModel), (readingModel, chosen.readingModel)] {
            var items = offered
            if picker === drawingModel { items.insert(.init(id: "", title: "Same as Answering"), at: 0) }
            if !id.isEmpty, !models.contains(where: { $0.id == id }) { items.append(.init(id: id, title: models.isEmpty ? id : "\(id) · not offered now")) }
            picker.set(items, selected: id.isEmpty && picker !== drawingModel ? nil : id)
            picker.placeholder = signedIn ? "None yet" : "Connect a provider"
            picker.isEnabled = !models.isEmpty
            picker.toolTip = picker.selectedTitle
        }
        let drawing = chosen.drawingModel.isEmpty ? chosen.askingModel : chosen.drawingModel
        for (picker, id, level) in [(effort, chosen.askingModel, chosen.askingEffort), (drawingEffort, drawing, chosen.drawingEffort), (readingEffort, chosen.readingModel, chosen.readingEffort)] {
            let model = models.first { $0.id == id }
            picker.set((model?.levels ?? []).map { .init(id: $0, title: Self.levels[$0] ?? $0) }, selected: model?.level(for: level))
            picker.placeholder = "Thinking"
            picker.isEnabled = (model?.levels.count ?? 0) > 1
            picker.toolTip = "How hard it thinks before it answers"
        }
    }
    private func save(_ change: (inout CompanionPreferences) -> Void) {
        guard let source else { return }
        var p = source.preferences
        change(&p)
        source.savePreferences(p)
    }
    private func showLimits(_ text: String) { limitsState.stringValue = text; limitsState.isHidden = text.isEmpty }
    @objc private func limitsChanged() {
        guard let source else { return }
        guard let tokenLimit = Int(tokens.stringValue), (1...1_000_000_000).contains(tokenLimit),
              let requestLimit = Int(requests.stringValue), (1...1_000_000).contains(requestLimit) else {
            showLimits("Use whole numbers: tokens from 1 to 1,000,000,000, requests from 1 to 1,000,000.")
            return
        }
        showLimits("")
        var p = source.preferences; p.tokenLimit = tokenLimit; p.requestLimit = requestLimit
        source.savePreferences(p)
        updateUsage()
    }
    /// There is no Save: a field is kept when it is left.
    package func controlTextDidEndEditing(_ obj: Notification) {
        limitsChanged()
    }
    private func rebuildReaders(_ values: [Reader]) {
        for view in readerStack.arrangedSubviews { readerStack.removeArrangedSubview(view); view.removeFromSuperview() }
        readerEditors = []
        for value in values { insertEditor(value) }
        updateReaderActions()
    }
    private func insertEditor(_ value: Reader) {
        let editor = CompanionReaderEditor(value)
        editor.onRemove = { [weak self, weak editor] in
            guard let self, let editor, self.readerEditors.count > 1 else { return }
            let remove = { [weak self, weak editor] in
                guard let self, let editor, self.readerEditors.count > 1 else { return }
                self.readerEditors.removeAll { $0 === editor }
                self.readerStack.removeArrangedSubview(editor); editor.removeFromSuperview()
                self.updateReaderActions(); self.saveReaderChanges()
            }
            let reader = editor.value
            // One just added and not yet written loses nothing.
            if reader.name == "New reader", reader.description.isEmpty { remove(); return }
            guard let window = self.window else { return }
            SheetDialog.confirm(over: window, title: reader.name.isEmpty ? "Remove this reader?" : "Remove the reader “\(reader.name)”?", detail: "Its instructions go for good.",
                                ok: "Remove Reader", destructive: true, keeps: true) { if $0 { remove() } }
        }
        editor.onDone = { [weak self] in self?.saveReaderChanges() }
        readerEditors.append(editor); readerStack.addArrangedSubview(editor)
        editor.widthAnchor.constraint(equalTo: readerStack.widthAnchor).isActive = true
    }
    private func appendReader() {
        guard readerEditors.count < 100 else { return }
        insertEditor(Reader(id: UUID().uuidString.lowercased(), name: "New reader", description: ""))
        updateReaderActions(); saveReaderChanges()
    }
    private func updateReaderActions() {
        addReader.isEnabled = readerEditors.count < 100
        for editor in readerEditors { editor.remove.isEnabled = readerEditors.count > 1 }
    }
    private func saveReaderChanges() {
        let values = readerEditors.map(\.value)
        guard let source, values != source.readers else { return }
        do {
            try Reader.validate(values)
        } catch {
            readerState.textColor = Theme.needsYou
            readerState.stringValue = "Not saved. Give every reader a name, and make very long names or instructions shorter."
            return
        }
        do {
            try source.saveReaders(values)
            readerState.textColor = Theme.muted; readerState.stringValue = "Saved"
            onChange?()
        } catch {
            readerState.textColor = Theme.needsYou
            readerState.stringValue = "Not saved: \(error.localizedDescription) Try again."
        }
    }
}

@MainActor private final class CompanionReaderEditor: ThemedView, NSTextFieldDelegate, NSTextViewDelegate {
    private let id: String
    private let name = NSTextField()
    private let instructions = NSTextView()
    let remove = SheetButton("Remove", bad: true, small: true)
    var onRemove: (() -> Void)?
    /// A field was left.
    var onDone: (() -> Void)?
    var value: Reader { Reader(id: id, name: name.stringValue.trimmingCharacters(in: .whitespacesAndNewlines), description: instructions.string) }
    init(_ reader: Reader) {
        id = reader.id
        super.init(frame: .zero)
        name.stringValue = reader.name; name.placeholderString = "Reader name"
        name.delegate = self
        name.setAccessibilityLabel("Reader name \(reader.id)")
        remove.run = { [weak self] in self?.onRemove?() }
        remove.setAccessibilityLabel("Remove reader \(reader.id)")
        let top = NSStackView(views: [SettingsFieldBox(name), remove]); top.spacing = 12
        let scroll = NSScrollView(); scroll.documentView = instructions
        scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true; scroll.borderType = .noBorder
        scroll.drawsBackground = false
        instructions.isRichText = false; instructions.string = reader.description
        instructions.font = Theme.font; instructions.textColor = Theme.ink; instructions.drawsBackground = false
        instructions.selectedTextAttributes = [.backgroundColor: Theme.accent.withAlphaComponent(0.34), .foregroundColor: Theme.ink]
        instructions.insertionPointColor = Theme.ink; instructions.textContainerInset = NSSize(width: 9, height: 8)
        instructions.isAutomaticQuoteSubstitutionEnabled = false; instructions.isAutomaticDashSubstitutionEnabled = false
        instructions.isHorizontallyResizable = false; instructions.isVerticallyResizable = true
        instructions.autoresizingMask = [.width]; instructions.textContainer?.widthTracksTextView = true
        instructions.delegate = self; instructions.setAccessibilityLabel("Reader instructions \(reader.id)")
        let caption = SettingsUI.label("Instructions", size: 11, colour: Theme.muted)
        let box = SettingsFieldBox(scroll, focus: instructions, height: 76, side: 2)
        let stack = NSStackView(views: [top, caption, box]); stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 7
        stack.translatesAutoresizingMaskIntoConstraints = false; addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor), stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            top.widthAnchor.constraint(equalTo: stack.widthAnchor), box.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        instructions.textColor = Theme.ink; instructions.insertionPointColor = Theme.ink
    }
    func controlTextDidEndEditing(_ obj: Notification) { onDone?() }
    func textDidEndEditing(_ notification: Notification) { onDone?() }
}
