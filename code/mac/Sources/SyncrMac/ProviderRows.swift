import AppKit
import SyncrCompanion

/// The Providers section of Settings: keys, subscriptions and the Claude Code CLI. Three views that keep themselves up to date.
@MainActor package final class ProviderRows {
    package let apiKeys = NSStackView(), subscriptions = NSStackView(), claudeCode = NSStackView()
    /// Connected or disconnected: the models offered are other ones.
    var accountsChanged: () -> Void = {}
    var onClaudeCode: ((Bool) -> Void)?
    private let pi: PiAISignInModel
    private let status: @Sendable (Bool) async -> ClaudeCodeStatus
    private let add = SettingsPicker(label: "Add a provider", plain: true, search: "Search providers…")
    private let note = SettingsUI.label("", size: 12, colour: Theme.needsYou)
    /// The catalog's trouble, when it is not only that nothing is connected.
    private var trouble = ""
    private var own: SettingsSwitch!
    private let version = SettingsUI.label("", size: 12, colour: Theme.muted)
    private var details: [NSView] = []
    private var asked = 0
    private var renderedAccounts: (signIns: [String: PiAISignInMethod], offered: [PiAIProviderInfo])?
    /// The sheet of the sign-in under way.
    package private(set) var signInPanel: NSPanel?
    private var signInSheet: PiAISignInSheet?

    init(pi: PiAISignInModel, claudeCode status: @escaping @Sendable (Bool) async -> ClaudeCodeStatus) {
        self.pi = pi; self.status = status
        for stack in [apiKeys, subscriptions, claudeCode] { stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 10 }
        add.placeholder = "Add a provider"
        add.onChange = { [weak self] id in self?.add.select(nil); self?.pi.signIn(id, .apiKey) }
        note.setAccessibilityLabel("Provider problem")
        buildClaudeCode()
        pi.changed = { [weak self] in self?.render() }
        pi.accountsChanged = { [weak self] in self?.accountsChanged() }
        render()
    }

    package func refresh() { pi.refresh(); check() }
    var connected: Set<String> { Set(pi.signIns.keys) }
    func cancel() { pi.cancel() }
    func show(state: String) {
        trouble = state.hasPrefix("Signed in. ") ? String(state.dropFirst(11)) : ["", "Signed in", "Not signed in", CompanionModelCatalog.checking].contains(state) ? "" : state
        showNote()
    }

    // MARK: Keys and subscriptions

    private func fill(_ stack: NSStackView, _ views: [NSView]) {
        for view in stack.arrangedSubviews { stack.removeArrangedSubview(view); view.removeFromSuperview() }
        for view in views {
            stack.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
    }
    /// A name, and beside it what can be done, as LearnHarness sets them out.
    private func line(_ views: [NSView]) -> NSView {
        let line = NSStackView(views: views + [NSView()]); line.spacing = 12; line.alignment = .centerY
        return line
    }
    private func name(_ text: String) -> NSTextField { let field = NSTextField(labelWithString: text); field.font = .systemFont(ofSize: 14); field.textColor = Theme.ink; return field }
    private func quiet(_ text: String) -> NSTextField { SettingsUI.label(text, size: 12, colour: Theme.muted) }

    private func render() {
        let current = (signIns: pi.signIns, offered: pi.offered)
        if renderedAccounts?.signIns != current.signIns || renderedAccounts?.offered != current.offered {
            renderedAccounts = current
            func sorted(_ method: PiAISignInMethod) -> [String] { pi.signIns.filter { $0.value == method }.keys.sorted { pi.name($0).localizedStandardCompare(pi.name($1)) == .orderedAscending } }
            let keys = sorted(.apiKey).map { id -> NSView in
                let remove = SheetButton("Remove", small: true) { [weak self] in self?.disconnect(id) }
                remove.setAccessibilityLabel("Remove the \(pi.name(id)) key")
                return line([name(pi.name(id)), remove])
            }
            add.set(pi.keyable.map { .init(id: $0.id, title: $0.name) }, selected: nil)
            add.isEnabled = !add.items.isEmpty
            fill(apiKeys, keys + [line([add]), quiet("Kept in your Mac’s Keychain. You pay the provider for what Syncr sends.")])

            let plans = PiAISignInModel.subscriptions.map(\.id), others = sorted(.oauth).filter { !plans.contains($0) }
            fill(subscriptions, (plans + others).map { id in
                if pi.signIns[id] == .oauth {
                    let out = SheetButton("Disconnect", small: true) { [weak self] in self?.disconnect(id) }
                    out.setAccessibilityLabel("Disconnect \(pi.name(id))")
                    return line([name(pi.name(id)), out, quiet("Connected")])
                }
                let title = PiAISignInModel.subscriptions.first { $0.id == id }?.name ?? pi.name(id)
                let connect = SheetButton("Connect", small: true) { [weak self] in self?.pi.signIn(id, .oauth) }
                connect.setAccessibilityLabel("Connect \(title)")
                connect.isEnabled = pi.offered.contains { $0.id == id && $0.oauth != nil }
                return line([name(title), connect])
            } + [note])
        }
        showNote()
        renderSignIn()
    }
    private func showNote() {
        note.stringValue = pi.problem.isEmpty ? trouble : pi.problem
        note.isHidden = note.stringValue.isEmpty
    }
    private func disconnect(_ id: String) {
        guard let window = apiKeys.window ?? subscriptions.window else { return }
        let key = pi.signIns[id] == .apiKey, name = pi.name(id)
        SheetDialog.confirm(over: window, title: key ? "Remove the \(name) key?" : "Disconnect \(name)?",
                            detail: key ? "To use it again you paste a key again." : "Syncr removes this sign-in from your Mac. Your subscription stays as it is.",
                            ok: key ? "Remove Key" : "Disconnect", destructive: true) { [weak self] ok in
            if ok { self?.pi.signOut(id) }
        }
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
            (apiKeys.window ?? subscriptions.window)?.beginSheet(sheet.panel)
        }
    }

    // MARK: Claude Code

    private func buildClaudeCode() {
        own = SettingsSwitch(value: false, label: "Claude Code") { [weak self] on in self?.show(claudeCode: on); self?.onClaudeCode?(on) }
        version.setAccessibilityLabel("Claude Code version")
        let again = SheetButton("Check again", small: true) { [weak self] in self?.check(fresh: true); self?.accountsChanged() }
        let setup = SheetButton("How to install", small: true) { NSWorkspace.shared.open(URL(string: "https://code.claude.com/docs/en/setup")!) }
        details = [line([version, again, setup]),
                   quiet("Install Claude Code and sign in to it once in Terminal. While this is on, Syncr runs it in the background when you ask; choose which of its models does what in Agent."),
                   quiet("Only the version is checked, not your sign-in or your limits. Claude Code’s own plan or key pays. Needs \(ClaudeCodeProvider.minimumVersion) or later.")]
        fill(claudeCode, [line([name("Claude Code"), own])] + details)
        show(claudeCode: false)
    }
    func show(claudeCode on: Bool) {
        let was = own.state == .on && details[0].isHidden == false
        own.state = on ? .on : .off
        for view in details { view.isHidden = !on }
        if on && !was { check() }
    }
    private func check(fresh: Bool = false) {
        guard own.state == .on else { return }
        asked += 1; let mine = asked
        version.stringValue = "Checking…"
        Task { [weak self, status] in
            let found = await status(fresh)
            guard let self, asked == mine else { return }
            version.stringValue = switch found {
            case .ready(let number): "Version \(number)"
            case .outdated(let number): "Version \(number) is too old"
            case .missing: "Not found on this Mac"
            case .unreadable: "Its version could not be read"
            }
        }
    }
}
