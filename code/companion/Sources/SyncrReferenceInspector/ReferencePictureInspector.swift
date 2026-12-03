import Foundation
import SyncrCompanion

// Fixture-only XML subset. Production must use the Rust filter/display list, never this parser.
package struct ReferencePictureInspector: PictureInspector {
    package init() {}
    package func filter(svg: String) throws -> String {
        guard svg.count <= 24000, !svg.contains("<!"), !svg.contains("script"), !svg.contains("http"), !svg.contains("style="), !svg.contains("stroke-dasharray"), !svg.contains("onload"), svg.hasPrefix("<svg"), svg.hasSuffix("</svg>") else { throw CompanionError.invalid("reference filter") }
        let root = try tree(svg)
        guard root.tag == "svg", root.attrs["viewBox"]?.hasPrefix("0 0 320 ") == true else { throw CompanionError.invalid("reference root") }
        let list = try displayList(svg: svg)
        guard !list.steps.isEmpty, list.always.count + list.steps.reduce(0, { $0 + $1.items.count }) >= 2 else { throw CompanionError.invalid("reference drawn count") }
        return svg
    }
    package func displayList(svg: String) throws -> PictureDisplayList {
        let root = try tree(svg); let dimensions = numbers(root.attrs["viewBox"] ?? "")
        guard dimensions.count == 4 else { throw CompanionError.invalid("fixture dimensions") }
        var defs: [String: XMLNode] = [:]
        func collect(_ n: XMLNode) { if let id = n.attrs["id"] { defs[id] = n }; n.children.forEach(collect) }; collect(root)
        var list = PictureDisplayList(height: dimensions[3], steps: []); var serial = 0
        func draw(_ node: XMLNode, inherited: [String: String] = [:], dx: Double = 0, dy: Double = 0, depth: Int = 0) -> [PictureDrawItem] {
            guard depth < 16 else { return [] }
            let a = inherited.merging(node.attrs, uniquingKeysWith: { _, b in b })
            func n(_ key: String, _ fallback: Double = 0) -> Double { Double(a[key] ?? "") ?? fallback }
            func p(_ x: Double, _ y: Double) -> PicturePoint { PicturePoint(x + dx, y + dy) }
            if node.tag == "defs" || node.tag == "marker" || node.tag == "title" { return [] }
            if node.tag == "use", let name = a["href"], let def = defs[String(name.dropFirst())] { return draw(def, inherited: a.filter { $0.key != "href" }, dx: dx + n("x"), dy: dy + n("y"), depth: depth + 1) }
            if node.tag == "g" || node.tag == "svg" { return node.children.flatMap { draw($0, inherited: a, dx: dx, dy: dy, depth: depth + 1) } }
            var points: [PicturePoint] = []; var text: String? = nil
            switch node.tag {
            case "text": text = node.text
            case "line": points = [p(n("x1"), n("y1")), p(n("x2"), n("y2"))]
            case "rect": let x = n("x"), y = n("y"), w = n("width"), h = n("height"); points = [p(x,y),p(x+w,y),p(x+w,y+h),p(x,y+h),p(x,y)]
            case "circle", "ellipse":
                let rx = n("r", n("rx")), ry = n("r", n("ry")); points = (0...16).map { i in let t = Double(i) * .pi / 8; return p(n("cx") + rx * cos(t), n("cy") + ry * sin(t)) }
            case "polyline", "polygon": let v = numbers(a["points"] ?? ""); for i in stride(from: 0, to: v.count - 1, by: 2) { points.append(p(v[i], v[i+1])) }; if node.tag == "polygon", let first = points.first { points.append(first) }
            case "path":
                // Fixtures use absolute M/L and a single quadratic Q only.
                let d = a["d"] ?? ""; let v = numbers(d)
                if d.contains("Q"), v.count == 6 { for i in 0...24 { let t = Double(i)/24, u = 1-t; points.append(p(u*u*v[0]+2*u*t*v[2]+t*t*v[4], u*u*v[1]+2*u*t*v[3]+t*t*v[5])) } }
                else { for i in stride(from: 0, to: max(0,v.count-1), by: 2) { points.append(p(v[i],v[i+1])) } }
            default: return []
            }
            serial += 1
            func token(_ key: String, _ fallback: String) -> String { (a[key] ?? fallback).replacingOccurrences(of: "var(--", with: "").replacingOccurrences(of: ")", with: "") }
            var drawn = [PictureDrawItem(id: "i\(serial)", points: points, text: text, x: n("x") + dx, y: n("y") + dy, fontSize: n("font-size",12), anchor: a["text-anchor"] ?? "start", stroke: token("stroke", "none"), fill: token("fill", "none"))]
            // As the core does, a marker becomes its own geometry at that end of the outline; no item carries an arrow flag.
            guard text == nil, points.count >= 2 else { return drawn }
            for (key, atStart) in [("marker-start", true), ("marker-end", false)] {
                guard let value = a[key], value.hasPrefix("url(#"), value.hasSuffix(")"), let marker = defs[String(value.dropFirst(5).dropLast())], marker.tag == "marker" else { continue }
                let end = atStart ? 0 : points.count - 1, from = points[atStart ? 0 : end - 1], to = points[atStart ? 1 : end]
                func m(_ key: String, _ fallback: Double = 0) -> Double { Double(marker.attrs[key] ?? "") ?? fallback }
                let orient = marker.attrs["orient"] ?? ""
                var angle = orient.hasPrefix("auto") ? atan2(to.y - from.y, to.x - from.x) : m("orient") * .pi / 180
                if atStart && orient == "auto-start-reverse" { angle += .pi }
                let scale = marker.attrs["markerUnits"] == "userSpaceOnUse" ? 1 : n("stroke-width", 1), box = numbers(marker.attrs["viewBox"] ?? "")
                func place(_ point: PicturePoint) -> PicturePoint {
                    var x = point.x, y = point.y
                    x -= m("refX"); y -= m("refY")
                    if box.count == 4, box[2] > 0, box[3] > 0 {
                        let w = m("markerWidth", 3), h = m("markerHeight", 3), fit = min(w / box[2], h / box[3])
                        x = (x - box[0]) * fit + (w - box[2] * fit) / 2; y = (y - box[1]) * fit + (h - box[3] * fit) / 2
                    }
                    x *= scale; y *= scale
                    return PicturePoint(points[end].x + x * cos(angle) - y * sin(angle), points[end].y + x * sin(angle) + y * cos(angle))
                }
                let style = a.filter { ["stroke", "fill", "stroke-width"].contains($0.key) }
                drawn += marker.children.flatMap { draw($0, inherited: style, depth: depth + 1) }.map { (item: PictureDrawItem) -> PictureDrawItem in var placed = item; placed.points = item.points.map(place); return placed }
            }
            return drawn
        }
        for node in root.children {
            if let step = node.attrs["data-step"].flatMap(Int.init) {
                func refs(_ name: String) -> [Int] { (node.attrs[name] ?? "").split(separator: ",").compactMap { Int($0) } }
                list.steps.append(PictureStep(number: step, caption: node.attrs["data-caption"] ?? "", items: draw(node, inherited: root.attrs), hide: refs("data-hide"), dim: refs("data-dim")))
            } else { list.always += draw(node, inherited: root.attrs) }
        }
        return list
    }
    private func numbers(_ s: String) -> [Double] {
        let regex = try! NSRegularExpression(pattern: "[-+]?[0-9]*\\.?[0-9]+")
        return regex.matches(in: s, range: NSRange(s.startIndex..., in: s)).compactMap { Range($0.range, in: s).flatMap { Double(s[$0]) } }
    }
    private func tree(_ svg: String) throws -> XMLNode {
        let parser = XMLParser(data: Data(svg.utf8)); let delegate = FixtureXML(); parser.delegate = delegate; parser.shouldResolveExternalEntities = false
        guard parser.parse(), let root = delegate.root else { throw CompanionError.invalid("fixture XML") }; return root
    }
}
private final class XMLNode {
    let tag: String; let attrs: [String: String]; var children: [XMLNode] = []; var text = ""
    init(_ tag: String, _ attrs: [String: String]) { self.tag = tag; self.attrs = attrs }
}
private final class FixtureXML: NSObject, XMLParserDelegate {
    var root: XMLNode?; var stack: [XMLNode] = []
    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
        let node = XMLNode(name, attributes); if let parent = stack.last { parent.children.append(node) } else { root = node }; stack.append(node)
    }
    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) { stack.removeLast() }
    func parser(_ parser: XMLParser, foundCharacters string: String) { stack.last?.text += string }
}
