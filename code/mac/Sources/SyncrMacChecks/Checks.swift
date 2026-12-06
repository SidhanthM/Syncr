import AppKit
import Foundation
import Metal
import SyncrCore
import SyncrCheckKit
import SyncrMacKit

struct CheckFailure: Error, CustomStringConvertible {
    let description: String
}
func check(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    if try !condition() { throw CheckFailure(description: message) }
}
func expectError(_ action: () throws -> Void, _ message: String) throws {
    do { try action() } catch { return }
    throw CheckFailure(description: message)
}

/// Runs `work` on the note through `editNote` and waits for the snapshot it leaves.
@MainActor func editAndWait(_ model: LibraryModel, _ id: String, _ work: @escaping @Sendable (Note) throws -> Void) throws -> NoteSnapshot {
    var result: Result<NoteSnapshot, Error>?
    model.editNote(id: id, work: work) { result = $0 }
    try spinMainLoop("note edit", timeout: 15) { result != nil }
    return try result!.get()
}
/// The note's snapshot as the library reads it, waited for.
@MainActor func storedSnapshot(_ model: LibraryModel, _ id: String) throws -> NoteSnapshot {
    var result: Result<NoteSnapshot, Error>?
    model.readSnapshot(id: id) { result = $0 }
    try spinMainLoop("snapshot", timeout: 15) { result != nil }
    return try result!.get()
}

/// A shared vector file, by its path under `code/shared/`, as its top-level object.
func sharedJSON(_ path: String) throws -> [String: Any] {
    let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../shared/\(path)").standardizedFileURL
    return try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
}
/// A vector's number as the core's `Float`.
func jsonFloat(_ any: Any?) -> Float { Float((any as! NSNumber).doubleValue) }

/// An offscreen target the renderer draws into and the checks read back.
func offscreenTexture(_ device: MTLDevice, _ width: Int, _ height: Int) throws -> MTLTexture {
    let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
    desc.usage = [.renderTarget, .shaderRead]; desc.storageMode = .shared
    guard let texture = device.makeTexture(descriptor: desc) else { throw CheckFailure(description: "Metal texture unavailable") }
    return texture
}
/// One BGRA pixel of an offscreen target.
func texturePixel(_ texture: MTLTexture, _ x: Int, _ y: Int) -> [UInt8] {
    var bytes = [UInt8](repeating: 0, count: 4)
    texture.getBytes(&bytes, bytesPerRow: 4, from: MTLRegionMake2D(x, y, 1, 1), mipmapLevel: 0)
    return bytes
}

@MainActor func importCopiesLeaveSourcesAlone() throws {
    let fm = FileManager.default
    let temp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: temp) }
    let source = try openLibrary(rootPath: temp.appendingPathComponent("source").path)
    let sources = try ["First", "Second"].map { title -> URL in
        let id = newId()
        _ = try source.createNote(request: CreateNoteRequest(operationId: newId(), noteId: id, firstSheetId: newId(), title: title, notebook: nil, kind: .note))
        let note = try source.openNote(noteId: id)
        let file = temp.appendingPathComponent("\(title).snote")
        _ = try note.exportCopy(destinationPath: file.path); try note.closeNote()
        return file
    }
    let original = try sources.map { try Data(contentsOf: $0) }
    let folder = temp.appendingPathComponent("Mac")
    let model = LibraryModel(folder: folder)
    try check(model.error == nil, "open library")
    for file in sources {
        let added = try model.importCopy(from: file)
        try model.open(id: added.id)
        try check(model.drawing?.title == added.title, "imported title")
    }
    try check(model.notes.count == 2, "indexed notes")
    try check(try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).filter(DocumentFiles.isDocument).count == 2, "two local copies")
    // The same copy again is merged into the note the Mac holds (link v1): every operation is a duplicate, nothing changes.
    let beforeAgain = model.notes.map { "\($0.id)@\($0.localSequence)" }
    _ = try model.importCopy(from: sources[0])
    try check(model.notes.map { "\($0.id)@\($0.localSequence)" } == beforeAgain, "importing the same copy again merges to no change")
    let bad = temp.appendingPathComponent("bad.snote")
    try Data([0, 1, 2]).write(to: bad)
    try expectError({ _ = try model.importCopy(from: bad) }, "invalid import must fail")
    try check(model.notes.count == 2, "failed imports did not add notes")
    // A file under a note's name that the library cannot read is never replaced by a copy of that note.
    let other = LibraryModel(folder: temp.appendingPathComponent("held"))
    let held = temp.appendingPathComponent("held/\(model.notes[0].id).snote"), unreadable = Data([9, 9, 9])
    try unreadable.write(to: held)
    for file in sources { _ = try? other.importCopy(from: file) }
    try check(try Data(contentsOf: held) == unreadable, "an unreadable file is left byte for byte")
    try check(try sources.map { try Data(contentsOf: $0) } == original, "sources unchanged")
}

func viewportAndOffscreenMeshPixels() throws {
    try check(canvasSize().width == 4800, "canvas width")
    try check(canvasSize().viewHeight == 3000, "canvas view height")
    var viewport = Viewport(left: 9000, top: 500, zoom: 2)
    let short = NoteGeometry(pages: [NoteGeometry.Page(sheetId: "s", rect: CGRect(x: 0, y: 0, width: 4800, height: 600), row: 0, autoHeight: true)])
    viewport.clamp(pixels: CGSize(width: 480, height: 300), geometry: short, scrollBottom: 400)
    // A bare page: sideways the view goes one view past the page, down to the lowest content.
    try check(viewport.left == 4800 && viewport.top == 400, "viewport clamp")
    var free = Viewport(left: 9000, top: -500, zoom: 2)
    free.clamp(pixels: CGSize(width: 480, height: 300), geometry: .canvas, scrollBottom: 400)
    try check(free.left == 9000 && free.top == -500, "a canvas has no edge to clamp to")
    let original = Viewport(left: 500, top: 300, zoom: 2)
    let anchor = SIMD2<Float>(0.25, 0.75)
    let pixels = CGSize(width: 480, height: 300)
    let before = original.visibleSize(pixels)
    let enlarged = original.zoomed(to: 4, around: anchor, pixels: pixels)
    let after = enlarged.visibleSize(pixels)
    try check(abs((original.left + anchor.x * before.x) - (enlarged.left + anchor.x * after.x)) < 0.01 &&
              abs((original.top + anchor.y * before.y) - (enlarged.top + anchor.y * after.y)) < 0.01,
              "pinch keeps its anchor stationary")
    try check(original.zoomed(to: 0, around: anchor, pixels: pixels).zoom == 1 &&
              original.zoomed(to: 100, around: anchor, pixels: pixels).zoom == 8,
              "pinch respects zoom limits")
    guard let device = MTLCreateSystemDefaultDevice() else { throw CheckFailure(description: "Metal device unavailable") }
    let renderer = try MeshRenderer(device: device)
    let texture = try offscreenTexture(device, 480, 300)
    let samples = try encodeSamples(channels: SampleChannels(x: [100], y: [100],
                             pressure: [0.5], elapsedMs: [0], tilt: nil, orientation: nil))
    let brush = Brush(family: .pen, size: .large, colour: .red)
    let mesh = try tessellateStroke(samples: samples, style: defaultStrokeStyle(brush: brush),
                                   transform: Affine(a: 1, b: 0, c: 0, d: 1, tx: 0, ty: 0))
    func pixel(_ x: Int, _ y: Int) -> [UInt8] { texturePixel(texture, x, y) }
    let drawing = Drawing(title: "Pixel", strokes: [DrawStroke(mesh: mesh, originX: 0,
                       originY: 0, colour: .red, highlighter: false)], lowestInk: mesh.maxY)
    try renderer.render(drawing, viewport: Viewport(zoom: 8), dark: false, target: texture)
    try check(pixel(80, 80)[2] > pixel(80, 80)[0], "light stroke is red")
    try check(pixel(0, 0)[2] > pixel(80, 80)[2], "light paper differs from stroke")
    let shifted = Drawing(title: "Shifted", strokes: [DrawStroke(mesh: mesh, originX: 0,
                         originY: 3200, colour: .red, highlighter: false)], lowestInk: 3300)
    try renderer.render(shifted, viewport: Viewport(left: 0, top: 3200, zoom: 8), dark: true, target: texture)
    try check(pixel(80, 80)[2] > pixel(0, 0)[2], "shifted stroke on dark paper")
    try check(pixel(100, 100) == pixel(0, 0), "no unshifted stroke")
}

@main struct Checks {
    @MainActor static func main() {
        let isolatedSettings = FileManager.default.temporaryDirectory.appendingPathComponent("syncr-checks-presentation-\(UUID().uuidString)")
        setenv("SYNCR_MAC_SETTINGS_FOLDER", isolatedSettings.path, 1)
        _ = NSApplication.shared
        let status = run(Array(CommandLine.arguments.dropFirst()))
        try? FileManager.default.removeItem(at: isolatedSettings)
        exit(status)
    }
    /// The checks the arguments ask for (`Registry.swift`; none: the full run, `--list`: their names), or one of four tools that
    /// check nothing: `--pairing-shots <folder>`, `--sheet-shots <folder>`, `--fixed-pages-shots <folder>` and `--dry-bench`.
    @MainActor private static func run(_ arguments: [String]) -> Int32 {
        do {
            if arguments.count == 2, arguments[0] == "--pairing-shots" { try pairingScreenshots(into: URL(fileURLWithPath: arguments[1])); return 0 }
            if arguments.count == 2, arguments[0] == "--sheet-shots" { try sheetScreenshots(into: URL(fileURLWithPath: arguments[1])); return 0 }
            if arguments.count == 2, arguments[0] == "--fixed-pages-shots" { try fixedPagesScreenshots(into: URL(fileURLWithPath: arguments[1])); return 0 }
            if arguments == ["--dry-bench"] { try dryCacheBench(); return 0 }
        } catch {
            fputs("\(arguments[0]) failed: \(error)\n", stderr)
            return 1
        }
        return Check.runAll(allChecks, title: "Mac viewer checks", arguments: arguments)
    }
}
