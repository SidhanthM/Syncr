import AppKit
import Foundation
import SyncrMacKit
import SyncrCheckKit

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

}

/// Link K.3: after a drop an approved Trackpad session may be taken up again, once, by the same phone, for a short while.
func pointerResumeChecks() throws {
    var resume = PointerResume()
    try check(!resume.take(phone: "A", sealed: false, at: 0), "a phone that never dropped under an approved session asks for consent")
    resume.dropped(phone: "A", sealed: false, at: 100)
    try check(!resume.take(phone: "B", sealed: false, at: 101), "another phone is not covered")
    try check(resume.take(phone: "A", sealed: false, at: 110), "the same phone, ten seconds later, takes it up again")
    try check(!resume.take(phone: "A", sealed: false, at: 111), "and only once")
    resume.dropped(phone: "A", sealed: false, at: 200)
    try check(!resume.take(phone: "A", sealed: false, at: 200 + PointerResume.window + 1), "after the window it asks again")
    resume.dropped(phone: "A", sealed: false, at: 300); resume.forget(phone: "A")
    try check(!resume.take(phone: "A", sealed: false, at: 301), "a phone that turned Trackpad off or was forgotten is not resumed")
    resume.dropped(phone: "A", sealed: false, at: 400); resume.forgetAll()
    try check(!resume.take(phone: "A", sealed: false, at: 401), "turning the link off forgets every resume")
    resume.dropped(phone: "A", sealed: true, at: 500)
    try check(!resume.take(phone: "A", sealed: false, at: 501), "allowed over Bluetooth, asked again over Wi-Fi")
    resume.dropped(phone: "A", sealed: false, at: 600)
    try check(resume.take(phone: "A", sealed: true, at: 601), "allowed over Wi-Fi, still allowed over Bluetooth")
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
}

/// The pen in Trackpad: a packet with `ax`, `ay` puts the cursor at that place on the pen's screen. Events go to the check's sink.
@MainActor func pointerPenChecks() throws {
    struct Posted: Equatable { var type: CGEventType; var at: CGPoint; var clicks: Int64 }
    final class Rig {
        let injector = PointerInjector()
        let session = SessionRig()
        var posted: [Posted] = []
        var seq: UInt64 = 0
        var seconds = 100.0
        var cursor = CGPoint(x: 500, y: 400)
        var screens = [CGRect(x: 0, y: 0, width: 1001, height: 801)]
        var now: UInt64 = 10_000_000_000
        init() {
            injector.sink = { [unowned self] in posted.append(Posted(type: $0.type, at: $0.location, clicks: $0.getIntegerValueField(.mouseEventClickState))) }
            injector.cursor = { [unowned self] in cursor }
            injector.listDisplays = { [unowned self] in screens }
            injector.nowNs = { [unowned self] in now }
            injector.nowSeconds = { [unowned self] in seconds }
            injector.doubleClickInterval = { 0.5 }
            injector.arm(session.session)
        }
        /// A pen packet; the cursor follows what was posted, as the system's does.
        func pen(_ x: Double, _ y: Double, down: Bool = false, readAgoMs: Double = 1) {
            seq += 1
            var p = PointerPacket(seq: seq, dx: 0, dy: 0, sx: 0, sy: 0, buttons: down ? 1 : 0, click: 0, ax: x, ay: y)
            p.readNs = now - UInt64(readAgoMs * 1e6)
            let before = posted.count
            injector.receive(p, from: session.session)
            if let last = posted.last, posted.count > before { cursor = last.at }
        }
        func take() -> [Posted] { defer { posted = [] }; return posted }
    }
    let r = Rig()
    try r.session.welcome()
    // Hover: the cursor goes to that place, once for a place; the same place again posts nothing.
    r.pen(0.5, 0.5)
    try check(r.take() == [Posted(type: .mouseMoved, at: CGPoint(x: 500, y: 400), clicks: 1)], "hover puts the cursor at that place on the screen")
    r.pen(0.5, 0.5)
    try check(r.take().isEmpty, "the same place again posts nothing")
    // Down: a move to the pen's place, then the press there. Drag: moves while held. Up: the release.
    r.pen(0.25, 0.25, down: true)
    try check(r.take() == [Posted(type: .mouseMoved, at: CGPoint(x: 250, y: 200), clicks: 1), Posted(type: .leftMouseDown, at: CGPoint(x: 250, y: 200), clicks: 1)], "touching moves there, then presses")
    r.pen(0.25, 0.25, down: true)
    try check(r.take().isEmpty && r.injector.buttonHeld, "the heartbeat repeating the last packet posts nothing")
    r.pen(0.5, 0.25, down: true)
    try check(r.take() == [Posted(type: .leftMouseDragged, at: CGPoint(x: 500, y: 200), clicks: 1)], "moving while touching drags")
    r.pen(0.75, 0.5)
    try check(r.take() == [Posted(type: .leftMouseUp, at: CGPoint(x: 750, y: 400), clicks: 1)] && !r.injector.buttonHeld, "lifting lets go at the pen's place")
    // A tap that wobbles stays a tap: no drag until the pen has moved 2 points from where it pressed, and it lets go where it pressed.
    r.seconds += 5
    r.pen(0.1, 0.1, down: true); _ = r.take()
    r.pen(0.1 + 1.5 / 1000, 0.1, down: true)
    try check(r.take().isEmpty, "1.5 points of wobble is not a drag")
    r.pen(0.1 + 1.0 / 1000, 0.1 + 1.0 / 800, down: false)
    try check(r.take() == [Posted(type: .leftMouseUp, at: CGPoint(x: 100, y: 80), clicks: 1)], "a wobbling tap lets go where it pressed")
    r.pen(0.1, 0.1, down: true); _ = r.take()
    r.pen(0.1 + 5.0 / 1000, 0.1, down: true)
    let drag = r.take()
    try check(drag.map(\.type) == [.leftMouseDragged], "past 2 points it drags (\(drag))")
    r.pen(0.3, 0.1)   // let go
    _ = r.take()
    // Double and triple clicks: presses soon and close; slow or far ones start again.
    r.seconds += 5
    func click(_ x: Double, _ y: Double) -> [Int64] {
        r.pen(x, y, down: true); r.pen(x, y); return r.take().filter { $0.type == .leftMouseDown }.map(\.clicks)
    }
    var counts = [click(0.2, 0.2)]
    r.seconds += 0.3; counts.append(click(0.2 + 3.0 / 1000, 0.2))
    r.seconds += 0.3; counts.append(click(0.2, 0.2 + 2.0 / 800))
    r.seconds += 0.3; counts.append(click(0.2, 0.2))
    try check(counts == [[1], [2], [3], [3]], "one, two, three clicks and no more (\(counts))")
    r.seconds += 0.6; counts = [click(0.2, 0.2)]
    r.seconds += 0.1; counts.append(click(0.2 + 10.0 / 1000, 0.2))
    try check(counts == [[1], [1]], "a slow press and a press 10 points away start again (\(counts))")
    // A screen left of the main one: the pen goes where the cursor is. The screen stays until the pen has been away half a second.
    let left = CGRect(x: -1500, y: 100, width: 1500, height: 900)
    r.screens = [CGRect(x: 0, y: 0, width: 1001, height: 801), left]; r.injector.displaysDidChange()
    r.seconds += 1; r.cursor = CGPoint(x: -700, y: 500)
    try check(abs(r.injector.penAspect()! - 1500.0 / 900.0) < 1e-9, "the pad stands for the screen the cursor is on")
    r.pen(0, 0)
    try check(r.take() == [Posted(type: .mouseMoved, at: CGPoint(x: -1500, y: 100), clicks: 1)], "top left of a screen left of the main one")
    r.pen(1, 1)
    try check(r.take() == [Posted(type: .mouseMoved, at: CGPoint(x: -1, y: 999), clicks: 1)], "bottom right of it, inside the screen")
    r.cursor = CGPoint(x: 300, y: 300); r.seconds += 0.3
    try check(abs(r.injector.penAspect()! - 1500.0 / 900.0) < 1e-9, "the pen's screen stays while it is near")
    r.pen(0.5, 0.5)
    try check(r.take() == [Posted(type: .mouseMoved, at: CGPoint(x: -750.5, y: 549.5), clicks: 1)], "and its packets still go there")
    r.cursor = CGPoint(x: 300, y: 300); r.seconds += 0.6
    try check(abs(r.injector.penAspect()! - 1001.0 / 801.0) < 1e-9, "half a second away it follows the cursor again")
    // A late packet moves nothing; a late lift still lets go.
    r.pen(0.5, 0.5, down: true); _ = r.take()
    r.pen(0.9, 0.9, down: true, readAgoMs: 250)
    try check(r.take().isEmpty && r.injector.buttonHeld, "a late packet in a touch does nothing")
    r.pen(0.9, 0.9, down: false, readAgoMs: 250)
    try check(r.take().map(\.type) == [.leftMouseUp] && !r.injector.buttonHeld, "a late lift still lets go")
    // Disarming mid-touch lets go.
    r.pen(0.4, 0.4, down: true); _ = r.take()
    r.injector.disarm(r.session.session)
    try check(r.take().map(\.type) == [.leftMouseUp] && !r.injector.buttonHeld, "disarm lets go of a pen touch")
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
    try rig.welcome()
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

@MainActor let pointerSuite: [Check] = [
    Check("pointer.scroll", "pointer") { try pointerScrollChecks() },
    Check("pointer.resume", "pointer") { try pointerResumeChecks() },
    Check("pointer.trace", "pointer") { try pointerTraceChecks() },
    Check("pointer.injector", "pointer") { try pointerInjectorChecks() },
    Check("pointer.pen", "pointer") { try pointerPenChecks() },
    Check("pointer.consent", "pointer") { try trackpadConsentChecks() },
    Check("pointer.main-blocked", "pointer") { try pointerMainBlockedCheck() },
]

/// The consent sheet and what follows each answer, with real sheets on a window of the check's own. An app-modal dialog here would
/// hang the check, as it would stall the app.
@MainActor func trackpadConsentChecks() throws {
    let rig = SessionRig(), other = SessionRig()
    try rig.welcome(); try other.welcome()
    var accessible = false
    let pointer = RemotePointer(trusted: { _ in accessible })
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer { pointer.stopAll(); window.orderOut(nil) }
    func told(_ rig: SessionRig) -> String {
        rig.controls.compactMap { if case .pointerState(_, let ready, let message, _) = $0 { "\(ready) \(message)" } else { nil } }.last ?? ""
    }
    func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap { views($0) } }
    func ask(_ rig: SessionRig) { pointer.request(rig.session, version: 1, on: true) }
    func press(_ title: String) throws {
        guard let content = window.attachedSheet?.contentView else { throw CheckFailure(description: "no sheet to press \(title) on") }
        guard let button = views(content).lazy.compactMap({ $0 as? NSButton }).first(where: { $0.accessibilityLabel() == title }) else {
            throw CheckFailure(description: "no \(title) button")
        }
        button.performClick(nil)
        try linkPump("the sheet closed", timeout: 5) { window.attachedSheet == nil }
    }

    ask(rig)
    try check(told(rig) == "false Open Syncr on the Mac, then ask again.", "with no window there is no dialog at all (\(told(rig)))")
    pointer.consentWindow = { window }
    ask(rig)
    try check(window.isVisible && window.attachedSheet != nil, "a window that was put away is brought up, with the question on it")
    ask(other)
    try check(told(other) == "false Another phone controls the Mac.", "a second phone while the first is asked (\(told(other)))")
    try press("Not now")
    try check(!pointer.isOn && told(rig) == "false The Mac said no to Trackpad.", "Not now (\(told(rig)))")

    ask(rig)
    try press("Allow")
    try check(!pointer.isOn && told(rig).contains("Accessibility"), "allowed, and macOS has not yet (\(told(rig)))")
    accessible = true
    try linkPump("granted once macOS allows it", timeout: 5) { pointer.isOn }
    try check(told(rig) == "true Trackpad connected", "the phone is told (\(told(rig)))")
    ask(other)
    try check(told(other) == "false Another phone controls the Mac.", "a second phone while the first has control (\(told(other)))")
    pointer.stop(rig.session)
    ask(rig)
    try press("Allow")
    try check(pointer.isOn, "Allow arms at once")
    pointer.stop(rig.session)

    // The phone turns away with the question open, and with it waiting behind another sheet.
    ask(rig)
    pointer.stop(rig.session)
    try linkPump("the question is taken down", timeout: 5) { window.attachedSheet == nil }
    let first = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
    window.beginSheet(first)
    ask(rig)
    pointer.stop(rig.session)
    window.endSheet(first)
    try linkPump("nothing is left waiting behind", timeout: 2) { window.attachedSheet == nil }
    RunLoop.main.run(until: Date().addingTimeInterval(0.5))
    try check(window.attachedSheet == nil && !pointer.isOn, "no stale question comes up")
}
