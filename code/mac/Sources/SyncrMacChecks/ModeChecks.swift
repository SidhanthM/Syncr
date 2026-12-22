import AppKit
import Foundation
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
    var clicks = 0
    mode.onClick = { clicks += 1 }
    mode.debugClick()
    mode.show(typing: true)
    try check(mode.debugTitle == "Type" && clicks == 1, "the switch says Type and a click asks to switch")
    mode.show(typing: false, readOnly: true)
    mode.debugClick()
    try check(mode.debugTitle == "Read-only" && clicks == 1, "a note that cannot be written says so and takes no click")
}
