import AppKit
import SyncrCore
import SyncrMacKit

/// The card layer on its own: a document editor, stored items, and no note view, window or event.
@MainActor func companionCardLayerChecks() throws {
    let editor = DocumentEditor()
    let text = "First paragraph with a claim to check.\n\nSecond paragraph.\n\nThird."
    editor.show(document: MemoryTextDocument(text), title: "Cards", width: 1600)
    let layer = CompanionCardLayer(editor: editor)
    var repositions = 0, contents = 0, asks = 0
    layer.onReposition = { repositions += 1 }
    layer.onItemsChanged = { contents += 1 }
    layer.onStreamingAskChanged = { asks += 1 }
    func item(_ id: String, _ body: CompanionBody) -> CompanionItemView {
        CompanionItemView(id: id, authorId: "a", head: EntityHead(operationId: "o", confirmedRevision: nil), tombstone: false, body: body)
    }
    let claim = text.range(of: "a claim")!, start = text[..<claim.lowerBound].utf8.count
    let items = [item("a1", .anchor(target: .text(blockId: "b", start: UInt32(start), end: UInt32(start + 7), detached: false))),
                 item("m1", .marginNote(anchorId: "a1", kind: .flag, text: "Needs a source.", reader: "Editor", state: .open, sources: []))]
    let actions = RecordingCompanionActions()
    layer.show(items: items, colour: .systemRed, controller: actions)
    try check(layer.rects.count == 1 && layer.identified.map(\.0) == ["m1"] && layer.identified[0].1 is ThreadCard, "cards: one margin card, known by its item")
    try check(repositions > 0 && contents == 1, "cards: the view is asked to place them and to take the new contents")
    try check(editor.textView.passages == [NSRange(location: text.utf16.distance(from: text.utf16.startIndex, to: claim.lowerBound), length: 7)], "cards: the passage a note answers is marked")
    // Placed by the viewport: the cards stay in canvas units inside a layer whose frame carries the view's corner and scale.
    let viewport = Viewport(left: -900, top: 100, zoom: 1.5), size = CGSize(width: 1200, height: 800)
    let visible = viewport.visibleSize(size), scale = size.width / CGFloat(visible.x)
    layer.position(viewport: viewport, visible: visible, viewSize: size, scale: scale, geometry: .legacy)
    let left = min(0, editor.columnLeft - 140 - ThreadCard.marginWidth)
    try check(layer.identified[0].1.frame == layer.rects[0] && layer.identified[0].1.bounds.size == layer.rects[0].size, "cards: a card keeps its canvas rectangle")
    try check(abs(layer.overlay.bounds.minX - left) < 0.01 && abs(layer.overlay.frame.minX - (left + 900) * scale) < 0.01 && abs(layer.overlay.frame.minY + 100 * scale) < 0.01
              && abs(layer.overlay.frame.width - layer.overlay.bounds.width * scale) < 0.01 && layer.streamOverlay.frame == layer.overlay.frame,
              "cards: the layers cover the left margin too and are placed by the viewport")
    layer.position(viewport: viewport, visible: visible, viewSize: size, scale: scale, geometry: .canvas)
    try check(layer.overlay.frame == CGRect(origin: .zero, size: size) && abs(layer.overlay.bounds.minX + 900) < 0.01 && abs(layer.overlay.bounds.minY - 100) < 0.01,
              "cards: on a canvas the layers are exactly the view")
    try check(layer.takeMoved() && !layer.takeMoved(), "cards: a move is news once")
    // The answer being written holds space under its passage, and its thread until it is cleared.
    let end = text.range(of: "Second paragraph.").map { text[..<$0.upperBound].utf16.count }!
    layer.showStreamAnswer(passageEnd: end, text: "Writing.", step: nil, thread: "q")
    try check(layer.streamingAsk == "q" && asks == 1 && layer.streamOverlay.subviews.contains { $0 is ThreadCard } && !editor.imageGaps.isEmpty, "cards: an answer opens a space under its passage")
    layer.clearStream(keepAnswer: false)
    try check(layer.streamingAsk == nil && asks == 2 && editor.imageGaps.isEmpty, "cards: clearing the stream closes it")
    layer.show(items: [], colour: .systemRed, controller: actions)
    try check(layer.rects.isEmpty && layer.takeMoved() && editor.textView.passages.isEmpty, "cards: with no items nothing is left")
    try check(actions.calls.isEmpty, "cards: showing cards asks the companion for nothing")
}
