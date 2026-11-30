import Foundation
import Darwin
import SyncrCore

/// What the Mac's QR code holds (remaining-v1 P.1): `syncr://pair?h=<address>&p=<port>&m=<mac_id>&n=<name>&e=<unix seconds>`.
/// Where this Mac listens and who it is, never a secret: the four digits shown once a phone has connected are what pairs.
/// `e` is when the Mac stops offering the code; the phone refuses a link past it. Pure, so the checks decode what the screen shows.
package struct PairingLink: Equatable, Sendable {
    package var host: String
    package var port: UInt16
    package var macId: String
    var name: String
    package var expires: UInt64?

    /// How long a code is offered.
    static let lifetime: TimeInterval = 120

    package var url: String { pairLinkUrl(code: PairingCode(host: host, port: port, macId: macId, name: name, expiresAt: expires)) }

    /// Reads a link back, by the one rule both apps use (the core's `parse_pair_link`); nil unless it is a pairing link to an address
    /// on this network. The phone is who reads links; here the checks do.
    package static func parse(_ text: String) -> PairingLink? {
        parsePairLink(text: text).map { PairingLink(host: $0.host, port: $0.port, macId: $0.macId, name: $0.name, expires: $0.expiresAt) }
    }

    /// This Mac's address on the local network: the first private IPv4 of an up Ethernet or Wi-Fi interface (`en*`), Wi-Fi first.
    package static func localAddress() -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }
        var found: [(name: String, address: String)] = []
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let a = p.pointee
            guard let sa = a.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET), Int32(a.ifa_flags) & IFF_UP != 0, Int32(a.ifa_flags) & IFF_LOOPBACK == 0 else { continue }
            let name = String(cString: a.ifa_name)
            guard name.hasPrefix("en") else { continue }
            var addr = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &addr, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil else { continue }
            let text = String(cString: buffer)
            if isPrivate(text) { found.append((name, text)) }
        }
        return found.sorted { $0.name < $1.name }.first?.address
    }

    /// Whether an IPv4 address is one a pairing link may name: the core's rule (which also allows `.local` names).
    package static func isPrivate(_ address: String) -> Bool { pairHostAllowed(host: address) }
    package init(host: String, port: UInt16, macId: String, name: String, expires: UInt64? = nil) { self.host = host; self.port = port; self.macId = macId; self.name = name; self.expires = expires }
}
