import AppKit
import SyncrCore

// Settings > Appearance: the grids of themes, and the editor for one of a person's own (themes-v1).

/// A small picture of a theme with its name under it: the sidebar's ground, a line in the text colour, and dots for the accent,
/// the button and the three states. The chosen one is ringed in the current theme's accent.
@MainActor package final class ThemeTile: HandButton {
    static let size = NSSize(width: 148, height: 96)
    package let theme: CoreTheme
    var chosen = false { didSet { needsDisplay = true; setAccessibilityValue(NSNumber(value: chosen ? 1 : 0)) } }
    var run: (() -> Void)?
    /// An arrow key: -1 and 1 along the row, -2 and 2 to the row above and below.
    var move: ((Int) -> Void)?

    init(_ theme: CoreTheme) {
        self.theme = theme
        super.init(frame: NSRect(origin: .zero, size: Self.size))
        title = theme.name; isBordered = false; focusRingType = .none; target = self; action = #selector(clicked)
        setAccessibilityRole(.radioButton); setAccessibilityLabel(theme.name); setAccessibilityValue(NSNumber(value: 0))
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    @objc private func clicked() { run?() }
    package override var isFlipped: Bool { true }
    package override var acceptsFirstResponder: Bool { true }
    package override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 123: move?(-1)
        case 124: move?(1)
        case 126: move?(-2)
        case 125: move?(2)
        case 36, 76, 49: performClick(nil)
        default: super.keyDown(with: event)
        }
    }
    package override func draw(_ dirtyRect: NSRect) {
        let palette = themePalette(theme: theme)
        let box = NSRect(x: 4, y: 4, width: bounds.width - 8, height: 64)
        let ground = NSBezierPath(roundedRect: box, xRadius: 8, yRadius: 8)
        NSColor(argb: palette.sidebar).setFill(); ground.fill()
        NSColor(argb: palette.hairlineStrong).setStroke(); ground.stroke()
        NSColor(argb: palette.text).setFill()
        NSBezierPath(roundedRect: NSRect(x: box.minX + 12, y: box.minY + 17, width: box.width * 0.55, height: 4), xRadius: 2, yRadius: 2).fill()
        for (i, colour) in [palette.accent, palette.button, palette.connected, palette.needsYou, palette.disconnected].enumerated() {
            NSColor(argb: colour).setFill()
            NSBezierPath(ovalIn: NSRect(x: box.minX + 12 + CGFloat(i) * 17, y: box.maxY - 23, width: 10, height: 10)).fill()
        }
        if chosen {
            let ring = NSBezierPath(roundedRect: box.insetBy(dx: -2.5, dy: -2.5), xRadius: 10, yRadius: 10)
            Theme.accent.setStroke(); ring.lineWidth = 2; ring.stroke()
        }
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center; paragraph.lineBreakMode = .byTruncatingTail
        // The keyboard's place is under the name, so it never looks like the choice.
        if window?.firstResponder === self {
            Theme.ink.setFill()
            NSBezierPath(roundedRect: NSRect(x: bounds.midX - 14, y: bounds.maxY - 3, width: 28, height: 2), xRadius: 1, yRadius: 1).fill()
        }
        (theme.name as NSString).draw(in: NSRect(x: 4, y: box.maxY + 7, width: box.width, height: 17),
                                      withAttributes: [.font: Theme.font, .foregroundColor: chosen ? Theme.ink : Theme.muted, .paragraphStyle: paragraph])
    }
}

/// One kind's themes, wrapped to the width. One stop for Tab; the arrows move within it, Enter or Space chooses.
@MainActor package final class ThemeGrid: NSView {
    package let tiles: [ThemeTile]
    private var columns = 1
    private var height: NSLayoutConstraint!
    private static let gap: CGFloat = 8

    init(_ themes: [CoreTheme], chosen: String, label: String, choose: @escaping (CoreTheme) -> Void) {
        tiles = themes.map(ThemeTile.init)
        super.init(frame: .zero)
        height = heightAnchor.constraint(equalToConstant: ThemeTile.size.height)
        height.isActive = true
        for (i, tile) in tiles.enumerated() {
            tile.chosen = tile.theme.id == chosen
            tile.run = { choose(tile.theme) }
            tile.move = { [weak self] step in self?.move(from: i, step) }
            addSubview(tile)
        }
        setAccessibilityElement(true); setAccessibilityRole(.radioGroup); setAccessibilityLabel(label)
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    package override var isFlipped: Bool { true }
    package override func layout() {
        super.layout()
        columns = max(1, Int((bounds.width + Self.gap) / (ThemeTile.size.width + Self.gap)))
        for (i, tile) in tiles.enumerated() {
            tile.setFrameOrigin(NSPoint(x: CGFloat(i % columns) * (ThemeTile.size.width + Self.gap), y: CGFloat(i / columns) * (ThemeTile.size.height + Self.gap)))
        }
        let rows = CGFloat((tiles.count + columns - 1) / columns)
        let wanted = rows * ThemeTile.size.height + max(0, rows - 1) * Self.gap
        if height.constant != wanted { height.constant = wanted }
    }
    private func move(from index: Int, _ step: Int) {
        let to = index + (abs(step) == 2 ? step.signum() * columns : step)
        guard tiles.indices.contains(to) else { return }
        window?.makeFirstResponder(tiles[to])
        tiles[to].scrollToVisible(tiles[to].bounds)
    }
    /// Where Tab lands: the tile that has the keys, else the chosen one.
    var tabStop: ThemeTile? { tiles.first { $0 === window?.firstResponder } ?? tiles.first(where: \.chosen) ?? tiles.first }
}

private final class ThemeSwatch: NSView {
    var argb: UInt32 { didSet { needsDisplay = true } }
    init(_ argb: UInt32) {
        self.argb = argb
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: 26).isActive = true; heightAnchor.constraint(equalToConstant: 26).isActive = true
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6)
        NSColor(argb: argb).setFill(); shape.fill()
        Theme.hairlineStrong.setStroke(); shape.stroke()
    }
}

/// One of the ten colours in the editor: a swatch, its name, and its hex code. A click anywhere on it goes to the code.
@MainActor private final class ThemeColourRow: HandView {
    let row: SyncrCore.ThemeColourRow
    let field = NSTextField(), swatch: ThemeSwatch
    let box: SettingsFieldBox
    var lit = false { didSet { if lit != oldValue { needsDisplay = true } } }

    init(_ row: SyncrCore.ThemeColourRow, argb: UInt32) {
        self.row = row; swatch = ThemeSwatch(argb); box = SettingsFieldBox(field, height: 28)
        super.init(frame: .zero)
        let name = SettingsUI.label(row.title, size: 12.5, weight: .medium)
        field.stringValue = colourHex(argb: argb); field.setAccessibilityLabel("\(row.title) colour, hex code")
        toolTip = row.detail
        for view in [swatch, name, box] as [NSView] { view.translatesAutoresizingMaskIntoConstraints = false; addSubview(view) }
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 40),
            swatch.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10), swatch.centerYAnchor.constraint(equalTo: centerYAnchor),
            name.leadingAnchor.constraint(equalTo: swatch.trailingAnchor, constant: 10), name.centerYAnchor.constraint(equalTo: centerYAnchor),
            name.trailingAnchor.constraint(lessThanOrEqualTo: box.leadingAnchor, constant: -8),
            box.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8), box.centerYAnchor.constraint(equalTo: centerYAnchor), box.widthAnchor.constraint(equalToConstant: 92)
        ])
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    override func mouseDown(with event: NSEvent) { window?.makeFirstResponder(field) }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
    override func draw(_ dirtyRect: NSRect) {
        guard lit else { return }
        Theme.selected.setFill(); NSBezierPath(roundedRect: bounds.insetBy(dx: 3, dy: 2), xRadius: 8, yRadius: 8).fill()
    }
}

/// The ten colours beside the preview, or under it where the panel is narrow.
@MainActor private final class ThemeWorkbench: NSView {
    private let list: NSView, side: NSView
    private var beside: [NSLayoutConstraint] = [], stacked: [NSLayoutConstraint] = []
    init(list: NSView, side: NSView) {
        self.list = list; self.side = side
        super.init(frame: .zero)
        for view in [list, side] { view.translatesAutoresizingMaskIntoConstraints = false; addSubview(view) }
        NSLayoutConstraint.activate([list.leadingAnchor.constraint(equalTo: leadingAnchor), side.trailingAnchor.constraint(equalTo: trailingAnchor),
                                     side.topAnchor.constraint(equalTo: topAnchor)])
        beside = [list.topAnchor.constraint(equalTo: topAnchor), list.widthAnchor.constraint(equalToConstant: 292),
                  side.leadingAnchor.constraint(equalTo: list.trailingAnchor, constant: 18),
                  list.bottomAnchor.constraint(equalTo: bottomAnchor), side.bottomAnchor.constraint(equalTo: bottomAnchor)]
        stacked = [side.leadingAnchor.constraint(equalTo: leadingAnchor), list.topAnchor.constraint(equalTo: side.bottomAnchor, constant: 14),
                   list.trailingAnchor.constraint(equalTo: trailingAnchor), list.bottomAnchor.constraint(equalTo: bottomAnchor), side.heightAnchor.constraint(equalToConstant: 330)]
        NSLayoutConstraint.activate(beside)
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    override func setFrameSize(_ size: NSSize) {
        super.setFrameSize(size)
        // After this layout pass: constraints swapped within it leave what is above and below where it was.
        if size.width > 0, (size.width >= 640) != beside[0].isActive { DispatchQueue.main.async { [weak self] in self?.arrange() } }
    }
    private func arrange() {
        let wide = bounds.width >= 640
        guard wide != beside[0].isActive else { return }
        NSLayoutConstraint.deactivate(wide ? stacked : beside); NSLayoutConstraint.activate(wide ? beside : stacked)
    }
}

/// One of a person's own themes: its name, dark or light, and the ten colours by hex code beside a preview of what each one colours.
/// A valid code applies and saves at once; an invalid one marks its field and changes nothing.
@MainActor package final class ThemeEditor: NSStackView, NSTextFieldDelegate {
    private let store: ThemeStore
    package private(set) var theme: CoreTheme
    private var rows: [ThemeColourRow] = []
    package let preview: ThemePreview
    private let caption = SettingsUI.label("", size: 11.5, colour: Theme.muted)
    private let name = NSTextField()
    private let warnings = SettingsUI.label("", size: 11.5, colour: Theme.muted)
    private let failure = SettingsUI.label("", size: 11.5, colour: Theme.needsYou)
    private var focusWatch: NSKeyValueObservation?

    /// `rekind`: Dark or Light changed. `done` and `remove` are the two ways out.
    init(_ theme: CoreTheme, store: ThemeStore, pasteboard: NSPasteboard, rekind: @escaping () -> Void, remove: @escaping () -> Void, done: @escaping () -> Void) {
        self.theme = theme; self.store = store; preview = ThemePreview(theme)
        super.init(frame: .zero)
        orientation = .vertical; alignment = .leading; spacing = 14

        name.stringValue = theme.name; name.delegate = self; name.setAccessibilityLabel("Theme name")
        let nameBox = SettingsFieldBox(name)
        nameBox.widthAnchor.constraint(equalToConstant: 220).isActive = true
        let kind = SettingsSegments(titles: ["Dark", "Light"], selected: theme.dark ? 0 : 1, label: "Dark or light") { [weak self] index in
            guard let self else { return }
            var next = self.theme; next.dark = index == 0
            self.keep(next) { try self.store.choose($0) }
            rekind()
        }
        add(SettingsCard(rows: [
            SettingsUI.row(title: "Name", detail: "What it is called in the grid.", control: nameBox, separator: true),
            SettingsUI.row(title: "Dark or light", detail: "The grid it is in. The page follows it.", control: kind, separator: false),
        ]))

        rows = themeColourRows().map { row in
            let made = ThemeColourRow(row, argb: themeColour(theme: theme, colour: row.colour))
            made.field.delegate = self
            return made
        }
        preview.onPick = { [weak self] colour in self?.go(to: colour) }
        let side = NSStackView(views: [preview, caption]); side.orientation = .vertical; side.alignment = .leading; side.spacing = 8
        for view in [preview, caption] as [NSView] { view.widthAnchor.constraint(equalTo: side.widthAnchor).isActive = true }
        caption.heightAnchor.constraint(equalToConstant: 32).isActive = true
        add(ThemeWorkbench(list: SettingsCard(rows: rows), side: side))

        add(warnings); add(failure)
        let copy = SettingsButton("Copy theme") { [weak self] in
            guard let self, let text = try? themeToText(theme: self.theme) else { return }
            pasteboard.clearContents(); pasteboard.setString(text, forType: .string)
        }
        let delete = SettingsButton("Delete…", deletes: true, run: remove)
        let spacer = NSView(); spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let foot = NSStackView(views: [copy, delete, spacer, SheetButton("Done", role: .primary, run: done)]); foot.spacing = 10
        add(foot)
        failure.isHidden = true
        warn(); light(nil)
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    private func add(_ view: NSView) {
        addArrangedSubview(view)
        view.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
    }

    /// The colour whose field has the keys is the one the preview shows.
    package override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        focusWatch = window?.observe(\.firstResponder) { [weak self] _, _ in
            // The field editor is in place only after the change.
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.followFocus() } }
        }
    }
    private func followFocus() {
        let first = window?.firstResponder, held = (first as? NSTextView)?.delegate as? NSTextField ?? first as? NSTextField
        light(rows.first { $0.field === held }?.row.colour)
    }
    private func light(_ colour: ThemeColour?) {
        preview.lit = colour
        for row in rows { row.lit = row.row.colour == colour }
        let row = rows.first { $0.row.colour == colour }?.row
        caption.stringValue = row.map { "\($0.title): \($0.detail)" } ?? "Choose a colour to see where it is used, or click a part of the picture to go to its colour."
    }
    private func go(to colour: ThemeColour) {
        guard let row = rows.first(where: { $0.row.colour == colour }) else { return }
        window?.makeFirstResponder(row.field)
        row.scrollToVisible(row.bounds)
        light(colour)
    }

    private func warn() {
        warnings.stringValue = themeWarnings(theme: theme).map(\.message).joined(separator: " ")
        warnings.isHidden = warnings.stringValue.isEmpty
    }

    /// Saves `next` and draws the app in it; a failed write says so and keeps what was there.
    private func keep(_ next: CoreTheme, then: (CoreTheme) throws -> Void) {
        do {
            theme = try store.save(next)
            try then(theme)
            failure.isHidden = true
        } catch { failure.stringValue = ThemeStore.message(error); failure.isHidden = false }
        preview.theme = theme
        warn()
    }

    package func controlTextDidChange(_ note: Notification) {
        guard let field = note.object as? NSTextField else { return }
        if field === name {
            var next = theme; next.name = name.stringValue
            keep(next) { _ in }
        } else if let row = rows.first(where: { $0.field === field }) {
            let parsed = parseColourHex(text: field.stringValue)
            row.box.invalid = parsed == nil
            field.setAccessibilityHelp(parsed == nil ? "Not a hex code like #d39999. The colour is unchanged." : nil)
            guard let parsed else { return }
            keep(themeWithColour(theme: theme, colour: row.row.colour, argb: parsed)) { _ in store.apply() }
            row.swatch.argb = themeColour(theme: theme, colour: row.row.colour)
        }
    }
}
