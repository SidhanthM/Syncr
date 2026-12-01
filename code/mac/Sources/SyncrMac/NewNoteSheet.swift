import AppKit
import SyncrCore

/// What the New note sheet chose (P1, without a cover or the template gallery). The last choice is the next default.
package struct NewNoteOptions: Equatable, Codable, Sendable {
    package var title = "Untitled"
    /// A named size from the core ("A4", ...) or "Custom".
    package var size = "A4"
    package var customWidthMM = 210.0, customHeightMM = 297.0
    package var landscape = false
    /// "none", "lines", "dots" or "grid".
    package var template = "none"
    /// RGB of the paper; nil is the theme's paper.
    package var paper: [UInt8]? = nil
    package var patternColour: [UInt8] = [150, 150, 150]
    package var patternOpacity = 0.5
    package init() {}

    static let customRange = 10.0...2000.0
    /// Millimetres to note units, as the core's page sizes: 1600 across A4's 210.
    static let unitsPerMM: Float = 1600 / 210

    /// The page's width and height in note units, or nil when a custom side is out of range.
    package var extent: (width: Float, height: Float)? {
        var w: Float, h: Float
        if size == "Custom" {
            guard Self.customRange.contains(customWidthMM), Self.customRange.contains(customHeightMM) else { return nil }
            w = Float(customWidthMM) * Self.unitsPerMM; h = Float(customHeightMM) * Self.unitsPerMM
        } else if let named = pageSizes().first(where: { $0.name == size }) {
            w = named.width; h = named.height
        } else { (w, h) = PageActions.a4 }
        if size != "Custom", landscape { swap(&w, &h) }
        return (w, h)
    }
    var pattern: PagePattern { switch template { case "lines": .lines; case "dots": .dots; case "grid": .grid; default: .none } }
    var paperColour: Rgba? { paper.map { Rgba(r: $0[0], g: $0[1], b: $0[2], a: 255) } }
    var ruleColour: Rgba { Rgba(r: patternColour[0], g: patternColour[1], b: patternColour[2], a: UInt8((patternOpacity * 255).rounded())) }
}

/// Size, orientation and the two sides in millimetres, shared by the New note and Page size sheets. Picking a named size writes
/// its sides into the fields; typing a side makes the size Custom; the orientation turns a named size or swaps the typed sides.
@MainActor package final class PageSizeControls: NSStackView, NSTextFieldDelegate {
    package private(set) var options: NewNoteOptions
    var onChange: ((NewNoteOptions) -> Void)?
    private let sizes = pageSizes()
    private var names: [String] { sizes.map(\.name) + ["Custom"] }
    private let sizeMenu: MenuField
    let width = SheetField(placeholder: "W", suffix: "mm", alignment: .right)
    let height = SheetField(placeholder: "H", suffix: "mm", alignment: .right)
    private let turnStrip = ChoiceStrip([.init(title: "Portrait", glyph: ChoiceStrip.pageGlyph(landscape: false)),
                                           .init(title: "Landscape", glyph: ChoiceStrip.pageGlyph(landscape: true))],
                                          segmentWidth: 30, label: "Orientation")

    package init(options: NewNoteOptions) {
        self.options = options
        sizeMenu = MenuField(sizes.map { .init(title: $0.name, detail: "\(PagePreview.mm(Double($0.mmWidth))) × \(PagePreview.mm(Double($0.mmHeight))) mm") }
                         + [.init(title: "Custom")], label: "Page size")
        super.init(frame: .zero)
        orientation = .horizontal; spacing = 8; alignment = .centerY
        let by = NSTextField(labelWithString: "×"); by.font = SheetKit.font; by.textColor = Theme.muted
        setViews([sizeMenu, width, by, height, turnStrip], in: .leading)
        setCustomSpacing(6, after: width); setCustomSpacing(6, after: by); setCustomSpacing(10, after: height)
        sizeMenu.widthAnchor.constraint(equalToConstant: 116).isActive = true
        for f in [width, height] { f.widthAnchor.constraint(equalToConstant: 72).isActive = true; f.field.delegate = self }
        width.field.setAccessibilityLabel("Width in millimetres"); height.field.setAccessibilityLabel("Height in millimetres")
        sizeMenu.onChange = { [weak self] in self?.pick($0) }
        turnStrip.onChange = { [weak self] in self?.turn(landscape: $0 == 1) }
        show()
    }
    package required init?(coder: NSCoder) { fatalError("not used") }

    private var custom: Bool { options.size == "Custom" }
    /// The two sides as shown: a named size turned to the orientation, or the typed sides.
    private var sides: (Double, Double) {
        if custom { return (options.customWidthMM, options.customHeightMM) }
        guard let s = sizes.first(where: { $0.name == options.size }) else { return (210, 297) }
        let w = Double(s.mmWidth), h = Double(s.mmHeight)
        return options.landscape ? (h, w) : (w, h)
    }
    private var isLandscape: Bool { custom ? options.customWidthMM > options.customHeightMM : options.landscape }

    private func pick(_ index: Int) {
        if names[index] == "Custom" {
            (options.customWidthMM, options.customHeightMM) = sides
        } else if custom {
            options.landscape = options.customWidthMM > options.customHeightMM
        }
        options.size = names[index]
        changed()
    }
    private func turn(landscape: Bool) {
        guard landscape != isLandscape else { return }
        if custom { (options.customWidthMM, options.customHeightMM) = (options.customHeightMM, options.customWidthMM) } else { options.landscape = landscape }
        changed()
    }
    package func controlTextDidChange(_ obj: Notification) {
        options.size = "Custom"
        options.customWidthMM = width.field.doubleValue; options.customHeightMM = height.field.doubleValue
        changed()
    }
    private func changed() { show(); onChange?(options) }

    /// The checks: pick a size by name, turn the page, or type both sides, as the controls would; and what the fields show.
    package func debugPick(_ name: String) { if let i = names.firstIndex(of: name) { pick(i) } }
    package func debugTurn(landscape: Bool) { turn(landscape: landscape) }
    package func debugType(_ w: String, _ h: String) {
        width.stringValue = w; height.stringValue = h
        controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: width.field))
    }
    package var debugFields: (String, String, Bool, Bool) { (width.stringValue, height.stringValue, turnStrip.selected == 1, width.invalid || height.invalid) }

    private func show() {
        sizeMenu.selected = names.firstIndex(of: options.size) ?? 0
        let (w, h) = sides
        if width.field.currentEditor() == nil { width.stringValue = PagePreview.mm(w) }
        if height.field.currentEditor() == nil { height.stringValue = PagePreview.mm(h) }
        width.invalid = custom && !NewNoteOptions.customRange.contains(options.customWidthMM)
        height.invalid = custom && !NewNoteOptions.customRange.contains(options.customHeightMM)
        turnStrip.selected = isLandscape ? 1 : 0
    }
}

/// The sheet that opens from the sidebar button, Cmd-N and the palette: name, size, orientation, paper, pattern and its lines,
/// beside a preview of the page on the desk.
@MainActor package final class NewNoteSheet: NSObject, NSTextFieldDelegate {
    private var options: NewNoteOptions
    private var completion: ((NewNoteOptions?) -> Void)?
    private let name = SheetField(look: .title, placeholder: "Untitled")
    private let size: PageSizeControls
    private var papers: [ColourSwatch] = [], rules: [ColourSwatch] = [], tiles: [PatternTile] = []
    private let strength = ThinSliderCell.slider(value: 0.5, min: 0.05, max: 1, label: "Line strength")
    private let lines = NSStackView()
    private let preview = PagePreview()
    private let create = SheetButton("Create", role: .primary, key: "\r")
    private var panel: NSPanel!
    private static let patterns = [("none", "Blank"), ("lines", "Lined"), ("dots", "Dotted"), ("grid", "Grid")]
    /// Paper colours offered next to the theme's own.
    static let paperColours: [[UInt8]] = [[255, 255, 255], [252, 247, 232], [255, 249, 196], [226, 236, 246], [227, 241, 228], [38, 38, 36]]
    private static let paperNames = ["White", "Cream", "Yellow", "Blue", "Green", "Charcoal"]
    static let ruleColours: [[UInt8]] = [[150, 150, 150], [90, 90, 90], [70, 120, 190], [190, 90, 80], [80, 140, 90]]
    private static let ruleNames = ["Grey", "Graphite", "Blue", "Red", "Green"]

    package init(options: NewNoteOptions, notebook: String?) {
        self.options = options
        size = PageSizeControls(options: options)
        super.init()
        build(notebook: notebook)
        sync()
    }

    /// Shows the sheet over `window`; `completion` gets the choices, or nil when cancelled.
    func present(over window: NSWindow, completion: @escaping (NewNoteOptions?) -> Void) {
        self.completion = completion
        window.beginSheet(panel)
        panel.makeFirstResponder(name.field)
        name.field.currentEditor()?.selectAll(nil)
    }

    private func build(notebook: String?) {
        let eyebrow = SheetKit.section("New note · \(notebook ?? "Inbox")")
        name.stringValue = options.title
        name.field.delegate = self
        name.field.setAccessibilityLabel("Note name")
        size.onChange = { [weak self] in
            guard let self else { return }
            options.size = $0.size; options.customWidthMM = $0.customWidthMM; options.customHeightMM = $0.customHeightMM; options.landscape = $0.landscape
            sync()
        }

        papers = [ColourSwatch(.themePaper, label: "Theme paper") { [weak self] in self?.options.paper = nil; self?.sync() }]
            + zip(Self.paperColours, Self.paperNames).map { rgb, label in ColourSwatch(.colour(rgb), label: label) { [weak self] in self?.options.paper = rgb; self?.sync() } }
        tiles = Self.patterns.map { pattern, title in PatternTile(pattern: pattern, title: title) { [weak self] in self?.options.template = pattern; self?.sync() } }
        rules = zip(Self.ruleColours, Self.ruleNames).map { rgb, label in ColourSwatch(.colour(rgb), label: label) { [weak self] in self?.options.patternColour = rgb; self?.sync() } }
        strength.target = self; strength.action = #selector(strengthMoved)

        let paperRow = row(papers, spacing: 6)
        let tileRow = row(tiles, spacing: 10)
        let ruleRow = row(rules + [strength], spacing: 6)
        ruleRow.setCustomSpacing(16, after: rules.last!)
        lines.orientation = .vertical; lines.alignment = .leading; lines.spacing = 8
        lines.setViews([SheetKit.section("Lines"), ruleRow], in: .top)

        let form = NSStackView(views: [SheetKit.section("Size"), size, SheetKit.section("Paper"), paperRow, SheetKit.section("Pattern"), tileRow, lines])
        form.orientation = .vertical; form.alignment = .leading; form.spacing = 8
        form.setCustomSpacing(22, after: size); form.setCustomSpacing(20, after: paperRow); form.setCustomSpacing(18, after: tileRow)
        preview.translatesAutoresizingMaskIntoConstraints = false
        let body = NSStackView(views: [form, preview])
        body.orientation = .horizontal; body.alignment = .top; body.spacing = 28
        NSLayoutConstraint.activate([
            preview.widthAnchor.constraint(equalToConstant: 212),
            preview.heightAnchor.constraint(equalTo: form.heightAnchor),
            ruleRow.widthAnchor.constraint(equalTo: size.widthAnchor),
        ])

        let cancel = SheetButton("Cancel", key: "\u{1b}") { [weak self] in self?.finish(nil) }
        create.run = { [weak self] in self?.accept() }
        let (surface, stack) = SheetKit.surface([eyebrow, name, body, SheetKit.footer([cancel, create])], width: 680, spacing: 6)
        stack.setCustomSpacing(26, after: name); stack.setCustomSpacing(28, after: body)
        name.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        panel = SheetKit.panel(surface)
    }

    private func row(_ views: [NSView], spacing: CGFloat) -> NSStackView {
        let r = NSStackView(views: views); r.orientation = .horizontal; r.spacing = spacing; r.alignment = .centerY
        return r
    }

    @objc private func strengthMoved() { options.patternOpacity = strength.doubleValue; preview.options = options }

    private func sync() {
        papers.enumerated().forEach { i, s in s.selected = i == 0 ? options.paper == nil : options.paper == Self.paperColours[i - 1] }
        tiles.forEach { $0.selected = $0.pattern == options.template }
        rules.enumerated().forEach { i, s in s.selected = options.patternColour == Self.ruleColours[i] }
        strength.doubleValue = options.patternOpacity
        // Blank paper keeps the lines' row in place, faded and asleep, so nothing jumps.
        let ruled = options.template != "none"
        lines.alphaValue = ruled ? 1 : 0.35
        rules.forEach { $0.isEnabled = ruled }
        strength.isEnabled = ruled
        create.isEnabled = options.extent != nil
        preview.options = options
    }

    private func accept() {
        guard options.extent != nil else { return }
        options.title = name.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if options.title.isEmpty { options.title = "Untitled" }
        finish(options)
    }
    private func finish(_ result: NewNoteOptions?) {
        panel.sheetParent?.endSheet(panel)
        let done = completion; completion = nil
        done?(result)
    }

    /// The sheet's surface, for the checks' pictures.
    package var debugSurface: NSView? { panel.contentView }
}

/// "Page size…" for the pages chosen in the thumbnails: a named size and orientation, or millimetres, with the shape beside it.
/// The content is not scaled or moved.
@MainActor package final class PageSizeSheet: NSObject {
    private var options = NewNoteOptions()
    private let size: PageSizeControls
    private let preview = PagePreview()
    private let apply = SheetButton("Set Size", role: .primary, key: "\r")
    private var panel: NSPanel!
    private var completion: (((Float, Float)?) -> Void)?

    package override init() {
        size = PageSizeControls(options: options)
        super.init()
        preview.showsPaper = false
        preview.translatesAutoresizingMaskIntoConstraints = false
        size.onChange = { [weak self] in self?.options = $0; self?.sync() }
        let cancel = SheetButton("Cancel", key: "\u{1b}") { [weak self] in self?.finish(nil) }
        apply.run = { [weak self] in if let e = self?.options.extent { self?.finish((e.width, e.height)) } }
        let note = SheetKit.text("The content is not scaled or moved.")
        let (surface, stack) = SheetKit.surface([SheetKit.heading("Page size"), note, size, preview, SheetKit.footer([cancel, apply])], width: 452, spacing: 6)
        stack.setCustomSpacing(18, after: note); stack.setCustomSpacing(16, after: size); stack.setCustomSpacing(24, after: preview)
        NSLayoutConstraint.activate([preview.widthAnchor.constraint(equalTo: stack.widthAnchor), preview.heightAnchor.constraint(equalToConstant: 196)])
        panel = SheetKit.panel(surface)
        sync()
    }
    private func sync() { preview.options = options; apply.isEnabled = options.extent != nil }

    /// Shows the sheet over `window`; `completion` gets the new width and height in note units, or nil when cancelled.
    func present(over window: NSWindow, completion: @escaping ((Float, Float)?) -> Void) {
        self.completion = completion
        window.beginSheet(panel)
    }
    private func finish(_ result: (Float, Float)?) {
        panel.sheetParent?.endSheet(panel)
        let done = completion; completion = nil
        done?(result)
    }
    package var debugSurface: NSView? { panel.contentView }
}
