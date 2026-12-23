import AppKit
import ImageIO
import UniformTypeIdentifiers

package struct PreparedNoteImage: Sendable {
    package let data: Data
    package let width: Int
    package let height: Int
    let mime: String
}

package enum NoteImages {
    package static let maximumBytes = 8 * 1024 * 1024
    /// ImageIO decodes only a bounded thumbnail, applies orientation, and strips metadata.
    /// Kept separate from storage so importing never needs a main-thread core call.
    package static func prepare(_ data: Data, longSide: Int = 2400) throws -> PreparedNoteImage {
        guard data.count <= 64 * 1024 * 1024,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source) as String?,
              [UTType.png.identifier, UTType.jpeg.identifier, UTType.heic.identifier, UTType.heif.identifier, UTType.tiff.identifier].contains(type),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: min(2400, max(1, longSide)),
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else { throw ImageError.invalid }
        func encode(_ type: UTType, quality: Double?) -> Data? {
            let result = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(result, type.identifier as CFString, 1, nil) else { return nil }
            let options: CFDictionary? = quality.map { [kCGImageDestinationLossyCompressionQuality: $0] as CFDictionary }
            CGImageDestinationAddImage(destination, image, options)
            return CGImageDestinationFinalize(destination) ? result as Data : nil
        }
        if let png = encode(.png, quality: nil), png.count <= maximumBytes {
            return PreparedNoteImage(data: png, width: image.width, height: image.height, mime: "image/png")
        }
        for quality in [0.9, 0.75, 0.55] {
            if let jpeg = encode(.jpeg, quality: quality), jpeg.count <= maximumBytes {
                return PreparedNoteImage(data: jpeg, width: image.width, height: image.height, mime: "image/jpeg")
            }
        }
        throw ImageError.tooLarge
    }
    package enum ImageError: LocalizedError {
        case invalid, tooLarge
        package var errorDescription: String? { self == .invalid ? "This picture cannot be read. Use a PNG, JPEG or HEIC." : "This picture is too large, even made smaller. Crop it, then try again." }
    }
    /// The picture on a pasteboard, if it is one the user means: an image file, else the picture itself, but not when words came with it
    /// (cells copied from a spreadsheet carry both). A web address beside it is only where the picture is from (Safari's Copy Image).
    @MainActor package static func pasted(_ board: NSPasteboard) -> Data? {
        if let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           let url = urls.first, let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentTypeKey]),
           values.contentType?.conforms(to: .image) == true, let size = values.fileSize, size <= 64 * 1024 * 1024 {
            return try? Data(contentsOf: url, options: .mappedIfSafe)
        }
        let words = board.string(forType: .string) ?? ""
        let source = board.availableType(from: [.URL]) != nil && !words.contains(where: \.isWhitespace) && URL(string: words)?.scheme != nil
        if !words.isEmpty, !source { return nil }
        for type in [NSPasteboard.PasteboardType.png, .tiff, NSPasteboard.PasteboardType(UTType.jpeg.identifier), NSPasteboard.PasteboardType(UTType.heic.identifier)] {
            if let data = board.data(forType: type) { return data }
        }
        return nil
    }
}
