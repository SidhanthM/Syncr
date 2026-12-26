import AppKit
import SyncrCore

/// Bottom line: word count and companion budget. A failed save shows in needs-you colour (words at risk), as does live ink's
/// line.
@MainActor final class StatusBarView: ThemedView {
    private let failure = NSTextField(labelWithString: "")
    private let words = NSTextField(labelWithString: "")
    private let live = NSTextField(labelWithString: "")
    private let budget = NSTextField(labelWithString: "")
    private let said = NSTextField(labelWithString: "")
    private var lasting = "", saidEnds: Timer?

    override init(frame: NSRect) {
        super.init(frame: frame)
        fill = Theme.panel
        topLine = true
        for label in [failure, words, live, said, budget] {
            label.font = Theme.smallFont
            label.textColor = Theme.muted
            label.lineBreakMode = .byTruncatingTail
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        failure.textColor = Theme.needsYou
        said.textColor = Theme.ink
        words.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let row = NSStackView(views: [failure, words, live, spacer, said, budget])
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
        said.isHidden = true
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
    /// What the companion refused or could not do: 8 seconds, or until the next. A line that `stays` lasts until "" takes it back.
    func show(said text: String, stays: Bool) {
        if stays || text.isEmpty { lasting = text }
        saidEnds?.invalidate()
        put(text)
        guard !text.isEmpty else { return }
        NSAccessibility.post(element: window ?? self, notification: .announcementRequested, userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
        if !stays { saidEnds = Timer.scheduledTimer(withTimeInterval: 8, repeats: false) { [weak self] _ in MainActor.assumeIsolated { self.map { $0.put($0.lasting) } } } }
    }
    private func put(_ text: String) {
        said.stringValue = text
        said.toolTip = text
        said.isHidden = text.isEmpty
    }
    func show(budget text: String, tooltip: String, paused: Bool) {
        budget.stringValue = text
        budget.toolTip = tooltip
        budget.textColor = paused ? Theme.needsYou : Theme.muted
        budget.isHidden = text.isEmpty
    }
}
