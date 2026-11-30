#if SYNCR_HITCH
import Foundation

// Development builds only (hitch-hunt-v1 H.1, H.3): finding the pauses in one stroke's live ink and naming where each began.
// Pure: every time comes in as a number (ms), nothing here reads a clock, so the checks drive it with made-up timelines.

package enum HitchCause: String, CaseIterable, Sendable {
    case phone, link, macIngest = "mac-ingest", macMain = "mac-main", display
    var title: String {
        switch self {
        case .phone: "Phone"
        case .link: "Link"
        case .macIngest: "Mac ingest"
        case .macMain: "Mac main thread"
        case .display: "Display"
        }
    }
}

/// One live samples frame of a stroke, with every stage time known for it. Mac times are ms on the Mac's monotonic clock, phone
/// times ms on the phone's; the two are never compared directly.
package struct HitchFrame: Sendable {
    var number: UInt32
    /// The second path brought it first.
    var datagram: Bool
    /// Bluetooth (the third path) brought it first (Bluetooth ink v1).
    var bluetooth: Bool = false
    /// When a Bluetooth payload with this frame reached the Mac, first or not (ms, Mac clock); nil when none did.
    var bluetoothRead: Double? = nil
    /// Its samples: indices `first ..< first + count` of the stroke.
    var first: Int
    var count: Int
    /// The phone's time in the frame's header: when its link thread queued the batch (whole ms).
    var queued: Double
    /// From the phone's ring at pen-up, when it came: the socket write's start and end, and whether a datagram went too.
    var writeStart: Double?
    var writeEnd: Double?
    var phoneDatagram: Bool?
    /// From the ring: whether the phone offered a Bluetooth payload with it (1 taken, 2 not taken) and how long the offer took, ms.
    var phoneBluetooth: Int? = nil
    var phoneBluetoothMs: Double? = nil
    var read: Double
    var ingest: Double
    package var published: Double?
    package var take: Int?
    /// Frozen pieces of the live stroke when this frame was published.
    var pieces: Int = 0
    package init(number: UInt32, datagram: Bool, bluetooth: Bool = false, bluetoothRead: Double? = nil, first: Int, count: Int, queued: Double, writeStart: Double? = nil,
                 writeEnd: Double? = nil, phoneDatagram: Bool? = nil, phoneBluetooth: Int? = nil, phoneBluetoothMs: Double? = nil, read: Double, ingest: Double, published: Double? = nil, take: Int? = nil, pieces: Int = 0) {
        self.number = number; self.datagram = datagram; self.bluetooth = bluetooth; self.bluetoothRead = bluetoothRead; self.first = first
        self.count = count; self.queued = queued; self.writeStart = writeStart; self.writeEnd = writeEnd; self.phoneDatagram = phoneDatagram
        self.phoneBluetooth = phoneBluetooth; self.phoneBluetoothMs = phoneBluetoothMs; self.read = read; self.ingest = ingest
        self.published = published; self.take = take; self.pieces = pieces
    }
}

/// One drawn frame of the Mac's view: when the main thread took the wet frame, got a drawable, encoded, the GPU finished, and the
/// frame was presented (`real`: a true presented time, else the handler's time). `transaction`: it was presented with the window's
/// Core Animation transaction (the adaptive mode's choice for a moving view); `rebuilt`: it redrew the committed ink into the cache.
package struct HitchTake: Sendable {
    var id: Int
    var draw: Double
    var drawable: Double?
    var encoded: Double?
    var gpu: Double?
    package var presented: Double?
    var real = true
    var transaction = false
    var rebuilt = false
    package init(id: Int, draw: Double, drawable: Double? = nil, encoded: Double? = nil,
                 gpu: Double? = nil, presented: Double? = nil, real: Bool = true, transaction: Bool = false, rebuilt: Bool = false) {
        self.id = id; self.draw = draw; self.drawable = drawable; self.encoded = encoded; self.gpu = gpu; self.presented = presented; self.real = real
        self.transaction = transaction; self.rebuilt = rebuilt
    }
}

/// A pass of the Mac's main run loop longer than 8 ms, with the labelled work that ran in it.
package struct HitchBusy: Sendable {
    var start: Double; var end: Double; var labels: [String]
    package init(start: Double, end: Double, labels: [String]) { self.start = start; self.end = end; self.labels = labels }
}
/// Labelled main-thread work (text positioning, a stroke commit, ...).
package struct HitchSpan: Sendable { var label: String; var start: Double; var end: Double }
package struct HitchPing: Sendable { var at: Double; var rtt: Double }
/// The phone's link thread stopped for this long (phone ms).
package struct HitchPause: Sendable { var at: Double; var length: Double }
/// The phone's Wi-Fi once a second (phone ms): signal dBm, link speed Mbit/s, frequency MHz.
package struct HitchRadio: Sendable { var at: Double; var rssi: Int; var mbps: Int; var mhz: Int }

package struct HitchInput: Sendable {
    var stroke: String
    /// Pen time of every sample (ms since the stroke began, on the phone's clock).
    var elapsed: [Double]
    var frames: [HitchFrame]
    package var takes: [Int: HitchTake]
    var busy: [HitchBusy] = []
    var spans: [HitchSpan] = []
    var pings: [HitchPing] = []
    var pauses: [HitchPause] = []
    var radio: [HitchRadio] = []
    /// Whether the phone's ring came (its write times are then in `frames`).
    var phoneRing = false
    /// H.1's threshold (`link_timings().hitch_gap_us`), ms.
    var gapMs: Double
    /// One refresh of the Mac's panel: a gap the pen's own pause explains to within this is no hitch.
    var frameMs: Double = 1000.0 / 60
    package init(stroke: String, elapsed: [Double], frames: [HitchFrame], takes: [Int: HitchTake], busy: [HitchBusy] = [], spans: [HitchSpan] = [],
                 pings: [HitchPing] = [], pauses: [HitchPause] = [], radio: [HitchRadio] = [], phoneRing: Bool = false, gapMs: Double, frameMs: Double = 1000.0 / 60) {
        self.stroke = stroke; self.elapsed = elapsed; self.frames = frames; self.takes = takes; self.busy = busy; self.spans = spans
        self.pings = pings; self.pauses = pauses; self.radio = radio; self.phoneRing = phoneRing; self.gapMs = gapMs; self.frameMs = frameMs
    }
}

/// One stage-to-stage step of a frame's way, and how much later the first frame after the gap took it than the last one before.
package struct HitchHop: Sendable { package var name: String; var cause: HitchCause; var detail: String; package var growth: Double }

package struct Hitch: Sendable {
    package var cause: HitchCause
    /// The step it began at (`long write`, `injected stall`, ...).
    package var detail: String
    /// No new ink presented for this long: what the owner saw.
    package var gapMs: Double
    /// How much later the first frame after the gap took the step that caused it, against the last frame before: the stall itself,
    /// to within one frame's spacing.
    package var stallMs: Double
    /// Mac main thread: the longest run-loop pass inside the gap.
    package var heldMs: Double?
    /// The last present before the gap (Mac ms).
    var from: Double
    var to: Double
    var before: UInt32
    var after: UInt32
    /// The samples whose ink waited: drawn red after pen-up.
    var marks: Range<Int>
    /// The pen time those samples cover, ms.
    package var marksPenMs: Double
    package var hops: [HitchHop]
    /// Frames the stream, the datagrams and Bluetooth brought first, among those the gap held.
    package var stream: Int
    package var datagrams: Int
    var bluetooth: Int = 0
    /// Of those, frames the phone sent no datagram for (too large for one, or no second path).
    var noDatagram: Int
    var rttNear: Double?
    var rttMax: Double?
    var labels: [String]
    var penMsSoFar: Double
    var samplesSoFar: Int
    var pieces: Int
    var phonePause: Double?
    var radio: HitchRadio?
    var presentedReal: Bool
}

package struct HitchStroke: Sendable {
    package var stroke: String
    package var samples: Int
    /// Pen time from the first sample to the last, ms.
    var durationMs: Double
    package var hitches: [Hitch]
    var phoneRing: Bool
    /// Frames of the stroke each path brought first: stream, datagram, Bluetooth (Bluetooth ink v1).
    package var paths: [Int] = [0, 0, 0]
    /// For each frame Bluetooth also brought: how long after the first arrival its Bluetooth copy came, ms (0 when it was first).
    var bluetoothBehind: [Double] = []
    /// Frames Bluetooth never brought.
    var bluetoothMissing = 0
}

package enum HitchAnalysis {
    /// H.5's gap histogram: 33 to 50, 50 to 100, 100 to 250, over 250 ms.
    package static func histogram(_ gaps: [Double]) -> [Int] {
        [gaps.filter { $0 <= 50 }.count, gaps.filter { $0 > 50 && $0 <= 100 }.count, gaps.filter { $0 > 100 && $0 <= 250 }.count, gaps.filter { $0 > 250 }.count]
    }

    /// A frame's stamp at each step, in order. Nil where it is not known (no ring, not drawn).
    private static func stages(_ f: HitchFrame, _ t: HitchTake?, pen: Double) -> [(String, Double?)] {
        [("pen", pen), ("phone queued", f.queued), ("phone write start", f.writeStart), ("phone write end", f.writeEnd),
         ("Mac read", f.read), ("Mac ingest start", f.ingest), ("Mac published", f.published), ("Mac draw start", t?.draw),
         ("drawable", t?.drawable), ("encoded", t?.encoded), ("presented", t?.presented)]
    }

    private static func hopCause(_ from: String, _ to: String) -> (HitchCause, String) {
        switch to {
        case "phone queued": (.phone, "link thread late")
        case "phone write start": (.phone, "queued behind other sends")
        case "phone write end": (.phone, "long write")
        case "Mac read": (.link, "late on the network")
        case "Mac ingest start": (.macIngest, "ingest queue wait")
        case "Mac published": (.macIngest, "core and buffers")
        case "Mac draw start": (.macMain, "main thread late")
        case "drawable": (.display, "waiting for a drawable")
        case "encoded": (.macMain, "render")
        default: (.display, "presented late")
        }
    }

    package static func analyse(_ input: HitchInput) -> HitchStroke {
        let elapsed = input.elapsed
        let duration = (elapsed.last ?? 0) - (elapsed.first ?? 0)
        func pen(_ i: Int) -> Double { elapsed.isEmpty ? 0 : elapsed[min(max(0, i), elapsed.count - 1)] }

        // Frames of a take that was never presented show in the next presented one (its wet frame holds everything before it).
        let ordered = input.takes.values.sorted { $0.draw < $1.draw }
        var shownIn: [Int: Int] = [:]
        var waiting: [Int] = []
        for t in ordered {
            waiting.append(t.id)
            if t.presented != nil { for w in waiting { shownIn[w] = t.id }; waiting = [] }
        }
        var groups: [Int: [HitchFrame]] = [:]
        for f in input.frames { if let t = f.take, let shown = shownIn[t] { groups[shown, default: []].append(f) } }
        let drawn = groups.keys.compactMap { id -> (HitchTake, [HitchFrame])? in
            guard let t = input.takes[id], t.presented != nil else { return nil }
            return (t, groups[id]!)
        }.sorted { ($0.0.presented!, $0.0.draw) < ($1.0.presented!, $1.0.draw) }
        // Drawables presented at the same refresh are one present on screen: their frames join the earliest-drawn one's.
        var presents: [(HitchTake, [HitchFrame])] = []
        for (t, fs) in drawn {
            if let last = presents.last, t.presented! - last.0.presented! < 1 { presents[presents.count - 1].1 += fs } else { presents.append((t, fs)) }
        }
        presents = presents.map { ($0.0, $0.1.sorted { $0.number < $1.number }) }

        // Each frame's pen-to-present time on two clocks: only its distance from the stroke's usual one means anything. A frame later
        // than usual by more than a refresh after a gap waited for the same stall, even when it came in a later present.
        var lateness: [UInt32: Double] = [:]
        for (t, fs) in presents { for f in fs { lateness[f.number] = t.presented! - pen(f.first) } }
        let usual = lateness.values.sorted().dropFirst(lateness.count / 2).first ?? 0
        let byNumber = input.frames.sorted { $0.number < $1.number }

        var hitches: [Hitch] = []
        var shownTo = 0
        var lastBefore: HitchFrame?
        for (k, (take, frames)) in presents.enumerated() {
            defer {
                shownTo = max(shownTo, frames.map { $0.first + $0.count }.max() ?? 0)
                if let top = frames.max(by: { $0.number < $1.number }), top.number >= (lastBefore?.number ?? 0) { lastBefore = top }
            }
            guard k > 0, let n = lastBefore, let m = frames.first else { continue }
            let prev = presents[k - 1].0
            let gap = take.presented! - prev.presented!
            let newTo = frames.map { $0.first + $0.count }.max() ?? 0
            guard gap > input.gapMs, newTo > shownTo, shownTo > 0 else { continue }
            // The pen's own pause between the last sample shown and the next: a gap it explains is no hitch.
            let penGap = pen(shownTo) - pen(shownTo - 1)
            guard gap - penGap > input.frameMs else { continue }

            let sn = stages(n, input.takes[shownIn[n.take ?? -1] ?? -1] ?? prev, pen: pen(n.first))
            let mTake = input.takes[shownIn[m.take ?? -1] ?? -1] ?? take
            let sm = stages(m, mTake, pen: pen(m.first))
            var hops: [HitchHop] = []
            var lastName: String?, lastN = 0.0, lastM = 0.0
            for (i, (name, vm)) in sm.enumerated() {
                guard let vm, let vn = sn[i].1 else { continue }
                if let from = lastName {
                    let (cause, detail) = hopCause(from, name)
                    hops.append(HitchHop(name: "\(from) -> \(name)", cause: cause, detail: detail, growth: (vm - vn) - (lastM - lastN)))
                }
                lastName = name; lastN = vn; lastM = vm
            }
            guard var top = hops.max(by: { $0.growth < $1.growth }) else { continue }

            // Main thread or display: the take before this one may have held the main thread back while it was still on the GPU.
            let busy = input.busy.filter { $0.end > (m.published ?? m.read) && $0.start < take.draw }
            if top.name.hasSuffix("-> Mac draw start") {
                let before = ordered.last { $0.draw < take.draw }
                if busy.isEmpty, let gpu = before?.gpu, gpu > (m.published ?? m.read), gpu > take.draw - 2 {
                    top.cause = .display; top.detail = "previous frame still on the GPU"
                }
            }
            var markTo = newTo
            if let at = byNumber.firstIndex(where: { $0.number == m.number }) {
                for f in byNumber[at...] {
                    guard let l = lateness[f.number], l > usual + input.frameMs else { break }
                    markTo = max(markTo, f.first + f.count)
                }
            }
            let window = (prev.presented!, take.presented!)
            let spans = input.spans.filter { $0.end > window.0 && $0.start < window.1 }
            let labels = Array(Set(busy.flatMap(\.labels) + spans.map(\.label))).sorted()
            // Mac main thread: the named work is the longest labelled work inside the longest run-loop pass (else in the gap).
            let pass = busy.max { ($0.end - $0.start) < ($1.end - $1.start) }
            let inPass = pass.map { p in input.spans.filter { $0.end > p.start && $0.start < p.end } } ?? spans
            let work = inPass.max { ($0.end - $0.start) < ($1.end - $1.start) }
            if top.cause == .macMain { top.detail = work?.label ?? pass?.labels.first ?? "other" }
            let nearPing = input.pings.min { abs($0.at - window.0) < abs($1.at - window.0) }
            let pings = input.pings.filter { abs($0.at - window.0) < 2000 }
            let pause = input.pauses.filter { $0.at + $0.length > m.queued - gap && $0.at < m.queued + gap }.map(\.length).max()
            // Main thread: the named work's own length is the stall, measured directly (a frame's growth only bounds it to the frames'
            // spacing); without labelled work, the run-loop pass. `held` is the whole pass, which may hold more than the named work.
            let held = pass.map { $0.end - $0.start }
            let stall = top.cause == .macMain ? (work.map { $0.end - $0.start } ?? held ?? top.growth) : top.growth
            hitches.append(Hitch(
                cause: top.cause, detail: top.detail, gapMs: gap, stallMs: stall,
                heldMs: top.cause == .macMain ? held : nil,
                from: window.0, to: window.1, before: n.number, after: m.number, marks: shownTo..<markTo, marksPenMs: pen(markTo - 1) - pen(shownTo), hops: hops,
                stream: frames.filter { !$0.datagram && !$0.bluetooth }.count, datagrams: frames.filter(\.datagram).count,
                bluetooth: frames.filter(\.bluetooth).count,
                noDatagram: frames.filter { $0.phoneDatagram == false }.count,
                rttNear: nearPing?.rtt, rttMax: pings.map(\.rtt).max(),
                labels: labels, penMsSoFar: pen(shownTo - 1) - pen(0), samplesSoFar: shownTo, pieces: n.pieces,
                phonePause: pause, radio: input.radio.min { abs($0.at - m.queued) < abs($1.at - m.queued) },
                presentedReal: take.real && prev.real))
        }
        let paths = [input.frames.filter { !$0.datagram && !$0.bluetooth }.count, input.frames.filter(\.datagram).count,
                     input.frames.filter(\.bluetooth).count]
        return HitchStroke(stroke: input.stroke, samples: elapsed.count, durationMs: duration, hitches: hitches, phoneRing: input.phoneRing,
                           paths: paths, bluetoothBehind: input.frames.compactMap { f in f.bluetoothRead.map { max(0, $0 - f.read) } },
                           bluetoothMissing: input.frames.filter { $0.bluetoothRead == nil }.count)
    }

    /// H.3's record: the cause, the gap, the context, and the stage times of every frame from one second before the gap to one
    /// second after (Mac stages from the last present before it, phone stages from the frame before it).
    package static func record(_ h: Hitch, _ input: HitchInput, date: Date = Date()) -> [String: Any] {
        func r(_ v: Double?) -> Any { v.map { ($0 * 100).rounded() / 100 } ?? NSNull() }
        let base = h.from
        let phoneBase = input.frames.first { $0.number == h.before }?.queued ?? 0
        let around = input.frames.filter { $0.read > base - 1000 && $0.read < h.to + 1000 }
        let frames: [[String: Any]] = around.map { f in
            let t = f.take.flatMap { input.takes[$0] }
            var o: [String: Any] = ["n": f.number, "path": f.bluetooth ? "bluetooth" : f.datagram ? "datagram" : "stream", "samples": [f.first, f.first + f.count],
                                    "queued": r(f.queued - phoneBase), "read": r(f.read - base), "ingest": r(f.ingest - base),
                                    "published": r(f.published.map { $0 - base }), "draw": r(t.map { $0.draw - base }),
                                    "drawable": r(t?.drawable.map { $0 - base }), "encoded": r(t?.encoded.map { $0 - base }),
                                    "presented": r(t?.presented.map { $0 - base }), "pieces": f.pieces]
            if let s = f.writeStart, let e = f.writeEnd { o["write_start"] = r(s - phoneBase); o["write_end"] = r(e - phoneBase) }
            if let d = f.phoneDatagram { o["phone_datagram"] = d }
            if let b = f.phoneBluetooth { o["phone_bluetooth"] = b == 1 ? "taken" : "not taken"; o["phone_bluetooth_ms"] = r(f.phoneBluetoothMs) }
            if let b = f.bluetoothRead { o["bt_read"] = r(b - base) }
            if let g = t?.gpu { o["gpu_done"] = r(g - base) }
            if t?.real == false { o["handler_time"] = true }
            if t?.transaction == true { o["transaction"] = true }
            if t?.rebuilt == true { o["rebuilt"] = true }
            return o
        }
        var context: [String: Any] = ["stroke_ms_so_far": r(h.penMsSoFar), "samples_so_far": h.samplesSoFar, "pieces": h.pieces,
                                      "main_thread_labels": h.labels,
                                      "rtt_near_ms": r(h.rttNear), "rtt_max_2s_ms": r(h.rttMax), "phone_ring": input.phoneRing,
                                      "phone_link_thread_pause_ms": r(h.phonePause), "presented_times_real": h.presentedReal]
        if let w = h.radio { context["wifi"] = ["rssi_dbm": w.rssi, "link_mbps": w.mbps, "mhz": w.mhz] }
        return [
            "at": ISO8601DateFormatter().string(from: date), "stroke": input.stroke, "cause": h.cause.rawValue, "detail": h.detail,
            "gap_ms": r(h.gapMs), "stall_ms": r(h.stallMs), "held_ms": r(h.heldMs), "frames_before_after": [h.before, h.after],
            "marked_samples": [h.marks.lowerBound, h.marks.upperBound], "marked_pen_ms": r(h.marksPenMs),
            "paths": ["stream": h.stream, "datagram": h.datagrams, "bluetooth": h.bluetooth, "phone_sent_no_datagram": h.noDatagram],
            "hops": h.hops.map { ["hop": $0.name, "growth_ms": r($0.growth)] },
            "context": context, "frames": frames,
        ]
    }
}
#endif
