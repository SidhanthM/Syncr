import Foundation
import SyncrCore

/// A trackpad pull past the end of the pages (adds a page, or flips a paginated note). The numbers and the decision are the
/// core's (`pull_thresholds`, `flip_decision`), taken once when the pull starts; tracking the pull and drawing it stay with
/// the view. The Mac holds the pull already resisted by half (so it needs about twice the travel of the phone's raw pull),
/// caps it at 0.4 of the width, and has no flick or reversal veto.
package struct PagePull {
    /// What letting go does with the two pulls.
    package struct Outcome: Equatable {
        var addPage = false; var showRow: Int? = nil
        package init(addPage: Bool = false, showRow: Int? = nil) { self.addPage = addPage; self.showRow = showRow }
    }

    package let numbers: PullThresholds
    private var rules: PageRules { PageNumbers.rules }

    /// `width` is the view's width in points, `zoomPercent` the xnotes percent at the start of the pull.
    package init(width: CGFloat, zoomPercent: Float) {
        numbers = pullThresholds(viewWidth: Float(width), zoomPercent: zoomPercent, input: .scroll, density: 1)
    }

    /// The sideways pull after the scroll `dx` (positive toward the next row): resisted, held to the cap, and zero again once it
    /// reverses through nothing.
    package func sideways(_ pull: CGFloat, by dx: CGFloat) -> CGFloat {
        let cap = CGFloat(numbers.stretchCap)
        let next = min(max(pull + dx * CGFloat(rules.resist), -cap), cap)
        return pull != 0 && next * pull < 0 ? 0 : next
    }
    /// The downward pull after the scroll `dy`: resisted, between nothing and the most it may stretch.
    package func down(_ pull: CGFloat, by dy: CGFloat) -> CGFloat {
        min(max(pull + dy * CGFloat(rules.resist), 0), CGFloat(rules.maxStretch))
    }
    /// Whether letting go now adds a page (the haptic's moment).
    package func armed(down pull: CGFloat) -> Bool { flipDecision(t: numbers, axis: .vertical, pull: Float(pull), velocity: 0, ageMs: 0, last: false) == .add }

    /// The fingers came off with these pulls, on row `row` of `rows` of a paginated note (a scroll note has none).
    package func ending(x: CGFloat, y: CGFloat, row: Int, rows: Int) -> Outcome {
        var out = Outcome()
        if y != 0, armed(down: y) { out.addPage = true }
        if x != 0 {
            switch flipDecision(t: numbers, axis: .horizontal, pull: Float(x), velocity: 0, ageMs: 0, last: row >= rows - 1) {
            case .add: out.addPage = true
            case .next: out.showRow = row + 1
            case .previous: if row > 0 { out.showRow = row - 1 }
            case .stay: break
            }
        }
        return out
    }
}
