import AppKit
import SyncrCore
import SyncrMacKit

// The Mac's side of the phone's pad, through the link controller with a welcomed session and no socket: what each of the phone's pad
// messages does to the view, to the pen frame and to what the phone is told.

@MainActor func padThroughControllerChecks() throws {
    let rig = try InkRig(dir: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), debug: false)
    var view = CGRect(x: 0, y: 1000, width: 2000, height: 1200)
    var did: [String] = []
    var shownFrame: CGRect?
    rig.live.visibleRect = { view }
    rig.live.scrollBy = { dx, dy in did.append("scroll \(Int(dx.rounded())),\(Int(dy.rounded()))"); view = view.offsetBy(dx: dx, dy: dy) }
    rig.live.showPadFrame = { shownFrame = $0 }
    rig.live.pageBottom = { 3000 }
    let link = LinkController(model: rig.model, workspace: rig.workspace, live: rig.live, options: .init(port: nil, loopbackOnly: true, advertise: false))
    link.publisher.minIntervalMs = 0
    var paths: [PadPath] = [], histories: [Bool] = [], statuses = 0
    link.onPadPath = { paths.append($0) }
    link.onPadHistory = { histories.append($0) }
    link.onStatus = { statuses += 1 }
    let phone = SessionRig()
    try phone.welcome()
    link.handle(.welcomed(phone.session))
    func send(_ message: LinkMessage) { link.handle(.message(phone.session, message)) }
    var target: TargetInfo? {
        for c in phone.controls.reversed() { if case .target(let info) = c { return info } }
        return nil
    }
    let path = PadPath(kind: .erase, id: "P1", note: "N1", sheet: "S1", pts: [1, 2], phase: .begin)

    try check(!link.padOn && !link.toolsOn && link.padMode == nil, "pad: nothing before the phone's pad is on")
    send(.path(path)); send(.history(redo: true))
    try check(paths.isEmpty && histories.isEmpty && did.isEmpty, "pad: with the pad off nothing the pad sends does anything")
    // On, with no note open: one is made. No padmode yet: no frame, no additions.
    try check(rig.workspace.active == nil, "pad: no note open")
    let before = statuses
    send(.pad(on: true))
    try check(link.padOn && link.toolsOn && rig.workspace.active != nil && statuses > before, "pad: turning it on opens a note to write in")
    try rig.model.open(id: rig.workspace.active!)
    link.stateChanged()
    try check(target?.note == rig.workspace.active && target?.writable == true && target?.frameRect == nil && target?.viewRect == nil, "pad: a pad that said no padmode gets no pad additions")
    try check(link.padFrame == nil && shownFrame == nil, "pad: and no frame")
    // Local: a pen frame, drawn on the Mac and told to the phone with the view and the page's end.
    send(.padMode(local: true, aspect: 2))
    guard let frame = link.padFrame?.rect(in: view) else { throw CheckFailure(description: "pad: Local mode has a frame") }
    try check(link.padMode?.local == true && link.padMode?.aspect == 2 && abs(frame.width / frame.height - 2) < 0.01 && view.contains(frame), "pad: the frame has the pad's shape, in view")
    try check(shownFrame == frame && target?.frameRect == frame && target?.viewRect == view && target?.pageHeight == 3000 + Double(view.height), "pad: the frame, the view and the page's end go out")
    // The first ask after the pad opens is a reconnect's, for where the frame last was: it takes the size and leaves the place and the view.
    did = []
    send(.frame(rect: WireRect(x: 5000, y: 9000, w: 600, h: 300)))
    let first = link.padFrame?.rect(in: view) ?? .zero
    try check(did.isEmpty && first.width == 600 && first.midX == frame.midX && first.midY == frame.midY, "pad: the first ask keeps the place and does not move the view (\(did), \(first))")
    // A frame the phone moved past the view's edge scrolls the view to it.
    did = []
    let wanted = CGRect(x: 600, y: 2400, width: 400, height: 200)
    send(.frame(rect: WireRect(x: Double(wanted.minX), y: Double(wanted.minY), w: Double(wanted.width), h: Double(wanted.height))))
    let moved = link.padFrame?.rect(in: view) ?? .zero
    try check(did.count == 1 && did[0].hasPrefix("scroll ") && view.contains(moved) && shownFrame == moved && target?.frameRect == moved, "pad: the view follows the frame (\(did), \(moved) in \(view))")
    // Paths and history reach the app.
    did = []
    send(.path(path)); send(.history(redo: false))
    try check(paths == [path] && histories == [false] && did.isEmpty, "pad: the tools reach the app")
    // Whole view: no frame, and the view goes out as it is.
    send(.padMode(local: false, aspect: 2))
    try check(link.padFrame == nil && shownFrame == nil && target?.frameRect == nil && target?.viewRect == view, "pad: Whole view has no frame")
    send(.frame(rect: WireRect(x: 0, y: 0, w: 100, h: 50)))
    try check(link.padFrame == nil, "pad: a frame without one to move is ignored")
    // The tool bar's choices are shared both ways.
    send(.tool(tool: PadToolMessage(tool: .eraser, pen: .fineliner, sizes: [:], inks: [:], lassoBox: true, n: 3)))
    try check(link.tools.state.tool == .eraser && link.tools.state.lassoBox, "pad: the phone's tool is taken")
    phone.clearSent()
    link.tools.choose(.pen)
    try check(phone.controls.contains { if case .tool(let t) = $0 { t.tool == .pen } else { false } }, "pad: the Mac's choice is sent to the phone")
    // Off: the frame goes; what the pad said last is kept for when it comes back on.
    send(.padMode(local: true, aspect: 1.5))
    try check(link.padFrame != nil, "pad: Edit again has a frame")
    send(.pad(on: false))
    try check(!link.padOn && !link.toolsOn && link.padFrame == nil && shownFrame == nil && target?.frameRect == nil && link.padMode?.aspect == 1.5, "pad: off takes the frame away")
    send(.pad(on: true))
    try check(link.padFrame != nil && abs(link.padFrame!.aspect - 1.5) < 0.001 && shownFrame != nil, "pad: on again brings the mode back")
    // Closing the last note hides both the pen frame and the pad tool bar until a note is open again.
    if let open = rig.workspace.active {
        rig.workspace.closeNote()
        link.stateChanged()
        try check(!link.toolsOn && shownFrame == nil, "pad: closing the last note hides the tool bar and pen frame")
        rig.workspace.open(open)
        link.stateChanged()
        try check(link.toolsOn && shownFrame != nil, "pad: opening a note brings the tool bar and pen frame back")
    }
    // The last phone gone: nothing is left of its pad.
    link.handle(.closed(phone.session))
    try check(!link.padOn && link.padMode == nil && link.padFrame == nil && shownFrame == nil, "pad: with no phone nothing is left")
    // What the debug control does, with no phone.
    link.debugPad(local: true, aspect: 1.6, frame: nil)
    try check(link.padOn && link.padFrame != nil && shownFrame != nil, "pad: the debug control's pad")
    // The controller's delayed sends run while it is still here to answer them.
    let settled = Date().addingTimeInterval(0.4)
    while Date() < settled { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005)) }
    withExtendedLifetime(link) {}
}

@MainActor private final class FakePadHost: MacPadHost {
    var padVisibleRect = CGRect(x: 0, y: 0, width: 2000, height: 1200)
    var padPageBottom: CGFloat = 500
    var padNoteIsCanvas = false
    var padNoteId: String?
    var padViewSettled = true
    var padHasWritableNote = false
    var padPeersHaveTools = false
    var refuseNote = false
    var did: [String] = []
    func padOpenNewNote() throws {
        if refuseNote { throw CheckFailure(description: "no library") }
        padHasWritableNote = true; did.append("new note")
    }
    /// A canvas camera applies its scroll later: the rectangle read back does not move here.
    func padScrollView(dx: CGFloat, dy: CGFloat) { did.append("scroll") ; if !padNoteIsCanvas { padVisibleRect = padVisibleRect.offsetBy(dx: dx, dy: dy) } }
    func padShowFrame(_ rect: CGRect?) {}
    func padSendTool(_ message: PadToolMessage) { did.append("tool") }
    func padTargetChanged() { did.append("target") }
    func padLayoutStale() { did.append("layout") }
    func padStatusChanged() { did.append("status") }
    func padLog(_ line: String) { did.append(line) }
}

/// The pad session on its own: the order it tells its host things in, a note that cannot be made, and a canvas.
@MainActor func padSessionChecks() throws {
    let host = FakePadHost()
    let pad = MacPadSession()
    pad.host = host
    host.refuseNote = true
    pad.setOn(true)
    try check(pad.on && host.did.count == 5 && host.did[0] == "link: pad on=true" && host.did[1].hasPrefix("link: pad-note-failed reason=") && Array(host.did[2...]) == ["layout", "target", "status"],
              "pad session: with no note to be had it is on, and says why (\(host.did))")
    host.did = []; host.refuseNote = false
    pad.setOn(false)
    try check(host.did == ["link: pad on=false", "target", "status"], "pad session: off (\(host.did))")
    pad.setMode(local: true, aspect: 2)
    try check(pad.frame == nil, "pad session: a mode told while off makes no frame yet")
    host.did = []
    pad.setOn(true)
    try check(pad.frame != nil && host.did == ["link: pad on=true", "new note", "layout", "link: padmode local=true aspect=2.000", "layout", "target", "status"],
              "pad session: on applies the mode it was told (\(host.did))")
    // On a canvas the frame is placed where the scroll will put the view, and the phone is told of no page.
    host.padNoteIsCanvas = true
    pad.noteKindChanged()
    try check(pad.frame?.unbounded == true, "pad session: on a canvas the frame has no edge")
    host.did = []
    let wanted = CGRect(x: -3000, y: -2000, width: 400, height: 200)
    pad.setFrame(CGRect(x: 9000, y: 9000, width: 400, height: 200))   // the first ask after opening keeps the place
    host.did = []
    pad.setFrame(wanted)
    let scrolled = PadFrame.scroll(toShow: wanted, view: host.padVisibleRect, unbounded: true)
    let placed = pad.shownFrame(in: host.padVisibleRect.offsetBy(dx: scrolled.dx, dy: scrolled.dy))
    try check(host.did == ["scroll", "target"] && placed != nil && abs(placed!.minX - wanted.minX) < 1 && abs(placed!.minY - wanted.minY) < 1, "pad session: the canvas frame is placed in the view to come (\(String(describing: placed)))")
    var target = TargetSnapshot()
    let before = pad.shownFrame(in: host.padVisibleRect)
    try check(pad.shownFrame(in: CGRect(x: 100, y: 100, width: 500, height: 300)) == before, "pad session: a Mac zoom leaves the frame where it is")
    pad.add(to: &target)
    try check(target.visible == host.padVisibleRect && target.frame != nil && target.pageHeight == nil, "pad session: no page on a canvas")
    host.padNoteIsCanvas = false; pad.noteKindChanged()
    pad.add(to: &target)
    try check(target.pageHeight == Double(500 + host.padVisibleRect.height), "pad session: a page's end on a note")
    try check(!pad.toolsOn, "pad session: no tools without a phone")
    host.padPeersHaveTools = true
    var paths = 0
    pad.onPath = { _ in paths += 1 }
    pad.path(PadPath(kind: .erase, id: "P", note: "N", sheet: "S", pts: [1, 2], phase: .begin))
    try check(pad.toolsOn && paths == 1, "pad session: and with one the path goes through")
    host.did = []
    pad.tools.choose(.lasso)
    try check(host.did == ["tool"], "pad session: the Mac's choice is sent")

    try padFramePerNote()
}

/// The pen frame follows the view while a note is still opening, is kept per note once the opening view is in place, and a note
/// that is come back to has it where it was (the repro: the frame was left 6,000 units below the view after a switch).
@MainActor private func padFramePerNote() throws {
    let host = FakePadHost()
    host.padHasWritableNote = true
    host.padNoteId = "A"
    let pad = MacPadSession()
    pad.host = host
    pad.setOn(true)
    pad.setMode(local: true, aspect: 2)
    let top = CGRect(x: 0, y: 0, width: 2000, height: 1200)
    func off(_ frame: CGRect?, _ view: CGRect) -> String { frame.map { "\($0.minX - view.minX), \($0.minY - view.minY)" } ?? "none" }
    host.padVisibleRect = top
    let a = pad.shownFrame(in: top)
    try check(a != nil && off(a, top) == "\(a!.minX), 0.0", "pad frame: a note's frame starts at the top of its view (\(off(a, top)))")
    // The Mac scrolls and zooms: the frame stays.
    let scrolled = top.offsetBy(dx: 300, dy: 6000)
    try check(pad.shownFrame(in: scrolled) == a, "pad frame: it stays where it is when the view moves")
    // Switch to B: it is the active note but still opening, and the view is still A's, far down. Nothing is pinned.
    host.padNoteId = "B"; host.padViewSettled = false
    let during = pad.shownFrame(in: scrolled)
    try check(during != nil && during!.minY == scrolled.minY, "pad frame: a note still opening gets the frame at the view, not A's place (\(off(during, scrolled)))")
    // B's opening view arrives, at the top.
    host.padViewSettled = true
    let b = pad.shownFrame(in: top)
    try check(b != nil && b!.minY == top.minY && pad.shownFrame(in: scrolled.offsetBy(dx: 0, dy: 900)) == b, "pad frame: once settled it is at B's view, and kept there (\(off(b, top)))")
    // Back to A: its frame is where it was.
    host.padNoteId = "A"
    try check(pad.shownFrame(in: top) == a, "pad frame: coming back to a note puts it where it was")
    // A phone that asks while a note is opening is not answered with the last note's view.
    host.padNoteId = "C"; host.padViewSettled = false; host.did = []
    pad.setFrame(CGRect(x: 100, y: 7000, width: 500, height: 250))
    try check(host.did.isEmpty, "pad frame: a request while the note is opening does nothing (\(host.did))")
}
