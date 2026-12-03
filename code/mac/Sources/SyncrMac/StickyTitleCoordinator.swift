import AppKit

/// Runs the sticky title (look-and-ink v1 §4.2) for the note view: it shows once the page's own title has scrolled off, steps
/// aside for typing and pad ink, and returns on mouse movement or a quiet moment. The rule is `StickyTitleState`, the band
/// `StickyTitleView`.
@MainActor final class StickyTitleCoordinator {
    let view = StickyTitleView()
    private var state = StickyTitleState() { didSet { view.setShown(state.visible) } }
    private var timer: Timer?
    /// Checks only: how many timers were made.
    private(set) var timersMade = 0

    /// `gone`: the page's own title has scrolled off.
    func scrolled(gone: Bool, title: String) {
        view.set(title: title)
        if state.titleOnScreen == gone { state.masthead(onScreen: !gone) }
    }
    /// Typing or pad ink.
    func activity() {
        state.activity(at: CACurrentMediaTime())
        scheduleReturn()
    }
    func mouseMoved() {
        guard state.hidden else { return }
        state.mouseMoved(at: CACurrentMediaTime()); scheduleReturn()
    }
    /// A waiting timer is left alone: activity only moves the return later, so it fires early at worst and waits again for what is
    /// left. This runs at every pen frame.
    private func scheduleReturn() {
        guard timer == nil, let wait = state.wake(at: CACurrentMediaTime()) else { return }
        let made = Timer(timeInterval: wait, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.timer = nil
                self.state.tick(at: CACurrentMediaTime()); self.scheduleReturn()
            }
        }
        RunLoop.main.add(made, forMode: .common); timer = made; timersMade += 1
    }
}
