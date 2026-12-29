import AppKit

/// Formatted text: paragraphs, lists, inline and fenced code; nothing else. An unterminated fence (still streaming) is code to
/// the end.
package enum CompanionMarkup {
    package enum Block: Equatable {
        case paragraph(String)
        case bullet(String)
        case numbered(Int, String)
        case code(language: String, text: String)
    }

    package static func blocks(_ text: String) -> [Block] {
        var out: [Block] = []
        var paragraph: [String] = []
        var code: (language: String, lines: [String])?
        func flush() {
            if !paragraph.isEmpty { out.append(.paragraph(paragraph.joined(separator: " "))); paragraph = [] }
        }
        for raw in text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
            if var open = code {
                if raw.trimmingCharacters(in: .whitespaces).hasPrefix("```") { out.append(.code(language: open.language, text: open.lines.joined(separator: "\n"))); code = nil }
                else { open.lines.append(raw); code = open }
                continue
            }
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") { flush(); code = (String(line.dropFirst(3)).trimmingCharacters(in: .whitespaces), []); continue }
            if line.isEmpty { flush(); continue }
            if let item = listItem(line) { flush(); out.append(item); continue }
            // A line indented under a list item continues it.
            if raw.hasPrefix("  "), let last = out.last {
                switch last {
                case .bullet(let t): out[out.count - 1] = .bullet(t + " " + line); continue
                case .numbered(let n, let t): out[out.count - 1] = .numbered(n, t + " " + line); continue
                default: break
                }
            }
            paragraph.append(line)
        }
        flush()
        if let open = code { out.append(.code(language: open.language, text: open.lines.joined(separator: "\n"))) }
        return out
    }

    private static func listItem(_ line: String) -> Block? {
        if line.hasPrefix("- ") || line.hasPrefix("* ") { return .bullet(String(line.dropFirst(2))) }
        var digits = ""
        for c in line { if c.isNumber, digits.count < 3 { digits.append(c) } else { break } }
        if !digits.isEmpty, let n = Int(digits) {
            let rest = line.dropFirst(digits.count)
            if rest.hasPrefix(". ") || rest.hasPrefix(") ") { return .numbered(n, String(rest.dropFirst(2))) }
        }
        return nil
    }

    package static let codeBlock = NSAttributedString.Key("syncr.codeBlock")

    /// `size` is the body size in the caller's units; code is a little smaller, in the system monospace.
    @MainActor package static func attributed(_ text: String, size: CGFloat, colour: NSColor = Paper.ink, font: NSFont? = nil) -> NSAttributedString {
        let body = font ?? Theme.serif(size)
        let mono = NSFont.monospacedSystemFont(ofSize: size * 0.86, weight: .regular)
        let out = NSMutableAttributedString()
        let gap = size * 0.55
        func paragraphStyle(indent: CGFloat = 0, hanging: CGFloat = 0, after: CGFloat, tabs: Bool = false) -> NSMutableParagraphStyle {
            let p = NSMutableParagraphStyle()
            p.firstLineHeadIndent = indent; p.headIndent = indent + hanging; p.paragraphSpacing = after; p.lineSpacing = size * 0.22
            if tabs { p.tabStops = [NSTextTab(textAlignment: .left, location: indent + hanging)]; p.defaultTabInterval = hanging }
            return p
        }
        func inline(_ s: String, _ attributes: [NSAttributedString.Key: Any]) -> NSAttributedString {
            let result = NSMutableAttributedString()
            let parts = s.components(separatedBy: "`")
            for (i, part) in parts.enumerated() where !part.isEmpty {
                // Odd parts sit between backticks; a final unmatched backtick leaves its text plain.
                if i % 2 == 1, i < parts.count - 1 {
                    var code = attributes; code[.font] = mono; code[.backgroundColor] = Paper.wash
                    result.append(NSAttributedString(string: part, attributes: code))
                } else { result.append(NSAttributedString(string: (i % 2 == 1 ? "`" : "") + part, attributes: attributes)) }
            }
            return result
        }
        let blocks = blocks(text)
        var codeID = 0
        for (index, block) in blocks.enumerated() {
            let last = index == blocks.count - 1
            switch block {
            case .paragraph(let t):
                out.append(inline(t + (last ? "" : "\n"), [.font: body, .foregroundColor: colour, .paragraphStyle: paragraphStyle(after: gap)]))
            case .bullet(let t):
                out.append(inline("•\t" + t + (last ? "" : "\n"), [.font: body, .foregroundColor: colour, .paragraphStyle: paragraphStyle(indent: size * 0.2, hanging: size * 1.0, after: gap * 0.45, tabs: true)]))
            case .numbered(let n, let t):
                out.append(inline("\(n).\t" + t + (last ? "" : "\n"), [.font: body, .foregroundColor: colour, .paragraphStyle: paragraphStyle(indent: size * 0.2, hanging: size * 1.3, after: gap * 0.45, tabs: true)]))
            case .code(let language, let t):
                codeID += 1
                let style = paragraphStyle(indent: size * 0.7, after: 0)
                style.tailIndent = -size * 0.7; style.lineSpacing = size * 0.12
                // The lines are one block: the last newline carries the spacing after it.
                let lines = t.components(separatedBy: "\n")
                // A reply's block is small, so it is highlighted in place; a huge one stays plain.
                let spans = t.utf8.count <= 16_384 ? CodeHighlight.spans(language: language, code: t) ?? [] : []
                var codeOffset = 0
                for (i, line) in lines.enumerated() {
                    let lineStart = out.length
                    let end = i == lines.count - 1
                    let p = style.mutableCopy() as! NSMutableParagraphStyle
                    if i == 0 { p.paragraphSpacingBefore = size * 0.5 }
                    if end { p.paragraphSpacing = size * 0.9 }
                    out.append(NSAttributedString(string: (line.isEmpty ? " " : line) + (end && last ? "" : "\n"), attributes: [.font: mono, .foregroundColor: colour, .paragraphStyle: p, codeBlock: codeID]))
                    let length = (line as NSString).length
                    for span in spans where Int(span.end) > codeOffset && Int(span.start) < codeOffset + length && !CodeHighlight.isPlain(span.token) {
                        let from = max(Int(span.start), codeOffset), to = min(Int(span.end), codeOffset + length)
                        let range = NSRange(location: lineStart + from - codeOffset, length: to - from)
                        out.addAttribute(.foregroundColor, value: CodeHighlight.colour(span.token), range: range)
                        if CodeColours.isItalic(span.token) { out.addAttribute(.obliqueness, value: 0.16, range: range) }
                    }
                    codeOffset += length + 1
                }
            }
        }
        // Trailing spacing is not wanted below the last block.
        return out
    }
}

/// Selectable, copyable companion text at a fixed width. Code blocks sit on a quiet rounded fill from the theme.
@MainActor package final class RichTextView: NSTextView {
    private var codePad: CGFloat = 0
    package override var isFlipped: Bool { true }
    /// An unclipped view's I-beam area reaches far past its words, over the pen on the page.
    package override func addCursorRect(_ rect: NSRect, cursor: NSCursor) {
        let shown = rect.intersection(bounds)
        // No overlap gives CGRect.null, whose infinite origin AppKit aborts on.
        if !shown.isEmpty { super.addCursorRect(shown, cursor: cursor) }
    }
    package override func mouseEntered(with event: NSEvent) { if ownsPointer(event) { super.mouseEntered(with: event) } }
    package override func mouseMoved(with event: NSEvent) { if ownsPointer(event) { super.mouseMoved(with: event) } }
    package override func cursorUpdate(with event: NSEvent) { if ownsPointer(event) { super.cursorUpdate(with: event) } }

    convenience init() {
        let storage = NSTextStorage(), manager = NSLayoutManager(), container = NSTextContainer(size: CGSize(width: 100, height: CGFloat.greatestFiniteMagnitude))
        storage.addLayoutManager(manager); manager.addTextContainer(container)
        self.init(frame: .zero, textContainer: container)
        drawsBackground = false; isEditable = false; isSelectable = true
        textContainerInset = .zero; textContainer?.lineFragmentPadding = 0
        isVerticallyResizable = false; isHorizontallyResizable = false
        textContainer?.widthTracksTextView = false
    }
    /// Lays the text out at `width` and returns the height it needs, in the units of `size`.
    @discardableResult package func show(_ text: String, size: CGFloat, width: CGFloat, colour: NSColor = Paper.ink, font: NSFont? = nil) -> CGFloat {
        codePad = size * 0.4
        textStorage?.setAttributedString(CompanionMarkup.attributed(text, size: size, colour: colour, font: font))
        textContainer?.containerSize = CGSize(width: width, height: CGFloat.greatestFiniteMagnitude)
        guard let manager = layoutManager, let container = textContainer else { return 0 }
        manager.ensureLayout(for: container)
        let height = ceil(manager.usedRect(for: container).height + codePad)
        frame = CGRect(x: frame.minX, y: frame.minY, width: width, height: height)
        needsDisplay = true
        return height
    }
    /// One rectangle per fenced block, as laid out, in this view's coordinates.
    package func codeRects() -> [CGRect] {
        guard let storage = textStorage, let manager = layoutManager, let container = textContainer else { return [] }
        var rects: [CGRect] = []
        storage.enumerateAttribute(CompanionMarkup.codeBlock, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
            guard value != nil else { return }
            let glyphs = manager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            let box = manager.boundingRect(forGlyphRange: glyphs, in: container)
            rects.append(CGRect(x: 0, y: box.minY - codePad, width: bounds.width, height: box.height + codePad * 2))
        }
        return rects
    }
    package override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        for r in codeRects() {
            let path = NSBezierPath(roundedRect: r, xRadius: codePad * 0.8, yRadius: codePad * 0.8)
            Paper.wash.setFill(); path.fill()
            Paper.hairline.setStroke(); path.lineWidth = max(0.5, codePad * 0.04); path.stroke()
        }
    }
    package override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
    package override func scrollWheel(with event: NSEvent) { nextResponder?.scrollWheel(with: event) }
}

final class FlippedView: NSView { override var isFlipped: Bool { true } }
