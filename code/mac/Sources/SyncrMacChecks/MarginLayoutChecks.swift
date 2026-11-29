import Foundation
import SyncrCore

/// The shared margin vectors (`code/shared/layout/margin-v1.json`) through the Mac's adapter and the core, plus the
/// adapter's own mapping from NSRange lines to the core's offsets.
@MainActor func marginLayoutChecks() throws {
    let vectors = try sharedJSON("layout/margin-v1.json")["vectors"] as! [[String: Any]]
    try check(vectors.count >= 8, "margin vectors present")
    for v in vectors {
        let name = v["name"] as! String
        let input = try marginInput(v["input"] as! [String: Any])
        let out = layoutMargins(input: input)
        let expected = v["expected"] as! [String: Any]
        let places = expected["placements"] as! [[String: Any]]
        try check(out.placements.count == places.count, "\(name): placement count")
        for (got, want) in zip(out.placements, places) {
            let lane: MarginLane = (want["lane"] as! String) == "left" ? .left : .right
            try check(got.id == want["id"] as! String && got.lane == lane &&
                      got.x == jsonFloat(want["x"]) && got.y == jsonFloat(want["y"]) &&
                      got.width == jsonFloat(want["width"]) && got.height == jsonFloat(want["height"]),
                      "\(name): \(got.id) at \(got.x),\(got.y) \(got.width)x\(got.height)")
        }
        try check(out.bottom == jsonFloat(expected["bottom"]), "\(name): bottom")
    }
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

private func marginInput(_ j: [String: Any]) throws -> MarginInput {
    let lines = (j["lines"] as! [[String: Any]]).map { MarginLine(start: UInt32(truncating: $0["start"] as! NSNumber), end: UInt32(truncating: $0["end"] as! NSNumber), top: jsonFloat($0["top"])) }
    let items = (j["items"] as! [[String: Any]]).map { i -> MarginItem in
        let a = i["anchor"] as! [String: Any]
        let anchor: MarginAnchor
        switch a["kind"] as! String {
        case "text": anchor = .text(offset: UInt32(truncating: a["offset"] as! NSNumber))
        case "canvas": anchor = .canvas(y: jsonFloat(a["y"]))
        default: anchor = .none
        }
        return MarginItem(id: i["id"] as! String, kind: (i["kind"] as! String) == "picture" ? .picture : .note, anchor: anchor, height: jsonFloat(i["height"]))
    }
    return MarginInput(policy: (j["policy"] as! String) == "phone" ? .phone : .desktop, columnLeft: jsonFloat(j["column_left"]),
                       columnRight: jsonFloat(j["column_right"]), cardWidth: jsonFloat(j["card_width"]), gap: jsonFloat(j["gap"]),
                       laneTop: jsonFloat(j["lane_top"]), spacing: jsonFloat(j["spacing"]), defaultTop: jsonFloat(j["default_top"]), lines: lines, items: items)
}
