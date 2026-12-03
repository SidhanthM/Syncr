import CoreBluetooth
import Foundation
import SyncrCore

/// Bluetooth ink v1 B.3: the Mac's Bluetooth LE receiver for live ink, the third path beside the connection and the datagrams.
///
/// In the role the B.0 probe chose, the Mac is the peripheral: for each welcomed connection it advertises a service UUID made for
/// that connection (sent to the phone in the `bluetooth` message, never the pairing token), with one characteristic the phone
/// writes payloads to without response. Each payload goes straight to the live ink engine with its receive time, from the
/// Bluetooth queue: no hop to the main thread. The payload carries the connection's key; the core drops one with any other.
/// No pairing or bonding is asked for.
///
/// Only an app bundle that declares the Bluetooth usage creates the manager: an unbundled `swift run`, the checks and the joined
/// test never touch the radio or raise the macOS prompt.
final class BluetoothInk: NSObject, CBPeripheralManagerDelegate, @unchecked Sendable {
    static let shared = BluetoothInk()
    /// The characteristic inside each connection's service, the same in both apps: the core's `bluetooth_ink_layout`, asked once
    /// (every write is compared with it).
    private static let characteristicID = bluetoothInkLayout().characteristic
    static var characteristic: CBUUID { CBUUID(string: characteristicID) }

    /// This process may use Bluetooth: it runs from a bundle whose Info.plist has the usage description (or the joined test's fake).
    static var allowedHere: Bool {
        #if SYNCR_HITCH
        if FakeRadio.shared != nil { return true }
        #endif
        return Bundle.main.object(forInfoDictionaryKey: "NSBluetoothAlwaysUsageDescription") != nil
    }

    /// On by default in development builds; release builds keep it off until the owner accepts it (contract rule 6).
    static var enabled: Bool {
        #if SYNCR_HITCH
        if HitchSwitches.noBluetooth { return false }
        let fallback = true
        #else
        let fallback = false
        #endif
        return UserDefaults.standard.object(forKey: "BluetoothInk") as? Bool ?? fallback
    }

    private struct Offer {
        let service: CBMutableService
        let data: CBMutableCharacteristic
        let receive: (Data, UInt64) -> Void
    }

    private let queue = DispatchQueue(label: "dev.syncr.mac.bluetooth", qos: .userInteractive)
    // All below belong to `queue`.
    private var manager: CBPeripheralManager?
    private var offer: Offer?
    private var added = false
    private var watching = false
    private var lastWriteNs: UInt64 = 0
    private var lowLatency: Set<UUID> = []
    private var writes = 0
    private var log: (String) -> Void = { _ in }

    /// Advertises `service` for one connection; every payload written to it goes to `receive` (on the Bluetooth queue). A newer
    /// offer replaces an older one. False when Bluetooth may not run here or is off by setting.
    func open(service: UUID, log: @escaping (String) -> Void, receive: @escaping (Data, UInt64) -> Void) -> Bool {
        guard Self.allowedHere, Self.enabled else { return false }
        queue.async { [self] in
            self.log = log
            let data = CBMutableCharacteristic(type: Self.characteristic, properties: [.writeWithoutResponse], value: nil,
                                               permissions: [.writeable])
            let s = CBMutableService(type: CBUUID(nsuuid: service), primary: true)
            s.characteristics = [data]
            withdrawCurrent()
            offer = Offer(service: s, data: data, receive: receive)
            writes = 0
            #if SYNCR_HITCH
            if let fake = FakeRadio.shared { fake.route = { [weak self] payload, ns in self?.queue.async { self?.fakeWrite(payload, ns) } }; return }
            #endif
            if let manager { if manager.state == .poweredOn { publish() } }
            else { manager = CBPeripheralManager(delegate: self, queue: queue) }
            watch()
        }
        return true
    }

    /// The connection that advertised `service` ended.
    func close(service: UUID) {
        queue.async { [self] in
            guard offer?.service.uuid == CBUUID(nsuuid: service) else { return }
            log("bluetooth: closed writes=\(writes)")
            withdrawCurrent()
            offer = nil
        }
    }

    private func withdrawCurrent() {
        guard let manager, let offer else { return }
        manager.stopAdvertising()
        if added { manager.remove(offer.service) }
        added = false
    }

    private func publish() {
        guard let manager, let offer, !added else { return }
        added = true
        manager.add(offer.service)
    }

    private func advertise() {
        guard let manager, let offer, added, !manager.isAdvertising else { return }
        manager.startAdvertising([CBAdvertisementDataServiceUUIDsKey: [offer.service.uuid]])
    }

    /// While the phone writes, advertising stops (it only costs air time then); after 2 s with no write it starts again, so a phone
    /// that dropped (or has not found the Mac yet) can find it. Looks once a second while a connection's offer is up, not otherwise.
    private func watch() {
        guard !watching, manager != nil, offer != nil else { return }
        watching = true
        queue.asyncAfter(deadline: .now() + 1) { [self] in
            watching = false
            if let manager, manager.state == .poweredOn, offer != nil, monotonicNs() &- lastWriteNs > 2_000_000_000 { advertise() }
            watch()
        }
    }

    #if SYNCR_HITCH
    /// The joined test's fake radio: a payload as if the phone had written it (on `queue`).
    private func fakeWrite(_ payload: Data, _ ns: UInt64) {
        guard let offer else { return }
        writes += 1
        offer.receive(payload, ns)
    }
    #endif

    // MARK: CBPeripheralManagerDelegate (on `queue`)

    func peripheralManagerDidUpdateState(_ m: CBPeripheralManager) {
        switch m.state {
        case .poweredOn: log("bluetooth: on"); added = false; publish()
        case .unauthorized: log("bluetooth: not allowed (System Settings > Privacy & Security > Bluetooth); Wi-Fi carries on")
        case .poweredOff: log("bluetooth: off; Wi-Fi carries on")
        default: log("bluetooth: state \(m.state.rawValue)")
        }
    }

    func peripheralManager(_ m: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        if let error { log("bluetooth: could not add the service: \(error.localizedDescription)"); return }
        advertise()
    }

    func peripheralManagerDidStartAdvertising(_ m: CBPeripheralManager, error: Error?) {
        if let error { log("bluetooth: advertising failed: \(error.localizedDescription)") }
    }

    func peripheralManager(_ m: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        let ns = monotonicNs()
        guard let offer else { return }
        for r in requests where r.characteristic.uuid == Self.characteristic {
            guard let value = r.value else { continue }
            if lowLatency.insert(r.central.identifier).inserted {
                m.setDesiredConnectionLatency(.low, for: r.central)
                log("bluetooth: phone writing, payload up to \(r.central.maximumUpdateValueLength)")
            }
            if m.isAdvertising { m.stopAdvertising() }
            lastWriteNs = ns
            writes += 1
            offer.receive(value, ns)
        }
    }
}

#if SYNCR_HITCH
/// Bluetooth ink v1 B.4, development builds only: with `SYNCR_MAC_FAKE_BLUETOOTH=1` the joined test stands in for the radio. A
/// loopback UDP socket takes each datagram as one Bluetooth payload, stamped when it is read, and hands it to the connection's
/// offer exactly as a write from the phone would be. CoreBluetooth is never created. The port is logged at listen time.
final class FakeRadio: @unchecked Sendable {
    static let shared: FakeRadio? = ProcessInfo.processInfo.environment["SYNCR_MAC_FAKE_BLUETOOTH"] == "1" ? FakeRadio() : nil
    let port: UInt16
    private let fd: Int32
    private let lock = NSLock()
    nonisolated(unsafe) private var routeValue: ((Data, UInt64) -> Void)?
    var route: ((Data, UInt64) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return routeValue }
        set { lock.lock(); routeValue = newValue; lock.unlock() }
    }

    private init?() {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return nil }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1"); addr.sin_port = 0
        let bound = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard bound == 0 else { close(fd); return nil }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) } }
        self.fd = fd
        port = UInt16(bigEndian: addr.sin_port)
        let t = Thread { [self] in
            var buf = [UInt8](repeating: 0, count: 2048)
            while true {
                let n = recv(fd, &buf, buf.count, 0)
                let ns = monotonicNs()
                if n <= 0 { break }
                route?(Data(buf[0..<n]), ns)
            }
        }
        t.name = "syncr-fake-bluetooth"
        t.qualityOfService = .userInteractive
        t.start()
    }
}
#endif
