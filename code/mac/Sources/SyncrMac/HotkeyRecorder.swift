import AppKit

/// A local monitor consumes recording events before application menus or text views see them.
/// It exists only for the sheet's lifetime; there is no global keyboard monitoring.
@MainActor final class HotkeyRecorder: NSObject, NSWindowDelegate {
    private let panel: NSPanel
    private let store: HotkeyStore
    private let command: AppCommand
    private let preview = NSTextField(labelWithString: "")
    private let message = NSTextField(wrappingLabelWithString: "Press a shortcut. Escape cancels.")
    private let save = SheetButton("Save", key: "\r")
    private var candidate: KeyBinding?
    private var monitor: Any?
    private var focusObserver: NSObjectProtocol?
    var onFinish: (() -> Void)?

    init(command: AppCommand, store: HotkeyStore) {
        self.command = command; self.store = store
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 520, height: 260), styleMask: [.titled], backing: .buffered, defer: false)
        super.init()
        panel.title = "New shortcut"
        panel.isReleasedWhenClosed = false
        panel.backgroundColor = Theme.highest
        panel.delegate = self
        let content = ThemedView(); content.fill = Theme.highest
        let title = NSTextField(labelWithString: command.title)
        title.font = .systemFont(ofSize: 19, weight: .semibold); title.textColor = Theme.ink
        let hint = NSTextField(wrappingLabelWithString: "Hold Ctrl, Option or Command and press a key. Try another before you save, if you like.")
        hint.font = Theme.font; hint.textColor = Theme.muted
        preview.font = .systemFont(ofSize: 22, weight: .medium); preview.textColor = Theme.ink; preview.alignment = .center
        preview.setAccessibilityLabel("Keys pressed")
        message.font = Theme.font; message.textColor = Theme.muted
        save.isEnabled = false
        save.run = { [weak self] in self?.commit() }
        let cancel = SheetButton("Cancel") { [weak self] in self?.finish() }
        let buttons = NSStackView(views: [NSView(), cancel, save]); buttons.spacing = 10
        let stack = NSStackView(views: [title, hint, preview, message, buttons])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack); panel.contentView = content
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 24),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor, constant: -24),
            hint.widthAnchor.constraint(equalTo: stack.widthAnchor), message.widthAnchor.constraint(equalTo: stack.widthAnchor),
            preview.widthAnchor.constraint(equalTo: stack.widthAnchor), preview.heightAnchor.constraint(equalToConstant: 44),
            buttons.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
    }
    func show(over window: NSWindow) {
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            let handled = MainActor.assumeIsolated {
                guard let self, self.panel.isKeyWindow else { return false }
                self.record(event)
                return true
            }
            return handled ? nil : event
        }
        // Never keep swallowing shortcuts after the user switches away from Syncr.
        focusObserver = NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.finish() }
        }
        window.beginSheet(panel)
    }
    func record(_ event: NSEvent) {
        guard !event.isARepeat else { return }
        if event.keyCode == 53 { finish(); return }
        // Return is the pen line's: it saves what was pressed.
        if event.keyCode == 36, event.modifierFlags.isDisjoint(with: [.command, .control, .option, .shift]), save.isEnabled { commit(); return }
        guard let binding = KeyBinding(event: event) else { return }
        candidate = binding; preview.stringValue = binding.display
        let error = binding.validationError(for: command) ?? store.conflict(for: binding, excluding: command).map { "“\($0.title)” already uses these keys. Remove them there first." }
        message.stringValue = error ?? "Ready to save. Press another combination to change it."
        message.textColor = error == nil ? Theme.muted : Theme.needsYou
        save.isEnabled = error == nil
    }
    private func commit() {
        guard let candidate else { return }
        do { try store.set(candidate, for: command); finish() }
        catch { message.stringValue = error.localizedDescription; message.textColor = Theme.needsYou }
    }
    func finish() {
        if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
        if let focusObserver { NotificationCenter.default.removeObserver(focusObserver); self.focusObserver = nil }
        panel.sheetParent?.endSheet(panel)
        panel.orderOut(nil)
        onFinish?()
    }
}
