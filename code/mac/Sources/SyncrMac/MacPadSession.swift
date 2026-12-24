import Foundation
import SyncrCore

/// What the pad session needs of the Mac around it: the view it moves and draws on, the note it writes in and the phones it tells.
@MainActor package protocol MacPadHost: AnyObject {
    /// What the note view shows, in canvas units.
    var padVisibleRect: CGRect { get }
    /// The lowest content of the note, in canvas units.
    var padPageBottom: CGFloat { get }
    var padNoteIsCanvas: Bool { get }
    /// The shown note's pages' bounds in canvas units, which the pen frame stays inside; nil for a canvas or with no pages.
    var padPaper: CGRect? { get }
    /// The shown note, so a pinned pen frame is not carried to another one.
    var padNoteId: String? { get }
    /// The active note is the one on screen and its opening view is in place: only then is the pen frame kept where it is.
    var padViewSettled: Bool { get }
    var padHasWritableNote: Bool { get }
    /// A phone is connected.
    var padPeersHaveTools: Bool { get }
    func padOpenNewNote() throws
    func padScrollView(dx: CGFloat, dy: CGFloat)
    /// The pen frame's outline on the Mac, in canvas units; nil hides it.
    func padShowFrame(_ rect: CGRect?)
    /// Tells every phone what the user chose on the Mac.
    func padSendTool(_ message: PadToolMessage)
    /// What the phone is told about the view may have changed.
    func padTargetChanged()
    /// The next `layout` goes out whatever the last one was.
    func padLayoutStale()
    func padStatusChanged()
    func padLog(_ line: String)
}

extension MacPadHost {
    /// No paper known: the pen frame keeps the old 0...4800 across.
    package var padPaper: CGRect? { nil }
    package var padNoteId: String? { nil }
    package var padViewSettled: Bool { true }
}

/// The Mac's side of the phone's pad (rework-v1 §V, tablet-tools-v1): whether it is on, how it maps (the whole view, or a pen frame in
/// Local mode), where the pen frame is (kept per note), what its messages do to the view, and the tool it shares with the Mac.
@MainActor package final class MacPadSession {
    package weak var host: MacPadHost?
    package private(set) var on = false
    /// The tool state shared with the phone (tablet-tools-v1): the bar, the hotkeys and ink editing read it.
    package let tools = PadTools()
    /// Every `path` the phone sends while its pad is on and the tool is Eraser, Lasso or Typing (the pad's pen, not ink), in order.
    /// Ink editing sets this.
    package var onPath: ((PadPath) -> Void)?
    /// The pad's Undo (`redo` false) or Redo. Ink editing sets this.
    var onHistory: ((_ redo: Bool) -> Void)?
    /// What the pad asked for with `padmode`; nil until it does, and no pad additions go before that.
    private(set) var mode: (local: Bool, aspect: CGFloat)?
    /// The pen frame while the pad is in Local mode.
    package private(set) var frame: PadFrame?
    /// Where the pen frame was last put on each note, for the app's run: coming back to a note puts it there again.
    private var places: [String: CGRect] = [:]
    /// The phone has asked for a frame since the pad was opened: its first ask (a reconnect repeats the last one) sets the size only.
    private var asked = false
    /// The pad is on, a writable note is open and a phone is connected: the Mac shows the phone's tool bar and listens for paths and history.
    package var toolsOn: Bool { on && host?.padPeersHaveTools == true && host?.padHasWritableNote == true }

    package init() {
        tools.onLocalChange = { [weak self] in self?.host?.padSendTool($0) }
    }

    /// A canvas has no edges, so the pen frame is not held to the old page width on it.
    private var isCanvas: Bool { host?.padNoteIsCanvas ?? false }
    private var visible: CGRect { host?.padVisibleRect ?? .zero }

    /// A phone was welcomed: its tool numbers start again and nothing of the last one's pad is kept.
    func newPeer() { tools.newPeer(); clear() }

    package func setOn(_ on: Bool) {
        // Opening Tablet mode is picking up the pen: Type gives way to the drawing tool, on both sides.
        if on, !self.on, tools.tool == .typing { tools.toggleTyping() }
        self.on = on
        host?.padLog("link: pad on=\(on)")
        defer { host?.padStatusChanged() }
        if on, host?.padHasWritableNote == false {
            do { try host?.padOpenNewNote() } catch { host?.padLog("link: pad-note-failed reason=\(error.localizedDescription)") }
        }
        asked = false
        if !on { frame = nil }
        else { host?.padLayoutStale(); if let mode { setMode(local: mode.local, aspect: Double(mode.aspect)); return } }
        host?.padTargetChanged()
    }

    /// The pad says how it maps. Local: the pen writes inside a pen frame the Mac draws as an outline; otherwise the
    /// pad is the whole view, as before.
    package func setMode(local: Bool, aspect: Double) {
        mode = (local, PadFrame.cleanAspect(CGFloat(aspect)))
        if local && on {
            var next = frame ?? PadFrame(aspect: CGFloat(aspect))
            next.aspect = PadFrame.cleanAspect(CGFloat(aspect))
            next.unbounded = isCanvas
            next.paper = paper
            frame = next
        } else { frame = nil }
        host?.padLog("link: padmode local=\(local) aspect=\(String(format: "%.3f", aspect))")
        host?.padLayoutStale()
        host?.padTargetChanged()
    }

    /// The phone moved or resized the pen frame. It is sized to fit, the view scrolls so the frame stays in sight, and
    /// the answer is the next `target`.
    package func setFrame(_ wanted: CGRect) {
        // A note still opening has no view to place a frame in yet; the phone is told no frame until it has one.
        guard on, var next = frame, host?.padViewSettled == true else { return }
        next.unbounded = isCanvas
        next.paper = paper
        let before = visible
        // A phone that connects again asks for the frame it last had, wherever that was: the first ask keeps its size and the place
        // the Mac has, so the Mac's view does not jump.
        var wanted = wanted
        let note = host?.padNoteId ?? ""
        if !asked {
            next.pinned = places[note]
            let here = next.rect(in: before)
            wanted = CGRect(x: here.midX - wanted.width / 2, y: here.midY - wanted.height / 2, width: wanted.width, height: wanted.height)
        }
        guard let sized = next.sized(wanted) else { return }
        asked = true
        let scroll = PadFrame.scroll(toShow: sized, view: before, unbounded: next.unbounded, paper: next.paper)
        if abs(scroll.dx) > 0.5 || abs(scroll.dy) > 0.5 { host?.padScrollView(dx: scroll.dx, dy: scroll.dy) }
        next.pinned = sized
        places[note] = sized
        frame = next
        host?.padTargetChanged()
    }

    package func path(_ path: PadPath) {
        guard toolsOn else { return }
        onPath?(path)
    }
    func history(redo: Bool) {
        guard toolsOn else { return }
        onHistory?(redo)
    }

    /// The shown note may have become a canvas, or stopped being one.
    package func noteKindChanged() { frame?.unbounded = isCanvas; frame?.paper = paper }

    /// The pages the frame stays on, as the note has them now (a page may have been added or resized).
    private var paper: CGRect? { isCanvas ? nil : host?.padPaper }

    /// The pen frame as the view `visible` shows it, while the pad is on and a writable note is open.
    package func shownFrame(in visible: CGRect) -> CGRect? {
        guard on, host?.padHasWritableNote == true else { return nil }
        return pin(in: visible)
    }

    /// The frame for this view. It is kept where it is only for the active note once that note's opening view is in place; until then
    /// it follows the view, so a note still opening is not given the last note's place. Each note has its own.
    private func pin(in visible: CGRect) -> CGRect? {
        guard var next = frame else { return nil }
        let note = host?.padNoteId ?? ""
        next.pinned = places[note]
        next.paper = paper
        let rect = next.rect(in: visible)
        if places[note] == nil, visible.width > 1, host?.padViewSettled == true, host?.padHasWritableNote == true {
            places[note] = rect; next.pinned = rect
        }
        frame = next
        return rect
    }

    /// The pad's additions to what the phone is told about the view, for a pad that asked for them with `padmode`.
    package func add(to target: inout TargetSnapshot) {
        guard on, mode != nil else { return }
        let visible = visible
        target.visible = visible
        target.frame = pin(in: visible)
        // A canvas has no page: no `page` in the target is how the phone knows the frame has no edge to keep inside.
        if !isCanvas { target.pageHeight = Double((host?.padPageBottom ?? 0) + visible.height); target.paper = paper }
    }

    /// The pad's mode and frame are forgotten.
    func clear() {
        mode = nil; frame = nil; asked = false
        host?.padShowFrame(nil)
    }

    /// No phone is connected any more.
    func disconnected() { on = false; clear() }

    #if SYNCR_DEBUG_CONTROL
    /// For the debug control: what a `padmode` and a `frame` from the phone do, without a phone.
    func debug(local: Bool, aspect: Double, frame wanted: CGRect?) {
        on = true
        setMode(local: local, aspect: aspect)
        if let wanted { setFrame(wanted) }
        host?.padShowFrame(pin(in: visible))
    }
    #endif
}
