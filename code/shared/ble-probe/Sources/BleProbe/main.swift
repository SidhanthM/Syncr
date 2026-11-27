// Bluetooth ink v1, B.0 spike (throwaway). Receives the phone's BLE probe packets by Bluetooth LE and by UDP over
// Wi-Fi at the same time, and reports each path's arrival gaps in the hitch trial's buckets. The Mac is always the
// receiver, as in the product. Scans for and connects to the probe's own service only. See README.md.
import CoreBluetooth
import CoreWLAN
import Darwin
import Foundation

let serviceID = CBUUID(string: "5C1D0000-7E4F-4B8A-9C1E-53796E637201")
let dataID = CBUUID(string: "5C1D0001-7E4F-4B8A-9C1E-53796E637201")
let psmID = CBUUID(string: "5C1D0002-7E4F-4B8A-9C1E-53796E637201")
let addrID = CBUUID(string: "5C1D0003-7E4F-4B8A-9C1E-53796E637201")
let packetSize = 60
let hitchGapMs = 33.4

func nowUs() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000 }
func say(_ s: String) {
    let t = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
    FileHandle.standardOutput.write("\(t) \(s)\n".data(using: .utf8)!)
}

enum Mode: String, CaseIterable {
    case pNotify = "p-notify", pL2cap = "p-l2cap", cWrite = "c-write", cL2cap = "c-l2cap"
    var phonePeripheral: Bool { self == .pNotify || self == .pL2cap }
    var l2cap: Bool { self == .pL2cap || self == .cL2cap }
    var describe: String {
        switch self {
        case .pNotify: return "phone peripheral, GATT notifications (Mac central)"
        case .pL2cap: return "phone peripheral, L2CAP channel (Mac central)"
        case .cWrite: return "phone central, GATT write without response (Mac peripheral)"
        case .cL2cap: return "phone central, L2CAP channel (Mac peripheral)"
        }
    }
}

// MARK: - Packets and tracks

struct Packet {
    let kind: UInt8, path: UInt8, mode: UInt8, interval: UInt16, seq: UInt32
    let gen: UInt64, send: UInt64, dropped: UInt32, wifiMhz: UInt16, payload: UInt16, total: UInt32

    init?(_ d: Data) {
        guard d.count >= packetSize else { return nil }
        let b = [UInt8](d.prefix(packetSize))
        func u(_ at: Int, _ n: Int) -> UInt64 { (0..<n).reduce(0) { $0 | UInt64(b[at + $1]) << (8 * $1) } }
        guard u(0, 2) == 0x5359 else { return nil }
        kind = b[2]; path = b[3]; mode = b[4]
        interval = UInt16(u(6, 2)); seq = UInt32(u(8, 4)); gen = u(12, 8); send = u(20, 8)
        dropped = UInt32(u(28, 4)); wifiMhz = UInt16(u(32, 2)); payload = UInt16(u(34, 2)); total = UInt32(u(36, 4))
    }
}

struct Arrival { let seq: UInt32, gen: UInt64, send: UInt64, at: UInt64 }

final class Track {
    let name: String
    var arrivals: [Arrival] = []
    var total: UInt32?
    var last: Packet?
    init(_ name: String) { self.name = name; arrivals.reserveCapacity(16_000) }
}

final class Sink {
    let lock = NSLock()
    let ble = Track("bluetooth"), udp = Track("wifi udp")
    var first: UInt64?
    var onFirst: (() -> Void)?
    var onEnd: (() -> Void)?

    /// A Bluetooth value may carry several packets back to back.
    func receivedBatch(_ d: Data, at: UInt64) {
        var i = d.startIndex
        while i + packetSize <= d.endIndex { received(d[i..<(i + packetSize)], at: at); i += packetSize }
    }

    func received(_ d: Data, at: UInt64) {
        guard let p = Packet(d) else { return }
        lock.lock()
        let t = p.path == 1 ? udp : ble
        var fire: (() -> Void)?
        if p.kind == 1 {
            if t.total == nil { t.total = p.total; if t === ble { fire = onEnd } }
        } else {
            t.arrivals.append(Arrival(seq: p.seq, gen: p.gen, send: p.send, at: at))
            t.last = p
            if first == nil { first = at; fire = onFirst }
        }
        lock.unlock()
        fire?()
    }
}

let sink = Sink()

// MARK: - Conditions: Mac Wi-Fi band, AirDrop/Handoff (AWDL), power

func wifiInterface() -> CWInterface? { CWWiFiClient.shared().interface() }

func wifiDescription() -> String {
    guard let ch = wifiInterface()?.wlanChannel() else { return "Mac Wi-Fi: not connected" }
    let band: String
    switch ch.channelBand {
    case .band2GHz: band = "2.4 GHz"
    case .band5GHz: band = "5 GHz"
    case .band6GHz: band = "6 GHz"
    default: band = "band ?"
    }
    let width: String
    switch ch.channelWidth {
    case .width20MHz: width = "20 MHz"
    case .width40MHz: width = "40 MHz"
    case .width80MHz: width = "80 MHz"
    case .width160MHz: width = "160 MHz"
    default: width = "? MHz"
    }
    return "Mac Wi-Fi: channel \(ch.channelNumber), \(band), \(width)"
}

func shell(_ path: String, _ args: [String]) -> String {
    let p = Process(); p.executableURL = URL(fileURLWithPath: path); p.arguments = args
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = Pipe()
    guard (try? p.run()) != nil else { return "" }
    p.waitUntilExit()
    return String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
}

func awdlDescription() -> String {
    let out = shell("/sbin/ifconfig", ["awdl0"])
    if out.isEmpty { return "AWDL: no awdl0" }
    let status = out.split(separator: "\n").first { $0.contains("status:") }?.split(separator: ":").last?
        .trimmingCharacters(in: .whitespaces) ?? "?"
    let up = out.contains("<UP,") ? "up" : "down"
    return "AWDL (AirDrop/Handoff): \(up), \(status)"
}

func powerDescription() -> String {
    let out = shell("/usr/bin/pmset", ["-g", "batt"])
    let source = out.contains("AC Power") ? "mains" : "battery"
    let pct = out.range(of: #"\d+%"#, options: .regularExpression).map { String(out[$0]) } ?? "?"
    return "power: \(source) \(pct)"
}

func conditions() -> String { "\(wifiDescription()) · \(awdlDescription()) · \(powerDescription())" }

/// The Mac's IPv4 address on the Wi-Fi interface, for the phone's UDP copy.
func wifiAddress() -> String? {
    let name = wifiInterface()?.interfaceName ?? "en0"
    var head: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&head) == 0 else { return nil }
    defer { freeifaddrs(head) }
    var p = head
    while let a = p {
        if String(cString: a.pointee.ifa_name) == name, let sa = a.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) {
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
            return String(cString: host)
        }
        p = a.pointee.ifa_next
    }
    return nil
}

// MARK: - UDP receiver

final class UDPReceiver {
    let fd: Int32
    let port: UInt16
    init?() {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return nil }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = INADDR_ANY; addr.sin_port = 0
        let ok = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard ok == 0 else { close(fd); return nil }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            getsockname(fd, $0, &len) } }
        self.fd = fd
        port = UInt16(bigEndian: addr.sin_port)
        let t = Thread { [fd] in
            var buf = [UInt8](repeating: 0, count: 256)
            while true {
                let n = recv(fd, &buf, buf.count, 0)
                let at = nowUs()
                if n <= 0 { break }
                sink.received(Data(buf[0..<n]), at: at)
            }
        }
        t.qualityOfService = .userInteractive
        t.start()
    }
}

// MARK: - L2CAP stream reader

final class StreamReader: NSObject, StreamDelegate {
    let channel: CBL2CAPChannel
    var buffer = Data()
    var onEnd: (() -> Void)?
    init(_ channel: CBL2CAPChannel) { self.channel = channel }

    func start() {
        let t = Thread { [self] in
            channel.inputStream.delegate = self
            channel.inputStream.schedule(in: .current, forMode: .default)
            channel.inputStream.open()
            channel.outputStream.open()
            RunLoop.current.run()
        }
        t.qualityOfService = .userInteractive
        t.start()
    }

    func stream(_ s: Stream, handle event: Stream.Event) {
        switch event {
        case .hasBytesAvailable:
            let at = nowUs()
            var buf = [UInt8](repeating: 0, count: 4096)
            let n = channel.inputStream.read(&buf, maxLength: buf.count)
            if n > 0 { buffer.append(contentsOf: buf[0..<n]) }
            while buffer.count >= packetSize {
                if buffer[buffer.startIndex] != 0x59 || buffer[buffer.startIndex + 1] != 0x53 {
                    buffer.removeFirst() // resync on the magic
                    continue
                }
                sink.received(buffer.prefix(packetSize), at: at)
                buffer.removeFirst(packetSize)
            }
        case .endEncountered, .errorOccurred:
            say("L2CAP channel closed")
            onEnd?()
        default: break
        }
    }
}

// MARK: - Bluetooth roles

let bleQueue = DispatchQueue(label: "ble-probe", qos: .userInteractive)

func stateProblem(_ state: CBManagerState) -> String? {
    switch state {
    case .poweredOn: return nil
    case .unauthorized: return "Bluetooth not allowed for this app: System Settings > Privacy & Security > Bluetooth"
    case .poweredOff: return "Bluetooth is off"
    case .unsupported: return "Bluetooth LE unsupported"
    default: return "Bluetooth state \(state.rawValue)"
    }
}

/// Phone as peripheral (p-notify, p-l2cap): the Mac scans for the probe's service, connects, writes its UDP address,
/// then subscribes or opens the phone's L2CAP channel.
final class MacCentral: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    let mode: Mode, address: String
    var manager: CBCentralManager!
    var phone: CBPeripheral?
    var data: CBCharacteristic?, psm: CBCharacteristic?
    var reader: StreamReader?
    var onEnd: (() -> Void)?

    init(mode: Mode, address: String) {
        self.mode = mode; self.address = address
        super.init()
        manager = CBCentralManager(delegate: self, queue: bleQueue)
    }

    func centralManagerDidUpdateState(_ c: CBCentralManager) {
        if let problem = stateProblem(c.state) { return say(problem) }
        c.scanForPeripherals(withServices: [serviceID])
        say("scanning for the phone's probe (service \(serviceID.uuidString.prefix(8))…); start \(mode.rawValue) on the phone")
    }

    func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral, advertisementData: [String: Any], rssi: NSNumber) {
        guard phone == nil else { return }
        phone = p
        c.stopScan()
        say("found the phone (rssi \(rssi)); connecting")
        c.connect(p)
    }

    func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) {
        p.delegate = self
        p.discoverServices([serviceID])
    }

    func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        say("connect failed: \(error?.localizedDescription ?? "?")"); onEnd?()
    }

    func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        say("phone disconnected"); onEnd?()
    }

    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard let s = p.services?.first(where: { $0.uuid == serviceID }) else { return say("probe service missing") }
        p.discoverCharacteristics([dataID, psmID, addrID], for: s)
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        let cs = s.characteristics ?? []
        data = cs.first { $0.uuid == dataID }; psm = cs.first { $0.uuid == psmID }
        guard let addr = cs.first(where: { $0.uuid == addrID }) else { return say("address characteristic missing") }
        // The address, and the link's payload so the phone can pack several packets into one notification.
        let payload = p.maximumWriteValueLength(for: .withoutResponse)
        p.writeValue("\(address)|\(payload)".data(using: .utf8)!, for: addr, type: .withResponse)
    }

    func peripheral(_ p: CBPeripheral, didWriteValueFor ch: CBCharacteristic, error: Error?) {
        say("sent UDP address \(address) and payload \(p.maximumWriteValueLength(for: .withoutResponse))")
        if mode.l2cap, let psm { p.readValue(for: psm) } else if let data { p.setNotifyValue(true, for: data) }
    }

    func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor ch: CBCharacteristic, error: Error?) {
        say(error.map { "subscribe failed: \($0.localizedDescription)" } ?? "subscribed; packets should flow")
    }

    func peripheral(_ p: CBPeripheral, didUpdateValueFor ch: CBCharacteristic, error: Error?) {
        let at = nowUs()
        guard let v = ch.value else { return }
        if ch.uuid == dataID { return sink.receivedBatch(v, at: at) }
        if ch.uuid == psmID, v.count >= 2 {
            let n = CBL2CAPPSM(v[v.startIndex]) | CBL2CAPPSM(v[v.startIndex + 1]) << 8
            say("phone L2CAP PSM \(n); opening")
            p.openL2CAPChannel(n)
        }
    }

    func peripheral(_ p: CBPeripheral, didOpen channel: CBL2CAPChannel?, error: Error?) {
        guard let channel else { return say("L2CAP open failed: \(error?.localizedDescription ?? "?")") }
        say("L2CAP open")
        let r = StreamReader(channel); r.onEnd = onEnd; reader = r; r.start()
    }
}

/// Phone as central (c-write, c-l2cap): the Mac advertises the probe's service with its UDP address (and an L2CAP
/// PSM) to read; the phone writes without response or opens the channel.
final class MacPeripheral: NSObject, CBPeripheralManagerDelegate {
    let mode: Mode, address: String
    var manager: CBPeripheralManager!
    var seen = false
    var reader: StreamReader?
    var onEnd: (() -> Void)?

    init(mode: Mode, address: String) {
        self.mode = mode; self.address = address
        super.init()
        manager = CBPeripheralManager(delegate: self, queue: bleQueue)
    }

    func peripheralManagerDidUpdateState(_ m: CBPeripheralManager) {
        if let problem = stateProblem(m.state) { return say(problem) }
        if mode.l2cap { m.publishL2CAPChannel(withEncryption: false) } else { addService(psm: 0) }
    }

    func peripheralManager(_ m: CBPeripheralManager, didPublishL2CAPChannel psm: CBL2CAPPSM, error: Error?) {
        if let error { return say("L2CAP publish failed: \(error.localizedDescription)") }
        say("L2CAP published, PSM \(psm)")
        addService(psm: psm)
    }

    func addService(psm: CBL2CAPPSM) {
        let s = CBMutableService(type: serviceID, primary: true)
        s.characteristics = [
            CBMutableCharacteristic(type: dataID, properties: [.writeWithoutResponse], value: nil, permissions: [.writeable]),
            CBMutableCharacteristic(type: psmID, properties: [.read], value: Data([UInt8(psm & 0xff), UInt8(psm >> 8)]),
                                    permissions: [.readable]),
            CBMutableCharacteristic(type: addrID, properties: [.read], value: address.data(using: .utf8), permissions: [.readable]),
        ]
        manager.add(s)
    }

    func peripheralManager(_ m: CBPeripheralManager, didAdd s: CBService, error: Error?) {
        if let error { return say("add service failed: \(error.localizedDescription)") }
        m.startAdvertising([CBAdvertisementDataServiceUUIDsKey: [serviceID], CBAdvertisementDataLocalNameKey: "SyncrProbe"])
    }

    func peripheralManagerDidStartAdvertising(_ m: CBPeripheralManager, error: Error?) {
        say(error.map { "advertising failed: \($0.localizedDescription)" } ?? "advertising; start \(mode.rawValue) on the phone")
    }

    func firstContact(_ m: CBPeripheralManager, _ c: CBCentral) {
        guard !seen else { return }
        seen = true
        m.setDesiredConnectionLatency(.low, for: c)
        m.stopAdvertising()
        say("phone connected; asked for low latency; Mac max notify \(c.maximumUpdateValueLength)")
    }

    func peripheralManager(_ m: CBPeripheralManager, didReceiveRead r: CBATTRequest) {
        firstContact(m, r.central)
    }

    func peripheralManager(_ m: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        let at = nowUs()
        for r in requests {
            firstContact(m, r.central)
            if let v = r.value { sink.receivedBatch(v, at: at) }
        }
    }

    func peripheralManager(_ m: CBPeripheralManager, didOpen channel: CBL2CAPChannel?, error: Error?) {
        guard let channel else { return say("L2CAP open failed: \(error?.localizedDescription ?? "?")") }
        say("L2CAP open")
        let r = StreamReader(channel); r.onEnd = onEnd; reader = r; r.start()
    }
}

// MARK: - Report

func percentile(_ sorted: [Double], _ q: Double) -> Double {
    sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * q + 0.5))]
}

struct Summary {
    var row: String
    var over: Int
}

func summarise(_ t: Track) -> Summary {
    let a = t.arrivals
    guard let lastPacket = t.last, !a.isEmpty else {
        return Summary(row: "| \(t.name) | 0 | 0 | | | | | | | | | | |", over: 0)
    }
    let sent = Int(t.total ?? (a.map(\.seq).max()! + 1))
    let unique = Set(a.map(\.seq)).count
    var gaps: [Double] = []
    for i in 1..<a.count { gaps.append(Double(a[i].at &- a[i - 1].at) / 1000) }
    func count(_ lo: Double, _ hi: Double) -> Int { gaps.filter { $0 > lo && $0 <= hi }.count }
    let over = gaps.filter { $0 > hitchGapMs }.count
    let worst = gaps.max() ?? 0
    // Lateness: arrival minus generation (two clocks, so relative to the run's quickest packet).
    let delays = a.map { Double(Int64(bitPattern: $0.at) - Int64(bitPattern: $0.gen)) / 1000 }
    let lo = delays.min()!
    let late = delays.map { $0 - lo }.sorted()
    // Arrival bursts: the commonest gap over 2 ms, to 0.5 ms, is about the connection interval.
    var bins: [Int: Int] = [:]
    for g in gaps where g > 2 { bins[Int((g * 2).rounded()), default: 0] += 1 }
    let burst = bins.max { $0.value < $1.value }.map { String(format: "%.1f ms (%d%%)", Double($0.key) / 2, 100 * $0.value / max(1, gaps.count)) } ?? "-"
    let f = { (x: Double) in String(format: "%.1f", x) }
    let row = "| \(t.name) | \(sent) | \(unique) | \(sent - unique) | \(lastPacket.dropped) | \(count(16.7, hitchGapMs)) | "
        + "\(count(hitchGapMs, 50)) | \(count(50, 100)) | \(count(100, 250)) | \(count(250, .infinity)) | \(f(worst)) | "
        + "\(f(percentile(late, 0.5))) / \(f(percentile(late, 0.99))) / \(f(late.last!)) | \(burst) |"
    return Summary(row: row, over: over)
}

func report(mode: Mode, note: String, started: String) -> String {
    sink.lock.lock(); defer { sink.lock.unlock() }
    let b = summarise(sink.ble), u = summarise(sink.udp)
    let p = sink.ble.last ?? sink.udp.last
    let interval = p.map { $0.interval == 0 ? "unknown (phone saw no update)" : String(format: "%.2f ms", Double($0.interval) * 1.25) } ?? "-"
    let phoneWifi = p.map { "\($0.wifiMhz) MHz" } ?? "-"
    var s = "## \(started) · \(mode.rawValue): \(mode.describe)\n\n"
    s += "\(conditions()) · phone Wi-Fi \(phoneWifi)\n\n"
    s += "Connection interval (phone's report): \(interval) · Bluetooth payload (phone): \(sink.ble.last?.payload ?? 0)"
    if !note.isEmpty { s += " · note: \(note)" }
    s += "\n\n| path | sent | received | lost | phone dropped | 16.7–33.4 | 33.4–50 | 50–100 | 100–250 | >250 | worst gap ms | lateness p50 / p99 / max ms | commonest gap |\n"
    s += "|---|---|---|---|---|---|---|---|---|---|---|---|---|\n\(b.row)\n\(u.row)\n\n"
    if sink.ble.arrivals.isEmpty {
        s += "**Bluetooth: no packets.**\n"
    } else {
        s += b.over == 0 ? "**Bluetooth: no gap over 33.4 ms (meets B.0's bar for this run).**\n"
                         : "**Bluetooth: \(b.over) gaps over 33.4 ms.**\n"
    }
    return s
}

func logFolder() -> URL {
    let u = ProcessInfo.processInfo.environment["BLE_PROBE_DIR"].map { URL(fileURLWithPath: $0) }
        ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Syncr/ble-probe")
    try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
    return u
}

func writeCSV(mode: Mode, stamp: String) -> URL {
    sink.lock.lock(); defer { sink.lock.unlock() }
    var s = "path,seq,gen_us,send_us,arrival_us\n"
    for t in [sink.ble, sink.udp] { for a in t.arrivals { s += "\(t.name),\(a.seq),\(a.gen),\(a.send),\(a.at)\n" } }
    let u = logFolder().appendingPathComponent("\(stamp)-\(mode.rawValue).csv")
    try? s.write(to: u, atomically: true, encoding: .utf8)
    return u
}

// MARK: - Main

let args = Array(CommandLine.arguments.dropFirst())
func option(_ name: String) -> String? { args.firstIndex(of: name).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }

if args.first == "state" {
    print("Bluetooth authorization: \(["not determined", "restricted", "denied", "allowed"][Int(CBManager.authorization.rawValue)])")
    print(conditions())
    print("Mac Wi-Fi address: \(wifiAddress() ?? "none")")
    exit(0)
}

guard let modeName = args.first, let mode = Mode(rawValue: modeName) else {
    print("usage: ble-probe <\(Mode.allCases.map(\.rawValue).joined(separator: "|"))> [--note TEXT] | state")
    exit(2)
}
let note = option("--note") ?? ""
let seconds = 60.0
guard let udp = UDPReceiver() else { print("could not open a UDP socket"); exit(1) }
guard let ip = wifiAddress() else { print("no IPv4 address on the Wi-Fi interface; join Wi-Fi first"); exit(1) }
let address = "\(ip):\(udp.port)"
let stampFormat = DateFormatter(); stampFormat.dateFormat = "yyyy-MM-dd HH:mm:ss"
let fileFormat = DateFormatter(); fileFormat.dateFormat = "yyyyMMdd-HHmmss"
let started = Date()
say("\(mode.rawValue): \(mode.describe)")
say(conditions())
say("UDP copy on \(address)")

var finished = false
func finish() {
    DispatchQueue.main.async {
        guard !finished else { return }
        finished = true
        let text = report(mode: mode, note: note, started: stampFormat.string(from: started))
        let csv = writeCSV(mode: mode, stamp: fileFormat.string(from: started))
        let md = logFolder().appendingPathComponent("results.md")
        if let h = try? FileHandle(forWritingTo: md) { h.seekToEndOfFile(); h.write(("\n" + text).data(using: .utf8)!); try? h.close() }
        else { try? ("# BLE probe results (Bluetooth ink v1 B.0)\n\n" + text).write(to: md, atomically: true, encoding: .utf8) }
        print("\n" + text)
        print("Appended to \(md.path); raw arrivals in \(csv.path)")
        exit(0)
    }
}

// The phone's end marker comes after 60 s; give the UDP copy a second more. A lost marker or a dropped connection
// still ends the run.
sink.onEnd = { DispatchQueue.main.asyncAfter(deadline: .now() + 1) { finish() } }
sink.onFirst = {
    say("first packet; running \(Int(seconds)) s")
    DispatchQueue.main.asyncAfter(deadline: .now() + seconds + 10) { finish() }
}
var role: AnyObject?
if args.contains("--no-bluetooth") {
    say("--no-bluetooth: self-test, UDP only (packets marked path 0 count as Bluetooth)")
} else if mode.phonePeripheral {
    let c = MacCentral(mode: mode, address: address); c.onEnd = { DispatchQueue.main.asyncAfter(deadline: .now() + 1) { finish() } }
    role = c
} else {
    let p = MacPeripheral(mode: mode, address: address); p.onEnd = { DispatchQueue.main.asyncAfter(deadline: .now() + 1) { finish() } }
    role = p
}
signal(SIGINT, SIG_IGN)
let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
interrupt.setEventHandler { say("interrupted"); finish() }
interrupt.resume()
dispatchMain()
