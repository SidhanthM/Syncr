import AppKit
import SyncrCompanion
import SyncrMacKit

/// Sign-ins that only exist here: no helper, no Keychain, no network.
final class FakeAccounts: PiAIAccounts, @unchecked Sendable {
    var offered = [PiAIProviderInfo(id: "plan", name: "Plan", oauth: "Plan sign-in", subscription: true, apiKey: "Plan key"),
                   PiAIProviderInfo(id: "keyed", name: "Keyed", apiKey: "Keyed key")]
    var listing: Error?
    /// The sign-in tasks write these off the main thread while a check reads them: every access takes the lock.
    private let lock = NSLock()
    private var _signed: [String] = [], _events: AsyncStream<PiAISignInEvent>.Continuation?, _cancelled = 0, _answers: [String] = []
    var signed: [String] { get { lock.withLock { _signed } } set { lock.withLock { _signed = newValue } } }
    var events: AsyncStream<PiAISignInEvent>.Continuation? { get { lock.withLock { _events } } set { lock.withLock { _events = newValue } } }
    var cancelled: Int { lock.withLock { _cancelled } }
    var answers: [String] { lock.withLock { _answers } }
    func providers() async throws -> [PiAIProviderInfo] { if let listing { throw listing }; return offered }
    func signedInProviders() throws -> [String] { signed }
    func signIn(provider: String, method: PiAISignInMethod) -> AsyncStream<PiAISignInEvent> {
        let (stream, continuation) = AsyncStream<PiAISignInEvent>.makeStream()
        continuation.onTermination = { [weak self] in if case .cancelled = $0 { self?.lock.withLock { self?._cancelled += 1 } } }
        events = continuation
        return stream
    }
    func answer(_ prompt: PiAIPrompt, with value: String) async { lock.withLock { _answers.append(value) } }
    func signOut(provider: String) async throws { lock.withLock { _signed.removeAll { $0 == provider } } }
}

@MainActor private final class FakeSource: CompanionSettingsSource {
    var preferences = CompanionPreferences()
    var readers = Reader.starters
    var voicePreferences = VoicePreferences()
    var settingsModels: [ProviderModel] = []
    var settingsProviderState = "Fake"
    var settingsMeter = BudgetMeter(day: BudgetMeter.dayKey())
    var refreshes = 0
    func refreshModels() { refreshes += 1 }
    func savePreferences(_ value: CompanionPreferences) { preferences = value }
    func saveReaders(_ value: [Reader]) throws {}
    func saveVoice(_ value: VoicePreferences) {}
}

@MainActor func piAISettingsChecks() throws {
    func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap { descendants($0) } }
    func shown(_ root: NSView) -> [NSView] { descendants(root).filter { !$0.isHiddenOrHasHiddenAncestor } }
    func button(_ title: String, in root: NSView) throws -> NSButton {
        guard let found = shown(root).compactMap({ $0 as? NSButton }).first(where: { $0.title == title || $0.accessibilityLabel() == title }) else {
            throw CheckFailure(description: "missing button: \(title)")
        }
        return found
    }
    func says(_ words: String, in root: NSView) -> Bool { shown(root).contains { ($0 as? NSTextField)?.stringValue.contains(words) == true } }
    func wait(_ what: String, _ done: () -> Bool) throws { try spinMainLoop(what, timeout: 5, until: done) }

    var preferences = CompanionPreferences()
    preferences.provider = "pi-ai"
    try check(preferences.makeProvider() is PiAIProvider, "pi-ai builds the pi-ai provider")

    let accounts = FakeAccounts(), source = FakeSource()
    var opened: [URL] = []
    let pi = PiAISignInModel(accounts: accounts, open: { opened.append($0) })
    let view = CompanionSettingsView(source: source, pi: pi)
    view.present(sections: [.provider])
    guard let provider = descendants(view).compactMap({ $0 as? SettingsPicker }).first(where: { $0.accessibilityLabel() == "Companion provider" }),
          let choices = descendants(view).compactMap({ $0 as? SettingsPicker }).first(where: { $0.accessibilityLabel() == "pi-ai sign-in to add" }) else {
        throw CheckFailure(description: "provider controls are missing")
    }
    try check(choices.isHiddenOrHasHiddenAncestor, "another provider shows no pi-ai controls")
    try check(provider.items.first { $0.id == "pi-ai" }?.title == "pi-ai sign-in", "the pi-ai route is offered by name")
    try choose(provider, "pi-ai")
    try wait("the offered sign-ins") { !pi.choices.isEmpty }
    try check(source.preferences.provider == "pi-ai" && choices.items.map(\.title) == ["Plan sign-in · subscription", "Plan · API key", "Keyed · API key"],
              "subscriptions, then keys: \(choices.items.map(\.title))")

    /// Presses Sign in and waits for that sign-in's stream.
    func start() throws {
        accounts.events = nil
        try button("Sign in…", in: view).performClick(nil)
        try wait("the sign-in to start") { accounts.events != nil }
    }
    // A browser and device-code sign-in with a pasted code.
    try start()
    guard let panel = view.signInPanel, panel.contentView != nil else { throw CheckFailure(description: "no sign-in sheet") }
    let page = URL(string: "https://example.org/sign-in")!, device = URL(string: "https://example.org/device")!
    accounts.events?.yield(.openURL(page, instructions: "Finish in the browser."))
    accounts.events?.yield(.deviceCode("ABCD-1234", at: device))
    accounts.events?.yield(.prompt(PiAIPrompt(signIn: 1, id: 1, kind: .manualCode, message: "Paste the code")))
    try wait("the question") { pi.flow?.prompt != nil }
    var sheet = panel.contentView!
    try check(opened == [page], "only the browser sign-in opens by itself: \(opened)")
    try check(says("ABCD-1234", in: sheet) && says(device.absoluteString, in: sheet) && says("Finish in the browser.", in: sheet), "code, link and instructions")
    func field() -> NSTextField? { shown(view.signInPanel!.contentView!).compactMap { $0 as? NSTextField }.first { $0.accessibilityLabel() == "Sign-in answer" } }
    field()?.stringValue = "half"
    accounts.events?.yield(.message("Still waiting", links: []))
    try wait("the message") { pi.flow?.notes.last == "Still waiting" }
    try check(field()?.stringValue == "half", "an update keeps a half-typed answer")
    field()?.stringValue = " the-code "
    try button("Continue", in: panel.contentView!).performClick(nil)
    try wait("the answer") { accounts.answers == ["the-code"] }
    try check(field() == nil, "the field goes once answered")
    accounts.signed = ["plan"]
    let refreshes = source.refreshes
    accounts.events?.yield(.done)
    try wait("signed in") { pi.flow == nil }
    try check(view.signInPanel == nil && pi.signedIn == ["plan"] && says("Plan · Signed in", in: view) && source.refreshes == refreshes + 1,
              "signed in: the sheet goes, the row shows, the models are asked for again")
    _ = try button("Sign out of Plan", in: view)

    // A typed key is secret; a question the browser answered loses its field; a failure stays until closed.
    try start()
    accounts.events?.yield(.prompt(PiAIPrompt(signIn: 2, id: 2, kind: .secret, message: "Paste the key")))
    try wait("the key question") { pi.flow?.prompt?.id == 2 }
    try check(field() is NSSecureTextField, "a key is typed hidden")
    accounts.events?.yield(.promptClosed(2))
    accounts.events?.yield(.prompt(PiAIPrompt(signIn: 2, id: 3, kind: .select, message: "How?", options: [.init(id: "device", label: "Device code")])))
    try wait("the choice") { pi.flow?.prompt?.id == 3 }
    try button("Device code", in: view.signInPanel!.contentView!).performClick(nil)
    try wait("the chosen option") { accounts.answers.last == "device" }
    accounts.events?.yield(.failed("The code expired."))
    try wait("the failure") { pi.flow?.failure != nil }
    sheet = view.signInPanel!.contentView!
    try check(says("The code expired.", in: sheet) && pi.signedIn == ["plan"], "the reason is shown")
    try button("Close", in: sheet).performClick(nil)
    try check(pi.flow == nil && view.signInPanel == nil, "closed")

    // A plain question can be answered blank (Copilot asks for an Enterprise domain, blank for github.com).
    try start()
    accounts.events?.yield(.prompt(PiAIPrompt(signIn: 3, id: 4, kind: .text, message: "GitHub Enterprise URL/domain (blank for github.com)")))
    try wait("the blank question") { pi.flow?.prompt?.id == 4 }
    let answered = accounts.answers.count
    try button("Continue", in: view.signInPanel!.contentView!).performClick(nil)
    try wait("the blank answer") { accounts.answers.count == answered + 1 }
    try check(accounts.answers.last == "", "a blank answer is sent")
    try button("Cancel", in: view.signInPanel!.contentView!).performClick(nil)
    try wait("closed after the blank answer") { pi.flow == nil }

    // Cancel ends the sign-in itself, not only its sheet.
    let before = accounts.cancelled
    try start()
    accounts.events?.yield(.openURL(page, instructions: ""))
    try wait("the page") { pi.flow?.page != nil }
    try button("Cancel", in: view.signInPanel!.contentView!).performClick(nil)
    try wait("the cancel") { accounts.cancelled == before + 1 }
    try check(pi.flow == nil && view.signInPanel == nil, "cancelled")

    let again = source.refreshes
    pi.signOut("plan")
    try wait("signed out") { pi.signedIn.isEmpty }
    try check(!says("Signed in", in: view) && source.refreshes == again + 1, "signed out: the row goes and the models are asked for again")

    // Without Node nothing is offered, and the reason is said once.
    accounts.listing = CompanionError.unavailable("Node is not installed: pi-ai needs Node 22.19 or later.")
    pi.refresh()
    try wait("no Node") { !pi.problem.isEmpty }
    try check(choices.isHiddenOrHasHiddenAncestor && says("Node is not installed", in: view), "the reason, and nothing to sign in with")
    view.update(models: [], state: pi.problem)
    try check(shown(view).filter { ($0 as? NSTextField)?.stringValue.contains("Node is not installed") == true }.count == 1, "said once")

    try choose(provider, "codex")
    try check(choices.isHiddenOrHasHiddenAncestor, "Codex hides the pi-ai controls")
    print("pi-ai settings: OK (choices, browser/device/pasted/hidden/chosen answers, failure, cancel, sign-out, missing Node)")
}
