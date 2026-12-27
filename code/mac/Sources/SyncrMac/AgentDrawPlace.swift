import Foundation
import SyncrCore
import SyncrCompanion

// Drawing from the terminal, as far as plain values go: where a drawing goes, what is in the picture and which drawings may
// be changed.

/// What the place of a drawing is decided from. Rects are canvas units as shown; offsets in `text` are UTF-8 bytes.
package struct DrawFacts {
    /// The note's title as it goes out.
    package var title = "That note"
    package var canvas = false, onScreen = true
    package var text = ""
    package var selected: ByteSpan?
    /// Text boxes, as shown.
    package var boxes: [(text: String, rect: CGRect)] = []
    /// All of the note's handwriting; nil when it has none.
    package var ink: CGRect?
    package var view = CGRect.zero
    /// Off screen: some handwriting has no home.
    package var loose = false
    /// Every live pinned drawing; off screen only their number counts, text boxes among them.
    package var pinned: [CGRect] = []
    /// The bottom of each line of `text` as shown; empty off screen.
    package var bottoms: [CGFloat] = []
    /// The text column.
    package var column: ClosedRange<CGFloat> = 100...1500
    package var lineHeight: CGFloat = 67
    package init() {}
}

package enum DrawPlace: Equatable {
    /// What `draw` named.
    package enum Target: Equatable {
        case none
        case under(String)
        /// The numbered handwriting: its box (nil: it is gone) and a byte of the paragraph it belongs to (nil: none).
        case ink(box: CGRect?, at: Int?)
        /// `instead_of`: where a free drawing stands; nil for one that hangs under words.
        case change(free: CGRect?)
    }
    /// Under the paragraph that ends these words.
    case hang(ByteSpan)
    /// The drawing keeps its anchor.
    case keep
    /// At the clear place nearest `near` (empty: centred on it, else directly below it), not above `top`.
    case free(near: CGRect, top: CGFloat?)
    case refused(String)

    /// The room left round a free drawing, and the least its card under it is: its width, and the height kept for it.
    package static let gap: CGFloat = 40, cardWidth: CGFloat = 600, cardHeight: CGFloat = 180
    /// A free drawing in a note stays in the phone's column, below the title.
    package static let phone: ClosedRange<CGFloat> = 100...1500, top: CGFloat = 260
    package static let inkGone = "That handwriting is gone. Call read_note with to_draw again."
    package static let notThere = "Those words are not in the note."

    package static func of(_ target: Target, _ f: DrawFacts) -> DrawPlace {
        let openFirst = DrawPlace.refused("Open \(f.title) in Syncr first.")
        // Where things stand is not known for a note off screen.
        let unknown = !f.onScreen && (f.loose || !f.pinned.isEmpty)
        // A sliver above a place: "directly below it" is that place.
        func at(_ x: CGFloat, _ y: CGFloat) -> CGRect { CGRect(x: x, y: y - gap - 1, width: 1, height: 1) }
        if case .change(let free) = target {
            guard let free else { return unknown ? openFirst : .keep }
            return f.onScreen ? .free(near: at(free.minX, free.minY), top: f.canvas ? nil : top) : openFirst
        }
        func words(_ words: String, in found: Int) -> DrawPlace { .refused(found == 0 ? notThere : "Those words are there \(found) times. Give more of them.") }
        if !f.canvas, f.text.contains(where: { !$0.isWhitespace }) {
            var lines: [ByteSpan] = [], start = 0
            for line in f.text.split(separator: "\n", omittingEmptySubsequences: false) { lines.append(ByteSpan(start: start, end: start + line.utf8.count)); start += line.utf8.count + 1 }
            func line(_ byte: Int) -> Int { lines.lastIndex { $0.start <= byte } ?? 0 }
            let span: ByteSpan
            switch target {
            case .under(let asked):
                let found = occurrences(asked, in: f.text)
                guard found.count == 1 else { return words(asked, in: found.count) }
                span = found[0]
            case .ink(let box, let byte):
                guard box != nil else { return .refused(inkGone) }
                guard let byte else { return .refused("That handwriting belongs to no paragraph. Use under, with words of the note.") }
                span = lines[line(byte)]
            default:
                let bytes = Array(f.text.utf8)
                let last = lines.last { String(decoding: bytes[$0.start..<$0.end], as: UTF8.self).contains { !$0.isWhitespace } }
                guard let chosen = f.selected ?? last else { return .refused(notThere) }
                span = chosen
            }
            if unknown { return openFirst }
            // Room opened above a pinned drawing or a text box would push words onto it: the new one goes free, below.
            let i = line(max(span.start, span.end - 1))
            if i < f.bottoms.count {
                let bottom = f.bottoms[i]
                if (f.pinned + f.boxes.map(\.rect)).contains(where: { $0.maxY > bottom && $0.maxX > f.column.lowerBound && $0.minX < f.column.upperBound }) {
                    return .free(near: at(phone.lowerBound, bottom + gap), top: bottom)
                }
            }
            return .hang(span)
        }
        guard f.onScreen else { return openFirst }
        let near: CGRect
        switch target {
        case .ink(let box, _):
            guard let box else { return .refused(inkGone) }
            near = box
        case .under(let asked):
            let found = f.canvas ? f.boxes.flatMap { box in occurrences(asked, in: box.text).map { _ in box.rect } } : []
            guard found.count == 1 else { return words(asked, in: found.count) }
            near = found[0]
        default:
            if f.canvas { near = CGRect(x: f.view.midX, y: f.view.midY, width: 0, height: 0) }
            else { near = f.ink ?? at(phone.lowerBound, top + 4 * f.lineHeight) }
        }
        return .free(near: near, top: f.canvas ? nil : top)
    }

    /// Where the ink of a drawing hung under the paragraph ending at byte `end` must not be: the strokes that do not move
    /// when room opens there. Those are ink with no home, ink of the paragraphs above, and marks on its own words; ink in its
    /// own room and below goes down with the text.
    package static func stays(_ strokes: [(id: String?, box: CGRect)], ties: [InkTie], text: String, end: Int) -> [CGRect] {
        let bytes = Array(text.utf8)
        func paragraph(_ byte: Int) -> Int { bytes.prefix(max(0, byte)).reduce(0) { $1 == 10 ? $0 + 1 : $0 } }
        let own = paragraph(end)
        let homes = Dictionary(ties.map { ($0.stroke, $0) }, uniquingKeysWith: { a, _ in a })
        return strokes.filter { stroke in
            guard let tie = stroke.id.flatMap({ homes[$0] }) else { return true }
            let at = paragraph(Int(tie.at))
            return at < own || at == own && tie.room == nil
        }.map(\.box)
    }

    /// How far down the ink `box` of a hung drawing goes until it is clear of `stays`: never up, never sideways.
    package static func shift(_ box: CGRect, past stays: [CGRect]) throws -> CGFloat {
        guard !stays.isEmpty else { return 0 }
        let near = SketchRect(CGRect(x: box.minX, y: box.minY - gap - 1, width: 1, height: 1))
        let spot = try clearSpot(input: ClearSpotInput(width: Float(box.width), height: Float(box.height), near: near, taken: stays.map { SketchRect($0) },
                                                       gap: Float(gap), left: Float(box.minX), right: Float(box.maxX + 1), top: Float(box.minY)))
        return max(0, CGFloat(spot.y) - box.minY)
    }

    /// Every place `words` stand in `text`, as Sketch finds them.
    package static func occurrences(_ words: String, in text: String) -> [ByteSpan] {
        var found: [ByteSpan] = [], base = 0, rest = text
        while let span = PassageFinder.find(words, in: rest), span.end > 0 {
            found.append(ByteSpan(start: base + span.start, end: base + span.end))
            base += span.end
            rest = String(decoding: Array(text.utf8)[base...], as: UTF8.self)
        }
        return found
    }
}

package enum DrawRead {
    /// The longest side of the crop, in canvas units, and of its picture, in pixels: a number is then never under 16 px.
    package static let mostUnits: CGFloat = 3000, mostPixels: CGFloat = 1536
    /// Round ink, the room its number may take.
    private static let tagRoom: CGFloat = 120

    /// What the numbered picture shows: the part on screen, grown to the ink that crosses its edge; with no ink in view, round
    /// the newest. `ink`: every stroke's box, newest last. Nil with none.
    package static func crop(view: CGRect, ink: [CGRect]) -> CGRect? {
        guard let newest = ink.last else { return nil }
        var window = view
        if !ink.contains(where: { $0.intersects(window) }) {
            let size = CGSize(width: min(view.width, mostUnits), height: min(view.height, mostUnits))
            window = CGRect(x: newest.midX - size.width / 2, y: newest.midY - size.height / 2, width: size.width, height: size.height)
        }
        let seen = ink.filter { $0.intersects(window) }.reduce(CGRect.null) { $0.union($1) }
        var crop = window.union(seen.insetBy(dx: -tagRoom, dy: -tagRoom))
        // Too much: what is kept is centred on the ink seen.
        let middle = seen.intersection(window)
        let centre = middle.isNull ? CGPoint(x: newest.midX, y: newest.midY) : CGPoint(x: middle.midX, y: middle.midY)
        if crop.width > mostUnits { crop = CGRect(x: centre.x - mostUnits / 2, y: crop.minY, width: mostUnits, height: crop.height) }
        if crop.height > mostUnits { crop = CGRect(x: crop.minX, y: centre.y - mostUnits / 2, width: crop.width, height: mostUnits) }
        return crop
    }

    /// The drawings a session may change: made by this Mac's companion (`mine`), not edited by the person, not red marks.
    package static func changeable(_ items: [CompanionItemView], mine: String, standsFree: (CompanionBody) -> Bool) -> [CompanionItemView] {
        items.filter { item in
            guard !item.tombstone, item.authorId == mine, case .sketch(_, _, _, _, _, let pinned, let edits) = item.body else { return false }
            return edits.isEmpty && (!pinned || standsFree(item.body))
        }.sorted { $0.id < $1.id }
    }

    /// What `read_note` with `to_draw` puts between the fences.
    package static func words(title: String, text: String, canvas: Bool, boxes: [String], selected: String?,
                              ink: [(number: UInt32, box: CGRect, words: String?)], drawings: [(id: String, lines: String)]) -> String {
        var out = "Title: \(title)\n\n" + (!text.isEmpty ? text : canvas && !boxes.isEmpty ? "" : "(no typed text)")
        if canvas, !boxes.isEmpty { out += "\nText boxes:\n" + boxes.map { "- \($0)" }.joined(separator: "\n") }
        if let selected { out += "\n\nSelected in Syncr: \(selected)" }
        if !ink.isEmpty {
            out += "\n\nHandwriting in the picture, by number (width by height in page units):\n" + ink.map { entry in
                let size = "\(entry.number): \(Int(entry.box.width.rounded())) by \(Int(entry.box.height.rounded()))"
                guard let words = entry.words else { return size }
                return size + ", by the words “\(words.prefix(60))”"
            }.joined(separator: "\n")
        }
        if !drawings.isEmpty {
            out += "\n\nDrawings that may be changed. To change one, give its id as instead_of with ALL the lines of the new drawing, keeping what still fits as it is:\n" + drawings.map { "\($0.id):\n\($0.lines.trimmingCharacters(in: .newlines))" }.joined(separator: "\n\n")
        }
        return out
    }
}
