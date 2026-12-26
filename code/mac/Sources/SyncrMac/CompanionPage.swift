import AppKit
import ImageIO
import UniformTypeIdentifiers
import SyncrCore
import SyncrCompanion

/// This note's context only. TextKit is main-thread; rasterizing/PNG runs on a utility task from immutable meshes, never
/// waiting on the live renderer or GPU.
package enum CompanionPage {
    /// With no typed text, centres on the visible page, or the newest writing if none visible. `gaps`: editor room for answers,
    /// pictures, drawings.
    @MainActor package static func region(snapshot:NoteSnapshot,selection:ByteSpan?,strokes:[DrawStroke] = [],visible:CGRect? = nil,gaps:[Int:CGFloat] = [:]) -> CanvasRegion {
        let width = DocumentLayout.columnLeft + DocumentLayout.columnWidth() + 100
        var page = DocumentLayout.page(note:snapshot)
        page?.imageGaps = gaps
        let utf16 = selection.map { String(decoding:Array((page?.text ?? "").utf8).prefix($0.start),as:UTF8.self).utf16.count } ?? 0
        let y = page.flatMap { page in DocumentLayout.lines(note:page,width:page.width).first { NSLocationInRange(utf16,$0.range) || $0.range.location == utf16 }?.rect.minY } ?? 260
        var top = max(0,y-500)
        if page?.text.isEmpty != false, let newest = strokes.last {
            func rows(_ s: DrawStroke) -> ClosedRange<CGFloat> { CGFloat(s.originY+s.mesh.minY)...CGFloat(s.originY+s.mesh.maxY) }
            let shown = visible.flatMap { v in strokes.contains { rows($0).overlaps(v.minY...v.maxY) } ? v.midY : nil }
            top = max(0,(shown ?? rows(newest).lowerBound + (rows(newest).upperBound - rows(newest).lowerBound) / 2) - 900)
        }
        // Ink in the margin left of x = 0 beside this part of the page belongs in the picture.
        let beside = strokes.filter { CGFloat($0.originY+$0.mesh.maxY) >= top && CGFloat($0.originY+$0.mesh.minY) <= top+1800 }
        let left = min(0, beside.map { CGFloat($0.originX+$0.mesh.minX) }.min() ?? 0)
        return CanvasRegion(x:left,y:top,width:max(3200,width+1600)-left,height:1800)
    }
    /// `tags`: each cluster's number is written in its tag square, and the picture is at most 768 px on its long side. `gaps` as for `region`:
    /// without them the text below an answer is drawn higher than it is, away from the ink beside it.
    @MainActor package static func image(snapshot:NoteSnapshot,selection:ByteSpan?,strokes:[DrawStroke],sketches:[(strokes:[DrawStroke],offset:SIMD2<Float>)] = [],region:CanvasRegion? = nil,tags:[StrokeCluster] = [],gaps:[Int:CGFloat] = [:],longest:CGFloat = 768,thin:Bool = false) async -> Data? {
        var page = DocumentLayout.page(note:snapshot) ?? DocumentPage(title:snapshot.title,text:"")
        page.imageGaps = gaps
        let region = region ?? Self.region(snapshot:snapshot,selection:selection,strokes:strokes,gaps:gaps)
        let crop = CGRect(x:region.x,y:region.y,width:region.width,height:region.height)
        let scale = tags.isEmpty ? min(0.4,1280/region.width) : min(1,longest/max(region.width,region.height))
        // Always the light page, whatever the app shows: the strokes below are drawn in the light palette.
        var rendered: CGImage?
        NSAppearance(named:.aqua)?.performAsCurrentDrawingAppearance {
            rendered = DocumentLayout.image(note:page,width:page.width,scale:scale,region:crop).cgImage(forProposedRect:nil,context:nil,hints:nil)
        }
        guard let cg = rendered else { return nil }
        return await Task.detached(priority:.utility) { raster(base:cg,strokes:strokes,sketches:sketches,crop:crop,scale:scale,tags:tags,thin:thin) }.value
    }
    /// The tagged picture of handwriting alone: its strokes on a light page, with nothing read and nothing on the main thread.
    static func ink(_ strokes:[DrawStroke],region:CanvasRegion,tags:[StrokeCluster],longest:CGFloat = 768,thin:Bool = false) async -> Data? {
        let crop = CGRect(x:region.x,y:region.y,width:region.width,height:region.height), scale = min(1,longest/max(region.width,region.height))
        return await Task.detached(priority:.userInitiated) { raster(base:nil,strokes:strokes,sketches:[],crop:crop,scale:scale,tags:tags,thin:thin) }.value
    }
    static func box(_ s: DrawStroke) -> CGRect {
        CGRect(x:CGFloat(s.originX+s.mesh.minX),y:CGFloat(s.originY+s.mesh.minY),width:CGFloat(s.mesh.maxX-s.mesh.minX),height:CGFloat(s.mesh.maxY-s.mesh.minY))
    }
    /// The part of the page a read of these new strokes shows: them, with what stands above and beside.
    static func around(_ strokes:[DrawStroke]) -> CanvasRegion {
        let all = strokes.reduce(CGRect.null) { $0.union(box($1)) }
        let top = max(0,all.minY-500), left = min(0,all.minX)
        return CanvasRegion(x:left,y:top,width:max(3200,all.maxX+100)-left,height:max(1800,all.maxY+500-top))
    }
    /// New handwriting alone on `paper` (or theme's light page), at most 768 px, for the first look at a pause. Off the main
    /// thread.
    static func writing(_ strokes:[DrawStroke],paper:Rgba?) async -> Data? {
        let all = strokes.reduce(CGRect.null) { $0.union(box($1)) }
        guard !all.isNull else { return nil }
        let crop = all.insetBy(dx:-24,dy:-24), scale = min(1,768/max(crop.width,crop.height))
        let page = PaperColours.page(false)
        let sheet = paper ?? Rgba(r:UInt8(truncatingIfNeeded:page >> 16),g:UInt8(truncatingIfNeeded:page >> 8),b:UInt8(truncatingIfNeeded:page),a:255)
        return await Task.detached(priority:.utility) { raster(base:nil,strokes:strokes,sketches:[],crop:crop,scale:scale,tags:[],paper:sheet) }.value
    }
    private static func raster(base:CGImage?,strokes:[DrawStroke],sketches:[(strokes:[DrawStroke],offset:SIMD2<Float>)],crop:CGRect,scale:CGFloat,tags:[StrokeCluster],paper:Rgba = Rgba(r:255,g:255,b:255,a:255),thin:Bool = false) -> Data? {
        // Ink is drawn as it looks on that paper.
        let dark = 3*Int(paper.r)+6*Int(paper.g)+Int(paper.b) < 1280
        let width = max(1,Int(crop.width*scale)), height = max(1,Int(crop.height*scale))
        guard let context = CGContext(data:nil,width:width,height:height,bitsPerComponent:8,bytesPerRow:0,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        if let base { context.draw(base,in:CGRect(x:0,y:0,width:width,height:height)) }
        else { context.setFillColor(CGColor(red:CGFloat(paper.r)/255,green:CGFloat(paper.g)/255,blue:CGFloat(paper.b)/255,alpha:1)); context.fill(CGRect(x:0,y:0,width:width,height:height)) }
        context.translateBy(x:0,y:CGFloat(height)); context.scaleBy(x:scale,y:-scale); context.translateBy(x:-crop.minX,y:-crop.minY)
        var triangles = 0
        func drawStroke(_ stroke: DrawStroke, shift: SIMD2<Float> = .zero) {
            let mesh = stroke.mesh, ox = stroke.originX + shift.x, oy = stroke.originY + shift.y
            guard crop.intersects(CGRect(x:CGFloat(mesh.minX+ox),y:CGFloat(mesh.minY+oy),width:CGFloat(mesh.maxX-mesh.minX),height:CGFloat(mesh.maxY-mesh.minY))) else { return }
            let colour = NotePalette.colour(stroke.colour,dark:dark,highlighter:stroke.highlighter)
            let ink = CGColor(red:CGFloat(colour.x),green:CGFloat(colour.y),blue:CGFloat(colour.z),alpha:CGFloat(colour.w))
            // A mesh is a few hundred triangles, far too many to fill for a crowded page: at this size a line of one width through
            // every point 1.5 px or more on looks the same. Past the triangle limit every stroke is such a line: none is left out.
            if thin || triangles + mesh.indices.count/12 > 200000, let samples = stroke.samples, let brush = stroke.brush, samples.count > 0 {
                let t = stroke.transform, least = 1.5/scale
                let line = CGMutablePath()
                var last = CGPoint.zero
                for i in 0..<samples.count {
                    let at = InkAffine.apply(t,samples.x[i],samples.y[i]), p = CGPoint(x:CGFloat(at.x+ox),y:CGFloat(at.y+oy))
                    if i == 0 { line.move(to:p) } else if i < samples.count-1, hypot(p.x-last.x,p.y-last.y) < least { continue }
                    line.addLine(to:p); last = p
                }
                context.setStrokeColor(ink); context.setLineWidth(CGFloat(defaultStrokeStyle(brush:brush).size) * CGFloat(abs(t.a*t.d - t.b*t.c).squareRoot()))
                context.setLineCap(.round); context.setLineJoin(.round); context.addPath(line); context.strokePath()
                return
            }
            let path = CGMutablePath()
            mesh.vertices.withUnsafeBytes { vertices in mesh.indices.withUnsafeBytes { indices in
                func point(_ offset:Int) -> CGPoint? {
                    let i = Int(UInt32(littleEndian:indices.loadUnaligned(fromByteOffset:offset,as:UInt32.self))) * 8
                    guard i+8 <= vertices.count else { return nil }
                    return CGPoint(x:CGFloat(Float(bitPattern:UInt32(littleEndian:vertices.loadUnaligned(fromByteOffset:i,as:UInt32.self)))+ox),y:CGFloat(Float(bitPattern:UInt32(littleEndian:vertices.loadUnaligned(fromByteOffset:i+4,as:UInt32.self)))+oy))
                }
                for offset in stride(from:0,to:indices.count-11,by:12) {
                    guard triangles < 200000, let a = point(offset), let b = point(offset+4), let c = point(offset+8) else { break }
                    path.move(to:a); path.addLine(to:b); path.addLine(to:c); path.closeSubpath(); triangles += 1
                }
            }}
            context.setFillColor(ink); context.addPath(path); context.fillPath()
        }
        for stroke in strokes { drawStroke(stroke) }
        for group in sketches { for stroke in group.strokes { drawStroke(stroke, shift: group.offset) } }
        // The numbers the model names clusters by: red, in their own squares, unlike the writing.
        for tag in tags {
            let box = CGRect(x:CGFloat(tag.tag.x),y:CGFloat(tag.tag.y),width:CGFloat(tag.tag.width),height:CGFloat(tag.tag.height))
            let red = CGColor(red:0.8,green:0.1,blue:0.1,alpha:1)
            context.setStrokeColor(red); context.setLineWidth(1.5); context.stroke(box)
            let line = CTLineCreateWithAttributedString(NSAttributedString(string:String(tag.number),attributes:[
                .font:CTFontCreateWithName("Helvetica-Bold" as CFString,box.height*0.72,nil), .foregroundColor:NSColor(cgColor:red)!]))
            let size = CTLineGetBoundsWithOptions(line,.useGlyphPathBounds)
            context.saveGState()
            context.translateBy(x:box.midX,y:box.midY); context.scaleBy(x:1,y:-1)
            context.textPosition = CGPoint(x:-size.midX,y:-size.midY); CTLineDraw(line,context)
            context.restoreGState()
        }
        guard let image = context.makeImage() else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data,UTType.png.identifier as CFString,1,nil) else { return nil }
        CGImageDestinationAddImage(destination,image,nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}
