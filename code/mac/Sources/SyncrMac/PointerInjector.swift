import AppKit
// Accessibility exposes legacy C globals without Swift concurrency annotations.
@preconcurrency import ApplicationServices

/// Turns the armed phone's trackpad packets into mouse and scroll events, on the thread that decoded them (the connection's queue):
/// once a session is armed, a packet never waits for the main thread (deepen-link-v2 T.2). Arming and disarming are `RemotePointer`'s,
/// on main: consent, the Accessibility check, the registry guard and the lease timer stay there.
///
/// One lock owns everything a packet touches: the armed session, `seq`, the button state, the scroll emitter, the lease clock, the
/// event source, the display list and the last Accessibility answer. Events are posted while it is held, so two connections (or a
/// packet and the lease timer) never interleave events.
///
/// Kept between packets: the event source (made when a session is armed), the display list (dropped by a display reconfiguration
/// callback and listed again on the next packet) and the Accessibility answer (asked by the lease timer, not per packet).
package final class PointerInjector: @unchecked Sendable {
    /// What the lease timer found.
    package enum Lease: Equatable { case idle, ok, timedOut, permissionLost }

    /// A held drag with no packet for this long is released and the session ends (the phone sends a heartbeat every 150 ms).
    static let dragTimeout = 1.2

    private let lock = NSLock()
    private weak var armed: LinkSession?
    private var sequence: UInt64 = 0
    private var leftDown = false
    private var dragClickCount = 1
    private var lastInput = 0.0
    private var source: CGEventSource?
    private var displays: [CGRect]?
    private var trusted = true
    #if SYNCR_DEBUG_CONTROL
    /// Debug only (`armRecording`): events are counted instead of posted.
    private var recording = false
    private var recorded = 0
    #else
    private var recording: Bool { false }
    #endif
    private var watchingDisplays = false
    private lazy var scroll = ScrollEmitter(natural: ScrollEmitter.systemNatural) { [unowned self] frame in
        if let event = RemotePointer.scrollEvent(frame, at: self.cursor(), source: self.source) { self.deliver(event) }
    }

    /// Checks only, set before a session is armed: every event goes here instead of to the system.
    package var sink: ((CGEvent) -> Void)?
    /// Where the cursor is now. Checks replace it so nothing depends on the real mouse.
    package var cursor: () -> CGPoint = { CGEvent(source: nil)?.location ?? .zero }
    /// The active displays' bounds, listed again after a reconfiguration. Checks replace it.
    package var listDisplays: () -> [CGRect] = PointerInjector.activeDisplays
    /// The clock packets are judged by (`monotonicNs`). Checks replace it.
    package var nowNs: () -> UInt64 = monotonicNs
    /// The lease clock, seconds. Checks replace it.
    package var nowSeconds: () -> Double = CACurrentMediaTime

    package init() {}
    deinit {
        if watchingDisplays { CGDisplayRemoveReconfigurationCallback(Self.displaysChanged, Unmanaged.passUnretained(self).toOpaque()) }
    }

    // MARK: Main thread: arming

    /// The session whose packets are injected, if any.
    package var armedSession: LinkSession? { lock.withLock { armed } }
    /// A drag is held right now (checks).
    package var buttonHeld: Bool { lock.withLock { leftDown } }

    /// Main: [session] may inject from now on.
    package func arm(_ session: LinkSession) { lock.withLock { armLocked(session) } }

    #if SYNCR_DEBUG_CONTROL
    /// Main, debug only: as `arm`, with the events counted instead of posted.
    func armRecording(_ session: LinkSession) { lock.withLock { armLocked(session); recording = true; recorded = 0 } }
    #endif

    private func armLocked(_ session: LinkSession) {
        if !watchingDisplays {
            watchingDisplays = true
            CGDisplayRegisterReconfigurationCallback(Self.displaysChanged, Unmanaged.passUnretained(self).toOpaque())
        }
        releaseLocked()
        armed = session; sequence = 0; lastInput = nowSeconds(); trusted = true
        #if SYNCR_DEBUG_CONTROL
        recording = false
        #endif
        source = CGEventSource(stateID: .hidSystemState)
        displays = nil
    }

    /// Main: ends [session]'s control and releases every button and scroll. False when it was not the armed one.
    @discardableResult package func disarm(_ session: LinkSession) -> Bool {
        lock.withLock {
            guard armed === session else { return false }
            releaseLocked()
            armed = nil; source = nil
            #if SYNCR_DEBUG_CONTROL
            recording = false
            #endif
            return true
        }
    }

    /// Main: releases every button and scroll, armed or not.
    func releaseAll() { lock.withLock { releaseLocked() } }

    /// Main, on the lease timer: re-checks the Accessibility answer, ends a quiet scroll and judges a held drag.
    package func lease(trusted isTrusted: Bool) -> Lease {
        lock.withLock {
            guard armed != nil else { releaseLocked(); return .idle }
            trusted = isTrusted
            if !isTrusted && !recording { return .permissionLost }
            let now = nowSeconds()
            scroll.tick(now: now)
            if leftDown && now - lastInput > Self.dragTimeout { return .timedOut }
            return .ok
        }
    }

    // MARK: Any thread: packets

    /// The connection's queue: one packet from [session]. Refused (no events) when [session] is not the armed one, the packet is out of
    /// order, or Accessibility was found removed. A late packet is neutered (`PointerPacket.late`), never refused: a release and the
    /// end of a scroll still go through, and the session carries on.
    package func receive(_ incoming: PointerPacket, from session: LinkSession) {
        let now = nowNs()
        lock.lock(); defer { lock.unlock() }
        guard armed === session, incoming.seq > sequence, trusted || recording else {
            #if SYNCR_DEBUG_CONTROL
            if PointerTrace.enabled, recording { PointerTrace.recorder.dropped(incoming, late: false) }
            #endif
            return
        }
        var marked = incoming
        marked.stale = incoming.late(atNs: now)
        let packet = marked.droppingLateMotion(buttonDown: leftDown)
        sequence = packet.seq; lastInput = nowSeconds()
        // Moving, pressing or clicking is never part of a scroll: close it first so the page settles before the cursor acts.
        if packet.dx != 0 || packet.dy != 0 || packet.buttons != 0 || packet.click != 0 { scroll.end() }
        let current = cursor()
        let point = nearestScreenPoint(CGPoint(x: current.x + packet.dx, y: current.y + packet.dy))
        if packet.dx != 0 || packet.dy != 0 {
            mouse(leftDown ? .leftMouseDragged : .mouseMoved, point, .left, dx: packet.dx, dy: packet.dy)
        }
        let pressed = packet.buttons == 1
        let wasDown = leftDown
        if pressed != leftDown {
            if pressed { dragClickCount = packet.click == 3 ? 2 : 1 }
            mouse(pressed ? .leftMouseDown : .leftMouseUp, point, .left, count: dragClickCount)
            leftDown = pressed
        }
        if !leftDown && !wasDown && packet.click != 0 {
            let button: CGMouseButton = packet.click == 2 ? .right : .left
            let count = packet.click == 3 ? 2 : 1
            for i in 1...count {
                mouse(button == .right ? .rightMouseDown : .leftMouseDown, point, button, count: i)
                mouse(button == .right ? .rightMouseUp : .leftMouseUp, point, button, count: i)
            }
        }
        if packet.sx != 0 || packet.sy != 0 { scroll.add(sx: packet.sx, sy: packet.sy, now: lastInput) }
        if packet.scrollEnd { scroll.end() }
        #if SYNCR_DEBUG_CONTROL
        if recording, PointerTrace.enabled {
            PointerTrace.recorder.built(packet, injector: now, built: monotonicNs(), events: recorded)
            recorded = 0
        }
        #endif
    }

    // MARK: Lock held

    private func releaseLocked() {
        scroll.end()
        if leftDown { mouse(.leftMouseUp, cursor(), .left, count: dragClickCount) }
        leftDown = false
    }

    /// The one place an event leaves: posted to the system, counted (debug recorder) or handed to a check.
    private func deliver(_ event: CGEvent) {
        if let sink { sink(event); return }
        #if SYNCR_DEBUG_CONTROL
        if recording { recorded += 1; return }
        #endif
        event.post(tap: .cghidEventTap)
    }

    private func mouse(_ type: CGEventType, _ point: CGPoint, _ button: CGMouseButton, dx: Double = 0, dy: Double = 0, count: Int = 1) {
        guard let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: button) else { return }
        event.setIntegerValueField(.mouseEventClickState, value: Int64(count))
        event.setIntegerValueField(.mouseEventDeltaX, value: Int64(dx.rounded()))
        event.setIntegerValueField(.mouseEventDeltaY, value: Int64(dy.rounded()))
        deliver(event)
    }

    private func nearestScreenPoint(_ point: CGPoint) -> CGPoint {
        let rects: [CGRect]
        if let displays { rects = displays } else { rects = listDisplays(); displays = rects }
        guard !rects.isEmpty else { return point }
        if rects.contains(where: { $0.contains(point) }) { return point }
        return rects.map { r in CGPoint(x: min(max(point.x, r.minX), r.maxX - 1), y: min(max(point.y, r.minY), r.maxY - 1)) }
            .min { hypot($0.x - point.x, $0.y - point.y) < hypot($1.x - point.x, $1.y - point.y) } ?? point
    }

    /// A display was added, removed, moved or resized: list them again on the next packet.
    package func displaysDidChange() { lock.withLock { displays = nil } }

    static func activeDisplays() -> [CGRect] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32); var count: UInt32 = 0
        guard CGGetActiveDisplayList(32, &ids, &count) == .success else { return [] }
        return ids.prefix(Int(count)).map(CGDisplayBounds)
    }

    private static let displaysChanged: CGDisplayReconfigurationCallBack = { _, flags, info in
        guard let info, !flags.contains(.beginConfigurationFlag) else { return }
        Unmanaged<PointerInjector>.fromOpaque(info).takeUnretainedValue().displaysDidChange()
    }
}
