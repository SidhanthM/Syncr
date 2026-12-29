import AppKit
import os
import SyncrCore
import SyncrMacKit
import SyncrCheckKit

// The failures hardening v1 found in ink, the link and the window shell, each forced.

@MainActor let hardeningMacSuite: [Check] = {
    var checks = [
        Check("hardening.waypoints", "hardening") { try waypointChecks() },
        Check("hardening.centred-view", "hardening") { try centredViewChecks() },
        Check("hardening.mouse-stroke", "hardening") { try mouseStrokeChecks() },
        Check("hardening.selection-keys", "hardening") { try selectionKeyChecks() },
        Check("hardening.glyphs-off-main", "hardening") { try glyphsOffMainChecks() },
        Check("hardening.colours-off-main", "hardening") { try coloursOffMainChecks() },
        Check("hardening.large-selection", "hardening") { try largeSelectionChecks() },
        Check("hardening.full-layout", "hardening") { try fullLayoutChecks() },
        Check("hardening.install-other-library", "hardening") { try installOtherLibraryChecks() },
        Check("hardening.listener-retry", "hardening") { try listenerRetryChecks() },
        Check("hardening.pair-window", "hardening") { try pairWindowChecks() },
        Check("hardening.sidebar-folder", "hardening") { try sidebarFolderChecks() },
        Check("hardening.sidebar-rename", "hardening") { try sidebarRenameChecks() },
    ]
    #if SYNCR_HITCH
    checks.append(Check("hardening.hitch-ring", "hardening") { try hitchRingChecks() })
    #endif
    return checks
}()

private func require<T>(_ value: T?, _ what: String) throws -> T {
    guard let value else { throw CheckFailure(description: what) }
    return value
}

/// A window that says it is key, which a check's process never is.
private final class KeyWindow: NSWindow { override var isKeyWindow: Bool { true } }
@MainActor private func keyWindow() -> KeyWindow {
    let window = KeyWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 768), styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    return window
}

/// The note view over a real library, switching notes as the window does.
@MainActor private final class ShownRig {
    let rig: InkRig
    let view: NoteDetailView
    let notebook: NotebookController
    let link: LinkController
    let window = keyWindow()
    var model: LibraryModel { rig.model }

    init() throws {
        rig = try InkRig(dir: linkTemp(), debug: false)
        notebook = NotebookController(model: rig.model, workspace: rig.workspace)
        link = LinkController(model: rig.model, workspace: rig.workspace, live: rig.live, options: .init(port: nil, loopbackOnly: true, advertise: false))
        view = NoteDetailView(model: rig.model)
        view.frame = window.contentRect(forFrameRect: window.frame); window.contentView = view; view.layoutSubtreeIfNeeded()
        view.attach(rig.live)
        view.attach(link.tools)
    }
    func open(_ id: String) throws {
        rig.model.onChange = nil
        rig.workspace.open(id)
        try rig.model.open(id: id)
        let canvas = rig.model.drawing?.geometry.isCanvas == true
        let block = rig.model.drawing?.textBlocks.first { $0.role == .document && !$0.tombstone }
        view.showDocument(canvas ? nil : notebook.document(note: id, block: block), title: "t", opening: true)
        view.openedNote = id
        view.noteChanged()
        rig.model.onChange = { [weak view] in view?.noteChanged() }
    }
    func mouse(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: view.mouseInk.convert(NSPoint(x: x, y: y), to: nil), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                           windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
    }
    func strokes(_ id: String) throws -> Int { try storedSnapshot(model, id).strokes.filter { !$0.tombstone }.count }
}

/// A canvas's saved views follow the note while the panel is open, and the panel never outlives its canvas.
@MainActor private func waypointChecks() throws {
    let shown = try ShownRig()
    let first = try shown.rig.workspace.newCanvas(title: "A"), second = try shown.rig.workspace.newCanvas(title: "B")
    shown.window.orderFront(nil)
    defer { shown.window.orderOut(nil) }
    try shown.open(first)
    let session = shown.view.canvasSession
    session.showWaypoints(from: shown.view)
    try check(session.panelOpen, "the waypoints panel is open")
    let phone = [Waypoint(name: "From the phone", cx: 10, cy: 20, zoom: 2)]
    let synced = try editAndWait(shown.model, first) { try CanvasCommands.setWaypoints($0, phone, newId: { newId() }) }
    shown.model.publishText(synced); shown.view.noteChanged()
    try check(session.waypoints == phone, "a waypoint that arrives under an open panel is in the list the next Save writes: \(session.waypoints)")
    try shown.open(second)
    try check(!session.panelOpen, "the other canvas's panel is closed")
    try check(session.waypoints.isEmpty, "the other canvas has its own list: \(session.waypoints)")
}

/// From a canvas back to a note already in the cache, the note opens centred as it did the first time.
@MainActor private func centredViewChecks() throws {
    let shown = try ShownRig()
    let note = try shown.rig.workspace.newNote(), canvas = try shown.rig.workspace.newCanvas(title: "C")
    try shown.open(note)
    let opened = shown.view.visibleCanvasRect
    try shown.open(canvas)
    try shown.open(note)
    try check(shown.view.visibleCanvasRect == opened, "the note opens as before: \(shown.view.visibleCanvasRect), was \(opened)")
}

/// A stroke drawn with the mouse stays in the note it was drawn on when another note is shown before the button is let go.
@MainActor private func mouseStrokeChecks() throws {
    let shown = try ShownRig()
    let first = try shown.rig.workspace.newNote(), second = try shown.rig.workspace.newNote()
    try shown.open(first)
    let ink = shown.view.mouseInk
    ink.mouseDown(with: shown.mouse(.leftMouseDown, 200, 300))
    ink.mouseDragged(with: shown.mouse(.leftMouseDragged, 260, 320))
    try shown.open(second)
    ink.mouseDragged(with: shown.mouse(.leftMouseDragged, 320, 340))
    ink.mouseUp(with: shown.mouse(.leftMouseUp, 320, 340))
    try spinMainLoop("the stroke saved", timeout: 20) { (try? shown.strokes(first) + shown.strokes(second)) == 1 }
    try check(try shown.strokes(second) == 0, "nothing is written into the note shown at release")
    try check(try shown.strokes(first) == 1, "the stroke is in the note it was drawn on")
}

/// Delete, with ink selected, is the selection's only in the note's own window with no sheet over it.
@MainActor private func selectionKeyChecks() throws {
    let shown = try ShownRig()
    let note = try shown.rig.workspace.newNote()
    try shown.open(note)
    let ink = shown.view.mouseInk
    ink.mouseDown(with: shown.mouse(.leftMouseDown, 200, 300))
    ink.mouseDragged(with: shown.mouse(.leftMouseDragged, 260, 320))
    ink.mouseUp(with: shown.mouse(.leftMouseUp, 260, 320))
    try spinMainLoop("the stroke shown", timeout: 20) { shown.model.drawing?.strokes.count == 1 }
    let all: [Double] = [0, 0, 6000, 0, 6000, 6000, 0, 6000]
    shown.view.inkEdit.pad(PadPath(kind: .select, id: "s", note: note, sheet: "", pts: all, phase: .begin))
    shown.view.inkEdit.pad(PadPath(kind: .select, id: "s", note: note, sheet: "", pts: [], phase: .end))
    func delete(in window: NSWindow) -> Bool {
        shown.view.inkEdit.key(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                characters: "\u{7F}", charactersIgnoringModifiers: "\u{7F}", isARepeat: false, keyCode: 51)!)
    }
    try check(!delete(in: keyWindow()), "Delete in another window is not the selection's")
    let sheet = keyWindow()
    shown.window.orderFront(nil)
    defer { shown.window.orderOut(nil) }
    shown.window.beginSheet(sheet)
    try check(!delete(in: shown.window), "Delete under a sheet is not the selection's")
    shown.window.endSheet(sheet)
    try spinMainLoop("the sheet gone", timeout: 10) { shown.window.attachedSheet == nil }
    shown.window.makeFirstResponder(nil)
    try check(try shown.strokes(note) == 1, "the ink is still there")
    try check(delete(in: shown.window), "in the note's window it is the selection's")
    try spinMainLoop("the ink deleted", timeout: 20) { (try? shown.strokes(note)) == 0 }
}

/// Runs `work` on another thread, as AppKit may draw an image or resolve a colour there. The Swift runtime traps a block tied to the
/// main thread or, as here, only says so on stderr.
private func offMain(_ work: @escaping @Sendable () -> Void) throws {
    let file = linkTemp()
    FileManager.default.createFile(atPath: file.path, contents: nil)
    defer { try? FileManager.default.removeItem(at: file) }
    let into = try FileHandle(forWritingTo: file), kept = dup(STDERR_FILENO), done = DispatchSemaphore(value: 0)
    dup2(into.fileDescriptor, STDERR_FILENO)
    Thread { work(); done.signal() }.start()
    done.wait()
    dup2(kept, STDERR_FILENO); close(kept)
    let said = try String(contentsOf: file, encoding: .utf8)
    try check(!said.contains("not called on the main thread"), String(said.prefix(200)))
}

@MainActor private func glyphsOffMainChecks() throws {
    let glyph = PenGlyphView.image(PenArtData.note, points: 15)
    let ring = MouseInkView.ring(20).image
    try offMain { _ = ring.tiffRepresentation; _ = glyph.tiffRepresentation }
}

@MainActor private func coloursOffMainChecks() throws {
    let colours = [Theme.ink, Paper.page, CompanionOverlay.colour(.blue), CodeHighlight.colour(.keyword)]
    try offMain { NSAppearance(named: .darkAqua)!.performAsCurrentDrawingAppearance { for colour in colours { _ = colour.cgColor } } }
}

/// A lasso over thousands of drawn-answer strokes says nothing the phone cannot take.
@MainActor private func largeSelectionChecks() throws {
    let shown = try ShownRig()
    let phone = SessionRig()
    try phone.welcome()
    shown.link.handle(.welcomed(phone.session))
    let marks = [newId(), newId()]
    phone.clearSent()
    shown.link.padSelected(note: "N", ids: marks + (0..<3_000).map { "\(newId()):\($0)" })
    try check(!phone.controls.contains { if case .bye = $0 { true } else { false } }, "the link stays up")
    let told = phone.controls.compactMap { if case .selection(_, let ids) = $0 { ids } else { nil } }
    try check(told == [marks], "the phone is told of the strokes it can hold: \(told.map(\.count))")
}

/// A page at every limit of the layout message at once still gets one the link can carry.
@MainActor private func fullLayoutChecks() throws {
    // Every count at its limit and every number as long as the wire takes it.
    let limits = wireLimits(), most = 9_999_999.9
    let perBlock = Int(limits.maxLayoutLines) / Int(limits.maxLayoutBlocks)
    let layout = PadLayout(
        scale: 1,
        blocks: (0..<Int(limits.maxLayoutBlocks)).map { _ in
            LayoutBlock(id: newId(), stamp: layoutTextStamp(text: "words"), x: -most, w: most, starts: (0..<perBlock).map { UInt32($0 * 30_000) },
                        tops: (0..<perBlock).map { Double($0) * 300_000.5 - most }, text: nil, free: false) },
        cards: (0..<Int(limits.maxLayoutCards)).map { _ in LayoutCard(id: newId(), x: -most, y: -most, w: most, h: most) },
        title: nil,
        shifts: (0..<Int(limits.maxLayoutShifts)).map { _ in let id = newId(); return LayoutShift(first: id, last: id, dx: -most, dy: -most) })
    func sends(_ message: LinkControl) -> Bool { (try? encodeLinkMessage(message: message)) != nil }
    try check(!sends(.layout(note: newId(), sheet: newId(), scale: 1, blocks: layout.blocks, cards: layout.cards, title: nil, shifts: layout.shifts)), "all of it is over the limit")
    try check(sends(.layout(note: newId(), sheet: newId(), scale: 1, blocks: layout.blocks, cards: layout.cards, title: nil, shifts: [])), "and fits without the shifts")
    let message = try require(layout.message(note: newId(), sheet: newId(), words: false), "there is a layout to send")
    try check(sends(message), "the layout fits in one message")
}

/// A copy staged for the old library folder is not installed into the new one.
@MainActor private func installOtherLibraryChecks() throws {
    let shown = try ShownRig()
    let phone = try PhoneNote(dir: shown.rig.dir, title: "From the old folder")
    let copy = try phone.export()
    let (sent, _) = try offer(for: copy.file, id: phone.noteId, seq: copy.seq, xfer: 1)
    // This session was configured with another staging folder, as one from before the switch is.
    let session = SessionRig()
    let answered = OSAllocatedUnfairLock<InstallOutcome?>(initialState: nil)
    shown.link.handle(.install(session.session, offer: sent, file: copy.file, reply: { outcome in answered.withLock { $0 = outcome } }))
    try spinMainLoop("an answer", timeout: 20) { answered.withLock { $0 != nil } }
    if case .refused? = answered.withLock({ $0 }) {} else { throw CheckFailure(description: "the copy is refused") }
    try check(!FileManager.default.fileExists(atPath: DocumentFiles.file(id: phone.noteId, kind: .note, in: shown.model.folder).path), "nothing is installed")
}

@MainActor private func listenerRetryChecks() throws {
    let shown = try ShownRig()
    let link = shown.link
    var waiting: Bool { if case .waiting = link.status { true } else { false } }
    link.listenRetry = 0.2
    link.setEnabled(true)
    defer { link.stop() }
    try spinMainLoop("listening", timeout: 15) { waiting }
    link.listenFailed("forced")
    try check(!waiting, "the failure shows")
    try spinMainLoop("listening again", timeout: 15) { waiting }
}

@MainActor private func pairWindowChecks() throws {
    let shown = try ShownRig()
    let link = shown.link
    let pairing = PairingWindowController(link: link)
    link.setEnabled(false)
    pairing.show()
    defer { NSApp.windows.first { $0.title == "Pair a phone" }?.close(); link.stop() }
    try spinMainLoop("listening", timeout: 15) { if case .waiting = link.status { true } else { false } }
    pairing.linkChanged()
    if case .unavailable(let reason) = pairing.stage, reason.contains("starting") { throw CheckFailure(description: "the window is left at: \(reason)") }
}

/// The window's side of the sidebar.
@MainActor private final class SidebarHost: SidebarDelegate {
    let workspace: Workspace
    let view = SidebarView(frame: NSRect(x: 0, y: 0, width: 240, height: 600))
    var renamed: [String] = []
    init(_ workspace: Workspace) { self.workspace = workspace; view.delegate = self; reload() }
    func reload() { view.update(workspace.sidebar, active: nil) }
    var outline: NSOutlineView {
        func find(_ view: NSView) -> NSOutlineView? { view as? NSOutlineView ?? view.subviews.lazy.compactMap(find).first }
        return find(view)!
    }
    func row(_ title: String) -> Int? {
        (0..<outline.numberOfRows).first { (outline.view(atColumn: 0, row: $0, makeIfNecessary: true) as? NSTableCellView)?.textField?.stringValue == title }
    }
    func sidebarOpen(note id: String) {}
    func sidebarSelectNotebook(_ name: String?) { workspace.selectNotebook(name); reload() }
    func sidebarFilterChanged(_ text: String) { reload() }
    func sidebarExpanded(_ key: String, _ expanded: Bool) { workspace.setExpanded(key, expanded) }
    func sidebarNewNote() {}
    func sidebarNewNotebook() {}
    func sidebarRename(note id: String, to title: String) { renamed.append(title) }
    func sidebarRename(notebook name: String, to new: String) { renamed.append(new) }
    func sidebarMove(note id: String, to notebook: String?) {}
    func sidebarDelete(note id: String) {}
    func sidebarDelete(notebook name: String) {}
    func sidebarPutAway(note id: String) {}
    func sidebarNotebookNames() -> [String] { [] }
}

@MainActor private func sidebarFolderChecks() throws {
    let shown = try ShownRig()
    try shown.rig.workspace.createNotebook("Folder")
    _ = try shown.rig.workspace.newNote()
    let host = SidebarHost(shown.rig.workspace)
    var open: Bool { host.outline.isItemExpanded(host.outline.item(atRow: host.row("Folder")!)) }
    var expect = open
    for click in 1...4 {
        host.outline.deselectAll(nil)
        host.outline.selectRowIndexes([try require(host.row("Folder"), "the folder's row")], byExtendingSelection: false)
        expect.toggle()
        try check(open == expect, "click \(click) on the folder \(expect ? "opens" : "closes") it")
    }
}

@MainActor private func sidebarRenameChecks() throws {
    let shown = try ShownRig()
    let note = try shown.rig.workspace.newNote()
    let host = SidebarHost(shown.rig.workspace)
    let window = keyWindow()
    window.contentView = host.view
    host.view.layoutSubtreeIfNeeded()
    host.view.beginRename(note: note)
    let editor = try require(window.firstResponder as? NSTextView, "the name is being edited")
    editor.insertText("Half typed", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
    let rows = host.outline.numberOfRows
    _ = try shown.rig.workspace.newNote()   // the phone brought a note
    host.reload()
    try check(window.firstResponder === editor && editor.string == "Half typed", "the field and its words stay: \(editor.string)")
    try check(host.renamed.isEmpty, "nothing is renamed yet")
    window.makeFirstResponder(nil)
    try check(host.renamed == ["Half typed"], "the typed name is delivered: \(host.renamed)")
    try check(host.outline.numberOfRows == rows + 1, "the new note shows once editing ends")
}

#if SYNCR_HITCH
/// Any device on the Wi-Fi may send this before it pairs.
@MainActor private func hitchRingChecks() throws {
    let ring = #"{"t":"hitch_ring","part":0,"parts":1,"n":[9223372036854775807,1],"s":[0,0],"w":[0,0]}"#
    try check(HitchRecorder.shared.phoneRing(Data([0x4A]) + Data(ring.utf8)), "the message is the recorder's")
    let done = DispatchSemaphore(value: 0)
    HitchRecorder.shared.afterAnalyses { done.signal() }
    try check(done.wait(timeout: .now() + 10) == .success, "and it survives it")
}
#endif
