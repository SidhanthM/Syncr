import AppKit
import SyncrCore

/// One line at the bottom of the window: the word count and the companion's budget. A save that failed shows there
/// too, in the needs-you colour, since it warns of lost words; so does live ink's own line.
@MainActor final class StatusBarView: ThemedView {
    private let failure = NSTextField(labelWithString: "")
    private let words = NSTextField(labelWithString: "")
    private let live = NSTextField(labelWithString: "")
    private let budget = NSTextField(labelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        fill = Theme.panel
        topLine = true
        for label in [failure, words, live, budget] {
            label.font = Theme.smallFont
            label.textColor = Theme.muted
            label.lineBreakMode = .byTruncatingTail
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        failure.textColor = Theme.needsYou
        words.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let row = NSStackView(views: [failure, words, live, spacer, budget])
        row.spacing = 14
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
            heightAnchor.constraint(equalToConstant: 26)
        ])
        show(save: "", words: nil)
        show(live: nil)
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    /// Of the save states only a failure is shown.
    func show(save text: String, words count: Int?) {
        let failed = text.hasPrefix("Not saved") || text.hasPrefix("Failed")
        failure.stringValue = failed ? text : ""
        failure.isHidden = !failed
        words.stringValue = count.map { $0 == 1 ? "1 word" : "\($0) words" } ?? ""
        words.isHidden = count == nil
    }
    /// Live-ink state from the phone (debug figures or a dropped stroke).
    func show(live text: String?) {
        live.stringValue = text ?? ""
        live.textColor = text?.contains("could not save") == true ? Theme.needsYou : Theme.muted
        live.isHidden = text == nil
    }
    func show(budget text: String, tooltip: String, paused: Bool) {
        budget.stringValue = text
        budget.toolTip = tooltip
        budget.textColor = paused ? Theme.needsYou : Theme.muted
        budget.isHidden = text.isEmpty
    }
}
