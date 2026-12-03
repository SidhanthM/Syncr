import Foundation

public enum PlannedAddition: Sendable, Equatable {
    case margin(span: ByteSpan, kind: String, text: String, sources: [Source])
    case canvasMargin(region: CanvasRegion, kind: String, text: String, sources: [Source])
    case picture(span: ByteSpan, title: String, svg: String)
    case reply(threadID: String, text: String, sources: [Source])
}
/// Pure final boundary before core mutations: never turn a failed quote into a guessed offset, and never let a reply create a thread.
public enum ResponsePlan {
    /// The additions a finished pass's staged items make. A `sources` item belongs to the margin note or reply before it.
    /// A region note is placed within `pageRegion`, the part of the canvas the page picture showed.
    public static func additions(_ items: [StreamItem], markdown: String, threadIDs: Set<String>, readingAlong: Bool = false, unpinnedNotes: Int = 0, pageRegion: CanvasRegion? = nil) -> [PlannedAddition] {
        var sources: [Int: [Source]] = [:]; var cited: Int?
        for (index, item) in items.enumerated() {
            switch item {
            case .margin, .canvasMargin, .reply: cited = index
            case .sources(let found): if let cited { sources[cited] = found }
            case .quiet, .picture: break
            }
        }
        var result: [PlannedAddition] = []; var margins = 0
        var room: Bool { !readingAlong || (margins == 0 && unpinnedNotes < 3) }
        for (index, item) in items.enumerated() {
            switch item {
            case .quiet, .sources: break
            case .margin(let quote, let kind, let text):
                guard room, let span = PassageFinder.find(quote, in: markdown) else { continue }
                result.append(.margin(span: span, kind: kind, text: text, sources: sources[index] ?? [])); margins += 1
            case .canvasMargin(let region, let kind, let text):
                guard room, let crop = pageRegion else { continue }
                result.append(.canvasMargin(region: CanvasRegion(x: crop.x + region.x * crop.width, y: crop.y + region.y * crop.height, width: region.width * crop.width, height: region.height * crop.height), kind: kind, text: text, sources: sources[index] ?? [])); margins += 1
            case .picture(_, let quote, let title, let svg):
                guard let span = PassageFinder.find(quote, in: markdown) else { continue }
                result.append(.picture(span: span, title: title, svg: svg))
            case .reply(let id, let text):
                guard !readingAlong, threadIDs.contains(id) else { continue }
                result.append(.reply(threadID: id, text: text, sources: sources[index] ?? []))
            }
        }
        return result
    }
}
