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
    guard case .pointer(let old) = try parseControl(#"{"t":"pointer","v":1,"seq":2,"dx":0,"dy":0,"sx":3,"sy":4,"buttons":0,"click":0}"#) else { throw CheckFailure(description: "legacy pointer packet did not parse") }
    try check(!old.scrollEnd && old.sy == 4, "a packet from a phone without se is still a plain scroll")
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
