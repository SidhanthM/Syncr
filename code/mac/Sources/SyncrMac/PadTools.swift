import Foundation
import SyncrCore

// The tool state the pad and the Mac share (tablet-tools-v1 B.6). One model: the bar, the hotkeys and
// the ink-editing parts read it. It is updated from `tool` messages and from the bar, and tells its owner about local changes only
// (`onLocalChange`), so a received message is never echoed. No UI and no sockets.

package enum PadTool: String, CaseIterable, Sendable {
    case pen, highlighter, eraser, lasso, typing
    var title: String {
        switch self {
        case .pen: "Pen"
        case .highlighter: "Highlighter"
        case .eraser: "Eraser"
        case .lasso: "Lasso"
        case .typing: "Type"
        }
    }
}

package enum PadPen: String, CaseIterable, Sendable {
    case fountain, ballpoint, fineliner
    var title: String { rawValue.capitalized }
}

// The link names these with the core's own enums (`SyncrCore.PadTool`, `PenLook` and `SyncrCore.InkTool`). The Mac keeps its
// own, which carry what the UI needs, and this is the one place the two meet.
extension PadTool {
    init(wire: SyncrCore.PadTool) {
        switch wire {
        case .pen: self = .pen
        case .highlighter: self = .highlighter
        case .eraser: self = .eraser
        case .lasso: self = .lasso
        case .typing: self = .typing
        }
    }
    var wire: SyncrCore.PadTool {
        switch self {
        case .pen: .pen
        case .highlighter: .highlighter
        case .eraser: .eraser
        case .lasso: .lasso
        case .typing: .typing
        }
    }
}

extension PadPen {
    init(wire: PenLook) {
        switch wire {
        case .fountain: self = .fountain
        case .ballpoint: self = .ballpoint
        case .fineliner: self = .fineliner
        }
    }
    var wire: PenLook {
        switch self {
        case .fountain: .fountain
        case .ballpoint: .ballpoint
        case .fineliner: .fineliner
        }
    }
}

extension InkTool {
    init(wire: SyncrCore.InkTool) {
        switch wire {
        case .fountain: self = .fountain
        case .ballpoint: self = .ballpoint
        case .fineliner: self = .fineliner
        case .highlighter: self = .highlighter
        }
    }
    var wire: SyncrCore.InkTool {
        switch self {
        case .fountain: .fountain
        case .ballpoint: .ballpoint
        case .fineliner: .fineliner
        case .highlighter: .highlighter
        }
    }
}

/// The four tools that draw, each with its own ink and size (as the phone's `InkTool`); also the Style panel's four pen types.
package enum InkTool: String, CaseIterable, Sendable {
    case fountain, ballpoint, fineliner, highlighter
    /// The look a brush stores for it: none for the fountain pen (the default look) and the highlighter.
    var look: PenLook? { switch self { case .ballpoint: .ballpoint; case .fineliner: .fineliner; case .fountain, .highlighter: nil } }
}

/// An ink: one of the five named colours, or an OKLCH colour exactly as it was chosen. The pad's tools and the selection's Style
/// panel both speak it.
package enum InkChoice: Equatable, Sendable {
    case named(InkColour)
    case custom(Oklch)

    /// The phone's text for an ink: `named:INK` or `oklch:l,c,h`.
    var text: String {
        switch self {
        case .named(let c): "named:" + Self.name(c)
        case .custom(let o): "oklch:\(Self.number(o.l)),\(Self.number(o.c)),\(Self.number(o.h))"
        }
    }

    init?(text: String) {
        let parts = text.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return nil }
        switch parts[0] {
        case "named":
            guard let c = InkColour.allNamed.first(where: { Self.name($0) == parts[1] }) else { return nil }
            self = .named(c)
        case "oklch":
            let v = parts[1].split(separator: ",", omittingEmptySubsequences: false).compactMap { Float($0) }
            guard v.count == 3, v.allSatisfy(\.isFinite), (0...1).contains(v[0]), (0...0.37).contains(v[1]), (0...360).contains(v[2]) else { return nil }
            self = .custom(Oklch(l: v[0], c: v[1], h: v[2]))
        default: return nil
        }
    }

    static func name(_ c: InkColour) -> String {
        switch c { case .ink: "INK"; case .red: "RED"; case .green: "GREEN"; case .blue: "BLUE"; case .orange: "ORANGE" }
    }
    /// Kotlin's `Float.toString` for the values an OKLCH ink holds: shortest text that reads back as the same float.
    private static func number(_ v: Float) -> String { "\(v)" }
}

extension InkColour {
    static let allNamed: [InkColour] = [.ink, .red, .green, .blue, .orange]
}

package struct PadToolState: Equatable, Sendable {
    package var tool: PadTool = .pen
    package var pen: PadPen = .fountain
    var sizes: [InkTool: BrushSize] = [:]
    var inks: [InkTool: InkChoice] = [:]
    /// Lasso by dragging a box (true) or by drawing a path around things (false).
    package var lassoBox = false

    var inkTool: InkTool {
        if tool == .highlighter { return .highlighter }
        switch pen { case .fountain: return .fountain; case .ballpoint: return .ballpoint; case .fineliner: return .fineliner }
    }
    package func size(_ t: InkTool) -> BrushSize { sizes[t] ?? .medium }
    package func ink(_ t: InkTool) -> InkChoice { inks[t] ?? .named(t == .highlighter ? .orange : .ink) }
    /// What the pen writes with now (the highlighter's while it is the tool; the pen's otherwise, even under another tool).
    package var brush: Brush { brush(for: inkTool) }
    package func brush(for t: InkTool) -> Brush {
        let family: BrushFamily = t == .highlighter ? .highlighter : .pen
        switch ink(t) {
        case .named(let c): return Brush(family: family, size: size(t), colour: c, look: t.look, customInk: nil, feel: nil)
        case .custom(let o): return Brush(family: family, size: size(t), colour: .ink, look: t.look, customInk: o, feel: nil)
        }
    }
}

@MainActor package final class PadTools {
    package private(set) var state = PadToolState()
    /// Custom inks chosen on this Mac, newest first (the phone does not send its recents).
    package private(set) var recentInks: [Oklch] = []
    static let maxRecentInks = 8
    /// Rises by one per local change; sent as `n`. Both counts start again when a phone connects.
    private var sent: Int64 = 0
    /// The newest `n` taken from the peer; a message not above it is dropped.
    private var taken: Int64 = 0
    /// Something changed, from either side: redraw.
    package var onChange: (() -> Void)?
    /// The user changed it here: send this message.
    package var onLocalChange: ((PadToolMessage) -> Void)?
    package init() {}

    package var tool: PadTool { state.tool }
    /// What Draw goes back to: the last tool that was not Type, chosen on either side.
    private var drawingTool = PadTool.pen
    package func toggleTyping() { choose(tool == .typing ? drawingTool : .typing) }

    package func newPeer() { taken = 0; sent = 0 }

    /// A `tool` message from the phone. False when it was stale, or crossed a change made here: the phone made it before it had seen
    /// the Mac's latest (`ack` below `sent`), and the phone adopts the Mac's when it arrives, so both end on the Mac's.
    @discardableResult package func adopt(_ m: PadToolMessage) -> Bool {
        guard m.n > taken else { return false }
        taken = m.n
        if let ack = m.ack, ack < sent { return false }
        var next = state
        next.tool = PadTool(wire: m.tool)
        next.pen = PadPen(wire: m.pen)
        for t in InkTool.allCases {
            if let s = m.sizes[t.wire] { next.sizes[t] = s }
            if let i = m.inks[t.wire].flatMap(InkChoice.init(text:)) { next.inks[t] = i }
        }
        next.lassoBox = m.lassoBox
        guard next != state else { return true }
        state = next
        if next.tool != .typing { drawingTool = next.tool }
        onChange?()
        return true
    }

    var message: PadToolMessage {
        var sizes: [SyncrCore.InkTool: BrushSize] = [:], inks: [SyncrCore.InkTool: String] = [:]
        for t in InkTool.allCases { sizes[t.wire] = state.size(t); inks[t.wire] = state.ink(t).text }
        return PadToolMessage(tool: state.tool.wire, pen: state.pen.wire, sizes: sizes, inks: inks, lassoBox: state.lassoBox, n: sent)
    }

    // MARK: Local changes (each sends once)

    package func choose(_ tool: PadTool) { change { $0.tool = tool } }
    package func choose(pen: PadPen) { change { $0.pen = pen; $0.tool = .pen } }
    package func set(size: BrushSize) { change { $0.sizes[$0.inkTool] = size } }
    package func set(ink: InkChoice) {
        change { $0.inks[$0.inkTool] = ink }
        if case .custom(let o) = ink { recentInks = Array(([o] + recentInks.filter { $0 != o }).prefix(Self.maxRecentInks)) }
    }
    package func set(lassoBox: Bool) { change { $0.lassoBox = lassoBox; $0.tool = .lasso } }

    private func change(_ edit: (inout PadToolState) -> Void) {
        var next = state
        edit(&next)
        guard next != state else { return }
        state = next
        if next.tool != .typing { drawingTool = next.tool }
        sent &+= 1
        onChange?()
        onLocalChange?(message)
    }

    static func sizeName(_ s: BrushSize) -> String {
        switch s { case .small: "small"; case .medium: "medium"; case .large: "large" }
    }
}
