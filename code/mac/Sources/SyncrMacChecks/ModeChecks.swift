import AppKit
import Foundation
import SyncrCore
import SyncrMacKit

/// The Draw | Type switch: what it says, what a click asks, and which tool Draw goes back to.
@MainActor func drawTypeChecks() throws {
    let tools = PadTools()
    tools.choose(.eraser)
    tools.toggleTyping()
    try check(tools.tool == .typing, "Draw switches to Type")
    tools.toggleTyping()
    try check(tools.tool == .eraser, "and Type goes back to the tool that was drawing")
    try check(AppCommand.toggleDrawType.shortcut == "⌘E", "Cmd-E switches")

    // The switch in the title bar.
    let mode = ModeButton()
    try check(mode.debugTitle == nil, "no note, no switch")
    mode.show(typing: false)
    try check(mode.debugTitle == "Draw", "the switch says Draw")
    mode.updateTrackingAreas()
    try check(mode.toolTip == "Drawing Mode (⌘E)" && mode.trackingAreas.contains { $0.owner !== mode }, "hovering names the mode: the tooltip's own tracking area survives layout")
    var clicks = 0
    mode.onClick = { clicks += 1 }
    mode.debugClick()
    mode.show(typing: true)
    try check(mode.debugTitle == "Type" && clicks == 1, "the switch says Type and a click asks to switch")
    mode.show(typing: false, readOnly: true)
    mode.debugClick()
    try check(mode.debugTitle == "Read-only" && clicks == 1, "a note that cannot be written says so and takes no click")
}

/// Draw mode: the text takes nothing, the cursor draws with the tool chosen, and opening the pad leaves Type.
@MainActor func drawModeChecks() throws {
    let session = MacPadSession()
    session.tools.choose(.eraser); session.tools.toggleTyping()
    session.setOn(true)
    try check(session.tools.tool == .eraser, "opening Tablet mode goes back to the tool that was drawing")
    session.tools.toggleTyping(); session.setOn(true)
    try check(session.tools.tool == .typing, "a pad already open leaves Type chosen")

    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
    let pen = MouseInkView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
    window.contentView?.addSubview(pen)
    let tools = PadTools()
    var strokes: [[CGPoint]] = [], paths: [PadPath] = []
    pen.tools = tools; pen.noteId = { "note" }; pen.scale = { 2 }
    pen.onStroke = { _, _, points, _, _, done in strokes.append(points); done() }
    pen.onPath = { paths.append($0) }
    func event(_ type: NSEvent.EventType, _ x: CGFloat) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: 100), modifierFlags: [], timestamp: 1, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
    }
    func drag(_ from: CGFloat, _ to: CGFloat) {
        pen.mouseDown(with: event(.leftMouseDown, from))
        if to != from { pen.mouseDragged(with: event(.leftMouseDragged, to)) }
        pen.mouseUp(with: event(.leftMouseUp, to))
    }
    tools.set(size: .small); let small = pen.ringDiameter
    tools.set(size: .large); let large = pen.ringDiameter
    pen.scale = { 4 }
    try check(large > small && pen.ringDiameter > large, "the ring grows with the brush's size and with the zoom")
    pen.scale = { 2 }; tools.set(size: .medium)
    drag(100, 140)
    try check(strokes.count == 1 && strokes[0].count == 2 && strokes[0][1].x - strokes[0][0].x == 20, "a drag is one stroke, in canvas units")
    tools.choose(.eraser); drag(100, 140)
    try check(paths.map(\.kind) == [.erase, .erase, .erase] && paths.map(\.phase) == [.begin, .move, .end], "the eraser goes the pad's way")
    paths = []; tools.choose(.lasso); drag(100, 100)
    try check(paths.map(\.kind) == [.tap], "a click with the lasso is a tap")
    paths = []; tools.toggleTyping(); drag(100, 140)
    try check(paths.isEmpty && strokes.count == 1, "nothing is drawn in Type")

    let editor = DocumentEditor()
    editor.show(document: MemoryTextDocument(""), title: "T", width: 1600)
    editor.locked = true
    editor.shortcut("bold")
    try check(!editor.textView.isEditable && editor.textView.string.isEmpty, "Draw takes no typing and no formatting")
    editor.locked = false
    try check(editor.textView.isEditable, "Type takes it again")
}

/// The whole way in the real window: a new note opens in Draw, a drag on the page is a stroke the note holds, and undo takes it back.
@MainActor func cursorInkChecks() throws {
    let library = FileManager.default.temporaryDirectory.appendingPathComponent("syncr-cursor-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: library) }
    let model = LibraryModel(folder: library), workspace = Workspace(model: model)
    let controller = MainWindowController(model: model, workspace: workspace) { _ in NSMenu() }
    defer { controller.quit(); controller.window.close() }
    controller.show()
    _ = try workspace.newNote()
    func all(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap { all($0) } }
    let content = controller.window.contentView!
    var pen: MouseInkView?
    try spinMainLoop("the cursor's pen", timeout: 10) {
        content.layoutSubtreeIfNeeded()
        pen = all(content).compactMap { $0 as? MouseInkView }.first { !$0.isHiddenOrHasHiddenAncestor && $0.bounds.width > 0 }
        return pen != nil && model.drawing?.sheetId != nil
    }
    let view = pen!, middle = view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
    try check(content.superview!.hitTest(middle) === view, "a click on the page reaches the pen, not the text")
    func event(_ type: NSEvent.EventType, _ dx: CGFloat) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: NSPoint(x: middle.x + dx, y: middle.y), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: controller.window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
    }
    view.mouseDown(with: event(.leftMouseDown, 0))
    view.mouseDragged(with: event(.leftMouseDragged, 40))
    view.mouseUp(with: event(.leftMouseUp, 40))
    try spinMainLoop("the stroke in the note", timeout: 10) { model.drawing?.strokes.count == 1 }
    let undo = NSMenuItem(); undo.representedObject = AppCommand.undo.rawValue
    controller.runMenu(undo)
    try spinMainLoop("the stroke undone", timeout: 10) { model.drawing?.strokes.isEmpty == true }
}
