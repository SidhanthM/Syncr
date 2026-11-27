#if SYNCR_HITCH
import Foundation
import SyncrCore

// Development builds only (hitch-hunt-v1 H.2): the Mac's half of the hitch recorder. Compiled only with `SYNCR_HITCH` (set for
// the debug configuration in Package.swift); a release build has none of this. Every call is a few stores under one lock, on a
// thread that already handles the frame; the analysis runs on its own queue after pen-up.

private func ms(_ ns: UInt64) -> Double { Double(ns) / 1e6 }

/// The experiment switches of the Hitch hunt menu (H.5). Off at launch, never saved.
enum HitchSwitches {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var values: [String: Bool] = [:]
    static func isOn(_ name: String) -> Bool { lock.lock(); defer { lock.unlock() }; return values[name] ?? false }
    static func set(_ name: String, _ on: Bool) { lock.lock(); values[name] = on; lock.unlock() }
    static var noPadPicture: Bool { isOn("pad-picture-off") }
    static var noDatagrams: Bool { isOn("datagrams-off") }
    static var arrivalOnly: Bool { isOn("arrival-only") }
    /// Bluetooth ink v1: no Bluetooth carrier (the next connection is not offered one; payloads already coming are dropped).
    static var noBluetooth: Bool { isOn("bluetooth-off") }
    static let all: [(name: String, title: String)] = [
        ("pad-picture-off", "Pad picture off"), ("datagrams-off", "Datagram path off"), ("bluetooth-off", "Bluetooth carrier off"),
        ("arrival-only", "Stream-only present (no adaptive mode)"),
    ]
}

/// H.6's stall injection: one stall of `ms` at `place`, `after` ms into the next stroke. For the joined test only (debug control).
enum HitchStall {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var armed: (place: String, ms: Int, after: Int)?
    nonisolated(unsafe) private static var anchor: UInt64?
    /// Renders a pad picture on the main thread and holds it `ms` longer. Set by the note view.
    nonisolated(unsafe) static var picture: (@MainActor (Int) -> Void)?

    static func arm(place: String, ms: Int, after: Int) { lock.lock(); armed = (place, ms, after); anchor = nil; lock.unlock() }
    static func strokeStarted(at ns: UInt64) { lock.lock(); if armed != nil, anchor == nil { anchor = ns }; lock.unlock() }
    /// The stall's length, once, when `place` is armed and its time in the stroke has come.
    static func due(_ place: String, now: UInt64 = monotonicNs()) -> Int? {
        lock.lock(); defer { lock.unlock() }
        guard let a = armed, a.place == place, let start = anchor, now >= start + UInt64(a.after) * 1_000_000 else { return nil }
        armed = nil; anchor = nil
        return a.ms
    }
    /// From the ingest queue after a drain: the stalls that run on the main thread.
    static func dispatchMain() {
        if let ms = due("main") {
            DispatchQueue.main.async { HitchRecorder.shared.span("injected stall") { usleep(UInt32(ms) * 1000) } }
        }
        if let ms = due("picture") {
            DispatchQueue.main.async { MainActor.assumeIsolated { picture?(ms) } }
        }
    }
}

final class HitchRecorder: @unchecked Sendable {
    static let shared = HitchRecorder()
    static let gapMs = Double(linkTimings().hitchGapUs) / 1000
    /// What each ring keeps.
    static let keepNs: UInt64 = 10_000_000_000
    /// Main-thread work longer than this is recorded (H.2).
    static let lateNs: UInt64 = 8_000_000

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "dev.syncr.mac.hitch", qos: .utility)

    private final class StrokeLog {
        let id: String
        var frames: [HitchFrame] = []
        var ended = false
        var endedAt: UInt64 = 0
        var elapsed: [Double] = []
        var x: [Float] = [], y: [Float] = [], pressure: [Float] = []
        var brush: Brush?
        var note: String?
        var ring = false
        var lastNumber: UInt32 = 0
        init(id: String) { self.id = id }
    }
    // Guarded by `lock`.
    private var strokes: [String: StrokeLog] = [:]
    /// Bluetooth ink v1: Bluetooth payloads that reached the Mac (whether or not their frames were first), for the trial summary.
    private var bluetoothPayloads = 0
    func bluetoothPayload() { lock.lock(); bluetoothPayloads += 1; lock.unlock() }
    /// When each frame's Bluetooth copy reached the Mac (first or not), by frame number in this connection; the last 8,192.
    private var bluetoothAt: [UInt32: UInt64] = [:]
    private var bluetoothOrder: [UInt32] = []
    func bluetoothArrived(first: UInt32, count: Int, ns: UInt64) {
        lock.lock(); defer { lock.unlock() }
        for i in 0..<count {
            let n = first &+ UInt32(i)
            guard bluetoothAt[n] == nil else { continue }
            bluetoothAt[n] = ns; bluetoothOrder.append(n)
        }
        if bluetoothOrder.count > 8192 { for n in bluetoothOrder.prefix(bluetoothOrder.count - 8192) { bluetoothAt[n] = nil }; bluetoothOrder.removeFirst(bluetoothOrder.count - 8192) }
    }
    var bluetoothPayloadCount: Int { lock.lock(); defer { lock.unlock() }; return bluetoothPayloads }
    private var byNumber: [UInt32: (String, Int)] = [:]
    private var unpublished: [(String, Int)] = []
    private var undrawn: [(String, Int)] = []
    private var takes: [Int: HitchTake] = [:]
    private var takeOrder: [Int] = []
    private var nextTake = 1
    private var currentTake: Int?
    private var busy: [HitchBusy] = []
    private var spans: [HitchSpan] = []
    private var pings: [HitchPing] = []
    private var pauses: [HitchPause] = []
    private var radio: [HitchRadio] = []
    private var results: [HitchStroke] = []
    private var ringParts: [Int: Data] = [:]

    /// A stroke was analysed (on the recorder's queue): its result, the marks to draw (note, samples in canvas units, brush, ranges).
    var onStroke: (@Sendable (HitchStroke, HitchInput, StrokeMarks?) -> Void)?

    struct StrokeMarks: Sendable {
        var note: String
        var stroke: String
        var brush: Brush
        var samples: SampleChannels
        var ranges: [Range<Int>]
    }

    // MARK: Frames (ingest queue, connection queue)

    func strokeStarted(_ id: String) {
        lock.lock(); defer { lock.unlock() }
        if strokes[id] == nil { strokes[id] = StrokeLog(id: id) }
    }

    func frameRead(stroke: String, number: UInt32, path: InkPath, readNs: UInt64, ingestNs: UInt64, queuedMs: UInt64, first: UInt32, count: UInt32) {
        lock.lock(); defer { lock.unlock() }
        guard let log = strokes[stroke], !log.ended else { return }
        if log.frames.count >= 50_000 { return }
        log.frames.append(HitchFrame(number: number, datagram: path == .datagram, bluetooth: path == .bluetooth, first: Int(first), count: Int(count), queued: Double(queuedMs),
                                     read: ms(readNs), ingest: ms(ingestNs)))
        log.lastNumber = max(log.lastNumber, number)
        byNumber[number] = (stroke, log.frames.count - 1)
        unpublished.append((stroke, log.frames.count - 1))
    }

    /// The ingest queue published a wet frame holding every frame read so far; `pieces`: frozen pieces per live stroke.
    func published(atNs ns: UInt64, pieces: [String: Int]) {
        lock.lock(); defer { lock.unlock() }
        for (s, i) in unpublished {
            guard let log = strokes[s], i < log.frames.count else { continue }
            log.frames[i].published = ms(ns)
            log.frames[i].pieces = pieces[s] ?? 0
            undrawn.append((s, i))
        }
        unpublished.removeAll(keepingCapacity: true)
    }

    /// Called by `LiveInk.take()` under its lock: the main thread takes every published frame for one drawn frame.
    func drawStart(atNs ns: UInt64) {
        lock.lock(); defer { lock.unlock() }
        guard !undrawn.isEmpty else { currentTake = nil; return }
        let id = nextTake; nextTake += 1
        for (s, i) in undrawn { if let log = strokes[s], i < log.frames.count { log.frames[i].take = id } }
        undrawn.removeAll(keepingCapacity: true)
        takes[id] = HitchTake(id: id, draw: ms(ns))
        takeOrder.append(id)
        while takeOrder.count > 4_000 { takes[takeOrder.removeFirst()] = nil }
        currentTake = id
    }

    /// Main thread, in `present`: the stage callback for the frame just taken, nil when it took no live frame.
    func takeSink() -> (@Sendable (String, UInt64) -> Void)? {
        lock.lock(); defer { lock.unlock() }
        guard let id = currentTake else { return nil }
        currentTake = nil
        return { [weak self] name, ns in self?.stage(id, name, ns) }
    }

    private func stage(_ id: Int, _ name: String, _ ns: UInt64) {
        lock.lock(); defer { lock.unlock() }
        guard var t = takes[id] else { return }
        switch name {
        case "drawable": t.drawable = ms(ns)
        case "encoded": t.encoded = ms(ns)
        case "gpu done": t.gpu = ms(ns)
        case "transaction": t.transaction = true
        case "cache rebuilt": t.rebuilt = true
        case "presented": if t.presented == nil { t.presented = ms(ns); t.real = true }
        case "presented (handler time)": if t.presented == nil { t.presented = ms(ns); t.real = false }
        default: return
        }
        takes[id] = t
    }

    func strokeDropped(_ id: String) { lock.lock(); strokes[id] = nil; lock.unlock() }

    /// Pen-up (ingest queue): the stroke's samples as the Mac holds them, its brush and the note it was drawn in. The analysis waits
    /// for the last presents and for the phone's ring (at most 1.5 s), then runs on the recorder's queue.
    func strokeEnded(_ id: String, samples: SampleChannels?, brush: Brush?, note: String?) {
        lock.lock()
        guard let log = strokes[id], !log.ended else { lock.unlock(); return }
        log.ended = true; log.endedAt = monotonicNs()
        if let samples {
            log.elapsed = samples.elapsedMs.map(Double.init); log.x = samples.x; log.y = samples.y; log.pressure = samples.pressure
        }
        log.brush = brush; log.note = note
        lock.unlock()
        queue.asyncAfter(deadline: .now() + 0.25) { [self] in waitForRing(id, tries: 13) }
    }

    private func waitForRing(_ id: String, tries: Int) {
        lock.lock(); let ready = strokes[id]?.ring ?? true; lock.unlock()
        if ready || tries <= 0 { analyse(id); return }
        queue.asyncAfter(deadline: .now() + 0.1) { [self] in waitForRing(id, tries: tries - 1) }
    }

    func connectionReset() {
        lock.lock(); byNumber = [:]; unpublished = []; ringParts = [:]; bluetoothAt = [:]; bluetoothOrder = []; lock.unlock()
    }

    // MARK: Context (main thread, connection queue)

    /// Labelled main-thread work. Always timed; kept when it is a pad picture or longer than 1 ms.
    @discardableResult
    func span<T>(_ label: String, _ work: () throws -> T) rethrows -> T {
        let start = monotonicNs()
        defer { endSpan(label, start) }
        return try work()
    }

    /// Ends labelled work begun at `start` (for a `defer` where wrapping the work would move code).
    func endSpan(_ label: String, _ start: UInt64) {
        let end = monotonicNs()
        guard label == "pad picture" || end - start > 1_000_000 else { return }
        lock.lock(); spans.append(HitchSpan(label: label, start: ms(start), end: ms(end))); trim(&spans, end); lock.unlock()
    }

    private func trim<T>(_ ring: inout [T], _ now: UInt64) where T: Sendable {
        let cutoff = ms(now) - ms(Self.keepNs)
        func at(_ v: T) -> Double {
            switch v {
            case let s as HitchSpan: s.end
            case let b as HitchBusy: b.end
            case let p as HitchPing: p.at
            default: .infinity
            }
        }
        if ring.count > 64, let k = ring.firstIndex(where: { at($0) >= cutoff }), k > 0 { ring.removeFirst(k) }
    }

    func mainLate(start: UInt64, end: UInt64) {
        lock.lock(); defer { lock.unlock() }
        let s = ms(start), e = ms(end)
        let labels = spans.filter { $0.end > s && $0.start < e }.map(\.label)
        busy.append(HitchBusy(start: s, end: e, labels: labels.isEmpty ? ["other"] : labels))
        trim(&busy, end)
    }

    func ping(rttMs: Double) {
        let now = monotonicNs()
        lock.lock(); pings.append(HitchPing(at: ms(now), rtt: rttMs)); trim(&pings, now); lock.unlock()
    }

    /// The phone's ring for the stroke that just ended (connection queue): one or more `hitch_ring` messages. True when `message`
    /// (kind byte first) was one, whether or not it read.
    func phoneRing(_ message: Data) -> Bool {
        let head = Data("{\"t\":\"hitch_ring\"".utf8)
        guard message.count > head.count + 1, message.dropFirst().prefix(head.count) == head else { return false }
        guard let o = try? JSONSerialization.jsonObject(with: message.dropFirst()) as? [String: Any],
              let part = o["part"] as? Int, let parts = o["parts"] as? Int, parts >= 1, parts <= 64 else { return true }
        lock.lock()
        ringParts[part] = message
        let all = (0..<parts).allSatisfy { ringParts[$0] != nil }
        let pieces = all ? (0..<parts).compactMap { ringParts[$0] } : []
        if all { ringParts = [:] }
        lock.unlock()
        if all { queue.async { [self] in applyRing(pieces) } }
        return true
    }

    private func applyRing(_ pieces: [Data]) {
        var touched = Set<String>()
        lock.lock(); defer { lock.unlock() }
        for piece in pieces {
            guard let o = try? JSONSerialization.jsonObject(with: piece.dropFirst()) as? [String: Any] else { continue }
            let base = (o["base"] as? NSNumber)?.doubleValue ?? 0
            let n = (o["n"] as? [NSNumber])?.map(\.int64Value) ?? []
            let ws = (o["s"] as? [NSNumber])?.map(\.doubleValue) ?? []
            let wl = (o["w"] as? [NSNumber])?.map(\.doubleValue) ?? []
            let dg = Array((o["d"] as? String) ?? "")
            let bt = Array((o["b"] as? String) ?? "")
            let bw = (o["bw"] as? [NSNumber])?.map(\.doubleValue) ?? []
            var number: Int64 = 0, start = base
            for i in 0..<min(n.count, ws.count, wl.count) {
                number = i == 0 ? n[0] : number + n[i]
                start += ws[i]
                guard number >= 0, let (s, k) = byNumber[UInt32(truncatingIfNeeded: number)], let log = strokes[s], k < log.frames.count else { continue }
                log.frames[k].writeStart = start / 1000
                log.frames[k].writeEnd = (start + wl[i]) / 1000
                if i < dg.count { log.frames[k].phoneDatagram = dg[i] == "1" }
                if i < bt.count, let b = bt[i].wholeNumberValue, b != 0 {
                    log.frames[k].phoneBluetooth = b
                    if i < bw.count { log.frames[k].phoneBluetoothMs = bw[i] / 1000 }
                }
                touched.insert(s)
            }
            for p in (o["p"] as? [[NSNumber]]) ?? [] where p.count == 2 {
                pauses.append(HitchPause(at: (base + p[0].doubleValue) / 1000, length: p[1].doubleValue / 1000))
            }
            for r in (o["r"] as? [[NSNumber]]) ?? [] where r.count == 4 {
                radio.append(HitchRadio(at: (base + r[0].doubleValue) / 1000, rssi: r[1].intValue, mbps: r[2].intValue, mhz: r[3].intValue))
            }
        }
        if pauses.count > 512 { pauses.removeFirst(pauses.count - 512) }
        if radio.count > 64 { radio.removeFirst(radio.count - 64) }
        for s in touched { strokes[s]?.ring = true }
    }

    // MARK: Analysis (recorder queue)

    private func analyse(_ id: String) {
        lock.lock()
        guard let log = strokes.removeValue(forKey: id) else { lock.unlock(); return }
        let used = Set(log.frames.compactMap(\.take))
        let frames = log.frames.map { f -> HitchFrame in var f = f; f.bluetoothRead = bluetoothAt[f.number].map(ms); return f }
        let input = HitchInput(stroke: id, elapsed: log.elapsed, frames: frames, takes: takes.filter { used.contains($0.key) || $0.value.draw >= (log.frames.first?.read ?? 0) },
                               busy: busy, spans: spans, pings: pings, pauses: pauses, radio: radio, phoneRing: log.ring, gapMs: Self.gapMs)
        for (n, entry) in byNumber where entry.0 == id { byNumber[n] = nil }
        lock.unlock()
        guard !log.frames.isEmpty, !log.elapsed.isEmpty else { return }
        let result = HitchAnalysis.analyse(input)
        lock.lock(); results.append(result); if results.count > 200 { results.removeFirst() }; lock.unlock()
        HitchFiles.write(result, input)
        var marks: StrokeMarks?
        if !result.hitches.isEmpty, let note = log.note, let brush = log.brush, log.x.count == log.elapsed.count {
            marks = StrokeMarks(note: note, stroke: id, brush: brush,
                                samples: SampleChannels(x: log.x, y: log.y, pressure: log.pressure, elapsedMs: log.elapsed.map { UInt32($0) }, tilt: nil, orientation: nil),
                                ranges: result.hitches.map(\.marks))
        }
        let line = "hitch-stroke id=\(id) samples=\(result.samples) pen-ms=\(Int(result.durationMs)) hitches=\(result.hitches.count) ring=\(result.phoneRing ? "phone" : "none")"
            + result.hitches.map { h in
                String(format: " | cause=%@ detail=%@ gap=%.1f stall=%.1f held=%@ marks=%d-%d", h.cause.rawValue, h.detail.replacingOccurrences(of: " ", with: "_"),
                       h.gapMs, h.stallMs, h.heldMs.map { String(format: "%.1f", $0) } ?? "-", h.marks.lowerBound, h.marks.upperBound)
            }.joined()
        FileHandle.standardError.write(Data(("link: " + line + "\n").utf8))
        onStroke?(result, input, marks)
    }

    /// Strokes analysed since the last `clearResults` (for the debug control).
    func analysed() -> [HitchStroke] { lock.lock(); defer { lock.unlock() }; return results }
    func clearResults() { lock.lock(); results = []; lock.unlock() }
    /// Runs `work` on the recorder's queue after every analysis queued so far.
    func afterAnalyses(_ work: @escaping @Sendable () -> Void) { queue.async(execute: work) }
}

/// Watches the Mac's main run loop and records every stretch of more than 8 ms between two of its activities (H.2: the main
/// thread late, with what ran).
@MainActor enum HitchMainWatch {
    nonisolated(unsafe) private static var last: UInt64 = 0
    private static var observer: CFRunLoopObserver?

    static func start() {
        guard observer == nil else { return }
        let activities = CFRunLoopActivity([.entry, .beforeTimers, .beforeSources, .beforeWaiting, .afterWaiting, .exit]).rawValue
        let o = CFRunLoopObserverCreateWithHandler(nil, activities, true, 0) { _, activity in
            let now = monotonicNs()
            // Time spent asleep is not lateness.
            if activity != .afterWaiting, last != 0, now - last > HitchRecorder.lateNs { HitchRecorder.shared.mainLate(start: last, end: now) }
            last = now
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), o, .commonModes)
        observer = o
    }
}

/// H.3's files: one JSON line per hitch in `~/Library/Logs/Syncr/hitches/<date>.jsonl` (or `SYNCR_HITCH_DIR`, which the joined test
/// sets to its scratch folder), never inside a note library.
enum HitchFiles {
    static var folder: URL {
        if let dir = ProcessInfo.processInfo.environment["SYNCR_HITCH_DIR"], !dir.isEmpty { return URL(fileURLWithPath: dir) }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Syncr/hitches")
    }

    static func day(_ date: Date = Date()) -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd"; return f.string(from: date)
    }

    static func append(_ text: String, to name: String) {
        let dir = folder
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name)
        if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(Data(text.utf8)); try? h.close() }
        else { try? Data(text.utf8).write(to: url) }
    }

    static func write(_ result: HitchStroke, _ input: HitchInput) {
        guard !result.hitches.isEmpty else { return }
        let lines = result.hitches.compactMap { h -> String? in
            guard let data = try? JSONSerialization.data(withJSONObject: HitchAnalysis.record(h, input), options: [.sortedKeys]) else { return nil }
            return String(decoding: data, as: UTF8.self)
        }
        append(lines.joined(separator: "\n") + "\n", to: "\(day()).jsonl")
    }
}
#endif
