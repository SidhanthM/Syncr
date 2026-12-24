import AppKit
@preconcurrency import ApplicationServices

/// What the Phone rows of Settings and the page behind them say and offer, taken from the link. Pure, so it is checked without a radio.
package struct ConnectionState: Equatable {
    package var enabled: Bool
    package var link: String
    package var bluetooth: BluetoothInk.State?
    package var trackpadAllowed: Bool
    /// Which radios are reaching a phone now.
    package var wifi: Bool, bluetoothLive: Bool
    /// The paired phone's name; nil when none is paired.
    package var phone: String?
    package init(enabled: Bool, link: String, bluetooth: BluetoothInk.State?, trackpadAllowed: Bool, wifi: Bool = false, bluetoothLive: Bool = false, phone: String? = nil) {
        self.enabled = enabled; self.link = link; self.bluetooth = bluetooth; self.trackpadAllowed = trackpadAllowed
        self.wifi = wifi; self.bluetoothLive = bluetoothLive; self.phone = phone
    }

    package var connected: Bool { enabled && (wifi || bluetoothLive) }
    /// What the phone's own row says after its name.
    package var status: String { !enabled ? "Off" : connected ? "Connected" : "Not connected" }
    /// Nothing is paired yet and a phone could be: the one row is then the offer to pair.
    package var needsPairing: Bool { phone == nil && enabled }

    /// The line under a row's name; "" for none.
    package func detail(_ id: SettingItem.ID) -> String {
        switch id {
        case .phoneLink: link.hasPrefix("Could not start") ? link : ""
        case .bluetoothInk: blocked(id) ? LinkController.bluetoothText(bluetooth) : "Keeps ink moving when Wi-Fi stalls"
        case .trackpadAccess: blocked(id) ? "macOS asks you to allow this once, for Trackpad." : ""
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

/// The live rows of the Phone group and of the page behind the phone's row. They change in place, so a state that moves
/// never takes the keyboard focus.
@MainActor final class ConnectionRows {
    private struct Row { let hint: NSTextField; var open: SheetButton?; var toggle: SettingsSwitch?; var note: NSView? }
    private var rows: [SettingItem.ID: Row] = [:]
    private var status: (button: SheetButton, dot: ThemedView)?
    private var badges: [(name: String, picture: SettingsDrawing, label: NSTextField)] = []
    private var lines: [NSTextField] = []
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

    var state: ConnectionState {
        if let shown { return shown }
        let link = link()
        return ConnectionState(enabled: link?.enabled ?? false, link: link?.connectionText ?? "This Mac cannot link a phone.",
                               bluetooth: link?.bluetooth, trackpadAllowed: AXIsProcessTrusted(),
                               wifi: link?.radios.wifi ?? false, bluetoothLive: link?.radios.bluetooth ?? false, phone: link?.phoneName)
    }

    /// The row for `item`; nil when it is not one of these. `open` shows the page behind the phone's row, `pair` the code.
    func row(_ item: SettingItem, open: @escaping () -> Void, pair: @escaping () -> Void) -> NSView? {
        switch item.id {
        case .phone:
            guard state.phone != nil else { return nil }
            let dot = ThemedView(); dot.radius = 3.5
            dot.widthAnchor.constraint(equalToConstant: 7).isActive = true; dot.heightAnchor.constraint(equalToConstant: 7).isActive = true
            let button = SheetButton(state.status, opens: true, run: open)
            button.identifier = NSUserInterfaceItemIdentifier(item.id.rawValue)
            status = (button, dot)
            let control = NSStackView(views: [dot, button]); control.spacing = 4
            let view = SettingsUI.row(title: state.phone ?? item.title, control: control)
            refresh()
            return view
        case .pairPhone:
            guard state.phone != nil else { return nil }
            return SettingsUI.row(title: item.title, control: pairButton(pair))
        case .phoneLink, .bluetoothInk, .trackpadAccess: break
        default: return nil
        }
        let hint = SettingsUI.label("", size: 12, colour: Theme.muted)
        var row = Row(hint: hint)
        var control: [NSView] = []
        if item.id != .phoneLink {
            let pane = item.id == .bluetoothInk ? "Privacy_Bluetooth" : "Privacy_Accessibility"
            let button = SheetButton("Open System Settings…") { [weak self] in
                let url = pane == "Privacy_Bluetooth" && self?.state.bluetooth == .radioOff ? "x-apple.systempreferences:com.apple.BluetoothSettings"
                    : "x-apple.systempreferences:com.apple.preference.security?\(pane)"
                NSWorkspace.shared.open(URL(string: url)!)
            }
            button.setAccessibilityLabel("Open System Settings for \(item.title)")
            // A permission left over from an older Syncr looks on and does nothing.
            if item.id == .trackpadAccess { button.toolTip = "Turn on Syncr in the list. If it is on already, remove it with – and add Syncr again." }
            row.open = button; control.append(button)
        }
        if item.id == .trackpadAccess {
            let note = SettingsUI.label("Allowed in macOS", colour: Theme.soft)
            note.setContentHuggingPriority(.required, for: .horizontal)
            row.note = note; control.append(note)
        } else {
            let toggle = SettingsSwitch(value: item.id == .phoneLink ? state.enabled : state.bluetooth != nil, label: item.title) { [weak self] on in
                if item.id == .phoneLink { self?.link()?.setEnabled(on) } else { self?.link()?.setBluetooth(on) }
            }
            toggle.identifier = NSUserInterfaceItemIdentifier(item.id.rawValue)
            row.toggle = toggle; control.append(toggle)
        }
        let stack = NSStackView(views: control); stack.spacing = 10
        let view = SettingsUI.row(title: item.title, hint: hint, control: stack)
        rows[item.id] = row
        refresh()
        return view
    }

    /// The offer to pair: the one row while no phone is paired, and *Another phone* after.
    func pairButton(_ pair: @escaping () -> Void) -> SheetButton {
        let button = SheetButton("Pair a phone", run: pair)
        button.identifier = NSUserInterfaceItemIdentifier(SettingItem.ID.pairPhone.rawValue)
        return button
    }

    /// The page behind the phone's row: Wi-Fi and Bluetooth, large, and what each is doing.
    func page() -> NSView {
        badges = [("Wi-Fi", PenArtData.art_wifi), ("Bluetooth", PenArtData.art_bluetooth)].map { name, glyph in
            let picture = SettingsDrawing(size: 92, label: name) { SettingsDrawing.radio(glyph, connected: $1, in: $0, progress: $2) }
            return (name, picture, SettingsUI.label(name, size: 12))
        }
        let columns = badges.map { badge in
            let column = NSStackView(views: [badge.picture, badge.label]); column.orientation = .vertical; column.spacing = 6
            return column
        }
        let pair = NSStackView(views: columns); pair.spacing = 56
        lines = [SettingsUI.label(""), SettingsUI.label("", size: 12, colour: Theme.muted)]
        let stack = NSStackView(views: [pair] + lines); stack.orientation = .vertical; stack.spacing = 12
        stack.setCustomSpacing(24, after: pair)
        for line in lines { line.alignment = .center; line.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        stack.edgeInsets = NSEdgeInsets(top: 24, left: 0, bottom: 14, right: 0)
        refresh()
        return stack
    }

    func refresh() {
        let state = state
        for (badge, on) in zip(badges, [state.wifi, state.bluetoothLive]) {
            badge.picture.on = on
            badge.picture.setAccessibilityLabel("\(badge.name): \(on ? "connected" : "not connected")")
            badge.label.textColor = on ? Theme.ink : Theme.muted
        }
        for (line, text) in zip(lines, [state.link, LinkController.bluetoothText(state.bluetooth)]) { line.stringValue = text }
        if let status {
            status.button.title = state.status
            status.button.setAccessibilityLabel("\(state.phone ?? "Your phone"): \(state.status)")
            status.dot.fill = Theme.connected
            status.dot.isHidden = !state.connected
        }
        for (id, row) in rows {
            let text = state.detail(id)
            if row.hint.stringValue != text { row.hint.stringValue = text }
            row.hint.isHidden = text.isEmpty
            row.open?.isHidden = !state.blocked(id)
            row.note?.isHidden = state.blocked(id)
            if let toggle = row.toggle {
                let on = id == .phoneLink ? state.enabled : state.bluetooth != nil
                if (toggle.state == .on) != on { toggle.state = on ? .on : .off }
            }
        }
    }
}
