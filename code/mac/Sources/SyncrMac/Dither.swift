import AppKit

/// Every duration of the Mac's motion, in one place; the phone's `Motion.kt` has the same names. Calm: nothing moves at
/// rest, motion only answers the user, every change runs 150 to 280 ms on ease-out (no springs, no bounce), appearing and
/// leaving is the soft front, line art is drawn on once, and only the waiting pen loops while the companion works.
package enum Motion {
    // The table: three durations and one easing.
    /// A press, a hover, a menu: the quickest thing that still reads as an answer.
    package static let quick: CFTimeInterval = 0.15
    /// Things appearing or leaving in place: the sticky title, a text line that changed.
    package static let standard: CFTimeInterval = 0.22
    /// Shape changes (the sidebar): the slowest ordinary motion.
    package static let slow: CFTimeInterval = 0.28
    /// Ease-out: starts fast, settles gently. The only easing.
    nonisolated(unsafe) static let easeOut = CAMediaTimingFunction(controlPoints: 0.2, 0, 0, 1)

    // Names for what uses them.
    /// The soft front of what the owner's own actions bring in or send away.
    package static let dissolve: CFTimeInterval = standard

    /// A companion card, picture or answer revealed from its top edge down.
    package static let reveal: CFTimeInterval = 0.42
    /// The same front run backwards when something is dismissed, replaced or undone: two thirds of the time.
    package static let leave: CFTimeInterval = reveal * 2 / 3
    /// A line of companion text that changed (a step's name): a plain fade, where a front would be noise.
    package static let textFade: CFTimeInterval = standard
    /// The sticky title appearing or leaving.
    package static let title: CFTimeInterval = dissolve
    /// The owner's own menus and panels.
    package static let menu: CFTimeInterval = quick
    /// Hover actions on a card.
    package static let hover: CFTimeInterval = quick
    /// A front does not start on the page while the pen is down or was active this recently (150 ms, in ns).
    static let penQuietNs: UInt64 = 150_000_000
}

/// A view that knows whether the phone's pen is writing on it: the note view. No front starts on it or inside it meanwhile.
@MainActor package protocol PenHost: NSView { var penBusy: Bool { get } }

/// What arrives and leaves does it on a soft front from its top edge down. With Reduce motion there is no front.
@MainActor package enum Dither {
    package static func pen(strokeOpen: Bool, idleNs: UInt64?) -> Bool { strokeOpen || (idleNs.map { $0 < Motion.penQuietNs } ?? false) }
    /// Whether the phone's pen is writing through `engine` now.
    package static func busy(_ engine: LiveInk) -> Bool { engine.strokeOpen || engine.penActive(within: Motion.penQuietNs) }
    /// A front that would start under a busy pen does not: the content lands finished, so nothing animates on the page under a
    /// stroke. The nearest `PenHost` around `view` says; a view outside one has no pen.
    private static func penDown(on view: NSView) -> Bool {
        guard freeze == nil else { return false }
        var around: NSView? = view
        while let here = around {
            if let host = here as? any PenHost { return host.penBusy }
            around = here.superview
        }
        return false
    }

    /// `SYNCR_MAC_DITHER_FREEZE=<0...1>` (checks and screenshots): every front stops at that point and stays.
    static let freeze: Double? = ProcessInfo.processInfo.environment["SYNCR_MAC_DITHER_FREEZE"].flatMap(Double.init).map { min(1, max(0, $0)) }

    package static let revealSeconds: CFTimeInterval = Motion.reveal

    /// The soft front, from the view's top edge down (the page's `softFront`): fully shown behind the front, fading to nothing
    /// over its last 23%. A gradient 1.3 view-heights tall hangs from the top edge inside the mask and grows with `scale(y:)`,
    /// so at 1 the view is whole. The render server plays the growth; the main thread does nothing while ink or typing runs.
    private static func softFront(_ view: NSView, _ layer: CALayer) -> (mask: CALayer, front: CAGradientLayer) {
        let mask = CALayer()
        mask.frame = layer.bounds
        let front = CAGradientLayer()
        let top = view.isFlipped ? 0 : layer.bounds.height
        front.colors = [CGColor.black, CGColor.black, CGColor.clear]
        front.locations = [0, 0.77, 1]
        front.startPoint = CGPoint(x: 0.5, y: view.isFlipped ? 0 : 1)
        front.endPoint = CGPoint(x: 0.5, y: view.isFlipped ? 1 : 0)
        front.bounds = CGRect(x: 0, y: 0, width: layer.bounds.width, height: layer.bounds.height * 1.3)
        front.anchorPoint = CGPoint(x: 0.5, y: view.isFlipped ? 0 : 1)
        front.position = CGPoint(x: layer.bounds.width / 2, y: top)
        mask.addSublayer(front)
        return (mask, front)
    }
    /// The front's size as a share of its full growth; a front this small shows nothing.
    private static func grown(_ share: Double) -> CATransform3D { CATransform3DMakeScale(1, max(0.001, share), 1) }

    /// Reveals `view` from its top edge down. Call once its frame is set and it is in its superview. `elapsed`: the reveal began that
    /// long ago on a view this one replaces (a card rebuilt as its text grows), and carries on from there.
    package static func reveal(_ view: NSView, duration: CFTimeInterval = revealSeconds, elapsed: CFTimeInterval = 0) {
        guard freeze != nil || (!AppPreferences.shared.reducedMotion && elapsed < duration) else { return }
        guard !penDown(on: view) else { return }
        view.wantsLayer = true
        guard let layer = view.layer, layer.bounds.width > 1, layer.bounds.height > 1 else { return }
        let (mask, front) = softFront(view, layer)
        if let freeze {
            front.transform = grown(freeze)
            layer.mask = mask
            return
        }
        let grow = CABasicAnimation(keyPath: "transform.scale.y")
        grow.fromValue = 0.001; grow.toValue = 1; grow.duration = duration
        if elapsed > 0 { grow.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) - elapsed }
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak layer, weak mask] in if let mask, layer?.mask === mask { layer?.mask = nil } }
        front.add(grow, forKey: "reveal")
        layer.mask = mask
        CATransaction.commit()
    }

    /// Takes `view` away the way it came, backwards and in two thirds of the time; `done` runs when it is gone
    /// (at once with Reduce motion). The view is left as it is: the caller removes it.
    package static func dissolveOut(_ view: NSView, duration: CFTimeInterval = Motion.leave, done: @escaping @MainActor () -> Void) {
        view.wantsLayer = true
        guard freeze != nil || !AppPreferences.shared.reducedMotion, !penDown(on: view), let layer = view.layer, layer.bounds.width > 1, layer.bounds.height > 1 else { done(); return }
        let (mask, front) = softFront(view, layer)
        if let freeze {
            front.transform = grown(1 - freeze)
            layer.mask = mask
            return
        }
        front.transform = grown(0)
        let shrink = CABasicAnimation(keyPath: "transform.scale.y")
        shrink.fromValue = 1; shrink.toValue = 0.001; shrink.duration = duration
        CATransaction.begin()
        CATransaction.setCompletionBlock { MainActor.assumeIsolated { done() } }
        front.add(shrink, forKey: "leave")
        layer.mask = mask
        CATransaction.commit()
    }

    /// Fades `view` in: for a line of text that changed, where a front would be noise.
    package static func fade(_ view: NSView, duration: CFTimeInterval = Motion.textFade) {
        guard !AppPreferences.shared.reducedMotion, !penDown(on: view) else { return }
        view.wantsLayer = true
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0; fade.toValue = 1; fade.duration = duration
        fade.timingFunction = Motion.easeOut
        view.layer?.add(fade, forKey: "fade")
    }
}
