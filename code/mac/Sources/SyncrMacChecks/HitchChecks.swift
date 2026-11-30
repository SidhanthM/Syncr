#if SYNCR_HITCH
import Foundation
import SyncrMacKit

// hitch-hunt-v1 H.1 and H.3 on made-up timelines: a stroke of one sample per frame, every stage a fixed step after the one before,
// a 60 Hz draw loop; one stall at one stage moves every frame that reaches that stage during it to the stall's end.

private enum Stage: Int { case queued = 0, writeStart, writeEnd, read, ingest, published }

private struct Stall { var stage: Stage?; var draw = false; var present = false; var at: Double; var ms: Double; var label = "other" }

/// `count` frames `every` ms apart (pen times); `pause` adds that much pen time before frame `pauseAt` (the pen resting).
private func simulate(count: Int = 300, every: Double = 1000.0 / 240, stall: Stall? = nil, pause: (at: Int, ms: Double)? = nil, ring: Bool = true) -> HitchInput {
    let steps: [Double] = [1.0, 0.2, 0.3, 3.0, 0.1, 0.4]  // pen->queued, ->write start, ->write end, ->read, ->ingest, ->published
    var frames: [HitchFrame] = []
    var elapsed: [Double] = []
    var lastAt = [Double](repeating: -1e9, count: steps.count)
    for i in 0..<count {
        var p = Double(i) * every
        if let pause, i >= pause.at { p += pause.ms }
        elapsed.append(p)
        // Phone stages on the phone's clock, Mac stages on a Mac clock 5,000 ms away: only differences inside a series mean anything.
        var t = p
        var times: [Double] = []
        for (k, step) in steps.enumerated() {
            t += step
            if k == Stage.read.rawValue { t += 5_000 }
            if let s = stall, let st = s.stage, st.rawValue == k {
                let at = k >= Stage.read.rawValue ? s.at + 5_000 : s.at
                if t >= at && t < at + s.ms { t = at + s.ms }
            }
            t = max(t, lastAt[k])  // in order at every stage
            lastAt[k] = t
            times.append(t)
        }
        frames.append(HitchFrame(number: UInt32(i + 1), datagram: i % 7 == 0, first: i, count: 1, queued: times[0].rounded(.down),
                                 writeStart: ring ? times[1] : nil, writeEnd: ring ? times[2] : nil, phoneDatagram: ring ? true : nil,
                                 read: times[3], ingest: times[4], published: times[5]))
    }
    // Arrival drawing, as the app does: the main thread draws when a frame is published and the frame before is off the GPU (3 ms),
    // taking everything published by then; presented 8 ms after the draw.
    var takes: [Int: HitchTake] = [:]
    var busy: [HitchBusy] = []
    var next = 0
    var id = 0
    var free = 0.0
    while next < frames.count, let pub = frames[next].published {
        var draw = max(pub, free)
        if let s = stall, s.draw, draw >= s.at + 5_000, draw < s.at + 5_000 + s.ms { draw = s.at + 5_000 + s.ms }
        var taken: [Int] = []
        while next < frames.count, let p = frames[next].published, p <= draw { taken.append(next); next += 1 }
        id += 1
        var presented = draw + 8
        if let s = stall, s.present, presented >= s.at + 5_000, presented < s.at + 5_000 + s.ms { presented = s.at + 5_000 + s.ms }
        takes[id] = HitchTake(id: id, draw: draw, drawable: draw + 0.1, encoded: draw + 1.5, gpu: draw + 3, presented: presented)
        for k in taken { frames[k].take = id }
        free = draw + 3
    }
    if let s = stall, s.draw { busy.append(HitchBusy(start: s.at + 5_000, end: s.at + 5_000 + s.ms, labels: [s.label])) }
    return HitchInput(stroke: "S", elapsed: elapsed, frames: frames, takes: takes, busy: busy, phoneRing: ring, gapMs: 33.4)
}

private func one(_ input: HitchInput, _ name: String) throws -> Hitch {
    let r = HitchAnalysis.analyse(input)
    try check(r.hitches.count == 1, "\(name): \(r.hitches.count) hitches, wanted one: \(r.hitches.map { "\($0.cause) \($0.gapMs)" })")
    return r.hitches[0]
}

func hitchChecks() throws {
    // H.1: a steady stroke has none, and a pen that rests is no hitch.
    try check(HitchAnalysis.analyse(simulate()).hitches.isEmpty, "a steady stroke has no hitch")
    try check(HitchAnalysis.analyse(simulate(pause: (150, 120))).hitches.isEmpty, "a resting pen is no hitch")
    try check(HitchAnalysis.analyse(simulate(stall: Stall(stage: .read, at: 600, ms: 20))).hitches.isEmpty, "a 20 ms stall is under the threshold")

    // H.3: each stage named, the stall measured to within one frame's spacing (4.2 ms here).
    let cases: [(Stall, HitchCause, String)] = [
        (Stall(stage: .queued, at: 600, ms: 60), .phone, "link thread late"),
        (Stall(stage: .writeEnd, at: 600, ms: 60), .phone, "long write"),
        (Stall(stage: .read, at: 600, ms: 60), .link, "late on the network"),
        (Stall(stage: .ingest, at: 600, ms: 60), .macIngest, "ingest queue wait"),
        (Stall(stage: nil, draw: true, at: 600, ms: 60, label: "text positioning"), .macMain, "text positioning"),
        (Stall(stage: nil, present: true, at: 600, ms: 60), .display, "presented late"),
    ]
    for (stall, cause, detail) in cases {
        let name = "\(stall.stage.map { "\($0)" } ?? (stall.draw ? "draw" : "present")) stall"
        let h = try one(simulate(stall: stall), name)
        try check(h.cause == cause, "\(name): cause \(h.cause), wanted \(cause) (hops \(h.hops.map { "\($0.name) \(Int($0.growth))" }))")
        try check(h.detail == detail, "\(name): detail \(h.detail), wanted \(detail)")
        try check(abs(h.stallMs - 60) <= 1000.0 / 240 + 1.5, "\(name): stall \(h.stallMs) ms, wanted 60")
        try check(h.gapMs > 33.4, "\(name): gap \(h.gapMs)")
        try check(abs(h.marksPenMs - 60) <= 20, "\(name): marked samples cover \(h.marksPenMs) ms of pen time")
        if cause == .macMain { try check(h.heldMs == 60, "\(name): held \(String(describing: h.heldMs))") }
    }

    // Without the phone's ring the phone's queue time stands in: a long write then reads as the link.
    let noRing = try one(simulate(stall: Stall(stage: .writeEnd, at: 600, ms: 60), ring: false), "no ring")
    try check(noRing.cause == .link, "without the ring a blocked write is the link: \(noRing.cause)")
    try check(noRing.stream + noRing.datagrams > 0, "the frames the gap held are counted by path")

    // A take that was never presented: its frames show in the next one.
    var dropped = simulate()
    if let k = dropped.takes.keys.sorted().dropFirst(20).first { dropped.takes[k]?.presented = nil }
    try check(HitchAnalysis.analyse(dropped).hitches.isEmpty, "a frame never presented only moves its ink to the next one")

    // The record has the frames around the gap and the context.
    let link = simulate(count: 900, stall: Stall(stage: .read, at: 1_500, ms: 80))
    let h = try one(link, "record")
    let record = HitchAnalysis.record(h, link)
    let frames = record["frames"] as? [[String: Any]] ?? []
    try check(frames.count > 400 && frames.count < 600, "about a second either side: \(frames.count) frames")
    try check(JSONSerialization.isValidJSONObject(record), "the record is JSON")
    try check(HitchAnalysis.histogram([34, 50, 51, 100, 101, 250, 251]) == [2, 2, 2, 1], "histogram edges")
    print("Hitch checks: OK (steady, resting pen, threshold, six stages named and measured, no ring, dropped frame, record)")
}
#endif
