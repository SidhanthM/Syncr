import Foundation
import Metal
import SyncrCore
import SyncrMacKit

// What the link and live ink checks share: the live ink pipeline offscreen.

let rigWidth = 1200, rigHeight = 750

/// Lets the main run loop turn for `seconds`: timers, springs back and queued hops.
@MainActor func settle(_ seconds: Double = 0.5) {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005)) }
}

/// A stored companion item as the cards read it.
func companionItem(_ id: String, _ body: CompanionBody, author: String = "a", gone: Bool = false) -> CompanionItemView {
    CompanionItemView(id: id, authorId: author, head: EntityHead(operationId: "o", confirmedRevision: nil), tombstone: gone, body: body)
}

/// Turns the main run loop until `condition` holds.
@MainActor func spinMainLoop(_ what: String, timeout: Double, until condition: () -> Bool) throws {
    let end = Date().addingTimeInterval(timeout)
    while !condition() {
        if Date() > end { throw CheckFailure(description: "timed out waiting for \(what)") }
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.002))
    }
}

/// How many pixels differ from the first one (the paper).
func inkPixels(_ bytes: [UInt8]) -> Int {
    let b = bytes[0], g = bytes[1], r = bytes[2], a = bytes[3]
    var n = 0
    // No Array per pixel: this runs before a latency measurement.
    for i in stride(from: 0, to: bytes.count, by: 4) {
        if bytes[i] != b || bytes[i + 1] != g || bytes[i + 2] != r || bytes[i + 3] != a { n += 1 }
    }
    return n
}

func previewSteps(_ plan: ReplayPlan) -> [ReplayStep] { plan.steps.filter { $0.preview != nil } }

/// A workspace and its live ink coordinator on a disposable library, with an offscreen target and a replay driver.
@MainActor class InkRig {
    let dir: URL
    let model: LibraryModel
    let workspace: Workspace
    let live: LiveInkCoordinator
    let renderer: MeshRenderer
    let texture: MTLTexture
    let driver: ReplayDriver
    var viewport = Viewport() { didSet { live.viewChanged(viewport) } }
    var engine: LiveInk { live.engine }
    var cleanup = true

    init(dir: URL, debug: Bool) throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw CheckFailure(description: "Metal device unavailable") }
        self.dir = dir
        model = LibraryModel(folder: dir.appendingPathComponent("lib"))
        workspace = Workspace(model: model)
        workspace.restoreSession()
        live = LiveInkCoordinator(model: model, workspace: workspace, device: device, debug: debug)
        renderer = try MeshRenderer(device: device)
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: rigWidth, height: rigHeight, mipmapped: false)
        desc.usage = [.renderTarget, .shaderRead]; desc.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: desc) else { throw CheckFailure(description: "Metal texture unavailable") }
        self.texture = texture
        driver = ReplayDriver(engine: live.engine)
        live.viewport = { [unowned self] in self.viewport }
    }
    deinit { if cleanup { try? FileManager.default.removeItem(at: dir) } }

    /// Feeds steps and waits for the engine to process them.
    func feed(_ steps: some Sequence<ReplayStep>) throws {
        for step in steps { try driver.feed(step, at: monotonicNs()) }
        engine.waitIdle()
    }

    /// `dot`: the pen's dot with the wet ink.
    func render(wet: Bool = true, dot: Bool = true) throws -> [UInt8] {
        var frame = wet ? engine.currentFrame : nil
        if !dot { frame?.hover = nil }
        try renderer.render(model.drawing, wet: frame, viewport: viewport, dark: false, target: texture)
        var bytes = [UInt8](repeating: 0, count: rigWidth * rigHeight * 4)
        texture.getBytes(&bytes, bytesPerRow: rigWidth * 4, from: MTLRegionMake2D(0, 0, rigWidth, rigHeight), mipmapLevel: 0)
        return bytes
    }
}
