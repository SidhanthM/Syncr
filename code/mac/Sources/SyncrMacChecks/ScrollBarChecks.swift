import AppKit
import SyncrMacKit

/// The salmon scrollbar (scrollbar v1): where the bar is, when there is none, and when it opens and settles. The clock is passed in.
@MainActor func scrollBarChecks() throws {
    func scroll(_ top: CGFloat, content: CGFloat = 6000) -> NoteScroll { NoteScroll(top: top, maxTop: 6000, visible: 2000, content: content) }
    func thumb(_ s: NoteScroll) -> (y: CGFloat, length: CGFloat) { ScrollBarGeometry.thumb(s, track: 800) ?? (-1, -1) }
    try check(thumb(scroll(0)) == (0, 200), "scrollbar: its length is the visible share of the note, at the top")
    try check(thumb(scroll(3000)) == (300, 200) && thumb(scroll(6000)) == (600, 200), "scrollbar: its place is how far down the view is")
    try check(thumb(scroll(-50)).y == 0 && thumb(scroll(9000)).y == 600, "scrollbar: never off its track")
    try check(thumb(NoteScroll(top: 0, maxTop: 1_000_000, visible: 2000, content: 1_000_000)).length == 36, "scrollbar: at least 36 long")
    try check(ScrollBarGeometry.thumb(scroll(0, content: 2000), track: 800) == nil, "scrollbar: none on a note that fits the view")
    try check(ScrollBarGeometry.top(from: 0, dragged: 300, scroll(0), track: 800, length: 200) == 3000
        && ScrollBarGeometry.top(from: 3000, dragged: -900, scroll(0), track: 800, length: 200) == 0, "scrollbar: dragging it scrolls in proportion, held to the range")

    let size = CGSize(width: 1200, height: 800)
    var s = ScrollBarState()
    s.view(note: "a", top: 0, zoom: 1.5, size: size, at: 10)
    s.view(note: "a", top: 0, zoom: 1.5, size: size, at: 11)
    try check(!s.open && s.wake(at: 11) == nil, "scrollbar: a view that does not move does not wake it")
    s.view(note: "a", top: 100, zoom: 1.5, size: size, at: 12)
    try check(s.open && s.wake(at: 12.25) == 0.75, "scrollbar: a move opens it")
    s.tick(at: 12.9); try check(s.open, "scrollbar: still open within the second")
    s.view(note: "a", top: 200, zoom: 1.5, size: size, at: 12.9)
    s.tick(at: 13.5); try check(s.open, "scrollbar: another move starts the second again")
    s.tick(at: 13.9); try check(!s.open, "scrollbar: it settles a second after the last move")
    s.view(note: "a", top: 200, zoom: 2, size: size, at: 20)
    try check(s.open, "scrollbar: a zoom wakes it"); s.tick(at: 30)
    s.view(note: "a", top: 200, zoom: 2.4, size: CGSize(width: 1000, height: 800), at: 31)
    try check(!s.open, "scrollbar: a resize that leaves the top alone does not")
    s.view(note: "b", top: 0, zoom: 1.5, size: size, at: 32)
    try check(!s.open, "scrollbar: nor does another note")
    s.hold(true, at: 40); s.tick(at: 60)
    try check(s.open && s.wake(at: 60) == nil, "scrollbar: open while held")
    s.hold(false, at: 60); s.tick(at: 61)
    try check(!s.open, "scrollbar: and settles after the release")

    // A canvas has none; a note's range is the one its view is clamped to.
    let host = FakeViewportHost(.canvas)
    let mover = NoteViewportController(canvasSession: CanvasSession())
    mover.host = host
    try check(mover.verticalScroll(content: 100_000) == nil, "scrollbar: none on a canvas")
    host.geometry = .legacy; host.lowestInk = 9000
    mover.move(0, 1_000_000)
    let end = mover.verticalScroll(content: 9000)
    try check(end?.top == end?.maxTop && end?.maxTop == 9000, "scrollbar: at the end of the scroll the bar is at the end of its track")

    let bar = ScrollBarView(frame: NSRect(x: 0, y: 0, width: ScrollBarGeometry.trackWidth, height: 800))
    bar.update(scroll(0, content: 100), note: "a", viewport: Viewport(), size: size, at: 0)
    try check(bar.isHidden && bar.hitTest(NSPoint(x: 6, y: 10)) == nil, "scrollbar: hidden when the note fits")
    bar.update(scroll(3000), note: "a", viewport: Viewport(), size: size, at: 1)
    try check(!bar.isHidden && bar.isOpen && bar.thumbRect == CGRect(x: 0, y: 300, width: 12, height: 200), "scrollbar: shown and open after a move")
    try check(bar.hitTest(NSPoint(x: 6, y: 400)) === bar && bar.hitTest(NSPoint(x: 6, y: 100)) == nil, "scrollbar: it takes a click only on the bar")
    var dragged: CGFloat?
    bar.onDrag = { dragged = $0 }
    func mouse(_ type: NSEvent.EventType, y: CGFloat) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: bar.convert(NSPoint(x: 6, y: y), to: nil), modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
    }
    bar.mouseDown(with: mouse(.leftMouseDown, y: 400)); bar.mouseDragged(with: mouse(.leftMouseDragged, y: 500))
    try check(dragged == 4000, "scrollbar: dragging the bar down scrolls the note down (\(dragged ?? -1))")
    bar.mouseUp(with: mouse(.leftMouseUp, y: 500))
    bar.update(nil, note: "a", viewport: Viewport(), size: size, at: 2)
    try check(bar.isHidden && !bar.isOpen, "scrollbar: gone on a canvas")
}
