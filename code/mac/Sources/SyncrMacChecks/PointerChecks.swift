import AppKit
import Foundation

/// Scroll frames from the phone, as the Mac turns them into trackpad-style events. Nothing here posts an event.
@MainActor func pointerScrollChecks() throws {
    var frames: [ScrollFrame] = []
    var natural = true
    let scroll = ScrollEmitter(natural: { natural }) { frames.append($0) }

    // A gesture is began, changed..., ended, in whole pixels, with the first frame carrying its delta.
    scroll.add(sx: 0, sy: 20, now: 1.00); scroll.add(sx: 0, sy: 8, now: 1.016); scroll.add(sx: 0, sy: -3, now: 1.032); scroll.end()
    try check(frames == [ScrollFrame(phase: .began, dx: 0, dy: 20), ScrollFrame(phase: .changed, dx: 0, dy: 8),
                         ScrollFrame(phase: .changed, dx: 0, dy: -3), ScrollFrame(phase: .ended, dx: 0, dy: 0)], "scroll runs began, changed, ended (\(frames))")
    try check(!scroll.active, "ended scroll is inactive")

    // Sub-pixel motion accumulates instead of being lost, and is dropped at the end instead of leaking into the next gesture.
    frames = []
    scroll.add(sx: 0, sy: 0.4, now: 2.0); scroll.add(sx: 0, sy: 0.4, now: 2.016); scroll.add(sx: 0, sy: 0.4, now: 2.032)
    try check(frames == [ScrollFrame(phase: .began, dx: 0, dy: 1)], "fractions add up to a pixel (\(frames))")
    scroll.end(); frames = []
    scroll.add(sx: 0, sy: 0.7, now: 3.0); scroll.end()
    try check(frames.isEmpty, "a gesture that never reached a pixel emits nothing, not even an end (\(frames))")
    scroll.add(sx: 0, sy: 0.4, now: 4.0)
    try check(frames.isEmpty, "the last gesture's remainder is not carried over")
    scroll.end()

    // Both axes, and a Mac set to non-natural scrolling flips them.
    frames = []
    scroll.add(sx: 5, sy: -6, now: 5.0); scroll.end()
    try check(frames.first == ScrollFrame(phase: .began, dx: 5, dy: -6), "both axes pass through in natural mode")
    natural = false; frames = []
    scroll.add(sx: 5, sy: -6, now: 6.0); scroll.add(sx: 1, sy: 1, now: 6.01); scroll.end()
    try check(frames.prefix(2) == [ScrollFrame(phase: .began, dx: -5, dy: 6), ScrollFrame(phase: .changed, dx: -1, dy: -1)], "non-natural direction flips the whole gesture")
    natural = true

    // A lost end packet cannot leave a scroll hanging: quiet for 150 ms ends it once; ending again is a no-op.
    frames = []
    scroll.add(sx: 0, sy: 10, now: 7.0)
    scroll.tick(now: 7.10); try check(scroll.active && frames.count == 1, "still scrolling inside the idle window")
    scroll.tick(now: 7.20); scroll.tick(now: 7.30); scroll.end()
    try check(frames.map(\.phase) == [.began, .ended], "idle timeout ends the scroll exactly once (\(frames))")

    // The event itself: continuous pixel scroll at the cursor, phase set, no momentum.
    let point = CGPoint(x: 321, y: 123)
    for (frame, phase) in [(ScrollFrame(phase: .began, dx: 3, dy: -9), 1), (ScrollFrame(phase: .changed, dx: 0, dy: 4), 2), (ScrollFrame(phase: .ended, dx: 0, dy: 0), 4)] {
        guard let event = RemotePointer.scrollEvent(frame, at: point, source: nil) else { throw CheckFailure(description: "scroll event was not built") }
        try check(event.type == .scrollWheel && event.getIntegerValueField(.scrollWheelEventIsContinuous) == 1, "scroll event is continuous")
        try check(event.getIntegerValueField(.scrollWheelEventScrollPhase) == Int64(phase), "phase \(phase) is set")
        try check(event.getIntegerValueField(.scrollWheelEventMomentumPhase) == 0, "no momentum phase")
        try check(event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1) == Int64(frame.dy) && event.getIntegerValueField(.scrollWheelEventPointDeltaAxis2) == Int64(frame.dx), "pixel deltas carry through (axis1 vertical, axis2 horizontal)")
        try check(event.location == point, "event sits at the cursor")
    }

    // Wire: `se` is optional, round-trips, and a packet without it is an ordinary one.
    let end = PointerPacket(seq: 9, dx: 0, dy: 0, sx: 0, sy: 0, buttons: 0, click: 0, scrollEnd: true)
    try check(try roundTripped(LinkControl.pointer(end)) == .pointer(end), "scroll end round-trips")
    try check(writtenJSON(LinkControl.pointer(PointerPacket(seq: 1, dx: 1, dy: 0, sx: 0, sy: 0, buttons: 0, click: 0)))["se"] == nil, "ordinary packets carry no se key")
    guard case .pointer(_, _, _, _, let oldScrollY, _, _, let oldScrollEnd, _) = try parseControl(#"{"t":"pointer","v":1,"seq":2,"dx":0,"dy":0,"sx":3,"sy":4,"buttons":0,"click":0}"#) else { throw CheckFailure(description: "legacy pointer packet did not parse") }
    try check(!oldScrollEnd && oldScrollY == 4, "a packet from a phone without se is still a plain scroll")
}

/// Link K.3: after a drop an approved Trackpad session may be taken up again, once, by the same phone, for a short while.
func pointerResumeChecks() throws {
    var resume = PointerResume()
    try check(!resume.take(phone: "A", at: 0), "a phone that never dropped under an approved session asks for consent")
    resume.dropped(phone: "A", at: 100)
    try check(!resume.take(phone: "B", at: 101), "another phone is not covered")
    try check(resume.take(phone: "A", at: 110), "the same phone, ten seconds later, takes it up again")
    try check(!resume.take(phone: "A", at: 111), "and only once")
    resume.dropped(phone: "A", at: 200)
    try check(!resume.take(phone: "A", at: 200 + PointerResume.window + 1), "after the window it asks again")
    resume.dropped(phone: "A", at: 300); resume.forget(phone: "A")
    try check(!resume.take(phone: "A", at: 301), "a phone that turned Trackpad off or was forgotten is not resumed")
    resume.dropped(phone: "A", at: 400); resume.forgetAll()
    try check(!resume.take(phone: "A", at: 401), "turning the link off forgets every resume")
}

/// Deepen-link-v2 H.1: the debug pointer recorder keeps the stage times, counts late and dropped packets and sequence gaps, and a normal
/// run stamps nothing.
func pointerTraceChecks() throws {
    try check(!PointerTrace.enabled || ProcessInfo.processInfo.environment["SYNCR_MAC_DEBUG_REPLAY"] == "1" || CommandLine.arguments.contains("--debug-replay"),
              "pointer stamps are on only with the debug flag")
    let recorder = PointerRecorder()
    try check(recorder.report().contains("packets=0"), "an empty recorder reports no packets")
    func packet(_ seq: UInt64, stale: Bool = false, stamps: PointerTrace.Stamps?) -> PointerPacket {
        var p = PointerPacket(seq: seq, dx: 1, dy: 0, sx: 0, sy: 0, buttons: 0, click: 0)
        p.stale = stale; p.trace = stamps; return p
    }
    // Read at 1 ms, decoded 0.1 ms later, at the injector 0.3 ms after the read, built 0.5 ms after it; the phone sent it 2 ms before the read
    // (clock offset 0.25 ms, its ts is whole ms).
    let ms: (Double) -> UInt64 = { UInt64($0 * 1e6) }
    func stamps(_ readMs: Double) -> PointerTrace.Stamps {
        PointerTrace.Stamps(read: ms(readMs), decoded: ms(readMs + 0.1), sentOnMacMs: readMs - 2, offsetMs: 0.25, sentMs: readMs - 2.25)
    }
    recorder.built(packet(1, stamps: stamps(10)), injector: ms(10.3), built: ms(10.5), events: 1)
    recorder.built(packet(2, stamps: stamps(20)), injector: ms(20.3), built: ms(20.5), events: 2)
    recorder.built(packet(4, stale: true, stamps: stamps(30)), injector: ms(30.3), built: ms(30.5), events: 0)   // 3 never arrived
    recorder.dropped(packet(5, stamps: nil), late: true)
    recorder.built(packet(9, stamps: nil), injector: 0, built: 0, events: 5)   // no stamps (debug flag off for it): not counted
    let line = recorder.report()
    try check(line.contains("packets=3 events=3 late=2 dropped=1 gaps=1 without-ts=0"), "counts: packets, events, late (stale and too old), dropped, a sequence gap (\(line))")
    try check(line.contains("clock-offset=0.250"), "the offset is printed (\(line))")
    try check(line.contains("decoded p50=0.100") && line.contains("injector p50=0.300") && line.contains("built p50=0.500"), "stages from the read (\(line))")
    try check(line.contains("from-send (ms): read p50=2.000") && line.contains("built p50=2.500"), "stages from the phone's ts, through the offset (\(line))")
    try check(line.contains("from-send-offset-0 (ms): built p50=2.750"), "and with no offset (\(line))")
    recorder.reset()
    try check(recorder.report().contains("packets=0 events=0 late=0 dropped=0 gaps=0"), "reset clears everything")
}

/// Deepen-link-v2 T.2: the injector, off the main thread. Nothing here posts an event: every event goes to the check's sink, and the
/// cursor, displays and clocks are the check's.
@MainActor func pointerInjectorChecks() throws {
    final class Rig {
        let injector = PointerInjector()
        var events: [CGEventType] = []
        var now: UInt64 = 10_000_000_000
        var seconds = 100.0
        var listed = 0
        init() {
            injector.sink = { [unowned self] in events.append($0.type) }
            injector.cursor = { CGPoint(x: 100, y: 100) }
            injector.listDisplays = { [unowned self] in listed += 1; return [CGRect(x: 0, y: 0, width: 1000, height: 800)] }
            injector.nowNs = { [unowned self] in now }
            injector.nowSeconds = { [unowned self] in seconds }
        }
        func packet(_ seq: UInt64, dx: Double = 0, sy: Double = 0, buttons: Int = 0, click: Int = 0, readAgoMs: Double = 1, sentAgoMs: Double? = nil) -> PointerPacket {
            var p = PointerPacket(seq: seq, dx: dx, dy: 0, sx: 0, sy: sy, buttons: buttons, click: click)
            p.readNs = now - UInt64(readAgoMs * 1e6)
            if let ago = sentAgoMs { p.sentOnMacMs = Double(now) / 1e6 - ago }
            return p
        }
    }
    let a = SessionRig(), b = SessionRig()

    // A late packet (by the Mac's clock since the read) moves nothing and presses nothing; a release still releases.
    var r = Rig()
    r.injector.arm(a.session)
    r.injector.receive(r.packet(1, dx: 5, buttons: 1), from: a.session)
    try check(r.events == [.leftMouseDragged, .leftMouseDown] || r.events == [.mouseMoved, .leftMouseDown], "a fresh press moves and presses (\(r.events))")
    r.events = []
    r.injector.receive(r.packet(2, dx: 9, buttons: 1, readAgoMs: 250), from: a.session)
    try check(r.events.isEmpty && r.injector.buttonHeld, "a late packet in a drag neither moves nor releases (\(r.events))")
    r.injector.receive(r.packet(3, dx: 9, buttons: 0, readAgoMs: 250), from: a.session)
    try check(r.events == [.leftMouseUp] && !r.injector.buttonHeld, "a late release still releases (\(r.events))")
    r.events = []
    r.injector.receive(r.packet(4, dx: 9, buttons: 1, click: 1, readAgoMs: 250), from: a.session)
    try check(r.events.isEmpty && !r.injector.buttonHeld, "a late press or click does nothing: no button held (\(r.events))")
    try check(r.injector.armedSession === a.session, "a late packet never ends the session")

    // Late by the phone's `ts` (placed on the Mac's clock), though it was read a moment ago.
    r.injector.receive(r.packet(5, dx: 3, buttons: 1, sentAgoMs: 260), from: a.session)
    try check(r.events.isEmpty && !r.injector.buttonHeld, "a packet late by ts is neutered (\(r.events))")
    r.injector.receive(r.packet(6, dx: 3, sentAgoMs: 150), from: a.session)
    try check(r.events == [.mouseMoved], "a packet 150 ms old by ts moves (\(r.events))")

    // The `seq` rule stays: an old or repeated packet makes nothing.
    r.events = []
    r.injector.receive(r.packet(6, dx: 3), from: a.session); r.injector.receive(r.packet(2, dx: 3), from: a.session)
    try check(r.events.isEmpty, "an old seq is refused")

    // A session that is not the armed one is refused, and holds nothing.
    r.injector.receive(r.packet(100, dx: 3, buttons: 1), from: b.session)
    try check(r.events.isEmpty && !r.injector.buttonHeld, "a foreign session makes no events and holds no button")
    try check(!r.injector.disarm(b.session) && r.injector.armedSession === a.session, "a foreign session cannot disarm the armed one")

    // Disarm mid-drag: the button is released at once and later packets from that session are refused.
    r = Rig(); r.injector.arm(a.session)
    r.injector.receive(r.packet(1, dx: 2, buttons: 1), from: a.session)
    r.injector.receive(r.packet(2, dx: 2, buttons: 1), from: a.session)
    try check(r.injector.buttonHeld, "dragging")
    r.events = []
    try check(r.injector.disarm(a.session), "the armed session disarms")
    try check(r.events == [.leftMouseUp] && !r.injector.buttonHeld, "disarm mid-drag releases the button (\(r.events))")
    r.injector.receive(r.packet(3, dx: 2, buttons: 1), from: a.session)
    try check(r.events == [.leftMouseUp] && r.injector.armedSession == nil, "after disarm nothing is injected")

    // A scroll open at disarm is ended, and a new arm starts its `seq` over.
    r = Rig(); r.injector.arm(a.session)
    r.injector.receive(r.packet(7, sy: 12), from: a.session)
    r.events = []
    r.injector.disarm(a.session)
    try check(r.events == [.scrollWheel], "disarm ends an open scroll (\(r.events))")
    r.injector.arm(a.session); r.events = []
    r.injector.receive(r.packet(1, dx: 1), from: a.session)
    try check(r.events == [.mouseMoved], "a new arm starts seq again")

    // The lease (main thread, every 100 ms): a held drag gone quiet, and Accessibility asked there rather than per packet.
    r = Rig(); r.injector.arm(a.session)
    r.injector.receive(r.packet(1, dx: 1, buttons: 1), from: a.session)
    r.seconds += 1.0
    try check(r.injector.lease(trusted: true) == .ok, "a drag quiet for 1 s is kept")
    r.seconds += 0.3
    try check(r.injector.lease(trusted: true) == .timedOut, "a drag quiet past 1.2 s times out")
    try check(r.injector.lease(trusted: false) == .permissionLost, "the lease finds Accessibility removed")
    r.events = []
    r.injector.receive(r.packet(2, dx: 1, buttons: 1), from: a.session)
    try check(r.events.isEmpty, "with Accessibility removed no packet is injected before the session is stopped")
    r.injector.disarm(a.session)
    try check(!r.injector.buttonHeld, "stopping after the lease leaves no button held")
    try check(PointerInjector().lease(trusted: true) == .idle, "nothing armed: idle")

    // The display list is kept between packets and listed again after a display change.
    r = Rig(); r.injector.arm(a.session)
    for seq in 1...20 { r.injector.receive(r.packet(UInt64(seq), dx: 1), from: a.session) }
    try check(r.listed == 1, "displays are listed once for many packets (\(r.listed))")
    r.injector.displaysDidChange()
    r.injector.receive(r.packet(21, dx: 1), from: a.session)
    try check(r.listed == 2, "a display change lists them again (\(r.listed))")
    r.injector.disarm(a.session)

    try pointerMainBlockedCheck()
}

/// The main thread blocked for 100 ms while packets arrive: each is still built within 1 ms of its read (deepen-link-v2 amendment to T).
/// The packets go through a real session on another queue, as the connection's queue does, into the injector.
@MainActor private func pointerMainBlockedCheck() throws {
    final class Times: @unchecked Sendable {
        let lock = NSLock()
        var read: [UInt64: UInt64] = [:]
        var built: [UInt64] = []
        var seq: UInt64 = 0
    }
    let times = Times()
    let injector = PointerInjector()
    injector.cursor = { CGPoint(x: 100, y: 100) }
    injector.listDisplays = { [CGRect(x: 0, y: 0, width: 1000, height: 800)] }
    let rig = SessionRig(pointer: { session, packet in injector.receive(packet, from: session) })
    try rig.welcome(v: 1)
    injector.arm(rig.session)
    injector.sink = { _ in
        let now = monotonicNs()
        times.lock.withLock { if let r = times.read[times.seq] { times.built.append(now - r) } }
    }
    let queue = DispatchQueue(label: "check.pointer.connection", qos: .userInteractive)
    let done = DispatchSemaphore(value: 0)
    let session: LinkSession = rig.session
    queue.async {
        for i in 1...25 {
            let seq = UInt64(i)
            let read = monotonicNs()
            times.lock.withLock { times.seq = seq; times.read[seq] = read }
            session.pointerReadNs = read
            session.receive(.control(.pointer(PointerPacket(seq: seq, dx: 1, dy: 0, sx: 0, sy: 0, buttons: 0, click: 0))), at: monotonicNs())
            Thread.sleep(forTimeInterval: 0.004)
        }
        done.signal()
    }
    Thread.sleep(forTimeInterval: 0.1)  // the main thread is busy for 100 ms while the packets arrive
    done.wait()
    injector.disarm(rig.session)
    let built = times.lock.withLock { times.built }
    let worst = Double(built.max() ?? .max) / 1e6
    try check(built.count == 25, "every packet was built while the main thread was blocked (\(built.count) of 25)")
    try check(worst < 1.0, String(format: "every packet built within 1 ms of its read with main blocked (worst %.3f ms)", worst))
    print(String(format: "Pointer with the main thread blocked 100 ms: 25 packets, read to built worst %.3f ms", worst))
}
