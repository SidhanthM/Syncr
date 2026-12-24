import AppKit
@preconcurrency import ApplicationServices

/// What the Connection page of Settings says and offers, taken from the link. Pure, so it is checked without a radio.
package struct ConnectionState: Equatable {
    package var enabled: Bool
    package var link: String
    package var bluetooth: BluetoothInk.State?
    package var trackpadAllowed: Bool
    /// Which radios are reaching a phone now.
    package var wifi: Bool, bluetoothLive: Bool
    package init(enabled: Bool, link: String, bluetooth: BluetoothInk.State?, trackpadAllowed: Bool, wifi: Bool = false, bluetoothLive: Bool = false) {
        self.enabled = enabled; self.link = link; self.bluetooth = bluetooth; self.trackpadAllowed = trackpadAllowed
        self.wifi = wifi; self.bluetoothLive = bluetoothLive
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
    private var badges: [(name: String, picture: SettingsDrawing, label: NSTextField)] = []
    private var pairing: SettingsDrawing?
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
                               bluetooth: link?.bluetooth, trackpadAllowed: AXIsProcessTrusted(),
                               wifi: link?.radios.wifi ?? false, bluetoothLive: link?.radios.bluetooth ?? false)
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
        let whole = item.id == .phoneLink ? under(radioBadges(), view) : view
        rows[item.id] = Row(view: whole, hint: hint, open: open, toggle: toggle)
        refresh()
        return whole
    }

    /// The phone beside "Pair a phone": its ring closes once a phone is connected.
    func pairDrawing() -> NSView {
        let connected = state.wifi || state.bluetoothLive
        let picture = SettingsDrawing(size: 48, label: "", on: connected) { SettingsDrawing.phone(connected: $1, in: $0, progress: $2) }
        picture.setAccessibilityElement(false)
        pairing = picture
        return picture
    }

    /// Wi-Fi and Bluetooth, large, above the phone link's row.
    private func radioBadges() -> NSView {
        let state = state
        badges = [("Wi-Fi", PenArtData.art_wifi, state.wifi), ("Bluetooth", PenArtData.art_bluetooth, state.bluetoothLive)].map { name, glyph, on in
            let picture = SettingsDrawing(size: 92, label: name, on: on) { SettingsDrawing.radio(glyph, connected: $1, in: $0, progress: $2) }
            return (name, picture, SettingsUI.label(name, size: 12))
        }
        let columns = badges.map { badge in
            let column = NSStackView(views: [badge.picture, badge.label]); column.orientation = .vertical; column.spacing = 6
            return column
        }
        let pair = NSStackView(views: columns); pair.spacing = 56
        pair.translatesAutoresizingMaskIntoConstraints = false
        let box = ThemedView(); box.bottomLine = true; box.addSubview(pair)
        NSLayoutConstraint.activate([
            pair.centerXAnchor.constraint(equalTo: box.centerXAnchor),
            pair.topAnchor.constraint(equalTo: box.topAnchor, constant: 18), pair.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -14)
        ])
        return box
    }

    private func under(_ top: NSView, _ row: NSView) -> NSView {
        let stack = NSStackView(views: [top, row]); stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 0
        for view in [top, row] { view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        return stack
    }

    func refresh() {
        let state = state
        for (badge, on) in zip(badges, [state.wifi, state.bluetoothLive]) {
            badge.picture.on = on
            badge.picture.setAccessibilityLabel("\(badge.name): \(on ? "connected" : "not connected")")
            badge.label.textColor = on ? Theme.ink : Theme.muted
        }
        pairing?.on = state.wifi || state.bluetoothLive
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
