import Foundation
import Metal
import SyncrCore

/// Monotonic nanoseconds (the clock `drawable.presentedTime` is on). Used for every receive and
/// present timestamp, so differences are meaningful; the absolute value is not.
package func monotonicNs() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

extension Viewport {
    /// View-relative units are the 4800 x 3000 reference window at this zoom, anchored at the
    /// viewport's top-left. Independent of the actual pixel size of the view. The centred document
    /// view shows space left of the canvas (`left` below zero); that space is not paper, so a point
    /// there lands on the canvas's left edge and ink never leaves the 0...4800 the phone can show.
    /// A canvas has no left edge to land on: `unbounded` lets the point go below zero.
    package func canvasPoint(_ x: Float, _ y: Float) -> (Float, Float) { (unbounded ? left + x / zoom : max(0, left + x / zoom), top + y / zoom) }
}

/// What a live-ink frame is allowed to draw into: the note open in the active tab, if writable. A frame for
/// anything else is dropped and counted.
struct LiveTarget: Equatable, Sendable {
    var noteId: String?
    var writable: Bool
    /// Mirror mode: the note is a read-only phone copy and canvas-space previews for it are drawn (never
    /// saved). Stroke-commits and view-relative frames (Tablet Stream) still need a writable note.
    var mirror = false
}

package enum PresentMode: String {
    /// Draw when a wet frame is published; no vsync wait on the layer.
    case arrival
    case arrivalSync = "arrival-sync"
    /// Arrival with presentsWithTransaction: presented in step with the window's Core Animation commit.
    case arrivalTransaction = "arrival-transaction"
    /// `arrival` while the view's transform is stable, transaction presentation only while it moves (`PresentPolicy`).
    case arrivalAdaptive = "arrival-adaptive"
    package static var current: PresentMode {
        // The editor combines AppKit text with Metal ink. Transaction presentation keeps both on the same viewport
        // during rapid pan/zoom direction changes; it costs about 20 ms, so the app pays it only while moving. The other
        // modes are for A/B runs: a build with the debug control takes one from `SYNCR_MAC_PRESENT_MODE`.
        #if SYNCR_DEBUG_CONTROL
        if let named = ProcessInfo.processInfo.environment["SYNCR_MAC_PRESENT_MODE"].flatMap(PresentMode.init(rawValue:)) { return named }
        #endif
        return .arrivalAdaptive
    }
}

/// Decides, per presented frame, whether `arrival-adaptive` presents with the window's Core Animation transaction.
/// A frame is "moving" when its viewport or the canvas size differs from the previous frame's, or an animation (slide,
/// live resize) is running. Moving frames and the one frame after them go through the transaction, so text, ink, margin
/// content and the pad outline always change viewport together; a stable view presents like `arrival`. It only looks at
/// frames already being drawn: nothing here schedules a frame.
///
/// A frame that carries fresh pen ink (`ink`) never goes through the transaction, whatever the view is doing: the
/// transaction costs the pen one or two refreshes, and the owner's strokes each began with a few such frames (2026-11-27;
/// with every frame presented on arrival, 2026-11-28, no stroke did). The view's motion is still followed, so the frames
/// around the ink are judged as before.
package struct PresentPolicy {
    private var last: Viewport?
    private var lastSize = CGSize.zero
    private var settling = false
    /// The frame last judged moved the view, or was the first after one that did, with fresh ink or without.
    package private(set) var inMotion = false
    package init() {}
    package mutating func transaction(viewport: Viewport, size: CGSize, animating: Bool, ink: Bool = false) -> Bool {
        let moving = animating || (last.map { $0 != viewport } ?? false) || (lastSize != .zero && lastSize != size)
        inMotion = moving || settling
        last = viewport; lastSize = size; settling = moving
        return inMotion && !ink
    }
}

enum LiveRefusal: String, Equatable, Sendable { case noNote, readOnly, wrongNote }

package struct LiveStats: Equatable, Sendable {
    package var framesReceived = 0
    package var malformed = 0
    package var refusedNoNote = 0, refusedReadOnly = 0, refusedWrongNote = 0
    package var droppedCancelled = 0, droppedExpired = 0
    package var commitsReassembled = 0, commitsSaved = 0, commitsRefused = 0, commitsFailed = 0, duplicateCommits = 0
    package var resets = 0
    var lastRefusal: LiveRefusal?
    var lastRefusalNs: UInt64 = 0
    var lastError: String?
}

#if SYNCR_DEBUG_CONTROL
/// Rolling window of frame-received to presented times. Software side only. Only in builds that can report it (debug builds, and the
/// latency harness's release build): a plain release build keeps no times and attaches no handler for them.
package final class LatencyStats: @unchecked Sendable {
    package struct Summary: Equatable, Sendable { package var count = 0, p50 = 0.0, p95 = 0.0, max = 0.0 }
    static let scope = "software side only: frame received to drawable presented; excludes pen, Wi-Fi and display scan-out"
    private let lock = NSLock()
    private var ring: [Double] = []
    private var next = 0
    private let capacity = 1024

    func record(ms: Double) {
        lock.lock(); defer { lock.unlock() }
        if ring.count < capacity { ring.append(ms) } else { ring[next] = ms; next = (next + 1) % capacity }
    }
    func reset() { lock.lock(); ring = []; next = 0; lock.unlock() }
    package func summary() -> Summary {
        lock.lock(); let values = ring.sorted(); lock.unlock()
        guard !values.isEmpty else { return Summary() }
        func percentile(_ p: Double) -> Double { values[min(values.count - 1, Int((Double(values.count - 1) * p).rounded()))] }
        return Summary(count: values.count, p50: percentile(0.5), p95: percentile(0.95), max: values[values.count - 1])
    }
    package func describe() -> String {
        let s = summary()
        guard s.count > 0 else { return "no frames measured" }
        return String(format: "p50 %.1f / p95 %.1f / max %.1f ms over %d frames (%@)", s.p50, s.p95, s.max, s.count, Self.scope)
    }
}
#endif

/// One immutable chunk of a live stroke, already in GPU buffers (built off the main thread).
package final class WetPiece: @unchecked Sendable {
    let vertices: MTLBuffer, indices: MTLBuffer
    package let indexCount: Int
    package let minX: Float, minY: Float, maxX: Float, maxY: Float
    package init?(mesh: StrokeMesh, device: MTLDevice) {
        guard !mesh.vertices.isEmpty, !mesh.indices.isEmpty else { return nil }
        let v = mesh.vertices.withUnsafeBytes { device.makeBuffer(bytes: $0.baseAddress!, length: $0.count) }
        let i = mesh.indices.withUnsafeBytes { device.makeBuffer(bytes: $0.baseAddress!, length: $0.count) }
        guard let v, let i else { return nil }
        vertices = v; indices = i; indexCount = mesh.indices.count / 4
        minX = mesh.minX; minY = mesh.minY; maxX = mesh.maxX; maxY = mesh.maxY
    }
}

package struct WetStroke: @unchecked Sendable {
    package let id: String
    let colour: InkColour
    package let highlighter: Bool
    package let pieces: [WetPiece]
    var custom: Oklch? = nil
}

package struct HoverDot: Equatable, Sendable { package var x: Float, y: Float }

/// What the renderer draws over the committed strokes. Replaced as a whole; newest wins.
package struct WetFrame: @unchecked Sendable {
    package var strokes: [WetStroke] = []
    package var hover: HoverDot?
    package var version: UInt64 = 0
    package var isEmpty: Bool { strokes.isEmpty && hover == nil }
}

/// One live stroke as drawn: the pieces the core built for it (`InkIn.wetTake`), in GPU buffers made on the ingest queue.
/// The core keeps the samples and decides the windows; this keeps only what the renderer draws.
final class WetEntry {
    let id: String
    let brush: Brush
    private var frozen: [WetPiece] = []
    private var tail: WetPiece?
    var ended = false

    init(id: String, brush: Brush) { self.id = id; self.brush = brush }

    /// Frozen pieces so far (the hitch recorder's context).
    var pieceCount: Int { frozen.count }

    /// Newly frozen pieces join the stroke; the tail is replaced.
    func apply(_ update: WetUpdate, device: MTLDevice) {
        frozen += update.frozen.compactMap { WetPiece(mesh: $0, device: device) }
        if let mesh = update.tail { tail = WetPiece(mesh: mesh, device: device) }
    }

    var stroke: WetStroke {
        // A highlighter is the one brush whose style discards self-overlap.
        WetStroke(id: id, colour: brush.colour, highlighter: brush.family == .highlighter, pieces: frozen + (tail.map { [$0] } ?? []),
                  custom: brush.customInk)
    }
}

extension WetView {
    init(_ v: Viewport) { self.init(left: v.left, top: v.top, zoom: v.zoom, unbounded: v.unbounded) }
}

/// The strokes whose previews were taken down, so that a late frame cannot bring one back: the last `limit` of them. The set is kept
/// beside the list because every publish asks it; building one from the list at each publish was most of what a publish cost.
package struct RemovedStrokes {
    static let limit = 256
    private var order: [String] = []
    private var ids: Set<String> = []
    package init() {}
    package func contains(_ id: String) -> Bool { ids.contains(id) }
    package mutating func add(_ new: some Sequence<String>) {
        for id in new where ids.insert(id).inserted { order.append(id) }
        while order.count > Self.limit { ids.remove(order.removeFirst()) }
    }
    package mutating func removeAll() { order.removeAll(); ids.removeAll() }
}

/// The live-ink engine: encoded frame bytes in (from the connection and from the second path's
/// datagrams), a `WetFrame` and committed strokes out. No sockets and no UI. `receive` may be called
/// from any queue. Everything else of the pipeline (the core's `InkIn`: ordering of the two paths,
/// decode, receiver, reassembly, wet ink pieces; then GPU buffer creation) runs on one serial queue,
/// in arrival order, so neither the main thread nor the display callback ever waits on it. The display side takes the latest frame
/// with `take()`: frames that arrive faster than the display refreshes are merged, because the
/// queue drains everything pending and tessellates once per stroke.
package final class LiveInk: @unchecked Sendable {
    static let hoverIdleNs: UInt64 = 1_000_000_000
    static let tickNs: Double = 0.1
    let device: MTLDevice
    #if SYNCR_DEBUG_CONTROL
    package let latency = LatencyStats()
    /// Per-stage times, each measured from the frame's receive time. Names in `stageOrder`.
    static let stageOrder = ["ingest start", "accepted", "meshed", "buffered", "published", "draw start", "encoded", "scheduled", "gpu done",
                             "presented", "presented (handler time)", "first frame after idle: presented"]
    /// Debug only (deepen-link-v2 L.1, `SYNCR_PEN_TRACE=1`, never set in the app): the drain also stamps "accepted" (the core's
    /// accept calls for every frame taken), "meshed" (the core's `wetTake`) and "buffered" (the meshes copied into Metal buffers).
    static let traceStages: Bool = ProcessInfo.processInfo.environment["SYNCR_PEN_TRACE"] == "1"
    let stages: [String: LatencyStats] = Dictionary(uniqueKeysWithValues: LiveInk.stageOrder.map { ($0, LatencyStats()) })
    /// Phone socket write to Mac presented, when a clock offset is known (software and Wi-Fi side only).
    package let phoneLatency = LatencyStats()
    /// What `phoneLatency` measures (improve-v1 C2): it starts at the frame's `sent_ms`, which the phone stamps when its link thread takes
    /// the pen's batch from the ring (the pump), not at the pen event; the phone logs pen event to pump beside it.
    static let phoneScope = "phone pump (the frame's sent_ms) to Mac drawable presented, clock offset from the lowest-round-trip ping; includes the phone's send queue, stream writer, socket and whichever carrier came first; excludes pen event to pump (the phone logs it), the digitiser and display scan-out"
    /// A stroke's End arrived (ingest queue). For the debug latency log.
    var onStrokeEnded: (@Sendable () -> Void)?
    #endif
    /// Set before the first frame. Called on the ingest queue after a new frame is published.
    var onWake: (@Sendable () -> Void)?
    /// A complete stroke commit for the active writable note, with the viewport frozen at its Begin.
    var onCommit: (@Sendable (StrokeCommit, Viewport?) -> Void)?
    /// Counters or refusal reasons changed. Called on the ingest queue.
    var onStatus: (@Sendable () -> Void)?
    /// A commit the engine will not hand on: it was sent again with no view to place it by (`unplaceable`), or its transfer was refused
    /// because another stroke's was open (`later`). The stroke ID and why; the phone is told either way. Called on the ingest queue.
    var onCommitDropped: (@Sendable (String, String) -> Void)?
    /// The phone sent again a stroke the note already holds (it lost the answer). One still being written says nothing: its own
    /// answer is coming. Called on the ingest queue.
    var onCommitDuplicate: (@Sendable (String) -> Void)?

    private struct Item { let bytes: Data; let ns: UInt64; let view: Viewport; var path: InkPath = .stream }
    private let ingest = DispatchQueue(label: "dev.syncr.mac.liveink", qos: .userInteractive)
    private let lock = NSLock()
    // Guarded by `lock`.
    private var inbox: [Item] = []
    private var draining = false
    private var lastReceiveNs: UInt64 = 0
    /// True while the phone's pen is writing or hovering: a live frame arrived within `ns`. The link holds its bulk
    /// traffic (note copies) back meanwhile, because it shares the phone's radio and its one connection with the ink.
    func penActive(within ns: UInt64 = 400_000_000) -> Bool {
        lock.lock(); let last = lastReceiveNs; lock.unlock()
        return last != 0 && monotonicNs() &- last < ns
    }
    private var target = LiveTarget(noteId: nil, writable: false)
    private var view = Viewport()
    private var viewsByRev: [UInt32: Viewport] = [:]
    private var viewRevOrder: [UInt32] = []
    /// Strokes the phone said it is sending again (`stroke_rev`): the view of the revision each began at, nil when that is no longer known.
    private var resends: [String: Viewport?] = [:]
    private var resendOrder: [String] = []
    private var clockOffsetMs: Double?
    private var hoverCanvas = false
    /// The shown note's first sheet and where each of its pages sits, in note units (see `sheetOffset`).
    private var sheets: (first: String?, places: [String: SIMD2<Float>]) = (nil, [:])
    private var openStrokes = 0
    private var sentTimes: [UInt64] = []
    private var statsValue = LiveStats()
    private var frame = WetFrame()
    private var times: [UInt64] = []
    private var removed = RemovedStrokes()
    /// The last commits handed on, by stroke ID: true once the note holds the stroke (`commitStored`), false while it is being written.
    private var commits: [String: Bool] = [:]
    private var epochValue: UInt32 = 1
    /// The connection's key, for the development recorder's Bluetooth arrivals only (the core checks every payload itself).
    nonisolated(unsafe) private var keyValue: UInt64 = 0
    /// Frames the datagrams brought first, per epoch already left (the disconnect line of a connection that has ended).
    private var datagramCounts: [UInt32: Int] = [:]
    private var workValue = (last: 0, max: 0)
    /// The core's live ink input. Called on `ingest` only (its own lock makes `datagramFrames` safe from anywhere).
    private let ink = InkIn(epoch: 1)
    // Confined to `ingest`.
    private var wet: [String: WetEntry] = [:]
    private var order: [String] = []
    private var hover: (x: Float, y: Float, ns: UInt64)?
    private var begunViews: [String: Viewport] = [:]
    private var begunOrder: [String] = []
    private var commitOrder: [String] = []
    /// The stroke last answered "later" for a refused chunk, so its other chunks do not each get an answer. Cleared when a commit completes.
    private var laterAnswered: String?
    private var tickScheduled = false
    private var pendingSent: [UInt64] = []

    /// A stroke began with this brush (ingest queue): the pen the phone is writing with now. For the status bar's pen glyph.
    var onPenSeen: (@Sendable (Brush) -> Void)?

    package init(device: MTLDevice) { self.device = device }

    // MARK: Thread-safe inputs and outputs

    package var stats: LiveStats { lock.lock(); defer { lock.unlock() }; return statsValue }
    package var epoch: UInt32 { lock.lock(); defer { lock.unlock() }; return epochValue }
    package var currentFrame: WetFrame { lock.lock(); defer { lock.unlock() }; return frame }
    /// Tessellation work (samples) of the last update and the largest update so far.
    package var work: (last: Int, max: Int) { lock.lock(); defer { lock.unlock() }; return workValue }

    package func setTarget(noteId: String?, writable: Bool, mirror: Bool = false) {
        let new = LiveTarget(noteId: noteId, writable: writable, mirror: mirror && !writable)
        lock.lock(); let old = target; target = new; lock.unlock()
        guard old.noteId != new.noteId else { return }
        ingest.async { [self] in
            wet.removeAll(); order.removeAll(); hover = nil
            ink.wetClear()
            publish(times: [])
        }
    }

    func setView(_ v: Viewport) { lock.lock(); view = v; lock.unlock() }

    /// The pad is in Local mode: its hover positions are canvas units, not view-relative ones.
    func setHoverCanvas(_ on: Bool) { lock.lock(); hoverCanvas = on; lock.unlock() }

    /// The shown note's first sheet and its pages' corners in note units. Main thread, whenever the note or its layout changes.
    func setSheets(first: String?, places: [String: SIMD2<Float>]) { lock.lock(); sheets = (first, places); lock.unlock() }

    /// Where Canvas-space ink sent for `sheet` goes, as an offset in note units. The first sheet takes it as it always did (the pad
    /// sends note units against it; an old note has only it); a later page's ink comes in that page's own units (the phone's notes
    /// screen) and moves by the page's corner. Nil for a sheet the shown note has no page for yet: its live ink is not drawn.
    private func sheetOffset(_ sheet: String) -> SIMD2<Float>? {
        lock.lock(); defer { lock.unlock() }
        guard let first = sheets.first, sheet != first else { return .zero }
        return sheets.places[sheet]
    }

    /// True while a stroke is being written (its Begin arrived, its End or drop has not).
    var strokeOpen: Bool { lock.lock(); defer { lock.unlock() }; return openStrokes > 0 }

    /// Remembers the viewport the phone was told about as `rev` (Tablet Stream), so a Begin that names it
    /// is placed with that viewport even if the view has scrolled on since. A bounded history.
    package func recordView(_ v: Viewport, rev: UInt32) {
        lock.lock()
        if viewsByRev.updateValue(v, forKey: rev) == nil { viewRevOrder.append(rev) }
        while viewRevOrder.count > 128 { viewsByRev[viewRevOrder.removeFirst()] = nil }
        lock.unlock()
    }

    /// The viewport the phone was told about as `rev` (a `path` taken view-relative is placed with it), nil when it is no longer known.
    func recordedView(rev: UInt32) -> Viewport? { lock.lock(); defer { lock.unlock() }; return viewsByRev[rev] }

    package func clearRecordedViews() { lock.lock(); viewsByRev = [:]; viewRevOrder = []; resends = [:]; resendOrder = []; lock.unlock() }

    /// `stroke_rev`: the stroke `strokeId` is sent again and was begun at target revision `rev`. Callable from the connection's queue; the
    /// commit that follows is placed with the view the phone echoed back (`vp`: left, top, zoom, unbounded) or else the one remembered for
    /// that revision, and is refused as unplaceable when a view-relative stroke has neither.
    package func expectResend(strokeId: String, rev: UInt32, vp: [Double]? = nil) {
        lock.lock()
        let echoed = vp.flatMap(Self.viewport(echo:))
        if resends.updateValue(echoed ?? viewsByRev[rev], forKey: strokeId) == nil { resendOrder.append(strokeId) }
        while resendOrder.count > 64 { resends[resendOrder.removeFirst()] = nil }
        lock.unlock()
    }

    /// The viewport a placement echo describes; nil for values no viewport has.
    package static func viewport(echo vp: [Double]) -> Viewport? {
        guard vp.count == 4, vp.allSatisfy(\.isFinite), vp[2] > 0, vp.allSatisfy({ abs($0) < 1e9 }) else { return nil }
        return Viewport(left: Float(vp[0]), top: Float(vp[1]), zoom: Float(vp[2]), unbounded: vp[3] != 0)
    }

    private func takeResend(_ strokeId: String) -> (known: Bool, view: Viewport?) {
        lock.lock(); defer { lock.unlock() }
        guard let entry = resends.removeValue(forKey: strokeId) else { return (false, nil) }
        resendOrder.removeAll { $0 == strokeId }
        return (true, entry)
    }

    /// Offset of the phone's monotonic clock from ours (phone minus Mac, ms), nil when unknown.
    func setClockOffset(_ ms: Double?) { lock.lock(); clockOffsetMs = ms; lock.unlock() }
    package var clockOffset: Double? { lock.lock(); defer { lock.unlock() }; return clockOffsetMs }

    private func resolvedView(rev: UInt32, fallback: Viewport) -> Viewport {
        lock.lock(); defer { lock.unlock() }
        return viewsByRev[rev] ?? fallback
    }

    /// One encoded frame read from the connection and when it arrived (`monotonicNs()` clock).
    package func receive(_ bytes: Data, at ns: UInt64) { enqueue(bytes, ns, path: .stream) }

    /// One datagram of the second path, key included, from the datagram queue: no hop on the way.
    package func receive(datagram: Data, at ns: UInt64) {
        if PenProbe.dropsDatagrams { return }
        enqueue(datagram, ns, path: .datagram)
    }

    /// One Bluetooth LE payload of the third path (Bluetooth ink v1), key included, from the Bluetooth queue: no hop on the way.
    package func receive(bluetooth payload: Data, at ns: UInt64) {
        if PenProbe.bluetooth(payload, key: connectionKey, ns: ns) { return }
        enqueue(payload, ns, path: .bluetooth)
    }

    private func enqueue(_ bytes: Data, _ ns: UInt64, path: InkPath) {
        lock.lock()
        lastReceiveNs = ns
        inbox.append(Item(bytes: bytes, ns: ns, view: view, path: path))
        let schedule = !draining
        draining = true
        lock.unlock()
        if schedule { ingest.async { [self] in drain() } }
    }

    /// Frames Bluetooth brought first in the current connection (Bluetooth ink v1).
    package func bluetoothFrames() -> Int { Int(ink.bluetoothFrames()) }

    /// Frames the second path brought before the connection did, in the connection of `epoch` (for its disconnect line).
    package func datagramFrames(epoch: UInt32) -> Int {
        lock.lock(); let current = epochValue, saved = datagramCounts[epoch]; lock.unlock()
        return current == epoch ? Int(ink.datagramFrames()) : saved ?? 0
    }

    /// Simulated disconnect: previews, hover, reassembly and wet ink are cleared; the next epoch is adopted.
    /// `epoch`: adopt this one (a new link connection) instead of the next number; `wait`: return only once
    /// it has taken effect (never from the ingest queue), so frames sent right after are read in the new epoch.
    /// `onlyIfEpoch`: do nothing unless the engine is still in this epoch, decided on the ingest queue. A connection that ended must
    /// not clear what a newer connection (already welcomed, in a newer epoch) is drawing: the close and the new welcome race when
    /// the phone reconnects at once.
    /// `key`: the new connection's datagram key (0: it takes no datagrams).
    package func reset(epoch: UInt32? = nil, key: UInt64 = 0, wait: Bool = false, onlyIfEpoch: UInt32? = nil) {
        let work: @Sendable () -> Void = { [self] in
            let leaving = ink.datagramFrames()
            lock.lock()
            if let only = onlyIfEpoch, epochValue != only { lock.unlock(); return }
            datagramCounts[epochValue] = Int(leaving)
            while datagramCounts.count > 8, let oldest = datagramCounts.keys.min() { datagramCounts[oldest] = nil }
            epochValue = epoch ?? epochValue &+ 1; let next = epochValue; removed.removeAll(); statsValue.resets += 1; keyValue = key
            lock.unlock()
            _ = ink.reset(epoch: next, key: key)
            PenProbe.connectionReset()
            wet.removeAll(); order.removeAll(); hover = nil
            begunViews.removeAll(); begunOrder.removeAll()
            publish(times: [])
            notifyStatus()
        }
        if wait { ingest.sync(execute: work) } else { ingest.async(execute: work) }
    }

    /// Expiry and hover idle at an explicit time. A timer calls this with the real clock while anything is live.
    package func tick(atNs ns: UInt64) { ingest.async { [self] in runTick(ns) } }

    /// Blocks until everything received so far has been processed. For checks and replay teardown only.
    package func waitIdle() { ingest.sync {} }

    /// The newest frame and the receive times of every frame it merges. Never blocks on tessellation.
    package func take() -> (frame: WetFrame, times: [UInt64], sent: [UInt64]) {
        lock.lock()
        let t = times; times = []
        let sent = sentTimes; sentTimes = []
        let newest = frame
        let now = monotonicNs()
        lock.unlock()
        // Recorded with `lock` free: the recorders have locks of their own.
        #if SYNCR_DEBUG_CONTROL
        recordStage("draw start", t, at: now)
        #endif
        PenProbe.drawStart(ns: now)
        return (newest, t, sent)
    }

    #if SYNCR_DEBUG_CONTROL
    func recordPresented(_ receiveTimes: [UInt64], at ns: UInt64) {
        for t in receiveTimes where ns >= t { latency.record(ms: Double(ns - t) / 1e6) }
    }

    func recordStage(_ name: String, _ receiveTimes: [UInt64], at ns: UInt64) {
        guard let stat = stages[name] else { return }
        for t in receiveTimes where ns >= t { stat.record(ms: Double(ns - t) / 1e6) }
    }

    package func resetLatency() { latency.reset(); phoneLatency.reset(); stages.values.forEach { $0.reset() } }

    package func describeStages() -> String {
        Self.stageOrder.compactMap { name -> String? in
            let s = stages[name]!.summary()
            return s.count == 0 ? nil : String(format: "  %-34@ p50 %6.1f  p95 %6.1f  max %6.1f ms  (n=%d)", name as NSString, s.p50, s.p95, s.max, s.count)
        }.joined(separator: "\n")
    }
    #endif

    /// A renderer stage callback for one drawn frame: records every stage, and the presented ones as the
    /// headline latency. `cold`: the frame had to wake an idle view. nil in a plain release build, so the
    /// renderer attaches no handler.
    package func stageSink(_ receiveTimes: [UInt64], cold: Bool = false, sent: [UInt64] = []) -> (@Sendable (String, UInt64) -> Void)? {
        #if SYNCR_DEBUG_CONTROL
        return { [self] name, ns in
            recordStage(name, receiveTimes, at: ns)
            if name.hasPrefix("presented") {
                recordPresented(receiveTimes, at: ns)
                for t in sent { phoneLatency.record(ms: (Double(ns) - Double(t)) / 1e6) }
                if cold { recordStage("first frame after idle: presented", receiveTimes, at: ns) }
            }
        }
        #else
        return nil
        #endif
    }

    /// Drops previews whose strokes are now part of the shown note, because its newer copy was just swapped
    /// in. Call in the same main-thread block that swaps the drawing, so no draw sees a stroke twice or
    /// in neither place. `ids` includes strokes the copy holds as deleted, so an erased stroke's preview goes
    /// too. Strokes not in `ids` (still being written, or saved after that copy) stay.
    package func finishMirror(strokeIds ids: Set<String>) {
        lock.lock()
        let published = frame.strokes.map(\.id).filter(ids.contains)
        removed.add(published)
        if !published.isEmpty { frame.strokes.removeAll { ids.contains($0.id) }; frame.version += 1 }
        lock.unlock()
        ingest.async { [self] in
            var dropped: [String] = []
            for id in order where ids.contains(id) { dropped.append(id) }
            guard !dropped.isEmpty || !published.isEmpty else { return }
            lock.lock(); removed.add(dropped); lock.unlock()
            for id in dropped { wet.removeValue(forKey: id); order.removeAll { $0 == id } }
            for id in Set(dropped + published) { _ = ink.commit(strokeId: id) }
            publish(times: [])
        }
    }

    package enum CommitOutcome: Equatable, Sendable { case saved, failed(String), refused }

    /// The Mac wrote, failed to write or refused a committed stroke. Removes its preview from the
    /// published frame immediately, under the same lock `take()` uses, so the caller can add the
    /// committed stroke to the drawing and call this in one main-thread block: the next draw has the
    /// one and not the other. A failed or refused stroke leaves no ghost ink either.
    package func finishCommit(strokeId: String, _ outcome: CommitOutcome) {
        lock.lock()
        removed.add(CollectionOfOne(strokeId))
        if frame.strokes.contains(where: { $0.id == strokeId }) {
            frame.strokes.removeAll { $0.id == strokeId }; frame.version += 1
        }
        switch outcome {
        case .saved: statsValue.commitsSaved += 1; statsValue.lastError = nil
        case .failed(let message): statsValue.commitsFailed += 1; statsValue.lastError = message
        case .refused: statsValue.commitsRefused += 1
        }
        // Nothing was written: the phone's resend is judged again, not swallowed as a duplicate.
        if outcome != .saved { commits[strokeId] = nil }
        lock.unlock()
        notifyStatus()
        ingest.async { [self] in
            if wet.removeValue(forKey: strokeId) != nil { order.removeAll { $0 == strokeId } }
            _ = ink.commit(strokeId: strokeId)
        }
    }

    /// The note holds this stroke now: a resend of it is answered at once. Apart from `finishCommit`, whose preview may wait
    /// for the note to be read again.
    func commitStored(strokeId: String) {
        lock.lock(); defer { lock.unlock() }
        if commits[strokeId] != nil { commits[strokeId] = true }
    }

    // MARK: Ingest queue

    private func syncOpen() {
        let open = wet.values.reduce(0) { $0 + ($1.ended ? 0 : 1) }
        lock.lock(); openStrokes = open; lock.unlock()
    }

    /// The two things only the probe reads, each worked out only when it asks.
    private var connectionKey: UInt64 { lock.lock(); defer { lock.unlock() }; return keyValue }
    private func endedStroke(_ id: String) -> (samples: SampleChannels?, brush: Brush, note: String?)? {
        guard let entry = wet[id] else { return nil }
        lock.lock(); let note = target.noteId; lock.unlock()
        return (ink.wetSamples(strokeId: id), entry.brush, note)
    }

    private func bump(_ change: (inout LiveStats) -> Void) { lock.lock(); change(&statsValue); lock.unlock() }
    private func notifyStatus() { onStatus?() }

    /// `mirrorSpace`: set for a preview frame's space; a read-only copy shows canvas previews in mirror mode.
    private func refusal(for noteId: String, mirrorSpace: CoordinateSpace? = nil) -> LiveRefusal? {
        lock.lock(); let t = target; lock.unlock()
        guard let active = t.noteId else { return .noNote }
        if active != noteId { return .wrongNote }
        if t.writable { return nil }
        return t.mirror && mirrorSpace == .canvas ? nil : .readOnly
    }

    private func refuse(_ why: LiveRefusal, commit: Bool = false) {
        bump {
            switch why {
            case .noNote: $0.refusedNoNote += 1
            case .readOnly: $0.refusedReadOnly += 1
            case .wrongNote: $0.refusedWrongNote += 1
            }
            if commit { $0.commitsRefused += 1 }
            $0.lastRefusal = why; $0.lastRefusalNs = monotonicNs()
        }
        notifyStatus()
    }

    /// The hitch recorder's view of this engine (ingest queue); empty without `SYNCR_HITCH`.
    private var probe = PenProbe()

    private func drain() {
        while true {
            PenProbe.stall("ingest")
            lock.lock()
            let items = inbox; inbox = []
            if items.isEmpty { draining = false; lock.unlock(); return }
            lock.unlock()
            let started = monotonicNs()
            probe.drainBegan(ns: started)
            var dirty: [String] = [], changed = false, visible: [UInt64] = []
            for item in items { process(item, dirty: &dirty, changed: &changed, visible: &visible) }
            #if SYNCR_DEBUG_CONTROL
            let accepted = Self.traceStages ? monotonicNs() : 0
            #endif
            var rebuilt = false
            // One call for every stroke that changed: its newly frozen pieces and its tail, built by the core.
            let updates = dirty.isEmpty ? [] : ink.wetTake()
            #if SYNCR_DEBUG_CONTROL
            let meshed = Self.traceStages ? monotonicNs() : 0
            #endif
            for update in updates {
                guard let entry = wet[update.strokeId] else { continue }
                if let error = update.error {
                    wet.removeValue(forKey: update.strokeId); order.removeAll { $0 == update.strokeId }
                    bump { $0.lastError = error }
                    changed = true
                    continue
                }
                entry.apply(update, device: device); rebuilt = true
                let work = Int(update.work)
                lock.lock(); workValue.last = work; workValue.max = max(workValue.max, work); lock.unlock()
            }
            if rebuilt || changed {
                #if SYNCR_DEBUG_CONTROL
                recordStage("ingest start", visible, at: started)
                if Self.traceStages {
                    let buffered = monotonicNs()
                    for (name, at) in [("accepted", accepted), ("meshed", meshed), ("buffered", buffered)] { recordStage(name, visible, at: at) }
                }
                #endif
                publish(times: visible)
                let now = monotonicNs()
                #if SYNCR_DEBUG_CONTROL
                recordStage("published", visible, at: now)
                #endif
                PenProbe.published(ns: now, wet: wet)
            } else { syncOpen() }
            scheduleTick()
        }
    }

    /// One call into the core per frame or datagram; limits, the two paths' order, decoding and reassembly are all inside it.
    private func process(_ item: Item, dirty: inout [String], changed: inout Bool, visible: inout [UInt64]) {
        bump { $0.framesReceived += 1 }
        let ms = item.ns / 1_000_000
        let events = switch item.path {
        case .stream: ink.acceptStream(frame: item.bytes, nowMs: ms)
        case .datagram: ink.acceptDatagram(datagram: item.bytes, nowMs: ms)
        case .bluetooth: ink.acceptBluetooth(payload: item.bytes, nowMs: ms)
        }
        apply(events, item, &dirty, &changed, &visible)
    }

    private func apply(_ events: [InkEvent], _ item: Item, _ dirty: inout [String], _ changed: inout Bool, _ visible: inout [UInt64]) {
        for event in events {
            switch event {
            case .commitReady(let commit): laterAnswered = nil; handle(commit, item)
            case .commitRefused(let id):
                // Another stroke's transfer is open: this one is not lost, the phone is told to send it again (once, not per chunk).
                if laterAnswered != id { laterAnswered = id; onCommitDropped?(id, "later") }
                bump { $0.commitsRefused += 1 }; notifyStatus()
            case .malformed: bump { $0.malformed += 1 }; notifyStatus()
            case .strokeStarted(let id, let noteId, let sheetId, let brush, let rev, let space):
                if hover != nil { hover = nil; changed = true }
                // The viewport the phone was told about as `rev` when it is still known, else the one at Begin.
                let view = space == .viewRelative ? resolvedView(rev: rev, fallback: item.view) : item.view
                begunViews[id] = view; begunOrder.append(id)
                while begunOrder.count > 64 { begunViews[begunOrder.removeFirst()] = nil }
                if let why = refusal(for: noteId, mirrorSpace: space) { refuse(why); ink.wetDrop(strokeId: id); continue }
                lock.lock(); let blocked = removed.contains(id); lock.unlock()
                if blocked { ink.wetDrop(strokeId: id); continue }
                if wet[id] != nil { continue }
                var placed = space == .viewRelative ? WetView(view) : nil
                if space == .canvas {
                    // A page the Mac has not got yet: the stroke arrives with the sync instead.
                    guard let offset = sheetOffset(sheetId) else { ink.wetDrop(strokeId: id); continue }
                    if offset != .zero { placed = WetView(left: offset.x, top: offset.y, zoom: 1, unbounded: true) }
                }
                wet[id] = WetEntry(id: id, brush: brush)
                // The core keeps the samples; it is told once how this stroke is placed.
                ink.wetBegin(strokeId: id, view: placed)
                order.append(id)
                onPenSeen?(brush)
                PenProbe.strokeStarted(id, readNs: item.ns)
            case .samplesAppended(let id, _, _, _, _, _):
                guard wet[id] != nil else { continue }
                dirty.append(id); visible.append(item.ns)
                #if SYNCR_DEBUG_CONTROL
                if case .samplesAppended(_, _, _, let sentMs, _, _) = event, sentMs > 0 {
                    lock.lock(); let offset = clockOffsetMs; lock.unlock()
                    if let offset { pendingSent.append(UInt64(max(0, (Double(sentMs) - offset) * 1e6))) }
                }
                #endif
                probe.samples(event, stroke: id, readNs: item.ns)
            case .strokeEnded(let id, _):
                wet[id]?.ended = true
                #if SYNCR_DEBUG_CONTROL
                if wet[id] != nil { onStrokeEnded?() }
                #endif
                PenProbe.strokeEnded(id, endedStroke(id))
            case .dropped(let id, let reason):
                bump {
                    switch reason {
                    case .cancelled: $0.droppedCancelled += 1
                    case .expired: $0.droppedExpired += 1
                    default: break
                    }
                }
                if wet.removeValue(forKey: id) != nil { order.removeAll { $0 == id }; changed = true }
                PenProbe.strokeDropped(id)
            case .hoverMoved(let noteId, _, let x, let y, _):
                if wet.values.contains(where: { !$0.ended }) { continue }
                if let why = refusal(for: noteId) { refuse(why); continue }
                lock.lock(); let canvas = hoverCanvas; lock.unlock()
                let (cx, cy) = canvas ? (x, y) : item.view.canvasPoint(x, y)
                hover = (cx, cy, item.ns); changed = true; visible.append(item.ns)
            }
        }
    }

    /// A reassembled commit. The live target does not decide here: it decides only what is drawn as live ink. The coordinator judges the
    /// stroke against the library and answers the phone exactly once, whichever note is on screen.
    private func handle(_ commit: StrokeCommit, _ item: Item) {
        bump { $0.commitsReassembled += 1 }
        let resend = takeResend(commit.strokeId)
        lock.lock(); let known = commits[commit.strokeId]; lock.unlock()
        if let stored = known {
            bump { $0.duplicateCommits += 1 }; notifyStatus()
            if stored { onCommitDuplicate?(commit.strokeId) }
            return
        }
        // A stroke in the phone's own view units is placed by the view frozen at its Begin on this run, else the one the phone echoed back,
        // else the one remembered for its revision. With none of them it cannot be placed.
        if resend.known, commit.space == .viewRelative, resend.view == nil, begunViews[commit.strokeId] == nil {
            bump { $0.commitsRefused += 1 }; notifyStatus(); onCommitDropped?(commit.strokeId, "unplaceable"); return
        }
        commitOrder.append(commit.strokeId)
        lock.lock()
        commits[commit.strokeId] = false
        while commitOrder.count > 1024 { commits[commitOrder.removeFirst()] = nil }
        lock.unlock()
        onCommit?(commit, begunViews[commit.strokeId] ?? resend.view ?? item.view)
    }

    private func runTick(_ ns: UInt64) {
        var changed = false
        let events = ink.tick(nowMs: ns / 1_000_000)
        var dirty: [String] = [], visible: [UInt64] = []
        apply(events, Item(bytes: Data(), ns: ns, view: Viewport()), &dirty, &changed, &visible)
        if let h = hover, ns >= h.ns, ns - h.ns >= Self.hoverIdleNs { hover = nil; changed = true }
        if changed { publish(times: []) }
        scheduleTick()
    }

    /// Only while something is live: no timer runs for an idle view.
    private func scheduleTick() {
        guard !tickScheduled, !wet.isEmpty || hover != nil else { return }
        tickScheduled = true
        ingest.asyncAfter(deadline: .now() + Self.tickNs) { [self] in tickScheduled = false; runTick(monotonicNs()) }
    }

    private func publish(times visible: [UInt64]) {
        syncOpen()
        lock.lock()
        var next = WetFrame(strokes: order.compactMap { id in removed.contains(id) ? nil : wet[id]?.stroke },
                            hover: hover.map { HoverDot(x: $0.x, y: $0.y) }, version: frame.version + 1)
        if next.strokes.isEmpty && next.hover == nil && frame.isEmpty { next.version = frame.version }
        frame = next
        times.append(contentsOf: visible)
        sentTimes.append(contentsOf: pendingSent); pendingSent = []
        lock.unlock()
        onWake?()
    }
}
