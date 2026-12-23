import AppKit
import CoreGraphics
import Foundation
import Metal
import SyncrCore
import SyncrMacKit

// The pad: the pen frame, the datagram and Bluetooth paths, and the tablet tools.

// MARK: - The pad: pen frame, the datagram and Bluetooth paths (rework-v1 §V)

func padChecks() throws {
    // The frame is fractions of the view: it starts at half the width, centred, at the top, in the pad's shape.
    let view = CGRect(x: -598, y: 0, width: 3200, height: 2283)
    var frame = PadFrame(aspect: 2.05)
    let usable = PadFrame.usable(view)
    try check(usable == CGRect(x: 0, y: 0, width: 2602, height: 2283), "only paper is usable: the view's part left of the canvas is not (\(usable))")
    let first = frame.rect(in: view)
    try check(abs(first.width - 1280) < 0.5 && abs(first.width / first.height - 2.05) < 1e-6 && abs(first.midX - 1301) < 0.5 && first.minY == 0, "default frame \(first)")
    try check(abs(frame.rect(in: view.offsetBy(dx: 598, dy: 0)).width - first.width) < 1e-6, "panning onto more paper does not resize the frame")
    // Until it is pinned it starts inside whatever the view shows.
    let scrolled = frame.rect(in: view.offsetBy(dx: 0, dy: 900))
    try check(scrolled.minY == 900 && scrolled.width == first.width, "an unpinned frame starts in the scrolled view (\(scrolled))")
    let zoomed = frame.rect(in: CGRect(x: 0, y: 0, width: 1600, height: 1100))
    try check(abs(zoomed.width - 640) < 0.5 && zoomed.maxX <= 1600, "an unpinned frame starts in the zoomed view (\(zoomed))")
    // A request keeps its centre, takes the pad's shape and is limited to the view and to the smallest width.
    let asked = frame.sized(CGRect(x: 300, y: 200, width: 900, height: 400), view: view)
    try check(abs(asked.width - 900) < 1e-6 && abs(asked.midX - 750) < 1e-6 && abs(asked.midY - 400) < 1e-6 && abs(asked.height - 900 / 2.05) < 1e-6, "sized request \(asked)")
    try check(frame.sized(CGRect(x: 0, y: 0, width: 5, height: 5), view: view).width == PadFrame.minWidth, "smallest frame")
    let widest = frame.sized(CGRect(x: 0, y: 0, width: 99_999, height: 10), view: view)
    try check(abs(widest.width - 2602) < 0.5 && widest.minX >= 0 && widest.maxX <= 4800, "largest frame is the usable view (\(widest))")
    try check(frame.sized(CGRect(x: CGFloat.nan, y: 0, width: CGFloat.infinity, height: 1), view: view) == frame.rect(in: view), "a nonsense request changes nothing")
    try check(frame.sized(CGRect(x: -900, y: -900, width: 900, height: 400), view: view).origin == .zero, "a request off the paper is pulled on")
    // Pinned, it ignores the view; a request past the view's edge says how far to scroll first.
    frame.pinned = asked
    let placed = frame.rect(in: CGRect(x: 0, y: 900, width: 1600, height: 1100))
    try check(abs(placed.minX - asked.minX) < 0.01 && abs(placed.minY - asked.minY) < 0.01 && abs(placed.width - asked.width) < 0.01, "a pinned frame stays through a scroll and a zoom \(placed)")
    let below = CGRect(x: 300, y: 2100, width: 900, height: 439)
    let scroll = PadFrame.scroll(toShow: below, view: view)
    try check(scroll.dx == 0 && abs(scroll.dy - 256) < 0.01, "scroll to show a frame past the bottom (\(scroll))")
    try check(PadFrame.scroll(toShow: asked, view: view) == .zero, "no scroll for a frame in view")
    try check(PadFrame.cleanAspect(CGFloat.nan) == 1.6 && PadFrame.cleanAspect(99) == 4 && PadFrame.cleanAspect(0.01) == 0.25, "aspect limits")
    // On pages the frame keeps to the paper, not the old 4800-wide canvas: never past a page's right edge.
    var paged = PadFrame(aspect: 1.6)
    paged.paper = CGRect(x: 0, y: 0, width: 1700, height: 2200)
    let wide = CGRect(x: -300, y: 0, width: 2400, height: 1500)
    let right = paged.sized(CGRect(x: 9_999, y: 0, width: 600, height: 375), view: wide) // as far right as it may go
    try check(right.maxX <= 1700.5 && right.minX >= 0, "a frame at the right edge stays on the page (\(right))")
    let pushed = paged.sized(CGRect(x: 1500, y: 100, width: 800, height: 500), view: wide)
    try check(pushed.maxX <= 1700.5, "a request past the page's edge is pulled back onto it (\(pushed))")

    // Shared vectors (code/shared/link-v1): a page keeps its bounds, a canvas has none.
    let padVectors = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../shared/link-v1/pad-frame-vectors.json").standardizedFileURL
    let padRoot = try JSONSerialization.jsonObject(with: Data(contentsOf: padVectors)) as! [String: Any]
    func rect(_ v: Any?) -> CGRect { let n = (v as! [NSNumber]).map { CGFloat(truncating: $0) }; return CGRect(x: n[0], y: n[1], width: n[2], height: n[3]) }
    for c in padRoot["mac_sized"] as! [[String: Any]] {
        var f = PadFrame(aspect: CGFloat(truncating: c["aspect"] as! NSNumber))
        f.unbounded = c["unbounded"] as! Bool
        let got = f.sized(rect(c["wanted"]), view: rect(c["view"])), want = rect(c["expect"])
        try check(abs(got.minX - want.minX) < 0.01 && abs(got.minY - want.minY) < 0.01 && abs(got.width - want.width) < 0.01 && abs(got.height - want.height) < 0.01,
                  "pad vector \(c["name"]!): \(got) vs \(want)")
    }
    // On a canvas the frame also follows the view anywhere, and the scroll to show it is measured against the view alone.
    var onCanvas = PadFrame(aspect: 2); onCanvas.unbounded = true
    let farView = CGRect(x: -9000, y: -5000, width: 3200, height: 1600)
    let farRect = onCanvas.rect(in: farView)
    try check(farView.contains(farRect), "canvas frame sits inside a view far off the old page (\(farRect))")
    try check(PadFrame.scroll(toShow: farRect, view: farView, unbounded: true) == .zero, "no scroll for a canvas frame in view")
    // A frame larger than the view cannot be inside it: the view goes inside the frame, and then stays (no back and forth).
    let big = CGRect(x: 1500, y: 1000, width: 5000, height: 4000), small = CGRect(x: 1000, y: 800, width: 2000, height: 1200)
    let toBig = PadFrame.scroll(toShow: big, view: small, unbounded: true)
    try check(toBig == CGVector(dx: 500, dy: 200), "a frame larger than the view moves it to the frame's edge (\(toBig))")
    try check(PadFrame.scroll(toShow: big, view: small.offsetBy(dx: toBig.dx, dy: toBig.dy), unbounded: true) == .zero, "and then nothing moves")
    try check(PadFrame.scroll(toShow: big, view: small.offsetBy(dx: 1000, dy: 300), unbounded: true) == .zero, "a view already inside the frame stays")
    try check(PadFrame.scroll(toShow: CGRect(x: -9000, y: -3300, width: 400, height: 200), view: farView, unbounded: true) == CGVector(dx: 0, dy: 300), "canvas scroll toward a frame below the view")

    // Two paths, one ordered run: the ordering is the core's (`InkIn`); its Rust tests run the shared race vectors
    // (link-v1/datagram-vectors.json). The session only hands both on: stream frames as read, datagrams as they came, key and all.
    func f(_ n: UInt8) -> Data { Data([0x50, n]) }
    let rig = SessionRig(udp: (50_123, 0x00ff_10aa_bbcc_dd01))
    try rig.welcome(); rig.live = []
    try check(rig.controls.contains(.udp(port: 50_123, key: "00ff10aabbccdd01")), "welcome is followed by the datagram port and key")
    try check(rig.resetKeys == [0x00ff_10aa_bbcc_dd01], "the live ink engine is told the connection's key with its epoch")
    rig.feed(.preview(f(0)))
    let datagram = Data([0x00, 0xff, 0x10, 0xaa, 0xbb, 0xcc, 0xdd, 0x01, 0, 0, 0, 0, 0, 2, 0x50, 0, 0, 2, 0x50, 1])
    rig.session.receiveDatagram(datagram, at: rig.now)
    rig.feed(.preview(f(1))); rig.feed(.preview(f(2)))
    try check(rig.live == [f(0), f(1), f(2)] && rig.datagrams == [datagram], "the session hands every frame on as it came (\(rig.live.map(\.hex)))")
    // The engine puts them in order: a datagram's frames are drawn once, whichever path brings them first.
    let engine = LiveInk(device: MTLCreateSystemDefaultDevice()!)
    engine.reset(epoch: 3, key: 9, wait: true)
    let note = newId(), sheet = newId()
    engine.setTarget(noteId: note, writable: true)
    func hover(_ n: UInt32) throws -> Data {
        try encodePreviewFrame(frame: PreviewFrame(epoch: 3, noteId: note, sheetId: sheet, strokeId: nil, sequence: n + 1, sentMs: 0, body: .hover(x: Float(n), y: 1)))
    }
    func dgram(key: UInt64, first: UInt32, _ frames: [Data]) -> Data {
        var d = Data((0..<8).map { UInt8(key >> (56 - 8 * $0) & 255) })
        d.append(contentsOf: [UInt8(first >> 24 & 255), UInt8(first >> 16 & 255), UInt8(first >> 8 & 255), UInt8(first & 255)])
        for frame in frames { d.append(contentsOf: [UInt8(frame.count >> 8), UInt8(frame.count & 255)]); d.append(frame) }
        return d
    }
    engine.receive(datagram: dgram(key: 9, first: 0, [try hover(0)]), at: monotonicNs())
    engine.receive(datagram: dgram(key: 7, first: 1, [try hover(1)]), at: monotonicNs())  // another connection's key: ignored
    engine.receive(try hover(0), at: monotonicNs())  // the connection's copy of frame 0: skipped
    engine.receive(try hover(1), at: monotonicNs())
    engine.waitIdle()
    try check(engine.datagramFrames(epoch: 3) == 1, "one frame came first by datagram (\(engine.datagramFrames(epoch: 3)))")
    try check(engine.currentFrame.hover?.x == 1, "frames drawn in order, each once (hover at \(String(describing: engine.currentFrame.hover)))")
    try check(engine.stats.malformed == 0, "nothing malformed")
    engine.reset(epoch: 4, key: 10, wait: true)
    try check(engine.datagramFrames(epoch: 3) == 1 && engine.datagramFrames(epoch: 4) == 0, "an ended connection's count is kept for its disconnect line")
    // Bluetooth ink v1 B.3: a third path. At welcome the session offers the Bluetooth service it opened, with the connection's key;
    // a Mac whose Bluetooth carrier is off (nothing opened) sends no such message.
    let service = UUID(uuidString: "5C1D7E4F-0A1B-4C2D-9E3F-53796E637201")!
    let bt = SessionRig(udp: (50_123, 0x00ff_10aa_bbcc_dd01), bluetooth: service); try bt.welcome()
    try check(bt.controls.contains(.bluetooth(service: "5c1d7e4f-0a1b-4c2d-9e3f-53796e637201", key: "00ff10aabbccdd01")),
              "welcome is followed by the Bluetooth service and the key")
    try check(bt.session.bluetoothService == service, "the session keeps its service to close with it")
    let btOff = SessionRig(udp: (50_123, 7)); try btOff.welcome()
    try check(!btOff.controls.contains { if case .bluetooth = $0 { true } else { false } }, "a Mac with the carrier off does not offer Bluetooth")
    // The switch in Settings acts on the open connection: off takes the service back, on offers again.
    func offers() -> Int { bt.controls.filter { if case .bluetooth = $0 { true } else { false } }.count }
    bt.session.offerBluetooth()
    try check(offers() == 1, "a service already offered is not offered twice")
    try check(bt.session.withdrawBluetooth() == service && bt.session.bluetoothService == nil, "turned off: the service is handed back to close")
    bt.session.offerBluetooth()
    try check(offers() == 2 && bt.session.bluetoothService == service, "turned on again: offered on the same connection")
    // The engine races Bluetooth payloads (the core's compact layout) with the other paths and counts what they brought first.
    engine.reset(epoch: 5, key: 11, wait: true)
    func hover5(_ n: UInt32) throws -> Data {
        try encodePreviewFrame(frame: PreviewFrame(epoch: 5, noteId: note, sheetId: sheet, strokeId: nil, sequence: n + 1, sentMs: 0, body: .hover(x: Float(n), y: 2)))
    }
    engine.receive(bluetooth: encodeBluetoothInk(key: 11, first: 0, frames: [try hover5(0), try hover5(1)])!, at: monotonicNs())
    engine.receive(bluetooth: encodeBluetoothInk(key: 12, first: 2, frames: [try hover5(2)])!, at: monotonicNs())  // another key: ignored
    engine.receive(datagram: dgram(key: 11, first: 1, [try hover5(1), try hover5(2)]), at: monotonicNs())
    for n in 0..<3 { engine.receive(try hover5(UInt32(n)), at: monotonicNs()) }
    engine.waitIdle()
    try check(engine.bluetoothFrames() == 2 && engine.datagramFrames(epoch: 5) == 1, "Bluetooth brought frames 0 and 1 first, a datagram frame 2 (\(engine.bluetoothFrames()), \(engine.datagramFrames(epoch: 5)))")
    try check(engine.currentFrame.hover?.x == 2 && engine.stats.malformed == 0, "drawn in order, each once")
    // A late Bluetooth payload (its frames already came by another path) or a missing one changes nothing on screen.
    engine.reset(epoch: 6, key: 13, wait: true)
    func hover6(_ n: UInt32) throws -> Data {
        try encodePreviewFrame(frame: PreviewFrame(epoch: 6, noteId: note, sheetId: sheet, strokeId: nil, sequence: n + 1, sentMs: 0, body: .hover(x: Float(n), y: 3)))
    }
    for n in 0..<4 { engine.receive(try hover6(UInt32(n)), at: monotonicNs()) }  // frames 0 to 3 by the connection; no Bluetooth for 0 and 1
    engine.waitIdle()
    let shown = engine.currentFrame.hover
    engine.receive(bluetooth: encodeBluetoothInk(key: 13, first: 2, frames: [try hover6(2), try hover6(3)])!, at: monotonicNs())  // late
    engine.waitIdle()
    try check(engine.currentFrame.hover == shown && shown?.x == 3 && engine.bluetoothFrames() == 0 && engine.stats.malformed == 0,
              "late and missing Bluetooth payloads change nothing on screen (\(String(describing: engine.currentFrame.hover)))")
    // The pad's messages reach the host.
    rig.feed(.padMode(local: true, aspect: 2.05)); rig.feed(.frame(CGRect(x: 1, y: 2, width: 300, height: 150)))
    try check(rig.padModes.count == 1 && rig.padModes[0].aspect == 2.05 && rig.frames == [CGRect(x: 1, y: 2, width: 300, height: 150)], "padmode and frame reach the host")

    // Pointer controls cannot reach a host before pairing.
    let pointerRig = SessionRig()
    let pointerPacket = PointerPacket(seq: 1, dx: 5, dy: -3, sx: 0, sy: 0, buttons: 0, click: 0)
    pointerRig.feed(.pointerMode(v: 1, on: true)); pointerRig.feed(.pointer(pointerPacket))
    try check(pointerRig.pointerModes.isEmpty && pointerRig.pointerPackets.isEmpty, "pointer input before pairing is ignored")
    try pointerRig.welcome()
    try check(pointerRig.controls.contains(.pointerState(v: 1, ready: false, message: "Choose Trackpad on the phone to request Mac control.")), "pointer capability is advertised only after welcome")
    pointerRig.feed(.pointerMode(v: 1, on: true)); pointerRig.feed(.pointer(pointerPacket))
    try check(pointerRig.pointerModes.count == 1 && pointerRig.pointerPackets.map({ var p = $0; p.readNs = 0; return p }) == [pointerPacket], "authenticated pointer request reaches the consent-gated host")
    // A pen packet keeps its place on the screen through the wire and the session; the message goes out as it came in.
    let pen = PointerPacket(seq: 2, dx: 0, dy: 0, sx: 0, sy: 0, buttons: 1, click: 0, ax: 0.25, ay: 0.75)
    pointerRig.feed(.pointer(pen))
    try check(pointerRig.pointerPackets.last.map { $0.ax == 0.25 && $0.ay == 0.75 && $0.buttons == 1 } == true, "a pen packet reaches the host with its place")
    try check(LinkMessage.pointer(pen) == .pointer(seq: 2, dx: 0, dy: 0, sx: 0, sy: 0, buttons: 1, click: 0, scrollEnd: false, ts: nil, ax: 0.25, ay: 0.75), "and goes out with ax and ay")
}

// MARK: - Tablet tools (tablet-tools-v1 W, B.6)

@MainActor func toolsChecks() throws {
    // The three messages reach the host.
    let rig = SessionRig(); try rig.welcome()
    let path = PadPath(kind: .erase, id: "P1", note: "N1", sheet: "S1", pts: [1, 2, 3.5, 4], phase: .begin)
    let tool = PadToolMessage(tool: .eraser, pen: .fineliner, sizes: [.fountain: .small], inks: [.highlighter: "oklch:0.85,0.12,95.25"], lassoBox: true, n: 3)
    rig.feed(.path(path)); rig.feed(.tool(tool)); rig.feed(.history(redo: true)); rig.feed(.history(redo: false))
    try check(rig.paths == [path] && rig.toolMessages == [tool] && rig.histories == [true, false], "they reach the host, in order")

    // PadTools: adopt, stale `n`, no echo, local change sends once.
    let model = PadTools()
    var sent: [PadToolMessage] = [], changes = 0
    model.onLocalChange = { sent.append($0) }; model.onChange = { changes += 1 }
    try check(model.adopt(PadToolMessage(tool: .lasso, pen: .fineliner, sizes: [.highlighter: .large], inks: [.ballpoint: "named:BLUE", .fineliner: "oklch:0.62,0.15,25.5"], lassoBox: true, n: 17)), "adopts a tool message")
    try check(model.state.tool == .lasso && model.state.pen == .fineliner && model.state.lassoBox && model.state.size(.highlighter) == .large
              && model.state.ink(.ballpoint) == .named(.blue) && model.state.ink(.fineliner) == .custom(Oklch(l: 0.62, c: 0.15, h: 25.5)), "its values are kept")
    try check(sent.isEmpty && changes == 1, "a received message is not echoed")
    try check(!model.adopt(PadToolMessage(tool: .pen, pen: .fountain, sizes: [:], inks: [:], lassoBox: false, n: 17)) && model.state.tool == .lasso, "a message whose n is not above the last is dropped")
    model.newPeer()
    try check(model.adopt(PadToolMessage(tool: .pen, pen: .fountain, sizes: [:], inks: [:], lassoBox: false, n: 1)) && model.tool == .pen, "a new connection starts counting again")
    model.choose(.eraser); model.choose(.eraser)
    try check(sent.count == 1 && sent[0].tool == .eraser && sent[0].n == 1, "a local change sends once, an unchanged one not at all")
    model.set(ink: .custom(Oklch(l: 0.5, c: 0.1, h: 10)))
    try check(sent.count == 2 && sent[1].n == 2 && sent[1].inks[.fountain] == "oklch:0.5,0.1,10.0" && model.recentInks.count == 1, "an ink change sends the custom ink in the phone's text")
    model.choose(pen: .ballpoint)
    try check(model.state.tool == .pen && model.state.brush.look == .ballpoint && sent.count == 3, "choosing a pen head selects the Pen")
    // Two changes that cross on the wire: the phone's was made before it saw the Mac's third, so the Mac keeps its own (the phone takes it).
    try check(!model.adopt(PadToolMessage(tool: .typing, pen: .fountain, sizes: [:], inks: [:], lassoBox: false, n: 2, ack: 2)) && model.tool == .pen,
              "a phone change that crossed the Mac's is dropped")
    try check(model.adopt(PadToolMessage(tool: .typing, pen: .fountain, sizes: [:], inks: [:], lassoBox: false, n: 3, ack: 3)) && model.tool == .typing,
              "one made after seeing the Mac's latest is taken")
}

/// `paper` goes to the phone after welcome and when the Mac's page turns, never twice for one state.
@MainActor func paperLinkChecks() throws {
    let rig = try InkRig(dir: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), debug: false)
    defer { NSApp.appearance = nil }
    NSApp.appearance = NSAppearance(named: .darkAqua)
    let link = LinkController(model: rig.model, workspace: rig.workspace, live: rig.live, options: .init(port: nil, loopbackOnly: true, advertise: false))
    let phone = SessionRig()
    try phone.welcome()
    var told: [Bool] { phone.controls.compactMap { if case .paper(let dark) = $0 { dark } else { nil } } }
    try check(told.isEmpty, "nothing before the app has welcomed the session")
    link.handle(.welcomed(phone.session))
    try check(told == [true], "told after welcome (\(told))")
    link.paperChanged()
    try check(told == [true], "not twice for one state")
    NSApp.appearance = NSAppearance(named: .aqua)
    try spinMainLoop("the paper's turn", timeout: 5) { told.count == 2 }
    link.paperChanged()
    try check(told == [true, false], "told when the page turns light, once (\(told))")
}
