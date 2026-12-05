import AppKit
import Metal
import MetalKit
import SyncrCore

/// The core's reference window, in canvas units. It never changes, so it is read over the binding once.
let referenceCanvas = canvasSize()

package struct Viewport: Equatable, Sendable {
    package var left: Float = 0
    package var top: Float = 0
    package var zoom: Float = 1
    /// A canvas view: it has no edge, so live ink in view-relative units may land left of zero too.
    package var unbounded = false
    package init(left: Float = 0, top: Float = 0, zoom: Float = 1, unbounded: Bool = false) {
        self.left = left; self.top = top; self.zoom = zoom; self.unbounded = unbounded
    }
    package func visibleSize(_ pixels: CGSize) -> SIMD2<Float> {
        let fit = min(Float(pixels.width) / referenceCanvas.width, Float(pixels.height) / referenceCanvas.viewHeight)
        return SIMD2(Float(pixels.width), Float(pixels.height)) / max(0.001, fit * zoom)
    }
    /// Convert preference-normalized NSEvent deltas (logical points) into canvas units.
    /// Pass NSView.bounds.size, never MTKView.drawableSize: backing scale must not
    /// change the distance content travels under a scroll gesture.
    package func scrollOffset(x: Float, y: Float, viewSize: CGSize) -> SIMD2<Float> {
        let fit = min(Float(viewSize.width) / referenceCanvas.width, Float(viewSize.height) / referenceCanvas.viewHeight)
        return SIMD2(x, y) / max(0.001, fit * zoom)
    }
    /// Keep the canvas point under a pinch stationary as the visible area changes.
    package func zoomed(to newZoom: Float, around fraction: SIMD2<Float>, pixels: CGSize, limits: ClosedRange<Float> = 1...8) -> Viewport {
        let before = visibleSize(pixels)
        var result = self
        result.zoom = min(limits.upperBound, max(limits.lowerBound, newZoom))
        let after = result.visibleSize(pixels)
        result.left += fraction.x * (before.x - after.x)
        result.top += fraction.y * (before.y - after.y)
        return result
    }
}

struct MeshUniforms {
    var origin: SIMD2<Float>
    var viewport: SIMD2<Float>
    var size: SIMD2<Float>
    var colour: SIMD4<Float>
    /// A canvas-space affine applied to the placed points (a, b, c, d, then tx, ty): identity unless ink is being moved.
    var linear: SIMD4<Float> = SIMD4(1, 0, 0, 1)
    var shift: SIMD2<Float> = SIMD2(0, 0)
}

private let shader = """
#include <metal_stdlib>
using namespace metal;
struct Uniforms { float2 origin; float2 viewport; float2 size; float4 colour; float4 linear; float2 shift; };
struct VertexOut { float4 position [[position]]; float4 colour; };
vertex VertexOut stroke_vertex(const device float2 *positions [[buffer(0)]],
                               const device uint *indices [[buffer(1)]],
                               constant Uniforms &u [[buffer(2)]], uint id [[vertex_id]]) {
    float2 placed = positions[indices[id]] + u.origin;
    float2 point = float2(u.linear.x * placed.x + u.linear.z * placed.y, u.linear.y * placed.x + u.linear.w * placed.y) + u.shift - u.viewport;
    VertexOut out;
    out.position = float4(point.x / u.size.x * 2.0 - 1.0,
                          1.0 - point.y / u.size.y * 2.0, 0.0, 1.0);
    out.colour = u.colour;
    return out;
}
vertex VertexOut reset_vertex(uint id [[vertex_id]]) {
    const float2 positions[3] = { float2(-1,-1), float2(3,-1), float2(-1,3) };
    VertexOut out; out.position = float4(positions[id],0,1); out.colour = float4(0);
    return out;
}
fragment float4 stroke_fragment(VertexOut v [[stage_in]]) { return v.colour; }
fragment float4 dry_fragment(VertexOut v [[stage_in]], texture2d<float, access::read> cache [[texture(0)]]) {
    return cache.read(uint2(v.position.xy));
}
"""

/// Owned by the UI thread. Buffers are immutable after upload and command buffers retain
/// their resources until GPU completion. Only the checks and the debug control ever synchronously wait.
package final class MeshRenderer {
    package let device: MTLDevice
    private let queue: MTLCommandQueue
    private let ordinary: MTLRenderPipelineState
    private let translucent: MTLRenderPipelineState
    private let reset: MTLRenderPipelineState
    private let dryCopy: MTLRenderPipelineState
    private let mask: MTLDepthStencilState
    private let unmasked: MTLDepthStencilState
    private let resetMask: MTLDepthStencilState
    private var colourTarget: MTLTexture?
    private var stencilTarget: MTLTexture?
    /// The attachments of the size drawn before this one, so going back to it rebuilds nothing.
    private var spareTargets: (colour: MTLTexture, stencil: MTLTexture)?
    private var drawingID: UUID?
    /// Weak handle to the drawing `uploads` belong to: if it is still retained (e.g. a cached note), its GPU buffers stay cached;
    /// if a reload replaced and released it, its deleted strokes' buffers are dropped immediately.
    private weak var currentDrawing: Drawing?
    /// What the core makes of each writer's own ink, asked once rather than for every stroke of every frame.
    private var customInks: [Oklch: ResolvedInk] = [:]
    private struct Upload { let stroke: DrawStroke; let vertices: MTLBuffer; let indices: MTLBuffer }
    private var uploads: [Upload] = []
    private struct CachedUploads { weak var owner: Drawing?; let uploads: [Upload]; let index: CanvasIndex; let extent: CGRect; let bytes: Int }
    private var uploadCache: [UUID: CachedUploads] = [:]
    private var uploadOrder: [UUID] = []
    private var uploadCacheBytes = 0
    private static let uploadCacheLimit = 6
    private static let uploadCacheMaxBytes = 48 * 1024 * 1024
    /// The bounds of every upload, in order, on a 512-unit grid: a canvas with thousands of strokes asks it which can be in
    /// view instead of testing each one every frame (`gridCulling`; measured in the canvas checks).
    private var index = CanvasIndex()
    private var uploadExtent = CGRect.null
    package var gridCulling = ProcessInfo.processInfo.environment["SYNCR_MAC_CULL_GRID"] != "0"
    /// Canvas viewports only (`unbounded`), and only once there are enough strokes for the grid to beat a straight pass.
    static let gridThreshold = 256
    /// The hover dot's rim on a unit circle and its 16-triangle fan, made once; a hover frame only scales and moves the rim.
    private static let hoverRim: [SIMD2<Float>] = {
        var rim: [SIMD2<Float>] = []
        for i in 0..<16 { let a = Float(i) * .pi / 8; rim.append(SIMD2<Float>(cos(a), sin(a))) }
        return rim
    }()
    private static let hoverFan: [UInt32] = {
        var fan: [UInt32] = []
        for i in 0..<16 { fan += [0, UInt32(1 + i), UInt32(1 + (i + 1) % 16)] }
        return fan
    }()
    package private(set) var bufferBuildCount = 0
    package private(set) var attachmentBuildCount = 0
    package private(set) var lastPassCount = 0
    package private(set) var lastStencilResetCount = 0

    /// The committed ink, rendered once and resolved, so a wet frame only has to copy it and draw the live strokes
    /// (`render(... cacheDry:)`). `SYNCR_MAC_DRY_CACHE=0` turns it off and every frame draws as it always did.
    private struct DryKey: Equatable { var drawing: UUID?; var strokes: Int; var width: Int; var height: Int; var viewport: Viewport; var dark: Bool; var geometry: NoteGeometry; var paper: Bool; var overlay: Int }
    package let dryCacheEnabled: Bool
    private var dryTexture: MTLTexture?
    private var dryKey: DryKey?
    package private(set) var dryCacheBuilds = 0
    package private(set) var dryCacheHits = 0
    #if SYNCR_DEBUG_CONTROL
    /// Per frame, off the main thread at GPU completion: CPU encode time, GPU time (both ms), whether the frame rebuilt the cache.
    package var frameTimes: (@Sendable (Double, Double, Bool) -> Void)?
    #endif

    package init(device: MTLDevice, dryCache: Bool? = nil) throws {
        self.device = device
        dryCacheEnabled = dryCache ?? (ProcessInfo.processInfo.environment["SYNCR_MAC_DRY_CACHE"] != "0")
        guard device.supportsTextureSampleCount(4), let queue = device.makeCommandQueue() else {
            throw RendererError.unavailable
        }
        self.queue = queue
        let source = try device.makeLibrary(source: shader, options: nil)
        func pipeline(_ highlighter: Bool, resetting: Bool = false, copying: Bool = false) throws -> MTLRenderPipelineState {
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = source.makeFunction(name: resetting || copying ? "reset_vertex" : "stroke_vertex")
            descriptor.fragmentFunction = source.makeFunction(name: copying ? "dry_fragment" : "stroke_fragment")
            descriptor.rasterSampleCount = 4
            descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
            descriptor.stencilAttachmentPixelFormat = .stencil8
            let attachment = descriptor.colorAttachments[0]!
            if resetting { attachment.writeMask = [] }
            attachment.isBlendingEnabled = highlighter
            attachment.sourceRGBBlendFactor = .sourceAlpha
            attachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
            attachment.sourceAlphaBlendFactor = .one
            attachment.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            return try device.makeRenderPipelineState(descriptor: descriptor)
        }
        ordinary = try pipeline(false)
        translucent = try pipeline(true)
        reset = try pipeline(false, resetting: true)
        dryCopy = try pipeline(false, copying: true)
        func state(_ comparison: MTLCompareFunction, _ operation: MTLStencilOperation) throws -> MTLDepthStencilState {
            let descriptor = MTLDepthStencilDescriptor()
            let face = MTLStencilDescriptor()
            face.stencilCompareFunction = comparison
            face.stencilFailureOperation = .keep
            face.depthFailureOperation = .keep
            face.depthStencilPassOperation = operation
            descriptor.frontFaceStencil = face; descriptor.backFaceStencil = face
            guard let state = device.makeDepthStencilState(descriptor: descriptor) else { throw RendererError.unavailable }
            return state
        }
        mask = try state(.notEqual, .replace)
        unmasked = try state(.always, .keep)
        resetMask = try state(.always, .replace)
    }

    private func prepare(_ drawing: Drawing?, width: Int, height: Int) throws {
        if colourTarget?.width != width || colourTarget?.height != height, let spare = spareTargets,
           spare.colour.width == width, spare.colour.height == height {
            spareTargets = colourTarget.flatMap { c in stencilTarget.map { (c, $0) } }
            colourTarget = spare.colour; stencilTarget = spare.stencil
        }
        if colourTarget?.width != width || colourTarget?.height != height {
            spareTargets = colourTarget.flatMap { c in stencilTarget.map { (c, $0) } }
            func texture(_ format: MTLPixelFormat) throws -> MTLTexture {
                let desc = MTLTextureDescriptor()
                desc.textureType = .type2DMultisample
                desc.pixelFormat = format; desc.width = width; desc.height = height
                desc.sampleCount = 4; desc.storageMode = .private; desc.usage = .renderTarget
                guard let texture = device.makeTexture(descriptor: desc) else { throw RendererError.unavailable }
                return texture
            }
            colourTarget = try texture(.bgra8Unorm)
            stencilTarget = try texture(.stencil8)
            attachmentBuildCount += 1
        }
        // A drawing that replaces another (a reload, another note) takes over the buffers of the meshes it shares with it. A buffer holds
        // a mesh's bytes and nothing else, so it is kept by the mesh's identity; where the stroke is placed, its colour and whether it
        // shows come from the new stroke and drawing at each frame. Recent drawings stay cached so switching notes rebuilds nothing.
        var held: [ObjectIdentifier: Upload] = [:]
        if drawingID != drawing?.id {
            // Drop any cached GPU buffers whose `Drawing` has been evicted or replaced.
            for (id, entry) in uploadCache where entry.owner == nil {
                uploadCache.removeValue(forKey: id)
                uploadOrder.removeAll { $0 == id }
                uploadCacheBytes -= entry.bytes
            }
            if let prev = drawingID, let prevOwner = currentDrawing, !uploads.isEmpty {
                let bytes = uploads.reduce(0) { $0 + $1.vertices.length + $1.indices.length }
                if bytes <= Self.uploadCacheMaxBytes {
                    if let old = uploadCache.removeValue(forKey: prev) { uploadCacheBytes -= old.bytes }
                    uploadOrder.removeAll { $0 == prev }
                    uploadCache[prev] = CachedUploads(owner: prevOwner, uploads: uploads, index: index, extent: uploadExtent, bytes: bytes)
                    uploadOrder.append(prev)
                    uploadCacheBytes += bytes
                    while uploadOrder.count > Self.uploadCacheLimit || uploadCacheBytes > Self.uploadCacheMaxBytes {
                        let evicted = uploadOrder.removeFirst()
                        if let gone = uploadCache.removeValue(forKey: evicted) { uploadCacheBytes -= gone.bytes }
                    }
                }
            }
            if let nextId = drawing?.id, let cached = uploadCache.removeValue(forKey: nextId) {
                uploadOrder.removeAll { $0 == nextId }
                uploadCacheBytes -= cached.bytes
                uploads = cached.uploads; drawingID = nextId; currentDrawing = drawing; index = cached.index; uploadExtent = cached.extent
            } else {
                held = Dictionary(uploads.map { (ObjectIdentifier($0.stroke.meshIdentity), $0) }, uniquingKeysWith: { a, _ in a })
                uploads.removeAll(); drawingID = drawing?.id; currentDrawing = drawing; index = CanvasIndex(); uploadExtent = .null
            }
        } else if currentDrawing == nil {
            currentDrawing = drawing
        }
        // Progressive loading only appends strokes. A new note/reload has a new Drawing ID.
        for stroke in (drawing?.strokes ?? []).dropFirst(uploads.count) {
            let mesh = stroke.mesh
            if let kept = held[ObjectIdentifier(stroke.meshIdentity)] {
                uploads.append(Upload(stroke: stroke, vertices: kept.vertices, indices: kept.indices))
            } else {
                guard !mesh.vertices.isEmpty, !mesh.indices.isEmpty else { throw RendererError.unavailable }
                let vertices = mesh.vertices.withUnsafeBytes { device.makeBuffer(bytes: $0.baseAddress!, length: $0.count) }
                let indices = mesh.indices.withUnsafeBytes { device.makeBuffer(bytes: $0.baseAddress!, length: $0.count) }
                guard let vertices, let indices else { throw RendererError.unavailable }
                uploads.append(Upload(stroke: stroke, vertices: vertices, indices: indices))
                bufferBuildCount += 2
            }
            let box = CGRect(x: CGFloat(mesh.minX + stroke.originX), y: CGFloat(mesh.minY + stroke.originY),
                             width: CGFloat(mesh.maxX - mesh.minX), height: CGFloat(mesh.maxY - mesh.minY))
            index.append(box); uploadExtent = uploadExtent.union(box)
        }
    }

    /// The paper of one page size and ruling, uploaded once: the sheet quad first, then the ruling's triangles.
    private struct PaperKey: Hashable { var width: UInt32; var height: UInt32; var pattern: UInt8; var spacing: UInt32 }
    private struct PaperBuffers { let positions: MTLBuffer; let sheetIndices: MTLBuffer; let ruling: (indices: MTLBuffer, count: Int)? }
    private var paperCache: [PaperKey: PaperBuffers] = [:]
    private func paperMesh(width: Float, height: Float, style: NoteGeometry.Style) -> PaperBuffers {
        let key = PaperKey(width: width.bitPattern, height: height.bitPattern, pattern: style.pattern, spacing: style.spacing.bitPattern)
        if let cached = paperCache[key] { return cached }
        var mesh = PagePaper.sheet(width: width, height: height)
        let sheetIndices = mesh.indices
        var ruling: [UInt32] = []
        if let extra = PagePaper.ruling(pattern: style.pattern, width: width, height: height, spacing: style.spacing) {
            let base = UInt32(mesh.positions.count)
            mesh.positions += extra.positions
            ruling = extra.indices.map { $0 + base }
        }
        let positions = device.makeBuffer(bytes: mesh.positions, length: mesh.positions.count * MemoryLayout<SIMD2<Float>>.stride)!
        let sheet = device.makeBuffer(bytes: sheetIndices, length: sheetIndices.count * 4)!
        let rulingBuffer = ruling.isEmpty ? nil : device.makeBuffer(bytes: ruling, length: ruling.count * 4)
        let made = PaperBuffers(positions: positions, sheetIndices: sheet, ruling: rulingBuffer.map { ($0, ruling.count) })
        if paperCache.count > 48 { paperCache.removeAll() }
        paperCache[key] = made
        return made
    }

    /// A single 4x MSAA pass for either output. Pass a drawable to present without blocking, or `completion` alone to draw
    /// offscreen without blocking; with neither, wait for offscreen pixel inspection. No per-stroke render passes.
    /// `wet` is the live-ink layer: drawn after the committed strokes in this same pass, continuing
    /// the same stencil references, so a live highlighter stroke is one coverage like a committed one.
    /// `stage` gets (name, monotonic ns) as the frame goes through: "encoded", "scheduled", "gpu done",
    /// "presented" (the drawable's presented time; "presented (handler time)" when the system reports none;
    /// offscreen, GPU completion).  `afterScheduled`: present only once the GPU work is scheduled, for
    /// layers with `presentsWithTransaction`. `cacheDry`: the view is still, so the committed ink may come from the
    /// dry cache (two passes in one command buffer: rebuild if stale, then cache + wet); leave it false while the view moves.
    package func render(_ drawing: Drawing?, wet: WetFrame? = nil, viewport: Viewport, dark: Bool, target: MTLTexture,
                presenting drawable: MTLDrawable? = nil,
                completion: (@Sendable (String?) -> Void)? = nil,
                stage: (@Sendable (String, UInt64) -> Void)? = nil,
                afterScheduled: Bool = false, cacheDry: Bool = false, paperless: Bool = false) throws {
        #if SYNCR_DEBUG_CONTROL
        let started = monotonicNs(), builds = dryCacheBuilds
        #endif
        try prepare(drawing, width: target.width, height: target.height)
        guard let buffer = queue.makeCommandBuffer() else { throw RendererError.unavailable }
        let visible = viewport.visibleSize(CGSize(width: target.width, height: target.height))
        let geometry = drawing?.geometry ?? .legacy
        // Whether pages rule what is drawn (hidden sheets, clipping), and whether their sheets are drawn on a desk.
        let showPaper = geometry.drawsPaper && !paperless
        let showSheets = showPaper && !geometry.isBarePage
        let pageColour = NotePalette.rgba(ThemeTokens.page(dark))
        // With sheets the window behind them is the desk; without (one auto-height page, or a drawing with no snapshot) the whole view is paper.
        let paper = showSheets ? NotePalette.rgba(ThemeTokens.well(dark)) : pageColour
        let overlay = drawing?.overlay ?? InkOverlay()
        let origins = Dictionary(geometry.pages.map { ($0.sheetId, SIMD2(Float($0.rect.minX), Float($0.rect.minY))) }, uniquingKeysWith: { a, _ in a })
        let target0 = SIMD2<Float>(Float(target.width), Float(target.height))
        func passDescriptor(resolving resolve: MTLTexture, clearing: Bool) -> MTLRenderPassDescriptor {
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = colourTarget
            pass.colorAttachments[0].resolveTexture = resolve
            // A pass that starts from the cached ink covers every pixel with it, so its colour needs no clear.
            pass.colorAttachments[0].loadAction = clearing ? .clear : .dontCare
            pass.colorAttachments[0].storeAction = .multisampleResolve
            pass.colorAttachments[0].clearColor = MTLClearColor(red: Double(paper.x), green: Double(paper.y), blue: Double(paper.z), alpha: 1)
            pass.stencilAttachment.texture = stencilTarget
            pass.stencilAttachment.loadAction = .clear
            pass.stencilAttachment.storeAction = .dontCare
            pass.stencilAttachment.clearStencil = 0
            return pass
        }
        func visibleBounds(_ minX: Float, _ minY: Float, _ maxX: Float, _ maxY: Float) -> Bool {
            !(maxX < viewport.left || minX > viewport.left + visible.x || maxY < viewport.top || minY > viewport.top + visible.y)
        }
        /// Encodes one pass: the committed strokes, the wet layer, or both. Stencil references start at zero in each pass.
        func encode(_ encoder: MTLRenderCommandEncoder, committed: Bool, wetLayer: Bool) {
            var reference: UInt32 = 0
            /// Binds pipeline and stencil state for one stroke. Highlighters take the next stencil reference.
            func bind(_ highlighter: Bool) {
                if highlighter {
                    if reference == 255 {
                        // Hardware stencil clear is a load action. On wrap, emulate it with
                        // a colour-masked fullscreen triangle *inside this same pass*.
                        encoder.setRenderPipelineState(reset)
                        encoder.setDepthStencilState(resetMask)
                        encoder.setStencilReferenceValue(0)
                        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                        reference = 0; lastStencilResetCount += 1
                    }
                    reference += 1
                    encoder.setDepthStencilState(mask)
                    encoder.setStencilReferenceValue(reference)
                } else { encoder.setDepthStencilState(unmasked) }
                encoder.setRenderPipelineState(highlighter ? translucent : ordinary)
            }
            func draw(_ vertices: MTLBuffer, _ indices: MTLBuffer, count: Int, origin: SIMD2<Float>, colour: SIMD4<Float>, moved: Affine? = nil) {
                encoder.setVertexBuffer(vertices, offset: 0, index: 0)
                encoder.setVertexBuffer(indices, offset: 0, index: 1)
                triangles(count, origin: origin, colour: colour, moved: moved)
            }
            /// A few triangles made for this frame (under the 4 KB each that go in the command buffer itself, so no `MTLBuffer` is made).
            func drawBytes(_ positions: UnsafeRawPointer, count: Int, _ indices: [UInt32], colour: SIMD4<Float>) {
                encoder.setVertexBytes(positions, length: count * MemoryLayout<SIMD2<Float>>.stride, index: 0)
                encoder.setVertexBytes(indices, length: indices.count * 4, index: 1)
                triangles(indices.count, origin: .zero, colour: colour)
            }
            func triangles(_ count: Int, origin: SIMD2<Float>, colour: SIMD4<Float>, moved: Affine? = nil) {
                var uniforms = MeshUniforms(origin: origin, viewport: SIMD2(viewport.left, viewport.top), size: visible, colour: colour)
                if let m = moved {
                    uniforms.linear = SIMD4(Float(m.a), Float(m.b), Float(m.c), Float(m.d)); uniforms.shift = SIMD2(Float(m.tx), Float(m.ty))
                }
                encoder.setVertexBytes(&uniforms, length: MemoryLayout<MeshUniforms>.stride, index: 2)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: count)
            }
            let full = MTLScissorRect(x: 0, y: 0, width: target.width, height: target.height)
            /// Confines drawing to a page's rectangle (ink outside a page is kept but clipped); false when none of it is on screen.
            func clip(to rect: CGRect?) -> Bool {
                guard let rect else { encoder.setScissorRect(full); return true }
                let x0 = max(0, ((Float(rect.minX) - viewport.left) / visible.x * target0.x).rounded(.down))
                let y0 = max(0, ((Float(rect.minY) - viewport.top) / visible.y * target0.y).rounded(.down))
                let x1 = min(target0.x, ((Float(rect.maxX) - viewport.left) / visible.x * target0.x).rounded(.up))
                let y1 = min(target0.y, ((Float(rect.maxY) - viewport.top) / visible.y * target0.y).rounded(.up))
                guard x1 > x0, y1 > y0 else { return false }
                encoder.setScissorRect(MTLScissorRect(x: Int(x0), y: Int(y0), width: Int(x1 - x0), height: Int(y1 - y0)))
                return true
            }
            if committed && showSheets {
                let unitsPerPixel = visible.x / target0.x
                var borders: [PagePaper.Mesh] = []
                let line = max(1, unitsPerPixel)
                for page in geometry.pages where visibleBounds(Float(page.rect.minX), Float(page.rect.minY), Float(page.rect.maxX), Float(page.rect.maxY)) {
                    let sheet = paperMesh(width: Float(page.rect.width), height: Float(page.rect.height), style: page.style)
                    let origin = SIMD2(Float(page.rect.minX), Float(page.rect.minY))
                    let fill = page.style.paper.map { NotePalette.rgba(UInt32($0.w) << 24 | UInt32($0.x) << 16 | UInt32($0.y) << 8 | UInt32($0.z)) } ?? pageColour
                    bind(false)
                    draw(sheet.positions, sheet.sheetIndices, count: 6, origin: origin, colour: SIMD4(fill.x, fill.y, fill.z, 1))
                    if let ruling = sheet.ruling {
                        let c = page.style.patternColour
                        bind(true)   // one stencil reference per page: crossings of a grid do not blend twice
                        encoder.setVertexBuffer(sheet.positions, offset: 0, index: 0)
                        encoder.setVertexBuffer(ruling.indices, offset: 0, index: 1)
                        var u = MeshUniforms(origin: origin, viewport: SIMD2(viewport.left, viewport.top), size: visible,
                                             colour: SIMD4(Float(c.x), Float(c.y), Float(c.z), Float(c.w)) / 255)
                        encoder.setVertexBytes(&u, length: MemoryLayout<MeshUniforms>.stride, index: 2)
                        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: ruling.count)
                    }
                    let r = page.rect
                    var border = PagePaper.Mesh()
                    border.quad(Float(r.minX) - line, Float(r.minY) - line, Float(r.maxX) + line, Float(r.minY))
                    border.quad(Float(r.minX) - line, Float(r.maxY), Float(r.maxX) + line, Float(r.maxY) + line)
                    border.quad(Float(r.minX) - line, Float(r.minY), Float(r.minX), Float(r.maxY))
                    border.quad(Float(r.maxX), Float(r.minY), Float(r.maxX) + line, Float(r.maxY))
                    borders.append(border)
                }
                if !borders.isEmpty {
                    let edge = NotePalette.rgba(ThemeTokens.muted(dark))
                    // One stencil reference for all of them, so borders that overlap do not blend twice.
                    bind(true)
                    for border in borders { drawBytes(border.positions, count: border.positions.count, border.indices, colour: SIMD4(edge.x, edge.y, edge.z, 0.45)) }
                }
            }
            if committed {
                func drawUpload(_ upload: Upload) {
                    let stroke = upload.stroke, mesh = stroke.mesh
                    if showPaper && geometry.hidden.contains(stroke.sheetId) { return }
                    let marked = stroke.markId.map { overlay.hidden.contains($0) ? 1 : overlay.moving.contains($0) ? 2 : 0 } ?? 0
                    if marked == 1 { return }
                    let place = origins[stroke.sheetId] ?? origins[geometry.pages.first?.sheetId ?? ""] ?? .zero
                    let ox = stroke.originX + place.x, oy = stroke.originY + place.y
                    // Ink being moved is drawn through the gesture's transform, so it is not culled by its stored place.
                    guard marked == 2 || visibleBounds(mesh.minX + ox, mesh.minY + oy, mesh.maxX + ox, mesh.maxY + oy) else { return }
                    // A page clips its ink; an auto-height page does not.
                    if showPaper { guard clip(to: geometry.page(forSheet: stroke.sheetId).flatMap { $0.autoHeight ? nil : $0.rect }) else { return } }
                    bind(stroke.highlighter)
                    draw(upload.vertices, upload.indices, count: mesh.indices.count / 4, origin: SIMD2(ox, oy),
                         colour: inkColour(stroke.colour, custom: stroke.custom, dark: dark, highlighter: stroke.highlighter),
                         moved: marked == 2 ? overlay.affine : nil)
                }
                // The grid's candidates come back in drawing order, so stacking and the highlighter's stencil are unchanged.
                // When the view holds most of the strokes anyway, the straight pass is cheaper than building the list.
                let view = CGRect(x: CGFloat(viewport.left), y: CGFloat(viewport.top), width: CGFloat(visible.x), height: CGFloat(visible.y))
                if viewport.unbounded, gridCulling, overlay.moving.isEmpty, uploads.count >= Self.gridThreshold, !uploadExtent.isNull,
                   view.width * view.height < uploadExtent.width * uploadExtent.height / 3 {
                    for i in index.query(view) { drawUpload(uploads[Int(i)]) }
                } else {
                    for upload in uploads { drawUpload(upload) }
                }
                if showPaper { _ = clip(to: nil) }
            }
            guard wetLayer else { return }
            // Wet layer, in note units. The first sheet of an old note takes live ink as it always did; with pages the ink
            // belongs to the page under the pen's first point and is clipped to it.
            for stroke in wet?.strokes ?? [] {
                var bound = false
                for piece in stroke.pieces where visibleBounds(piece.minX, piece.minY, piece.maxX, piece.maxY) {
                    if !bound {
                        if showPaper {
                            let first = CGPoint(x: Double(piece.minX + piece.maxX) / 2, y: Double(piece.minY + piece.maxY) / 2)
                            guard clip(to: geometry.page(at: first).flatMap { $0.autoHeight ? nil : $0.rect }) else { break }
                        }
                        bind(stroke.highlighter); bound = true
                    }
                    draw(piece.vertices, piece.indices, count: piece.indexCount, origin: .zero,
                         colour: inkColour(stroke.colour, custom: stroke.custom, dark: dark, highlighter: stroke.highlighter))
                }
            }
            if showPaper { _ = clip(to: nil) }
            if let hover = wet?.hover {
                // A fixed on-screen size whatever the zoom: 5 px radius.
                let radius = 5 * visible.x / Float(target.width)
                bind(false)
                withUnsafeTemporaryAllocation(of: SIMD2<Float>.self, capacity: 17) { points in
                    points[0] = SIMD2(hover.x, hover.y)
                    for (i, rim) in Self.hoverRim.enumerated() { points[1 + i] = SIMD2(hover.x + radius * rim.x, hover.y + radius * rim.y) }
                    drawBytes(points.baseAddress!, count: 17, Self.hoverFan, colour: MeshRenderer.colour(.ink, dark: dark, highlighter: false))
                }
            }
        }
        lastPassCount = 1; lastStencilResetCount = 0
        if cacheDry && dryCacheEnabled {
            // Still view: the committed ink comes from the cache, rebuilt (in this same command buffer) only when the
            // drawing, viewport, size or theme changed. The wet pass starts by copying the cache into its 4x target.
            let key = DryKey(drawing: drawingID, strokes: uploads.count, width: target.width, height: target.height, viewport: viewport, dark: dark, geometry: geometry, paper: showPaper, overlay: drawing?.overlay.revision ?? 0)
            if dryKey != key || dryTexture == nil {
                if dryTexture?.width != target.width || dryTexture?.height != target.height {
                    let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: target.width, height: target.height, mipmapped: false)
                    desc.usage = [.renderTarget, .shaderRead]; desc.storageMode = .private
                    guard let texture = device.makeTexture(descriptor: desc) else { throw RendererError.unavailable }
                    dryTexture = texture
                }
                guard let cache = dryTexture,
                      let build = buffer.makeRenderCommandEncoder(descriptor: passDescriptor(resolving: cache, clearing: true)) else { throw RendererError.unavailable }
                encode(build, committed: true, wetLayer: false)
                build.endEncoding()
                dryKey = key; dryCacheBuilds += 1
            } else { dryCacheHits += 1 }
            guard let cache = dryTexture,
                  let encoder = buffer.makeRenderCommandEncoder(descriptor: passDescriptor(resolving: target, clearing: false)) else { throw RendererError.unavailable }
            encoder.setRenderPipelineState(dryCopy)
            encoder.setDepthStencilState(unmasked)
            encoder.setFragmentTexture(cache, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            encode(encoder, committed: false, wetLayer: true)
            encoder.endEncoding()
            lastPassCount = 2
        } else {
            dryKey = nil  // the view is moving (or the cache is off): the cache is stale from here until a still frame rebuilds it
            guard let encoder = buffer.makeRenderCommandEncoder(descriptor: passDescriptor(resolving: target, clearing: true)) else { throw RendererError.unavailable }
            encode(encoder, committed: true, wetLayer: true)
            encoder.endEncoding()
        }
        #if SYNCR_DEBUG_CONTROL
        if let frameTimes {
            let encodeMs = Double(monotonicNs() - started) / 1e6, rebuilt = dryCacheBuilds != builds
            buffer.addCompletedHandler { b in frameTimes(encodeMs, (b.gpuEndTime - b.gpuStartTime) * 1000, rebuilt) }
        }
        #endif
        stage?("encoded", monotonicNs())
        if let stage {
            buffer.addScheduledHandler { _ in stage("scheduled", monotonicNs()) }
            buffer.addCompletedHandler { _ in stage("gpu done", monotonicNs()) }
        }
        if let drawable {
            if let stage {
                drawable.addPresentedHandler { d in
                    if d.presentedTime > 0 { stage("presented", UInt64(d.presentedTime * 1e9)) }
                    else { stage("presented (handler time)", monotonicNs()) }
                }
            }
            if let completion { buffer.addCompletedHandler { completion($0.error?.localizedDescription) } }
            if afterScheduled {
                buffer.commit(); buffer.waitUntilScheduled(); drawable.present()
            } else {
                buffer.present(drawable); buffer.commit()
            }
        } else if let completion {
            buffer.addCompletedHandler { b in
                stage?("presented", monotonicNs())
                completion(b.error?.localizedDescription)
            }
            buffer.commit()
        } else {
            buffer.commit(); buffer.waitUntilCompleted()
            if buffer.status == .error { throw buffer.error ?? RendererError.unavailable }
            stage?("presented", monotonicNs())
        }
    }
}

enum RendererError: Error { case unavailable }

extension MeshRenderer {
    private func inkColour(_ named: InkColour, custom: Oklch?, dark: Bool, highlighter: Bool) -> SIMD4<Float> {
        guard let custom else { return MeshRenderer.colour(named, dark: dark, highlighter: highlighter) }
        if let known = customInks[custom] { return MeshRenderer.colour(resolved: known, dark: dark, highlighter: highlighter) }
        let made = resolveCustomInk(ink: custom)
        // A colour picker can make any number of inks; a note holds a handful.
        if customInks.count >= 256 { customInks.removeAll() }
        customInks[custom] = made
        return MeshRenderer.colour(resolved: made, dark: dark, highlighter: highlighter)
    }
    /// The writer's own ink as the core resolved it: gamut-mapped and drawn as chosen in both themes; near-black and near-white
    /// greys take the window's ink so writing stays readable.
    private static func colour(resolved: ResolvedInk, dark: Bool, highlighter: Bool) -> SIMD4<Float> {
        let rgb = resolved.themeInk ? ThemeTokens.ink(dark) : resolved.argb
        return NotePalette.rgba(highlighter ? (rgb & 0x00ffffff) | (NotePalette.highlighterAlpha << 24) : rgb)
    }
}

extension MeshRenderer {
    /// Pen colours on the Mac's page. Plain ink is the window's Ink token so handwriting matches typed text
    /// at full strength; the other pen colours are the shared ones.
    package static func colour(_ colour: InkColour, custom: Oklch? = nil, dark: Bool, highlighter: Bool) -> SIMD4<Float> {
        if let custom { return Self.colour(resolved: resolveCustomInk(ink: custom), dark: dark, highlighter: highlighter) }
        guard colour == .ink else { return NotePalette.colour(colour, dark: dark, highlighter: highlighter) }
        let rgb = ThemeTokens.ink(dark)
        return NotePalette.rgba(highlighter ? (rgb & 0x00ffffff) | (NotePalette.highlighterAlpha << 24) : rgb)
    }
}
