import AppKit
import SyncrCore

extension NoteSnapshot {
    /// A note whose pages are not one auto-height sheet: any fixed size, or more than one page. Syncr no longer opens these (open pages v1).
    /// A canvas has no pages, and a note with none is the bare page.
    package var hasFixedPages: Bool {
        guard kind != .canvas else { return false }
        let live = pages.filter { !$0.tombstone }
        return !live.isEmpty && !(live.count == 1 && live[0].autoHeight)
    }
}

/// What the note area says in place of a note with fixed pages, with the one button that moves it to Recently deleted.
@MainActor final class FixedPagesNotice: NSView {
    var onDelete: (() -> Void)?
    private let label = NSTextField(labelWithString: FixedPagesList.refusal)
    private let button = SheetButton("Delete", role: .destructive)

    override init(frame: NSRect) {
        super.init(frame: frame)
        label.font = .systemFont(ofSize: 14); label.textColor = Paper.muted; label.alignment = .center
        button.run = { [weak self] in self?.onDelete?() }
        let stack = NSStackView(views: [label, button])
        stack.orientation = .vertical; stack.alignment = .centerX; stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([stack.centerXAnchor.constraint(equalTo: centerXAnchor), stack.centerYAnchor.constraint(equalTo: centerYAnchor)])
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); label.textColor = Paper.muted }
}

/// What the note area says in place of a note with fixed pages.
package enum FixedPagesList {
    package static let refusal = "This note has fixed pages, which Syncr no longer has."
}
