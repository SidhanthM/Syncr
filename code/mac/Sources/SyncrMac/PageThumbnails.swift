import AppKit
import Metal
import SyncrCore

/// The thumbnail sidebar of the shown note: what the strip lists, and its pictures, drawn by a renderer of their own (apart from
/// the window's, so neither rebuilds the other's targets) without the main thread waiting for the GPU.
@MainActor final class PageThumbnails {
    let strip = PageStrip()
    private(set) var shown = false
    private let model: LibraryModel
    private let device: MTLDevice?
    private var renderer: MeshRenderer?
    private let refreshTimer = Coalescer()
    /// The page most in view.
    var currentSheet: () -> String? = { nil }

    init(model: LibraryModel, device: MTLDevice?) {
        self.model = model
        self.device = device
        strip.isHidden = true
        strip.picture = { [weak self] sheet, pixels, done in
            guard let self else { done(nil); return }
            self.picture(sheet: sheet, pixels: pixels, done: done)
        }
    }

    func setShown(_ on: Bool) {
        shown = on
        strip.isHidden = !on
        if on { refresh(); if let current = currentSheet() { strip.reveal(current) } }
    }

    /// The note changed: the strip catches up once the changes pause.
    func scheduleRefresh() { refreshTimer.restart(afterMs: 250) { [weak self] in self?.refresh() } }

    func currentSheetChanged() { strip.reload(items: strip.items, current: currentSheet()) }

    private func refresh() {
        guard shown else { return }
        guard let drawing = model.drawing, !drawing.geometry.isCanvas else { strip.reload(items: [], current: nil); return }
        var counts: [String: Int] = [:]
        for stroke in drawing.strokes { counts[stroke.sheetId, default: 0] += 1 }
        let items = drawing.geometry.pages.map { page -> PageStrip.Item in
            var h = Hasher()
            h.combine(counts[page.sheetId] ?? 0); h.combine(Int(page.rect.width)); h.combine(Int(page.rect.height))
            h.combine(page.style.pattern); h.combine(page.style.spacing); h.combine(page.style.paper.map { Int($0.x) << 16 | Int($0.y) << 8 | Int($0.z) } ?? -1)
            h.combine(page.style.patternColour.x); h.combine(page.style.patternColour.w)
            h.combine(drawing.id)
            return PageStrip.Item(sheetId: page.sheetId, width: page.rect.width, height: page.rect.height, signature: h.finalize())
        }
        strip.reload(items: items, current: currentSheet())
    }

    /// A page of the note drawn small: paper, ruling and ink (the typed text is not part of it). `done` runs on the main thread once
    /// the GPU has drawn it and the pixels are read back, with nil when it cannot be drawn.
    private func picture(sheet: String, pixels: CGSize, done: @escaping @MainActor (CGImage?) -> Void) {
        guard let device, let drawing = model.drawing, let page = drawing.geometry.page(forSheet: sheet) else { done(nil); return }
        if renderer == nil { renderer = try? MeshRenderer(device: device, dryCache: false) }
        guard let renderer else { done(nil); return }
        let w = max(16, Int(pixels.width)), h = max(16, Int((CGFloat(w) * page.rect.height / page.rect.width).rounded()))
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
        desc.usage = [.renderTarget, .shaderRead]; desc.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: desc) else { done(nil); return }
        let reference = referenceCanvas
        let fit = min(Float(w) / reference.width, Float(h) / reference.viewHeight)
        let view = Viewport(left: Float(page.rect.minX), top: Float(page.rect.minY), zoom: Float(w) / (fit * Float(page.rect.width)))
        let dark = strip.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        nonisolated(unsafe) let drawn = texture  // read only after the GPU has finished with it
        do {
            try renderer.render(drawing, wet: nil, viewport: view, dark: dark, target: texture, completion: { error in
                let image = error == nil ? Self.image(of: drawn) : nil
                DispatchQueue.main.async { MainActor.assumeIsolated { done(image) } }
            })
        } catch { done(nil) }
    }

    nonisolated private static func image(of texture: MTLTexture) -> CGImage? {
        let w = texture.width, h = texture.height
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
              let bytes = ctx.data else { return nil }
        texture.getBytes(bytes, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        return ctx.makeImage()
    }
}
