import AppKit

// The hand over what can be clicked. A button is a `HandButton`, any other view that takes a click a `HandView`.

extension NSView {
    /// From `resetCursorRects`: the hand over this view, or over `rect` of it, unless something lies on top (Settings over the page).
    func addHand(_ rect: NSRect? = nil) {
        let shown = (rect ?? bounds).intersection(visibleRect)
        guard shown.width > 0, shown.height > 0, let window, let root = window.contentView?.superview ?? window.contentView,
              let hit = root.hitTest(convert(NSPoint(x: shown.midX, y: shown.midY), to: nil)), hit.isDescendant(of: self) else { return }
        addCursorRect(shown, cursor: .pointingHand)
    }
}

extension NSView {
    /// Whether the pointer at `event` is this view's to set. A text view sets its own wherever the mouse is within it, also
    /// under the pen, a pill, a card or Settings: those keep theirs.
    func ownsPointer(_ event: NSEvent) -> Bool {
        guard !isHiddenOrHasHiddenAncestor, let window,
              bounds.contains(convert(event.locationInWindow, from: nil)),
              let root = window.contentView?.superview ?? window.contentView else { return false }
        return root.hitTest(event.locationInWindow)?.isDescendant(of: self) == true
    }
}

package class HandButton: NSButton {
    package override var isEnabled: Bool { didSet { window?.invalidateCursorRects(for: self) } }
    package override func resetCursorRects() { super.resetCursorRects(); if isEnabled { addHand() } }
}

package class HandView: NSView {
    /// A click does something now.
    package var clickable: Bool { true }
    package override func resetCursorRects() { super.resetCursorRects(); if clickable { addHand() } }
}
