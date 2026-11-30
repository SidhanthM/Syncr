import Foundation
import SyncrCore
import SyncrMacKit

/// The adapter's own mapping from NSRange lines to the core's offsets. The shared margin vectors are run by the core.
@MainActor func marginLayoutChecks() throws {
    // The adapter: NSRange lines, notes and a picture, through the same call the note view makes.
    var margins = CompanionMarginLayout(columnLeft: 100, columnRight: 1500, width: 1000)
    margins.addNote("a", anchor: .canvas(y: 300), height: 400)
    margins.addNote("b", anchor: .canvas(y: 300), height: 200)
    margins.addNote("c", anchor: .text(offset: 10), height: 100)
    margins.addPicture("p", anchor: .none, height: 50)
    let lines = [CompanionMarginLayout.Line(range: NSRange(location: 0, length: 10), top: 260),
                 CompanionMarginLayout.Line(range: NSRange(location: 10, length: 10), top: 900)]
    let out = margins.place(lines: lines)
    let by = Dictionary(uniqueKeysWithValues: out.placements.map { ($0.id, $0) })
    try check(by["a"]?.x == -1040 && by["b"]?.x == 1640, "Annotations use both margins, including negative canvas coordinates")
    try check(by["c"]?.y == 900 && by["c"]?.lane == .right, "A text anchor attaches to the line holding its offset")
    try check(out.placements.last?.id == "p", "Pictures are placed after the notes")
}
