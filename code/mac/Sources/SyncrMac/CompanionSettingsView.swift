import AppKit
import SyncrCompanion

/// Companion part of Settings: rows, controls and the *Who answers*, *Daily limit* and *Readers* pages (one shown). Owns no
/// window; never reads credentials into controls or search metadata.
@MainActor package final class CompanionSettingsView: NSView, NSTextFieldDelegate {
    private weak var source: (any CompanionSettingsSource)?
    private let stack = NSStackView()
    private var sections: [SettingItem.ID: NSView] = [:]
    /// What the rows say may have changed.
    package var onChange: (() -> Void)?
    private let provider = SettingsPicker(label: "Who answers")
    /// The one Model row: the model that answers and draws.
    package let model = SettingsPicker(label: "Model", plain: true)
    package let voice = SettingsPicker(label: "Voice", plain: true)
    private let speed = NSSlider()
    private(set) lazy var speedRow: NSStackView = {
        let ends = ["Slower", "Faster"].map { SettingsUI.label($0, size: 12, colour: Theme.soft) }
        // A wrapping label stretches, and "Slower" would stand by the row's name.
        ends.forEach { $0.setContentHuggingPriority(.required, for: .horizontal) }
        return horizontal([ends[0], speed, ends[1]])
    }()
    private let accountState = SettingsUI.label("", size: 12, colour: Theme.muted)
    private let key = NSSecureTextField(string: "")
    private let keyControls = NSStackView(), accountActions = NSStackView()
    private let signInButton = SheetButton("Sign in with ChatGPT…")
    private var keyBox: NSView!
    private var removeKeyButton: SheetButton!
    private var signedIn = false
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
    private let pi: PiAISignInModel
    private let piControls = NSStackView(), piAccounts = NSStackView(), piChoice = SettingsPicker(label: "Sign-in to add")
    private let agentControls = NSStackView(), agentCommands = NSStackView()
    private let piNote = SettingsUI.label("", size: 12, colour: Theme.muted)
    private var piChoices: [PiAISignInModel.Choice] = []
    private var piAdd = NSStackView()
    /// The sheet of the sign-in under way.
    package private(set) var signInPanel: NSPanel?
    private var signInSheet: PiAISignInSheet?
    private var active: NSObjectProtocol?

    package init(source: any CompanionSettingsSource, pi: PiAISignInModel? = nil) {
        self.source = source
        self.pi = pi ?? PiAISignInModel()
        super.init(frame: .zero)
        self.pi.changed = { [weak self] in self?.renderPi() }
        self.pi.accountsChanged = { [weak self] in self?.source?.refreshModels() }
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 24
        stack.translatesAutoresizingMaskIntoConstraints = false; addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor), stack.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
        model.onChange = { [weak self] id in self?.save { $0.askingModel = id } }
        buildProvider(); buildUsage(); buildVoice(); buildReaders()
        reloadFromSource()
        // A sign-in finished in Terminal tells nobody; coming back to Syncr is when it is looked at again.
        active = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { if let self, self.window != nil || self.model.window != nil, !self.signedIn { self.refresh() } }
        }
    }
    isolated deinit { if let active { NotificationCenter.default.removeObserver(active) } }
    package required init?(coder: NSCoder) { fatalError("not used") }

    /// Settings came up: the provider is asked again what it offers.
    func opened() { refresh() }
    /// The page behind the row `page`.
    package func present(_ page: SettingItem.ID) {
        for (id, section) in sections { section.isHidden = id != page }
    }

    // MARK: What the rows say

    var needsSignIn: Bool {
        !usesAgent && !signedIn && !accountState.stringValue.isEmpty && accountState.stringValue != CompanionModelCatalog.checking
    }
    /// Your own agent has no models to choose.
    var hasModelRow: Bool { !usesAgent }
    var providerTitle: String { provider.selectedTitle ?? "" }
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
        key.stringValue = ""
        pi.cancel()
        reloadPreferences()
        selectVoice(source.voicePreferences)
        rebuildReaders(source.readers)
        readerState.stringValue = ""; showLimits("")
        update(models: source.settingsModels, state: source.settingsProviderState)
        // Settings left open over another library is not presented again.
        if usesPi, window != nil { pi.refresh() }
    }
    func reloadPreferences() {
        guard let source else { return }
        let p = source.preferences
        provider.select(Self.providers.contains { $0.id == p.provider } ? p.provider : "codex")
        tokens.stringValue = String(p.tokenLimit); requests.stringValue = String(p.requestLimit)
        showProviderControls()
        populateModels()
        updateUsage()
    }
    package func update(models: [ProviderModel], state: String) {
        self.models = models
        accountState.stringValue = state
        applyState()
        renderPiNote()
        populateModels()
        onChange?()
    }
    func clearSensitiveInput() { key.stringValue = "" }
    func updateUsage() {
        guard let meter = source?.settingsMeter else { return }
        usage.stringValue = "Today: \(meter.tokens.formatted()) tokens, \(meter.requests.formatted()) requests"
            + (meter.unmeteredRequests > 0 ? ", \(meter.unmeteredRequests.formatted()) without a token count" : "")
        // The same two counts that stop the companion (`BudgetMeter.reached`).
        let limits = source?.preferences
        usedToday = max(Double(meter.tokens) / Double(max(1, limits?.tokenLimit ?? meter.tokenLimit)),
                        Double(meter.unmeteredRequests) / Double(max(1, limits?.requestLimit ?? meter.requestLimit)))
        limitRing.setAccessibilityValue("\(Int((min(1, usedToday) * 100).rounded())) percent")
        limitRing.needsDisplay = true
        limitRing.isHidden = unlimited
        onChange?()
    }
    private static let providers = [("codex", "ChatGPT plan (Codex)"), ("claude", "Claude"), ("openai", "OpenAI"), ("pi-ai", "Another sign-in"), ("agent", "Your own agent")]
        .map { SettingsPicker.Item(id: $0.0, title: $0.1) }
    private var selectedProvider: String { provider.selectedID ?? "codex" }
    /// Claude and OpenAI take a key here; the other two sign in with their own tool in Terminal.
    private var usesKey: Bool { ["claude", "openai"].contains(selectedProvider) }

    private var usesPi: Bool { selectedProvider == "pi-ai" }
    private var usesAgent: Bool { selectedProvider == "agent" }

    private func refresh() {
        source?.refreshModels()
        if usesPi { pi.refresh() }
    }
    private func showProviderControls() {
        keyControls.isHidden = !usesKey
        accountActions.isHidden = usesKey || usesPi || usesAgent
        piControls.isHidden = !usesPi
        agentControls.isHidden = !usesAgent
        if usesAgent { renderAgentCommands() }
        applyState()
        let hint = selectedProvider == "openai" ? "OpenAI API key" : "Claude API key"
        key.placeholderAttributedString = NSAttributedString(string: hint, attributes: [.font: Theme.font, .foregroundColor: Theme.muted])
    }

    /// Shows the one next step for where things stand; an answer still on its way leaves it as it was.
    private func applyState() {
        let state = accountState.stringValue
        if state != CompanionModelCatalog.checking { signedIn = state.hasPrefix("Signed in") }
        signInButton.isHidden = signedIn
        keyBox.isHidden = signedIn
        removeKeyButton.isHidden = !signedIn
    }

    private func buildProvider() {
        provider.set(Self.providers, selected: "codex")
        provider.onChange = { [weak self] _ in self?.providerChanged() }
        provider.widthAnchor.constraint(equalToConstant: 220).isActive = true
        let header = horizontal([provider, NSView()])
        accountState.setAccessibilityLabel("Sign-in status")
        accountActions.orientation = .horizontal
        signInButton.run = { [weak self] in self?.signIn() }
        accountActions.addArrangedSubview(signInButton)
        key.setAccessibilityLabel("API key")
        let keyBox = SettingsFieldBox(key)
        keyBox.widthAnchor.constraint(greaterThanOrEqualToConstant: 160).isActive = true
        keyControls.orientation = .vertical; keyControls.alignment = .leading; keyControls.spacing = 8
        key.delegate = self
        self.keyBox = keyBox
        removeKeyButton = SheetButton("Remove key", bad: true) { [weak self] in self?.removeKey() }
        let buttons = horizontal([keyBox, removeKeyButton, NSView()])
        keyControls.addArrangedSubview(buttons)
        buttons.widthAnchor.constraint(equalTo: keyControls.widthAnchor).isActive = true
        keyControls.addArrangedSubview(SettingsUI.label("Kept in your Mac’s Keychain.", size: 11, colour: Theme.muted))
        buildPi()
        buildAgent()
        addSection(.provider, rows: [padded([header, accountState, accountActions, keyControls, piControls, agentControls])])
    }
    private func buildAgent() {
        agentControls.orientation = .vertical; agentControls.alignment = .leading; agentControls.spacing = 8
        agentCommands.orientation = .vertical; agentCommands.alignment = .leading; agentCommands.spacing = 6
        agentControls.addArrangedSubview(SettingsUI.label("The Claude Code on this Mac answers in your notes. Nothing to sign in to here.", size: 11.5, colour: Theme.muted))
        agentControls.addArrangedSubview(agentCommands)
        agentCommands.widthAnchor.constraint(equalTo: agentControls.widthAnchor).isActive = true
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
    private func buildPi() {
        for stack in [piControls, piAccounts] { stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 8 }
        piAdd = horizontal([piChoice, SheetButton("Sign in…") { [weak self] in self?.piSignIn() }])
        for view in [piAccounts, piAdd, piNote, SettingsUI.label("Sign-ins are kept in your Mac’s Keychain.", size: 11, colour: Theme.muted)] {
            piControls.addArrangedSubview(view)
        }
        piAdd.widthAnchor.constraint(equalTo: piControls.widthAnchor).isActive = true
        piAccounts.widthAnchor.constraint(equalTo: piControls.widthAnchor).isActive = true
    }
    private func renderPi() {
        for view in piAccounts.arrangedSubviews { piAccounts.removeArrangedSubview(view); view.removeFromSuperview() }
        for id in pi.signedIn {
            let name = pi.name(id)
            let out = SheetButton("Sign out", small: true) { [weak self] in self?.piSignOut(id) }
            out.setAccessibilityLabel("Sign out of \(name)")
            let row = horizontal([SettingsUI.label("\(name) · Signed in", size: 12.5), NSView(), out])
            piAccounts.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: piAccounts.widthAnchor).isActive = true
        }
        piAccounts.isHidden = pi.signedIn.isEmpty
        if piChoices != pi.choices {
            piChoices = pi.choices
            let items = piChoices.map { SettingsPicker.Item(id: Self.id($0), title: $0.title) }
            piChoice.set(items, selected: items.contains { $0.id == piChoice.selectedID } ? piChoice.selectedID : items.first?.id)
        }
        piAdd.isHidden = piChoices.isEmpty
        renderPiNote()
        renderSignIn()
    }
    private func renderPiNote() {
        let loading = piChoices.isEmpty && pi.problem.isEmpty ? "Loading the sign-ins…" : ""
        // The connection line may already say it (Node missing).
        piNote.stringValue = pi.problem == accountState.stringValue ? "" : pi.problem.isEmpty ? loading : pi.problem
        piNote.isHidden = piNote.stringValue.isEmpty
    }
    private func renderSignIn() {
        guard let flow = pi.flow else {
            if let panel = signInPanel { panel.sheetParent?.endSheet(panel) }
            signInPanel = nil; signInSheet = nil
            return
        }
        let sheet = signInSheet ?? PiAISignInSheet(model: pi)
        signInSheet = sheet
        sheet.show(flow)
        if signInPanel == nil {
            signInPanel = sheet.panel
            window?.beginSheet(sheet.panel)
        }
    }
    private static func id(_ choice: PiAISignInModel.Choice) -> String { "\(choice.provider) \(choice.method)" }
    private func piSignIn() {
        if let choice = piChoices.first(where: { Self.id($0) == piChoice.selectedID }) { pi.signIn(choice) }
    }
    private func piSignOut(_ id: String) {
        guard let window else { return }
        SheetDialog.confirm(over: window, title: "Sign out of \(pi.name(id))?", detail: "Syncr removes this sign-in from your Mac.",
                            ok: "Sign Out", destructive: true) { [weak self] ok in
            if ok { self?.pi.signOut(id) }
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
    private func buildVoice() {
        voice.set([.init(id: "", title: "System voice")]
                    + CompanionVoice.voices.map { .init(id: $0.identifier, title: "\($0.name) · \($0.language)") }, selected: "")
        voice.onChange = { [weak self] _ in self?.voiceChanged() }
        speed.cell = SettingsSliderCell()
        speed.minValue = 0.1; speed.maxValue = 0.7; speed.doubleValue = 0.5; speed.focusRingType = .none
        speed.target = self; speed.action = #selector(voiceChanged); speed.isContinuous = false
        speed.widthAnchor.constraint(equalToConstant: 130).isActive = true
        speed.setAccessibilityLabel("Speech speed")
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
    private func populateModels() {
        guard let source else { return }
        let chosen = source.preferences.askingModel
        var items = models.map { SettingsPicker.Item(id: $0.id, title: $0.name.isEmpty ? $0.id : $0.name) }
        if !chosen.isEmpty, !models.contains(where: { $0.id == chosen }) { items.append(.init(id: chosen, title: models.isEmpty ? chosen : "\(chosen) · not offered now")) }
        model.set(items, selected: chosen.isEmpty ? nil : chosen)
        model.placeholder = signedIn ? "None yet" : "Sign in first"
        model.isEnabled = !models.isEmpty
        model.toolTip = model.selectedTitle
    }
    private func providerChanged() {
        guard let source else { return }
        key.stringValue = ""; models = []; accountState.stringValue = ""; signedIn = false
        var p = source.preferences
        p.provider = selectedProvider
        p.forgetModels()
        showProviderControls()
        source.savePreferences(p)
        reloadPreferences()
        if usesPi { pi.refresh() } else { pi.cancel() }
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
        if obj.object as? NSTextField === key { saveKey() } else { limitsChanged() }
    }
    private func selectVoice(_ value: VoicePreferences) {
        voice.select(voice.items.contains { $0.id == value.identifier } ? value.identifier : "")
        speed.floatValue = value.rate
    }
    @objc private func voiceChanged() {
        source?.saveVoice(VoicePreferences(identifier: voice.selectedID ?? "", rate: speed.floatValue))
    }
    private func saveKey() {
        guard !key.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        do {
            if selectedProvider == "openai" { try OpenAIKeychain.set(key.stringValue) }
            else if selectedProvider == "claude" { try ClaudeKeychain.set(key.stringValue) }
            else { return }
            key.stringValue = ""; source?.refreshModels()
        } catch { accountState.stringValue = error.localizedDescription }
    }
    private func removeKey() {
        guard usesKey else { return }
        let removingOpenAI = selectedProvider == "openai"
        guard let window else { return }
        SheetDialog.confirm(over: window, title: "Remove the saved API key?", detail: "To use it again you paste a key again.",
                            ok: "Remove Key", destructive: true) { [weak self] ok in
            guard ok, let self else { return }
            do {
                if removingOpenAI { try OpenAIKeychain.delete() }
                else { try ClaudeKeychain.delete() }
                self.key.stringValue = ""; self.source?.refreshModels()
            } catch { self.accountState.stringValue = error.localizedDescription }
        }
    }
    private func signIn() {
        // The provider tool owns its terminal login and token. No credential passes through this form.
        let pi = FileManager.default.isExecutableFile(atPath: CodexProvider.locatePi())
        let script = NSAppleScript(source: "tell application \"Terminal\" to do script \"\(pi ? "pi" : "codex login")\"")
        var error: NSDictionary?
        _ = script?.executeAndReturnError(&error)
        accountState.stringValue = switch (error == nil, pi) {
        case (true, true): "In Terminal, type /login and pick OpenAI Codex. Then come back here."
        case (true, false): "Finish signing in, in Terminal. Then come back here."
        case (false, true): "Open Terminal, run pi, type /login and pick OpenAI Codex. Then come back here."
        case (false, false): "Open Terminal and run codex login. Then come back here."
        }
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
