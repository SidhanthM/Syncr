import AppKit
import SyncrCompanion
import SyncrMacKit

/// Sign-ins that only exist here: no helper, no Keychain, no network.
final class FakeAccounts: PiAIAccounts, @unchecked Sendable {
    var offered = [PiAIProviderInfo(id: "xai", name: "xAI", oauth: "Plan sign-in", subscription: true, apiKey: "Plan key"),
                   PiAIProviderInfo(id: "keyed", name: "Keyed", apiKey: "Keyed key")]
    var listing: Error?
    /// The sign-in tasks write these off the main thread while a check reads them: every access takes the lock.
    private let lock = NSLock()
    private var _signed: [String: PiAISignInMethod] = [:], _events: AsyncStream<PiAISignInEvent>.Continuation?, _cancelled = 0, _answers: [String] = []
    var signed: [String: PiAISignInMethod] { get { lock.withLock { _signed } } set { lock.withLock { _signed = newValue } } }
    var events: AsyncStream<PiAISignInEvent>.Continuation? { get { lock.withLock { _events } } set { lock.withLock { _events = newValue } } }
    var cancelled: Int { lock.withLock { _cancelled } }
    var answers: [String] { lock.withLock { _answers } }
    func providers() async throws -> [PiAIProviderInfo] { if let listing { throw listing }; return offered }
    func signIns() throws -> [String: PiAISignInMethod] { signed }
    func signIn(provider: String, method: PiAISignInMethod) -> AsyncStream<PiAISignInEvent> {
        let (stream, continuation) = AsyncStream<PiAISignInEvent>.makeStream()
        continuation.onTermination = { [weak self] in if case .cancelled = $0 { self?.lock.withLock { self?._cancelled += 1 } } }
        events = continuation
        return stream
    }
    func answer(_ prompt: PiAIPrompt, with value: String) async { lock.withLock { _answers.append(value) } }
    func signOut(provider: String) async throws { lock.withLock { _signed[provider] = nil } }
}

@MainActor private final class FakeSource: CompanionSettingsSource {
    var preferences = CompanionPreferences()
    var readers = Reader.starters
    var settingsModels: [ProviderModel] = []
    var settingsProviderState = "Fake"
    var settingsMeter = BudgetMeter(day: BudgetMeter.dayKey())
    var refreshes = 0
    func refreshModels() { refreshes += 1 }
    func savePreferences(_ value: CompanionPreferences) { preferences = value }
    func saveReaders(_ value: [Reader]) throws {}
}

/// What the fake Claude Code reports, and how often it was asked.
private final class StatusBox: @unchecked Sendable {
    private let lock = NSLock(); private var status: ClaudeCodeStatus, count = 0
    init(_ status: ClaudeCodeStatus) { self.status = status }
    var asked: Int { lock.withLock { count } }
    func set(_ value: ClaudeCodeStatus) { lock.withLock { status = value } }
    func next() -> ClaudeCodeStatus { lock.withLock { count += 1; return status } }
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

    let accounts = FakeAccounts(), source = FakeSource()
    var opened: [URL] = []
    let pi = PiAISignInModel(accounts: accounts, open: { opened.append($0) })
    let found = StatusBox(.ready("2.1.357"))
    let settings = CompanionSettingsView(source: source, pi: pi, claudeCode: { found.next() })
    let view = NSStackView(views: [settings.providers.apiKeys, settings.providers.subscriptions, settings.providers.claudeCode])
    try check(!(try button("Connect Grok", in: view)).isEnabled, "nothing to press before the providers are known")
    settings.providers.refresh()
    try wait("the offered providers") { !pi.keyable.isEmpty }
    guard let add = descendants(view).compactMap({ $0 as? SettingsPicker }).first(where: { $0.accessibilityLabel() == "Add a provider" }) else { throw CheckFailure(description: "no way to add a key") }
    try check(add.items.map(\.title) == ["Keyed", "xAI"], "a key can be added for each: \(add.items.map(\.title))")
    try check(["ChatGPT", "GitHub Copilot", "Grok"].allSatisfy { says($0, in: view) } && !(try button("Connect ChatGPT", in: view)).isEnabled, "the three plans, the ones on offer live")

    /// Presses Connect and waits for that sign-in's stream.
    func start() throws {
        accounts.events = nil
        pi.signIn("xai", .oauth)
        try wait("the sign-in to start") { accounts.events != nil }
    }
    // A browser and device-code sign-in with a pasted code.
    try button("Connect Grok", in: view).performClick(nil)
    try wait("the sign-in to start") { accounts.events != nil }
    guard let panel = settings.providers.signInPanel, panel.contentView != nil else { throw CheckFailure(description: "no sign-in sheet") }
    try check(says("Connect Grok", in: panel.contentView!), "the sheet names what is connected")
    let page = URL(string: "https://example.org/sign-in")!, device = URL(string: "https://example.org/device")!
    accounts.events?.yield(.openURL(page, instructions: "Finish in the browser."))
    accounts.events?.yield(.deviceCode("ABCD-1234", at: device))
    accounts.events?.yield(.prompt(PiAIPrompt(signIn: 1, id: 1, kind: .manualCode, message: "Paste the code")))
    try wait("the question") { pi.flow?.prompt != nil }
    var sheet = panel.contentView!
    try check(opened == [page], "only the browser sign-in opens by itself: \(opened)")
    try check(says("ABCD-1234", in: sheet) && says(device.absoluteString, in: sheet) && says("Finish in the browser.", in: sheet), "code, link and instructions")
    func field() -> NSTextField? { shown(settings.providers.signInPanel!.contentView!).compactMap { $0 as? NSTextField }.first { $0.accessibilityLabel() == "Sign-in answer" } }
    field()?.stringValue = "half"
    accounts.events?.yield(.message("Still waiting", links: []))
    try wait("the message") { pi.flow?.notes.last == "Still waiting" }
    try check(field()?.stringValue == "half", "an update keeps a half-typed answer")
    field()?.stringValue = " the-code "
    try button("Continue", in: panel.contentView!).performClick(nil)
    try wait("the answer") { accounts.answers == ["the-code"] }
    try check(field() == nil, "the field goes once answered")
    accounts.signed = ["xai": .oauth]
    let refreshes = source.refreshes
    accounts.events?.yield(.done)
    try wait("signed in") { pi.flow == nil }
    try check(settings.providers.signInPanel == nil && pi.signIns == ["xai": .oauth] && says("Connected", in: view) && source.refreshes == refreshes + 1,
              "signed in: the sheet goes, the row shows, the models are asked for again")
    _ = try button("Disconnect Grok", in: view)

    // A typed key is secret; a question the browser answered loses its field; a failure stays until closed.
    accounts.events = nil
    guard add.accessibilityPerformPress(), let row = pickerRows(add).first(where: { $0.accessibilityLabel() == "Keyed" }) else { throw CheckFailure(description: "the providers do not open") }
    _ = row.accessibilityPerformPress()
    try wait("the key sign-in to start") { accounts.events != nil }
    try check(add.selectedID == nil && says("Add a key for Keyed", in: settings.providers.signInPanel!.contentView!), "picking a provider asks for its key")
    accounts.events?.yield(.prompt(PiAIPrompt(signIn: 2, id: 2, kind: .secret, message: "Paste the key")))
    try wait("the key question") { pi.flow?.prompt?.id == 2 }
    try check(field() is NSSecureTextField, "a key is typed hidden")
    accounts.events?.yield(.promptClosed(2))
    accounts.events?.yield(.prompt(PiAIPrompt(signIn: 2, id: 3, kind: .select, message: "How?", options: [.init(id: "device", label: "Device code")])))
    try wait("the choice") { pi.flow?.prompt?.id == 3 }
    try button("Device code", in: settings.providers.signInPanel!.contentView!).performClick(nil)
    try wait("the chosen option") { accounts.answers.last == "device" }
    accounts.events?.yield(.failed("The code expired."))
    try wait("the failure") { pi.flow?.failure != nil }
    sheet = settings.providers.signInPanel!.contentView!
    try check(says("The code expired.", in: sheet) && pi.signIns == ["xai": .oauth], "the reason is shown")
    try button("Close", in: sheet).performClick(nil)
    try check(pi.flow == nil && settings.providers.signInPanel == nil, "closed")

    // A plain question can be answered blank (Copilot asks for an Enterprise domain, blank for github.com).
    try start()
    accounts.events?.yield(.prompt(PiAIPrompt(signIn: 3, id: 4, kind: .text, message: "GitHub Enterprise URL/domain (blank for github.com)")))
    try wait("the blank question") { pi.flow?.prompt?.id == 4 }
    let answered = accounts.answers.count
    try button("Continue", in: settings.providers.signInPanel!.contentView!).performClick(nil)
    try wait("the blank answer") { accounts.answers.count == answered + 1 }
    try check(accounts.answers.last == "", "a blank answer is sent")
    try button("Cancel", in: settings.providers.signInPanel!.contentView!).performClick(nil)
    try wait("closed after the blank answer") { pi.flow == nil }

    // Cancel ends the sign-in itself, not only its sheet.
    let before = accounts.cancelled
    try start()
    accounts.events?.yield(.openURL(page, instructions: ""))
    try wait("the page") { pi.flow?.page != nil }
    try button("Cancel", in: settings.providers.signInPanel!.contentView!).performClick(nil)
    try wait("the cancel") { accounts.cancelled == before + 1 }
    try check(pi.flow == nil && settings.providers.signInPanel == nil, "cancelled")

    accounts.signed = ["xai": .oauth, "keyed": .apiKey]
    pi.refresh()
    try wait("the key's row") { shown(view).contains { ($0 as? NSButton)?.accessibilityLabel() == "Remove the Keyed key" } }
    try check(!add.items.contains { $0.id == "keyed" }, "a provider with a key is not offered again")
    let again = source.refreshes
    pi.signOut("xai")
    try wait("signed out") { pi.signIns["xai"] == nil }
    try check(!says("Connected", in: view) && source.refreshes == again + 1, "disconnected: the row offers to connect and the models are asked for again")

    // Without Node nothing is offered, and the reason is said once.
    accounts.listing = CompanionError.unavailable("Node is not installed. Providers need Node 22.19 or later.")
    pi.refresh()
    try wait("no Node") { !pi.problem.isEmpty }
    settings.update(models: [], state: pi.problem)
    try check(shown(view).filter { ($0 as? NSTextField)?.stringValue.contains("Node is not installed") == true }.count == 1 && !add.isEnabled, "the reason, said once, and nothing to add")

    // Claude Code: off it is one line; on, its version, checked when asked.
    guard let own = descendants(view).compactMap({ $0 as? SettingsSwitch }).first(where: { $0.accessibilityLabel() == "Claude Code" }) else { throw CheckFailure(description: "no Claude Code switch") }
    try check(own.state == .off && !says("Version", in: view) && found.asked == 0, "off: nothing is looked for")
    own.performClick(nil)
    try wait("the version") { says("Version 2.1.357", in: view) }
    try check(source.preferences.claudeCode, "on is kept")
    for (status, words) in [(ClaudeCodeStatus.missing, "Not found on this Mac"), (.outdated("2.1.90"), "Version 2.1.90 is too old"), (.unreadable, "could not be read")] {
        found.set(status)
        try button("Check again", in: view).performClick(nil)
        try wait(words) { says(words, in: view) }
    }
    own.performClick(nil)
    try check(!source.preferences.claudeCode && !says("Check again", in: view) && !shown(view).contains { ($0 as? NSButton)?.title == "Check again" }, "and off again")
    print("pi-ai settings: OK (keys, plans, browser/device/pasted/hidden/chosen answers, failure, cancel, disconnect, missing Node, Claude Code)")
}
