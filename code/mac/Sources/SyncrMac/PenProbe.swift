import Foundation
import Metal
import SyncrCore

// The pen path's one way to the hitch recorder (hitch-hunt-v1 H.2): what `LiveInk`, the note view, the stroke commit and the read loop
// tell it, in one place instead of a fence at each spot. With `SYNCR_HITCH` it records; without, every member below is empty or a
// constant, inlined away, so the shipped app runs the pen path with nothing here in it. Whatever takes work to hand over is an
// `@autoclosure` or is worked out by the recording side from what the caller already holds: keep it so, and keep the two halves alike.

#if SYNCR_HITCH

/// One per live-ink engine, used on its ingest queue; the static members may be called from any thread they name.
struct PenProbe {
    /// When the drain that is processing the current item began.
    private var drainNs: UInt64 = 0

    // MARK: Arrival (the carriers' queues)

    /// The hitch hunt's switch for the datagram path.
    static var dropsDatagrams: Bool { HitchSwitches.noDatagrams }

    /// A Bluetooth payload arrived: recorded, and true when the hunt has the carrier switched off. Each frame's Bluetooth arrival, first or
    /// not: the payload's first number and how many frames the core reads in it.
    static func bluetooth(_ payload: Data, key: @autoclosure () -> UInt64, ns: UInt64) -> Bool {
        HitchRecorder.shared.bluetoothPayload()
        let key = key()
        if let read = decodeBluetoothInk(payload: payload), read.key == key {
            HitchRecorder.shared.bluetoothArrived(first: read.first, count: read.frames.count, ns: ns)
        }
        return HitchSwitches.noBluetooth
    }

    /// The joined test's injected stall at `place`, when one is due there.
    static func stall(_ place: String) {
        if let ms = HitchStall.due(place) { usleep(UInt32(ms) * 1000) }
    }

    // MARK: Ingest queue

    static func connectionReset() { HitchRecorder.shared.connectionReset() }
    mutating func drainBegan(ns: UInt64) { drainNs = ns }
    static func strokeStarted(_ id: String, readNs: UInt64) {
        HitchRecorder.shared.strokeStarted(id)
        HitchStall.strokeStarted(at: readNs)
    }
    /// A samples frame of the stroke `id` was read.
    func samples(_ event: InkEvent, stroke id: String, readNs: UInt64) {
        if case .samplesAppended(_, let first, let count, let sentMs, let number?, let path) = event {
            HitchRecorder.shared.frameRead(stroke: id, number: number, path: path, readNs: readNs, ingestNs: drainNs,
                                           queuedMs: sentMs, first: first, count: count)
        }
    }
    /// A stroke ended: its samples as the Mac holds them, its brush and the note it was drawn in, when it is a live one.
    static func strokeEnded(_ id: String, _ stroke: @autoclosure () -> (samples: SampleChannels?, brush: Brush, note: String?)?) {
        if let stroke = stroke() { HitchRecorder.shared.strokeEnded(id, samples: stroke.samples, brush: stroke.brush, note: stroke.note) }
    }
    static func strokeDropped(_ id: String) { HitchRecorder.shared.strokeDropped(id) }
    /// A wet frame holding everything read so far was published.
    static func published(ns: UInt64, wet: [String: WetEntry]) {
        HitchRecorder.shared.published(atNs: ns, pieces: wet.mapValues(\.pieceCount))
        HitchStall.dispatchMain()
    }

    // MARK: Drawing (main thread, except `drawStart`: under the engine's lock)

    static func drawStart(ns: UInt64) { HitchRecorder.shared.drawStart(atNs: ns) }

    /// Labelled main-thread work: `begin` before it, `end` after, or `span` around it.
    static func begin() -> UInt64 { monotonicNs() }
    static func end(_ label: String, _ start: UInt64) { HitchRecorder.shared.endSpan(label, start) }
    static func span(_ label: String, _ work: () -> Void) {
        let start = begin()
        work()
        end(label, start)
    }

    /// How the red pass asks the note view to draw again.
    @MainActor static func redraws(_ redraw: @escaping @MainActor () -> Void) { HitchMarks.shared.redraw = redraw }
    /// The hunt's switch: plain arrival, never the window's transaction.
    static var arrivalOnly: Bool { HitchSwitches.arrivalOnly }
    /// The wet frame to draw, with this note's red marks on top.
    static func overlay(_ wet: WetFrame?, note: @autoclosure () -> String?, device: MTLDevice?) -> WetFrame? {
        HitchMarks.shared.overlay(wet, note: note(), device: device)
    }

    /// One drawn frame as the recorder follows it, when it took a live frame.
    struct Frame {
        fileprivate var sink: (@Sendable (String, UInt64) -> Void)?
        fileprivate var cacheBuilds = 0
        /// The frame was encoded; `cacheBuilds` is the renderer's count of dry-cache builds now.
        func rendered(cacheBuilds now: Int) {
            if now != cacheBuilds { sink?("cache rebuilt", monotonicNs()) }
        }
    }
    /// The frame about to be drawn: its stages are recorded through `stage`, which is wrapped for it.
    static func frame(transaction: Bool, cacheBuilds: Int, stage: inout (@Sendable (String, UInt64) -> Void)?) -> Frame {
        var made = Frame(cacheBuilds: cacheBuilds)
        if let sink = HitchRecorder.shared.takeSink() {
            sink("drawable", monotonicNs())
            if transaction { sink("transaction", monotonicNs()) }
            let inner = stage
            stage = { name, ns in inner?(name, ns); sink(name, ns) }
            made.sink = sink
        }
        return made
    }
}

#else

/// The recorder is not in this build: nothing is kept and nothing is done.
struct PenProbe {
    @inline(__always) static var dropsDatagrams: Bool { false }
    @inline(__always) static func bluetooth(_ payload: Data, key: @autoclosure () -> UInt64, ns: UInt64) -> Bool { false }
    @inline(__always) static func stall(_ place: String) {}
    @inline(__always) static func connectionReset() {}
    @inline(__always) mutating func drainBegan(ns: UInt64) {}
    @inline(__always) static func strokeStarted(_ id: String, readNs: UInt64) {}
    @inline(__always) func samples(_ event: InkEvent, stroke id: String, readNs: UInt64) {}
    @inline(__always) static func strokeEnded(_ id: String, _ stroke: @autoclosure () -> (samples: SampleChannels?, brush: Brush, note: String?)?) {}
    @inline(__always) static func strokeDropped(_ id: String) {}
    @inline(__always) static func published(ns: UInt64, wet: [String: WetEntry]) {}
    @inline(__always) static func drawStart(ns: UInt64) {}
    @inline(__always) static func begin() -> UInt64 { 0 }
    @inline(__always) static func end(_ label: String, _ start: UInt64) {}
    @inline(__always) static func span(_ label: String, _ work: () -> Void) { work() }
    @MainActor @inline(__always) static func redraws(_ redraw: @escaping @MainActor () -> Void) {}
    @inline(__always) static var arrivalOnly: Bool { false }
    @inline(__always) static func overlay(_ wet: WetFrame?, note: @autoclosure () -> String?, device: MTLDevice?) -> WetFrame? { wet }
    struct Frame {
        @inline(__always) func rendered(cacheBuilds now: Int) {}
    }
    @inline(__always) static func frame(transaction: Bool, cacheBuilds: Int, stage: inout (@Sendable (String, UInt64) -> Void)?) -> Frame { Frame() }
}

#endif
