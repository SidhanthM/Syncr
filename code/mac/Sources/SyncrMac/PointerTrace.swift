#if SYNCR_DEBUG_CONTROL
import Foundation

/// Debug-only timing of trackpad packets through the real Mac (deepen-link-v2 H.1). With `SYNCR_MAC_DEBUG_REPLAY=1` the socket
/// reader, the session and the injector stamp each pointer packet on the Mac's own nanosecond clock; the debug control's
/// `pointer-report` prints the stages. In a normal run `enabled` is false: nothing is stamped and nothing is recorded. None of it is in
/// a plain release build (`SYNCR_DEBUG_CONTROL`).
///
/// Stages, each measured from the socket read (`read-to-…`, the Mac's clock alone, no offset) and from the phone's `ts` (`send-to-…`,
/// which needs the clock offset the pings give):
///   read     the socket delivered the bytes
///   decoded  the frame is decoded and handed to the session
///   injector the injector has the packet in hand (after any hop to another thread)
///   built    every event the packet makes is built (and, in the debug sink, recorded instead of posted)
package enum PointerTrace {
    package static let enabled: Bool = ProcessInfo.processInfo.environment["SYNCR_MAC_DEBUG_REPLAY"] == "1" || CommandLine.arguments.contains("--debug-replay")

    /// What the reader and the session know about one packet: when it was read and decoded, and when the phone sent it on the Mac's clock.
    package struct Stamps: Equatable, Sendable {
        var read: UInt64
        var decoded: UInt64
        /// The phone's `ts` on the Mac's clock (ms), when `ptime` and a clock offset exist.
        var sentOnMacMs: Double?
        var offsetMs: Double?
        /// The phone's `ts` as it came (its clock, whole ms).
        var sentMs: Double?
        package init(read: UInt64, decoded: UInt64, sentOnMacMs: Double? = nil, offsetMs: Double? = nil, sentMs: Double? = nil) {
            self.read = read; self.decoded = decoded; self.sentOnMacMs = sentOnMacMs; self.offsetMs = offsetMs; self.sentMs = sentMs
        }
    }

    static let recorder = PointerRecorder()
}

/// Collects the stage times of the packets the debug sink builds, and the packets it did not build.
package final class PointerRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var readToDecoded: [Double] = [], readToInjector: [Double] = [], readToBuilt: [Double] = []
    private var sendToRead: [Double] = [], sendToDecoded: [Double] = [], sendToInjector: [Double] = [], sendToBuilt: [Double] = []
    /// `ts` read against the Mac's clock with no offset at all: exact on loopback with a host-JVM phone (both clocks are the same
    /// monotonic clock), a figure the ping offset's error cannot move. Not a Wi-Fi number.
    private var sendToBuiltZero: [Double] = []
    private var packets = 0, late = 0, dropped = 0, gaps = 0, events = 0, withoutTs = 0
    private var lastSeq: UInt64?
    private var offset: Double?
    package init() {}

    package func reset() {
        lock.lock(); defer { lock.unlock() }
        readToDecoded = []; readToInjector = []; readToBuilt = []
        sendToRead = []; sendToDecoded = []; sendToInjector = []; sendToBuilt = []; sendToBuiltZero = []
        packets = 0; late = 0; dropped = 0; gaps = 0; events = 0; withoutTs = 0; lastSeq = nil; offset = nil
    }

    /// A packet whose events were built: [injector] and [built] are the Mac's `monotonicNs()` at the injector's entry and after the build.
    package func built(_ packet: PointerPacket, injector: UInt64, built: UInt64, events made: Int) {
        guard let t = packet.trace else { return }
        lock.lock(); defer { lock.unlock() }
        packets += 1; events += made
        if packet.stale { late += 1 }
        if let last = lastSeq, packet.seq > last + 1 { gaps += Int(packet.seq - last - 1) }
        lastSeq = packet.seq
        func ms(_ a: UInt64, _ b: UInt64) -> Double { Double(b &- a) / 1e6 }
        readToDecoded.append(ms(t.read, t.decoded)); readToInjector.append(ms(t.read, injector)); readToBuilt.append(ms(t.read, built))
        if let sent = t.sentOnMacMs {
            func at(_ ns: UInt64) -> Double { Double(ns) / 1e6 - sent }
            sendToRead.append(at(t.read)); sendToDecoded.append(at(t.decoded)); sendToInjector.append(at(injector)); sendToBuilt.append(at(built))
            if let o = t.offsetMs { offset = o }
            if let raw = t.sentMs { sendToBuiltZero.append(Double(built) / 1e6 - raw) }
        } else { withoutTs += 1 }
    }

    /// A packet that reached the Mac and made no events: the session was not armed, the packet was out of order or too late to run.
    package func dropped(_ packet: PointerPacket, late isLate: Bool) {
        lock.lock(); defer { lock.unlock() }
        dropped += 1
        if isLate { late += 1 }
    }

    /// One greppable line (the debug control prefixes `link: `).
    package func report() -> String {
        lock.lock(); defer { lock.unlock() }
        func q(_ v: [Double], _ p: Double) -> Double { v.isEmpty ? .nan : v.sorted()[min(v.count - 1, Int((Double(v.count) * p).rounded(.down)))] }
        func f(_ name: String, _ v: [Double]) -> String { v.isEmpty ? "\(name) none" : String(format: "%@ p50=%.3f p95=%.3f max=%.3f n=%d", name, q(v, 0.5), q(v, 0.95), v.max() ?? 0, v.count) }
        let off = offset.map { String(format: "%.3f", $0) } ?? "none"
        return "pointer-report packets=\(packets) events=\(events) late=\(late) dropped=\(dropped) gaps=\(gaps) without-ts=\(withoutTs) clock-offset=\(off) ms"
            + " | from-read (ms): \(f("decoded", readToDecoded)); \(f("injector", readToInjector)); \(f("built", readToBuilt))"
            + " | from-send (ms): \(f("read", sendToRead)); \(f("decoded", sendToDecoded)); \(f("injector", sendToInjector)); \(f("built", sendToBuilt))"
            + " | from-send-offset-0 (ms): \(f("built", sendToBuiltZero))"
    }
}
#endif
