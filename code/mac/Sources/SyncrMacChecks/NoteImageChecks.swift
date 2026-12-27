import AppKit
import CryptoKit
import SyncrMacKit

@MainActor func noteImageChecks() throws {
    let canvas = NSImage(size: CGSize(width: 3000,height: 1000), flipped: false) { rect in NSColor.systemBlue.setFill(); rect.fill(); return true }
    let source = NSBitmapImageRep(data: canvas.tiffRepresentation!)!.representation(using: .png, properties: [:])!
    let originalHash = Data(SHA256.hash(data: source))
    let image = try NoteImages.prepare(source)
    try check(image.width == 2400 && image.height == 800 && image.data.count <= NoteImages.maximumBytes, "image long side and bytes bounded")
    let small = try NoteImages.prepare(image.data, longSide: 1280)
    try check(small.width == 1280 && small.height <= 1280, "provider copy scaled independently")
    try check(Data(SHA256.hash(data: source)) == originalHash && source != image.data, "conversion leaves original bytes untouched")
    do { _ = try NoteImages.prepare(Data("not an image".utf8)); throw CheckFailure(description: "invalid image accepted") } catch is NoteImages.ImageError {}
    print("Image surface: OK (2400px/8MB import, 1280px provider copy, invalid bytes)")
}
