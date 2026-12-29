import AppKit
import SyncrCompanion

/// What Settings needs of the pi-ai sign-in: `PiAIProvider` in the app, a fake in the checks.
package protocol PiAIAccounts: Sendable {
    func providers() async throws -> [PiAIProviderInfo]
    func signIns() throws -> [String: PiAISignInMethod]
    func signIn(provider: String, method: PiAISignInMethod) -> AsyncStream<PiAISignInEvent>
    func answer(_ prompt: PiAIPrompt, with value: String) async
    func signOut(provider: String) async throws
}
extension PiAIProvider: PiAIAccounts {}

/// The pi-ai sign-ins as Settings shows them: what is offered, what is signed in to, and the sign-in under way.
@MainActor package final class PiAISignInModel {
    /// What the sign-in under way has shown so far.
    package struct Flow: Equatable {
        package let title: String
        package var page: URL?, code: String?
        package var notes: [String] = [], links: [URL] = []
        package var prompt: PiAIPrompt?
        package var failure: String?
    }

    private let accounts: any PiAIAccounts
    private let open: @MainActor (URL) -> Void
    package private(set) var offered: [PiAIProviderInfo] = []
    /// What is connected, and how.
    package private(set) var signIns: [String: PiAISignInMethod] = [:]
    /// Why nothing can be offered, or why the last sign-out failed.
    package private(set) var problem = ""
    package private(set) var flow: Flow?
    private var task: Task<Void, Never>?
    package var changed: () -> Void = {}
    /// Signed in or out: the provider's model list is another one.
    package var accountsChanged: () -> Void = {}

    package init(accounts: any PiAIAccounts = PiAIProvider(), open: @escaping @MainActor (URL) -> Void = { NSWorkspace.shared.open($0) }) {
        self.accounts = accounts; self.open = open
    }

    /// The plans that can be connected, as LearnHarness offers them. A Claude plan is used through Claude Code instead.
    package static let subscriptions = [(id: "openai-codex", name: "ChatGPT"), (id: "github-copilot", name: "GitHub Copilot"), (id: "xai", name: "Grok")]
    /// The providers a key can be added for.
    package var keyable: [PiAIProviderInfo] {
        offered.filter { $0.apiKey != nil && signIns[$0.id] != .apiKey }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
    package func name(_ provider: String) -> String {
        let plan = signIns[provider] == .apiKey ? nil : Self.subscriptions.first { $0.id == provider }?.name
        return plan ?? offered.first { $0.id == provider }?.name ?? provider
    }

    package func refresh() {
        Task { [weak self, accounts] in
            async let stored = Self.loadSignIns(accounts)
            let listResult: Result<[PiAIProviderInfo], Error>
            do { listResult = .success(try await accounts.providers()) } catch { listResult = .failure(error) }
            let signedResult = await stored
            guard let self else { return }
            self.applySignIns(signedResult)
            switch listResult {
            case .success(let list):
                self.offered = list
                if case .success = signedResult { self.problem = "" }
            case .failure(let error):
                self.offered = []
                self.problem = error.localizedDescription
            }
            self.changed()
        }
    }
    private static func loadSignIns(_ accounts: any PiAIAccounts) async -> Result<[String: PiAISignInMethod], Error> {
        await Task.detached(priority: .userInitiated) { Result { try accounts.signIns() } }.value
    }
    private func applySignIns(_ result: Result<[String: PiAISignInMethod], Error>) {
        switch result {
        case .success(let found): signIns = found
        case .failure: signIns = [:]; problem = "Your sign-ins could not be read from the Keychain. Unlock it and open Settings again."
        }
    }

    package func signIn(_ provider: String, _ method: PiAISignInMethod) {
        task?.cancel()
        flow = Flow(title: method == .apiKey ? "Add a key for \(name(provider))" : "Connect \(name(provider))")
        changed()
        task = Task { [weak self, accounts] in
            for await event in accounts.signIn(provider: provider, method: method) {
                if Task.isCancelled { return }
                self?.take(event)
            }
        }
    }
    private func take(_ event: PiAISignInEvent) {
        switch event {
        case .openURL(let url, let instructions):
            flow?.page = url
            if !instructions.isEmpty { flow?.notes.append(instructions) }
            open(url)
        case .deviceCode(let code, let url): flow?.code = code; flow?.page = url
        case .prompt(let prompt): flow?.prompt = prompt
        case .promptClosed(let id): if flow?.prompt?.id == id { flow?.prompt = nil }
        case .message(let text, let links): flow?.notes.append(text); flow?.links += links
        case .done:
            Task { [weak self, accounts] in
                let stored = await Self.loadSignIns(accounts)
                guard let self else { return }
                self.applySignIns(stored)
                self.flow = nil
                self.accountsChanged()
                self.changed()
            }
            return
        case .failed(let why): flow?.prompt = nil; flow?.failure = why
        }
        changed()
    }
    /// Answers the question shown. The value is handed on and not kept.
    package func answer(_ value: String) {
        guard let prompt = flow?.prompt else { return }
        flow?.prompt = nil
        changed()
        Task { [accounts] in await accounts.answer(prompt, with: value) }
    }
    /// Ends the sign-in under way, or closes a failed one.
    package func cancel() {
        task?.cancel(); task = nil
        guard flow != nil else { return }
        flow = nil
        changed()
    }
    package func signOut(_ provider: String) {
        Task { [weak self, accounts] in
            var failure = ""
            do { try await accounts.signOut(provider: provider) } catch { failure = error.localizedDescription }
            let stored = await Self.loadSignIns(accounts)
            guard let self else { return }
            problem = failure
            applySignIns(stored)
            accountsChanged()
            changed()
        }
    }
}

/// The sign-in under way, as a sheet: what pi-ai asks for, and Cancel.
@MainActor final class PiAISignInSheet {
    private let model: PiAISignInModel
    let panel = NSPanel(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
    /// The field of the question shown, kept while it is the same question so a half-typed answer survives an update.
    private var entry: (prompt: PiAIPrompt, view: NSView, value: () -> String)?

    init(model: PiAISignInModel) {
        self.model = model
        panel.backgroundColor = Theme.highest
        panel.isReleasedWhenClosed = false
        panel.autorecalculatesKeyViewLoop = true
    }

    func show(_ flow: PiAISignInModel.Flow) {
        var rows: [NSView] = [SheetKit.heading(flow.title)]
        var buttons: [NSView] = [SheetButton(flow.failure == nil ? "Cancel" : "Close", key: "\u{1b}") { [weak model] in model?.cancel() }]
        var field: NSView?
        if let failure = flow.failure {
            rows.append(SheetKit.text(failure, colour: Theme.needsYou))
        } else {
            rows += flow.notes.suffix(3).map { SheetKit.text($0) }
            rows += flow.links.suffix(3).map { link in SheetButton("Open \(link.host ?? "link")") { NSWorkspace.shared.open(link) } }
            if let code = flow.code {
                let shown = NSTextField(labelWithString: code)
                shown.font = .monospacedSystemFont(ofSize: 22, weight: .medium); shown.textColor = Theme.ink
                shown.isSelectable = true; shown.setAccessibilityLabel("Sign-in code")
                rows.append(SheetKit.text("Enter this code on the page:"))
                rows.append(shown)
            }
            if let page = flow.page {
                // Only the short device-code address is worth reading; a browser sign-in's is a screenful.
                if flow.code != nil { let link = SheetKit.text(page.absoluteString); link.isSelectable = true; rows.append(link) }
                rows.append(SheetButton("Open the page") { NSWorkspace.shared.open(page) })
            }
            if let prompt = flow.prompt {
                rows.append(SheetKit.text(prompt.message))
                if prompt.kind == .select {
                    rows += prompt.options.map { option in SheetButton(option.label) { [weak model] in model?.answer(option.id) } }
                } else {
                    if entry?.prompt != prompt { entry = makeEntry(prompt) }
                    field = entry?.view
                    rows.append(entry!.view)
                    buttons.append(SheetButton("Continue", key: "\r") { [weak self] in
                        // A plain question may be answered blank (Copilot's "blank for github.com"); a code or key may not.
                        guard let self, let value = entry?.value(), !value.isEmpty || prompt.kind == .text else { return }
                        model.answer(value)
                    })
                }
            } else {
                rows.append(SheetKit.text("Waiting for the sign-in…", colour: Theme.muted))
            }
        }
        if flow.prompt == nil { entry = nil }
        rows.append(SheetKit.footer(buttons))
        let (surface, stack) = SheetKit.surface(rows, width: 420, spacing: 12)
        field?.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        panel.contentView = surface
        surface.layoutSubtreeIfNeeded()
        panel.setContentSize(surface.fittingSize)
    }
    private func makeEntry(_ prompt: PiAIPrompt) -> (PiAIPrompt, NSView, () -> String) {
        if prompt.kind == .secret {
            let secure = NSSecureTextField(string: "")
            secure.placeholderString = prompt.placeholder
            secure.setAccessibilityLabel("Sign-in answer")
            return (prompt, SettingsFieldBox(secure), { secure.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) })
        }
        let box = SheetField(placeholder: prompt.placeholder)
        box.field.setAccessibilityLabel("Sign-in answer")
        return (prompt, box, { box.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) })
    }
}
