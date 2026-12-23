import AppKit
// Accessibility exposes legacy C globals without Swift concurrency annotations.
@preconcurrency import ApplicationServices

/// One frame of a trackpad-style scroll: whole pixels, with the phase apps use to tell a gesture's start and end.
package struct ScrollFrame: Equatable {
    package enum Phase: Int64 { case began = 1, changed = 2, ended = 4 }  // kCGScrollPhase*
    package var phase: Phase
    package var dx: Int32
    package var dy: Int32
    package init(phase: Phase, dx: Int32, dy: Int32) { self.phase = phase; self.dx = dx; self.dy = dy }
}

/// Turns the phone's per-frame scroll deltas into began, changed, ended frames. Sub-pixel remainders carry between
/// frames inside one gesture and are dropped at its end. A gesture that goes quiet is ended by `tick`, so a lost end
/// packet cannot leave an app waiting in mid-scroll. `natural` is asked once per gesture.
package final class ScrollEmitter {
    static let idle = 0.15
    private let emit: (ScrollFrame) -> Void
    private let natural: () -> Bool
    private var remainder = CGPoint.zero
    private var sign: CGFloat = 1
    private var lastInput = 0.0
    /// A began frame has gone out and no ended frame has.
    package private(set) var active = false
    private var pending = false

    package init(natural: @escaping () -> Bool, emit: @escaping (ScrollFrame) -> Void) { self.natural = natural; self.emit = emit }

    /// Finger down the pad (positive dy) moves the page down, as on a Mac trackpad with natural scrolling.
    static func systemNatural() -> Bool { UserDefaults.standard.object(forKey: "com.apple.swipescrolldirection") as? Bool ?? true }

    package func add(sx: Double, sy: Double, now: Double) {
        if !pending && !active { pending = true; remainder = .zero; sign = natural() ? 1 : -1 }
        lastInput = now
        remainder.x += CGFloat(sx) * sign; remainder.y += CGFloat(sy) * sign
        let x = Int32(remainder.x.rounded(.towardZero)), y = Int32(remainder.y.rounded(.towardZero))
        guard x != 0 || y != 0 else { return }
        remainder.x -= CGFloat(x); remainder.y -= CGFloat(y)
        emit(ScrollFrame(phase: active ? .changed : .began, dx: x, dy: y))
        active = true
    }

    package func end() {
        if active { emit(ScrollFrame(phase: .ended, dx: 0, dy: 0)) }
        active = false; pending = false; remainder = .zero
    }

    package func tick(now: Double) { if (active || pending) && now - lastInput > Self.idle { end() } }
}

/// Which phones may take Trackpad control up again without the consent sheet: only one whose approved session ended because the
/// link dropped (not because the phone or the owner turned it off), only for `window` seconds after that, and once. What was allowed over
/// Bluetooth, which is sealed, does not carry over to Wi-Fi, which is not. Pure, so it is
/// checked without a screen. The Mac still requires Accessibility, and every button is released when the session ends.
package struct PointerResume {
    package static let window: Double = 30
    private var until: [String: (limit: Double, sealed: Bool)] = [:]
    package init() {}

    package mutating func dropped(phone: String, sealed: Bool, at now: Double) { until[phone] = (now + Self.window, sealed) }
    package mutating func forget(phone: String) { until[phone] = nil }
    package mutating func forgetAll() { until = [:] }
    /// True once for a phone that dropped less than `window` seconds ago.
    package mutating func take(phone: String, sealed: Bool, at now: Double) -> Bool {
        guard let last = until.removeValue(forKey: phone) else { return false }
        return now <= last.limit && (sealed || !last.sealed)
    }
}

/// Only the explicitly approved paired connection may inject pointer events. No keyboard input. This is the main-thread half: consent,
/// the Accessibility check, the resume window and the lease timer. Packets go from the connection's queue straight to `injector`, which
/// owns the armed session and everything a packet touches (deepen-link-v2 T.2).
@MainActor package final class RemotePointer {
    private var resume = PointerResume()
    /// Thread-safe; the session factory hands it to every connection.
    nonisolated let injector = PointerInjector()
    private var owner: LinkSession? { injector.armedSession }
    /// A phone has Mac control (Trackpad mode) right now.
    package var isOn: Bool { owner != nil }
    private weak var pending: LinkSession?
    private var consent: SheetDialog?
    private var consentID = UUID()
    private var timer: Timer?
    /// The pen's screen shape the phone was last told, so a change (the cursor went to another screen, a display changed size) is told again.
    private var sentAspect: Double?
    /// The window the consent sheet goes on; it is brought up if it was put away. Never ask without one: the dialog would then
    /// run app-modal inside this main-queue block, and no other main-queue work (saves, the pen, the link) until it was answered.
    package var consentWindow: () -> NSWindow? = { nil }
    /// Whether macOS lets Syncr move the pointer, asking the user to allow it when `prompt`. Checks answer for themselves.
    private let trusted: (_ prompt: Bool) -> Bool

    package init(trusted: @escaping (Bool) -> Bool = RemotePointer.accessibility) { self.trusted = trusted }

    package nonisolated static func accessibility(_ prompt: Bool) -> Bool {
        prompt ? AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary) : AXIsProcessTrusted()
    }

    package func request(_ session: LinkSession, version: Int, on: Bool) {
        guard version == 1 else { report(session, false, "Update Syncr on both the phone and the Mac."); return }
        if !on {
            if let id = session.phoneId { resume.forget(phone: id) }
            stop(session); report(session, false, "Trackpad is off."); return
        }
        if owner === session { report(session, true, "Trackpad connected", aspect: injector.penAspect()); return }
        if pending === session { return }
        // The link dropped under an approved session a moment ago and the same phone is back: no sheet, buttons all released.
        if owner == nil, pending == nil, let id = session.phoneId, resume.take(phone: id, sealed: session.config.overBluetooth, at: CACurrentMediaTime()), trusted(false) {
            grant(session); return
        }
        guard owner == nil && pending == nil else { report(session, false, "Another phone controls the Mac."); return }
        guard let window = consentWindow() else { report(session, false, "Open Syncr on the Mac, then ask again."); return }
        pending = session
        let requestID = UUID(); consentID = requestID
        report(session, false, "Click Allow on your Mac to use Trackpad.")
        let finish: @MainActor (Bool) -> Void = { [weak self, weak session] allowed in
            guard let self, let session, self.pending === session, self.consentID == requestID else { return }
            self.consent = nil
            guard allowed else { self.pending = nil; self.report(session, false, "The Mac said no to Trackpad."); return }
            guard self.trusted(false) else {
                _ = self.trusted(true)
                self.report(session, false, "On the Mac, turn on Syncr in System Settings → Privacy & Security → Accessibility. Trackpad starts by itself.")
                self.awaitPermission(session, requestID)
                return
            }
            self.pending = nil
            self.grant(session)
        }
        if !window.isVisible { window.makeKeyAndOrderFront(nil) }
        consent = SheetDialog.confirm(over: window, title: "Allow \(session.phoneName) to control the pointer?",
                                      detail: "Its pen and fingers will move the cursor, click, draw and scroll in any app. It cannot type. "
                                          + (session.config.overBluetooth ? "" : "Wi-Fi is not encrypted here, so use a network you trust. ") + "Leaving Trackpad or disconnecting stops it.",
                                      ok: "Allow", cancel: "Not now", onReturn: false, done: finish)
    }

    #if SYNCR_DEBUG_CONTROL
    /// Debug only: arms this phone's session without the consent sheet, with the recorder in place of the final post. False when a
    /// phone already has control.
    func debugArm(_ session: LinkSession) -> Bool {
        guard PointerTrace.enabled, owner == nil, pending == nil else { return false }
        PointerTrace.recorder.reset()
        injector.armRecording(session)
        granted(session)
        return true
    }
    #endif

    /// The owner allowed this session but macOS has not yet: looks once a second, for two minutes. Turning Trackpad off, or the link
    /// closing, takes `pending` away and ends it (`stop`).
    private func awaitPermission(_ session: LinkSession, _ requestID: UUID, tries: Int = 120) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self, weak session] in
            MainActor.assumeIsolated {
                guard let self, let session, self.pending === session, self.consentID == requestID else { return }
                if self.trusted(false) { self.pending = nil; self.grant(session) }
                else if tries > 1 { self.awaitPermission(session, requestID, tries: tries - 1) }
                else { self.pending = nil; self.report(session, false, "The Mac still doesn't let Syncr move the pointer. Allow it under Accessibility, then ask again.") }
            }
        }
    }

    private func grant(_ session: LinkSession) {
        injector.arm(session)
        granted(session)
    }

    /// The injector is armed for `session`: the phone is told and the lease timer starts.
    private func granted(_ session: LinkSession) {
        sentAspect = injector.penAspect()
        report(session, true, "Trackpad connected", aspect: sentAspect)
        timer?.invalidate()
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkLease() }
        }
        self.timer = timer; RunLoop.main.add(timer, forMode: .common)
    }

    /// Ends the session and releases every button and scroll. `resumable`: the link dropped under it, so the same phone may take it
    /// up again for a short while without asking.
    package func stop(_ session: LinkSession, resumable: Bool = false) {
        if resumable, owner === session, let id = session.phoneId { resume.dropped(phone: id, sealed: session.config.overBluetooth, at: CACurrentMediaTime()) }
        if pending === session {
            pending = nil; consentID = UUID()
            let open = consent
            consent = nil
            open?.dismiss()
        }
        guard injector.disarm(session) else { return }
        timer?.invalidate(); timer = nil
    }

    func forget(phone: String) { resume.forget(phone: phone) }

    package func stopAll() {
        resume.forgetAll()
        if let pending { stop(pending) }
        if let owner { stop(owner) }
        injector.releaseAll()
    }

    /// Every 100 ms while a phone has control: the Accessibility answer is asked here, not per packet.
    private func checkLease() {
        guard let owner else { timer?.invalidate(); timer = nil; injector.releaseAll(); return }
        switch injector.lease(trusted: trusted(false)) {
        case .idle: break
        case .ok:
            if let aspect = injector.penAspect(), aspect != sentAspect { sentAspect = aspect; report(owner, true, "Trackpad connected", aspect: aspect) }
        case .timedOut:
            stop(owner)
            report(owner, false, "Trackpad paused: nothing came from the phone for a while.")
        case .permissionLost:
            stop(owner)
            report(owner, false, "The Mac no longer lets Syncr move the pointer. Turn Syncr on under Accessibility there.")
        }
    }

    /// A continuous (pixel) scroll event at the cursor, phased like a real trackpad's so apps scroll smoothly and settle.
    package nonisolated static func scrollEvent(_ frame: ScrollFrame, at point: CGPoint, source: CGEventSource?) -> CGEvent? {
        guard let event = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
                                  wheel1: frame.dy, wheel2: frame.dx, wheel3: 0) else { return nil }
        event.location = point
        event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        event.setIntegerValueField(.scrollWheelEventScrollPhase, value: frame.phase.rawValue)
        event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: 0)
        return event
    }

    private func report(_ session: LinkSession, _ ready: Bool, _ message: String, aspect: Double? = nil) {
        session.onExecutor { session.tellPointer(ready: ready, message, aspect: aspect) }
    }
}
