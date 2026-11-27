#if SYNCR_HITCH
import AppKit
import Metal
import SyncrCore

// Development builds only (hitch-hunt-v1 H.4, H.5): the red pass, trials, the Hitch hunt menu and the joined test's commands.

/// H.4: after pen-up, the parts of a stroke whose samples arrived during a hitch, drawn in red over the view. Kept in memory per
/// note: never written into the note, never synced, never in the pad's picture (that render passes no wet layer). Gone on relaunch.
final class HitchMarks: @unchecked Sendable {
    static let shared = HitchMarks()
    static let red = Oklch(l: 0.62, c: 0.22, h: 27)
    private let lock = NSLock()
    private var meshes: [String: [(stroke: String, colour: InkColour, mesh: StrokeMesh)]] = [:]
    private var built: (note: String, count: Int, strokes: [WetStroke])?
    /// Asks the note view to draw again (main thread).
    nonisolated(unsafe) var redraw: (@MainActor () -> Void)?

    /// Recorder queue: tessellates each marked range (with the sample before it, so the red joins the line) in canvas units.
    func add(_ m: HitchRecorder.StrokeMarks) {
        let style = defaultStrokeStyle(brush: m.brush)
        var made: [(String, InkColour, StrokeMesh)] = []
        for r in m.ranges {
            let from = max(0, r.lowerBound - 1), to = min(m.samples.x.count, r.upperBound)
            guard to - from >= 2 else { continue }
            let slice = SampleChannels(x: Array(m.samples.x[from..<to]), y: Array(m.samples.y[from..<to]), pressure: Array(m.samples.pressure[from..<to]),
                                       elapsedMs: Array(m.samples.elapsedMs[from..<to]), tilt: nil, orientation: nil)
            guard let bytes = try? encodeSamples(channels: slice), let mesh = try? tessellateStroke(samples: bytes, style: style, transform: InkAffine.identity) else { continue }
            made.append((m.stroke, m.brush.colour, mesh))
        }
        guard !made.isEmpty else { return }
        lock.lock(); meshes[m.note, default: []] += made.map { (stroke: $0.0, colour: $0.1, mesh: $0.2) }; built = nil; lock.unlock()
        DispatchQueue.main.async { MainActor.assumeIsolated { self.redraw?() } }
    }

    var count: Int { lock.lock(); defer { lock.unlock() }; return meshes.values.reduce(0) { $0 + $1.count } }
    func samplesMarked(note: String) -> Int { lock.lock(); defer { lock.unlock() }; return meshes[note]?.count ?? 0 }

    func clear() {
        lock.lock(); meshes = [:]; built = nil; lock.unlock()
        DispatchQueue.main.async { MainActor.assumeIsolated { self.redraw?() } }
    }

    /// The wet frame to draw with this note's marks on top (main thread).
    func overlay(_ wet: WetFrame?, note: String?, device: MTLDevice?) -> WetFrame? {
        guard let note, let device else { return wet }
        lock.lock(); defer { lock.unlock() }
        guard let list = meshes[note], !list.isEmpty else { return wet }
        if built?.note != note || built?.count != list.count {
            let strokes = list.enumerated().compactMap { i, m -> WetStroke? in
                guard let piece = WetPiece(mesh: m.mesh, device: device) else { return nil }
                return WetStroke(id: "hitch-\(i)-\(m.stroke)", colour: m.colour, highlighter: false, pieces: [piece], custom: Self.red)
            }
            built = (note, list.count, strokes)
        }
        var frame = wet ?? WetFrame()
        frame.strokes += built?.strokes ?? []
        return frame
    }
}

/// H.5: a named trial. Strokes of at least 5 s count; the summary is shown and appended to `trials.md`.
@MainActor final class HitchTrials {
    static let shared = HitchTrials()
    static let minStrokeMs = 5_000.0
    private(set) var name: String?
    private var started = Date()
    private var strokes: [HitchStroke] = []
    private var payloadsAtStart = 0
    /// Called with every summary line written (the debug control prints it).
    var onSummary: ((String) -> Void)?

    func start(_ name: String) {
        self.name = name.isEmpty ? "trial" : name; started = Date(); strokes = []
        payloadsAtStart = HitchRecorder.shared.bluetoothPayloadCount
    }
    func discard() { name = nil; strokes = [] }

    func add(_ stroke: HitchStroke) {
        guard name != nil, stroke.durationMs >= Self.minStrokeMs else { return }
        strokes.append(stroke)
    }

    var running: Bool { name != nil }
    var counted: Int { strokes.count }

    /// Ends the trial: its summary, which is also appended to `trials.md`. Nil when none was running.
    @discardableResult
    func end() -> String? {
        guard let name else { return nil }
        let text = Self.summary(name: name, from: started, to: Date(), strokes: strokes,
                                bluetoothPayloads: HitchRecorder.shared.bluetoothPayloadCount - payloadsAtStart)
        HitchFiles.append(text + "\n", to: "trials.md")
        onSummary?(Self.line(name: name, strokes: strokes))
        self.name = nil; strokes = []
        return text
    }

    static func histogram(_ gaps: [Double]) -> [Int] { HitchAnalysis.histogram(gaps) }

    static func summary(name: String, from: Date, to: Date, strokes: [HitchStroke], bluetoothPayloads: Int = 0) -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd HH:mm"
        let t = DateFormatter(); t.locale = f.locale; t.dateFormat = "HH:mm"
        let hitches = strokes.flatMap(\.hitches)
        let h = histogram(hitches.map(\.gapMs))
        let worst = hitches.map(\.gapMs).max()
        let byCause = HitchCause.allCases.map { c -> String in
            let these = hitches.filter { $0.cause == c }
            var s = "\(c.title) \(these.count)"
            let details = Dictionary(grouping: these, by: \.detail).map { "\($0.key) \($0.value.count)" }.sorted()
            if !details.isEmpty { s += " (" + details.joined(separator: ", ") + ")" }
            return s
        }.joined(separator: " · ")
        let long = strokes.filter { $0.durationMs >= 10_000 }
        let met = long.count >= 10 && long.allSatisfy { $0.hitches.isEmpty }
        let switches = HitchSwitches.all.filter { HitchSwitches.isOn($0.name) }.map(\.title)
        let rings = strokes.filter(\.phoneRing).count
        let paths = (0..<3).map { i in strokes.reduce(0) { $0 + $1.paths[i] } }
        let held = [hitches.reduce(0) { $0 + $1.stream }, hitches.reduce(0) { $0 + $1.datagrams }, hitches.reduce(0) { $0 + $1.bluetooth }]
        let behind = strokes.flatMap(\.bluetoothBehind).sorted()
        func q(_ p: Double) -> String { behind.isEmpty ? "-" : String(format: "%.1f", behind[min(behind.count - 1, Int(Double(behind.count) * p))]) }
        let missing = strokes.reduce(0) { $0 + $1.bluetoothMissing }
        return """
        ## \(name), \(f.string(from: from)) to \(t.string(from: to))

        - Strokes of 5 s or longer: \(strokes.count) (the phone's ring came for \(rings)); hitches: \(hitches.count); worst gap: \(worst.map { String(format: "%.1f ms", $0) } ?? "none")
        - Gaps: 33 to 50 ms: \(h[0]) · 50 to 100 ms: \(h[1]) · 100 to 250 ms: \(h[2]) · over 250 ms: \(h[3])
        - By cause: \(byCause)
        - Frames first by path: stream \(paths[0]) · datagram \(paths[1]) · Bluetooth \(paths[2]); of the frames the hitches held: stream \(held[0]) · datagram \(held[1]) · Bluetooth \(held[2]); Bluetooth payloads received: \(bluetoothPayloads)
        - Bluetooth behind the first path (ms): p50 \(q(0.5)) · p90 \(q(0.9)) · p99 \(q(0.99)) · max \(behind.last.map { String(format: "%.1f", $0) } ?? "-"); frames Bluetooth never brought: \(missing)
        - Switches on: \(switches.isEmpty ? "none" : switches.joined(separator: ", "))
        - Strokes of 10 s or longer: \(long.count), of them with no hitch: \(long.filter { $0.hitches.isEmpty }.count)
        - The bar (decision 15): ten strokes of 10 seconds, zero hitches. \(met ? "Met." : "Not met.")

        """
    }

    static func line(name: String, strokes: [HitchStroke]) -> String {
        let hitches = strokes.flatMap(\.hitches)
        let causes = HitchCause.allCases.map { c in "\(c.rawValue):\(hitches.filter { $0.cause == c }.count)" }.joined(separator: ",")
        return String(format: "hitch-trial name=%@ strokes=%d hitches=%d worst=%.1f hist=%@ causes=%@", name.replacingOccurrences(of: " ", with: "_"),
                      strokes.count, hitches.count, hitches.map(\.gapMs).max() ?? 0, histogram(hitches.map(\.gapMs)).map(String.init).joined(separator: ","), causes)
    }
}

/// Starts the recorder's main-thread watch and routes each analysed stroke to the red pass and the trial. Once, at launch.
@MainActor enum HitchHunt {
    static func start() {
        HitchMainWatch.start()
        HitchRecorder.shared.onStroke = { result, _, marks in
            if let marks { HitchMarks.shared.add(marks) }
            DispatchQueue.main.async { MainActor.assumeIsolated { HitchTrials.shared.add(result) } }
        }
    }

    /// The "Hitch hunt" menu (development builds only).
    static func menu() -> NSMenuItem {
        let menu = NSMenu(title: "Hitch hunt")
        menu.autoenablesItems = false
        func item(_ title: String, _ action: Selector, _ tag: Int = 0) -> NSMenuItem {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: ""); i.target = HitchMenuTarget.shared; i.tag = tag; return i
        }
        menu.addItem(item("Start Trial…", #selector(HitchMenuTarget.startTrial(_:))))
        menu.addItem(item("End Trial", #selector(HitchMenuTarget.endTrial(_:))))
        menu.addItem(.separator())
        menu.addItem(item("Clear Red Marks", #selector(HitchMenuTarget.clearMarks(_:))))
        menu.addItem(item("Show Hitch Files in Finder", #selector(HitchMenuTarget.showFiles(_:))))
        menu.addItem(.separator())
        for (k, s) in HitchSwitches.all.enumerated() {
            let i = item(s.title, #selector(HitchMenuTarget.toggle(_:)), k)
            i.state = HitchSwitches.isOn(s.name) ? .on : .off
            menu.addItem(i)
        }
        menu.delegate = HitchMenuTarget.shared
        let host = NSMenuItem(title: "Hitch hunt", action: nil, keyEquivalent: "")
        host.submenu = menu
        return host
    }
}

@MainActor final class HitchMenuTarget: NSObject, NSMenuDelegate {
    static let shared = HitchMenuTarget()

    func menuNeedsUpdate(_ menu: NSMenu) {
        for i in menu.items {
            if i.action == #selector(toggle(_:)), i.tag < HitchSwitches.all.count { i.state = HitchSwitches.isOn(HitchSwitches.all[i.tag].name) ? .on : .off }
            if i.action == #selector(endTrial(_:)) {
                i.isEnabled = HitchTrials.shared.running
                i.title = HitchTrials.shared.name.map { "End Trial \"\($0)\" (\(HitchTrials.shared.counted) strokes)" } ?? "End Trial"
            }
            if i.action == #selector(startTrial(_:)) { i.isEnabled = !HitchTrials.shared.running }
        }
    }

    @objc func startTrial(_ sender: Any?) {
        let alert = NSAlert()
        alert.messageText = "Start a hitch trial"
        alert.informativeText = "Name it after what is different this time (baseline, AirDrop off, pad picture off, hotspot). Strokes of 5 seconds or longer count until End Trial."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.placeholderString = "baseline"
        alert.accessoryView = field
        alert.addButton(withTitle: "Start"); alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        HitchTrials.shared.start(field.stringValue.trimmingCharacters(in: .whitespaces))
    }

    @objc func endTrial(_ sender: Any?) {
        guard let text = HitchTrials.shared.end() else { return }
        let alert = NSAlert()
        alert.messageText = "Trial ended"
        alert.informativeText = text + "\nAppended to " + HitchFiles.folder.appendingPathComponent("trials.md").path
        alert.runModal()
    }

    @objc func clearMarks(_ sender: Any?) { HitchMarks.shared.clear() }

    @objc func showFiles(_ sender: Any?) {
        let dir = HitchFiles.folder
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.activateFileViewerSelecting([dir])
    }

    @objc func toggle(_ sender: NSMenuItem) {
        guard sender.tag < HitchSwitches.all.count else { return }
        let name = HitchSwitches.all[sender.tag].name
        HitchSwitches.set(name, !HitchSwitches.isOn(name))
        sender.state = HitchSwitches.isOn(name) ? .on : .off
    }
}

/// The joined test's commands (debug control, development builds only):
///   hitch-reset                      forget analysed strokes and red marks; end any trial without writing it
///   hitch-stall <place> <ms> <after> one stall of <ms> at read|ingest|main|picture, <after> ms into the next stroke
///   hitch-report                     `link: hitch-report strokes=<n> hitches=<n> marks=<n> | <stroke line> | ...` once analyses are done
///   hitch-trial start <name> | end   a trial, as the menu runs one
///   hitch-switch <name> <on|off>     a switch of the menu
@MainActor enum HitchControl {
    static func handle(_ words: [String], say: @escaping @MainActor (String) -> Void) -> Bool {
        switch words.first {
        case "hitch-reset":
            HitchRecorder.shared.clearResults(); HitchMarks.shared.clear()
            HitchTrials.shared.discard()
            say("ack hitch-reset")
        case "hitch-stall":
            guard words.count == 4, let ms = Int(words[2]), let after = Int(words[3]), ["read", "ingest", "main", "picture"].contains(words[1]) else { say("hitch-stall refused"); return true }
            HitchStall.arm(place: words[1], ms: ms, after: after)
            say("ack hitch-stall \(words[1])")
        case "hitch-report":
            HitchRecorder.shared.afterAnalyses {
                let strokes = HitchRecorder.shared.analysed()
                let parts = strokes.map { s in
                    "stroke=\(s.stroke) pen-ms=\(Int(s.durationMs)) samples=\(s.samples) ring=\(s.phoneRing ? "phone" : "none") paths=\(s.paths.map(String.init).joined(separator: "/")) bt-behind-p50=\(s.bluetoothBehind.isEmpty ? "-" : String(format: "%.1f", s.bluetoothBehind.sorted()[s.bluetoothBehind.count / 2])) bt-missing=\(s.bluetoothMissing) hitches=\(s.hitches.count)"
                        + s.hitches.map { h in
                            String(format: " [cause=%@ detail=%@ gap=%.1f stall=%.1f marks=%d-%d pen-span=%.1f phone-pause=%.1f]", h.cause.rawValue, h.detail.replacingOccurrences(of: " ", with: "_"),
                                   h.gapMs, h.stallMs, h.marks.lowerBound, h.marks.upperBound, h.marksPenMs, h.phonePause ?? 0)
                        }.joined()
                }
                let line = "hitch-report strokes=\(strokes.count) hitches=\(strokes.reduce(0) { $0 + $1.hitches.count }) marks=\(HitchMarks.shared.count)"
                    + parts.map { " | " + $0 }.joined()
                DispatchQueue.main.async { MainActor.assumeIsolated { say(line) } }
            }
        case "hitch-trial":
            if words.count >= 3, words[1] == "start" { HitchTrials.shared.start(words.dropFirst(2).joined(separator: " ")); say("ack hitch-trial start") }
            else if words.count == 2, words[1] == "end" {
                HitchRecorder.shared.afterAnalyses {
                    DispatchQueue.main.async { MainActor.assumeIsolated {
                        HitchTrials.shared.onSummary = { say($0) }
                        if HitchTrials.shared.end() == nil { say("hitch-trial none") }
                        HitchTrials.shared.onSummary = nil
                    } }
                }
            } else { say("hitch-trial refused") }
        case "hitch-switch":
            guard words.count == 3, HitchSwitches.all.contains(where: { $0.name == words[1] }) else { say("hitch-switch refused"); return true }
            HitchSwitches.set(words[1], words[2] == "on")
            say("ack hitch-switch \(words[1]) \(words[2])")
        default: return false
        }
        return true
    }
}
#endif
