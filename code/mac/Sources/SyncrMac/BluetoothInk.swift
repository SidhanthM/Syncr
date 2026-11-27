import CoreBluetooth
import Foundation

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
    /// The characteristic inside each connection's service. Same in both apps (`BLUETOOTH_INK_CHARACTERISTIC` on the phone).
    static var characteristic: CBUUID { CBUUID(string: "53796E63-0001-4B8A-9C1E-6C6976652D69") }

    /// This process may use Bluetooth: it runs from a bundle whose Info.plist has the usage description.
    static var allowedHere: Bool { Bundle.main.object(forInfoDictionaryKey: "NSBluetoothAlwaysUsageDescription") != nil }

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
            if let manager { if manager.state == .poweredOn { publish() } }
            else { manager = CBPeripheralManager(delegate: self, queue: queue); watch() }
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
    /// that dropped (or has not found the Mac yet) can find it.
    private func watch() {
        queue.asyncAfter(deadline: .now() + 1) { [self] in
            if let manager, manager.state == .poweredOn, offer != nil, monotonicNs() &- lastWriteNs > 2_000_000_000 { advertise() }
            if manager != nil { watch() }
        }
    }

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
