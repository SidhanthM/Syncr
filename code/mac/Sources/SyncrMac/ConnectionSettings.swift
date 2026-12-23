import AppKit
@preconcurrency import ApplicationServices

/// What the Connection page of Settings says and offers, taken from the link. Pure, so it is checked without a radio.
package struct ConnectionState: Equatable {
    package var enabled: Bool
    package var link: String
    package var bluetooth: BluetoothInk.State?
    package var trackpadAllowed: Bool
    package init(enabled: Bool, link: String, bluetooth: BluetoothInk.State?, trackpadAllowed: Bool) {
        self.enabled = enabled; self.link = link; self.bluetooth = bluetooth; self.trackpadAllowed = trackpadAllowed
    }

    package func detail(_ id: SettingItem.ID) -> String {
        switch id {
        case .phoneLink: link
        case .bluetoothInk: LinkController.bluetoothText(bluetooth)
        case .trackpadAccess: "macOS asks you to allow this once, for Trackpad."
        default: ""
        }
    }
    /// The row shows a button to the macOS setting that blocks it.
    package func blocked(_ id: SettingItem.ID) -> Bool {
        switch id {
        case .bluetoothInk: bluetooth == .notAllowed || bluetooth == .radioOff
        case .trackpadAccess: !trackpadAllowed
        default: false
        }
    }
}

/// The live rows of the Connection page. They change in place, so a state that moves never takes the keyboard focus.
@MainActor final class ConnectionRows {
    private struct Row { let view: NSView; let hint: NSTextField; let open: NSView; let toggle: SettingsSwitch? }
    private var rows: [SettingItem.ID: Row] = [:]
    private let link: () -> LinkController?
    private var active: NSObjectProtocol?
    /// The checks' pictures and row checks: shown in place of the link's own state.
    var shown: ConnectionState? { didSet { refresh() } }

    init(link: @escaping () -> LinkController?) {
        self.link = link
        // A permission changed in System Settings tells nobody; coming back to Syncr is when it is looked at again.
        active = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }
    isolated deinit { if let active { NotificationCenter.default.removeObserver(active) } }

    private var state: ConnectionState {
        if let shown { return shown }
        let link = link()
        return ConnectionState(enabled: link?.enabled ?? false, link: link?.connectionText ?? "This Mac cannot link a phone.",
                               bluetooth: link?.bluetooth, trackpadAllowed: AXIsProcessTrusted())
    }

    /// Whether macOS still has to allow moving the pointer, the only time its row shows.
    var blocksTrackpad: Bool { state.blocked(.trackpadAccess) }

    /// The row for `item`; nil when it is not one of these.
    func row(_ item: SettingItem, separator: Bool) -> NSView? {
        let toggle: SettingsSwitch?, pane: String
        switch item.id {
        case .phoneLink:
            toggle = SettingsSwitch(value: state.enabled, label: item.title) { [weak self] in self?.link()?.setEnabled($0) }; pane = ""
        case .bluetoothInk:
            toggle = SettingsSwitch(value: state.bluetooth != nil, label: item.title) { [weak self] in self?.link()?.setBluetooth($0) }; pane = "Privacy_Bluetooth"
        case .trackpadAccess: toggle = nil; pane = "Privacy_Accessibility"
        default: return nil
        }
        let open = SettingsButton("Open System Settings…") { [weak self] in
            let url = pane == "Privacy_Bluetooth" && self?.state.bluetooth == .radioOff ? "x-apple.systempreferences:com.apple.BluetoothSettings"
                : "x-apple.systempreferences:com.apple.preference.security?\(pane)"
            NSWorkspace.shared.open(URL(string: url)!)
        }
        open.setAccessibilityLabel("Open System Settings for \(item.title)")
        // A permission left over from an older Syncr looks on and does nothing.
        if item.id == .trackpadAccess { open.toolTip = "Turn on Syncr in the list. If it is on already, remove it with – and add Syncr again." }
        let control = NSStackView(views: [open] + (toggle.map { [$0] } ?? [])); control.spacing = 12
        control.setHuggingPriority(.required, for: .horizontal)
        let hint = SettingsUI.label("", size: 11.5, colour: Theme.muted)
        let view = SettingsUI.row(title: item.title, hint: hint, control: control, separator: separator)
        rows[item.id] = Row(view: view, hint: hint, open: open, toggle: toggle)
        refresh()
        return view
    }

    func refresh() {
        let state = state
        for (id, row) in rows {
            let text = state.detail(id)
            if row.hint.stringValue != text { row.hint.stringValue = text }
            row.open.isHidden = !state.blocked(id)
            if id == .trackpadAccess { row.view.isHidden = !state.blocked(id) }
            if let toggle = row.toggle {
                let on = id == .phoneLink ? state.enabled : state.bluetooth != nil
                if (toggle.state == .on) != on { toggle.state = on ? .on : .off }
            }
        }
    }
}
