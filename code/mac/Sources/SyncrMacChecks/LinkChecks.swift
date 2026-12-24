import Foundation
import SyncrCore
import SyncrMacKit
import SyncrCheckKit

// Wi-Fi link, Mac side. Framing and hostile
// input, every shared vector, pairing, clock maths, the sync state machine, mirror mode, the Stream
// target and finally a real loopback socket through the Network.framework layer with a Swift fake
// phone. Everything runs on disposable libraries and binds to 127.0.0.1 only.
// The checks are in `LinkSessionChecks`, `LinkSocketChecks` and `LinkPadChecks`; what they share is in `LinkCheckSupport`.

@MainActor private func pixelCounterChecks() throws {
    let pixels: [[UInt8]] = [[255, 255, 255, 255], [255, 255, 255, 255], [254, 255, 255, 255],
                              [255, 254, 255, 255], [255, 255, 254, 255], [255, 255, 255, 254]]
    try check(inkPixels(pixels.flatMap { $0 }) == 4, "pixel counter compares every BGRA channel")
}

@MainActor let linkSuite: [Check] = [
    Check("link.pixel-counter", "link") { try pixelCounterChecks() },
    Check("link.framing", "link") { try framingChecks() },
    Check("link.vector", "link") { try vectorChecks() },
    Check("link.binary-vector", "link") { try binaryVectorChecks() },
    Check("link.clock", "link") { try clockChecks() },
    Check("link.watchdog", "link") { try watchdogChecks() },
    Check("link.slow-disk-watchdog", "link") { try slowDiskWatchdogChecks() },
    Check("link.replaced-while-writing", "link") { try replacedWhileWritingChecks() },
    Check("link.stroke-keep", "link") { try strokeKeepChecks() },
    Check("link.late-pointer", "link") { try latePointerChecks() },
    Check("link.pairing", "link") { try pairingChecks() },
    Check("link.incoming-order", "link") { try incomingOrderChecks() },
    Check("link.sync", "link") { try syncChecks() },
    Check("link.delta", "link") { try deltaChecks() },
    Check("link.push", "link") { try pushChecks() },
    Check("link.sync-policy", "link") { try syncPolicyChecks() },
    Check("link.bulk-input", "link") { try bulkInputChecks() },
    Check("link.mirror", "link") { try mirrorChecks() },
    Check("link.target", "link") { try targetChecks() },
    Check("link.coalescer", "link") { try coalescerChecks() },
    Check("link.layout-publisher", "link") { try layoutPublisherChecks() },
    Check("link.layout-words", "link") { try layoutWordsChecks() },
    Check("link.pad", "link") { try padChecks() },
    Check("link.paper", "link") { try paperLinkChecks() },
    Check("link.tools", "link") { try toolsChecks() },
    Check("link.relay", "link") { try relayChecks() },
    Check("link.closed-connection-freed", "link") { try closedConnectionIsFreedChecks() },
    Check("link.connection-limit", "link") { try connectionLimitChecks() },
    Check("link.loopback-end-to-end", "link") { try loopbackEndToEnd() },
    Check("link.deletes", "link") { try linkDeleteChecks() },
]
