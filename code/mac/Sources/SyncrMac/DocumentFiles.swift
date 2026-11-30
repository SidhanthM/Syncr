import AppKit
import SyncrCore
import UniformTypeIdentifiers

/// The three document file types. The core names them (`documentExtension`, `documentFileName`); this is
/// what the Mac needs to recognise them in panels, drops and Finder. An extension is only a hint: the kind
/// inside the file decides what a document is.
package enum DocumentFiles {
    /// New note, new canvas, and everything written before file types existed (kept in place, never renamed).
    static let extensions = ["snote", "scanvas", "syncr"]
    package static let typeIdentifiers = ["dev.syncr.note", "dev.syncr.canvas", "dev.syncr.document"]

    package static func isDocument(_ url: URL) -> Bool { extensions.contains(url.pathExtension.lowercased()) }

    /// What the Import panel offers. The extensions are listed as well as the declared types so the panel still
    /// works when the app runs outside its bundle (no Info.plist, nothing registered).
    static var contentTypes: [UTType] {
        typeIdentifiers.compactMap { UTType($0) } + extensions.compactMap { UTType(filenameExtension: $0) }
    }

    /// Document files a drag or paste carries.
    package static func urls(in pasteboard: NSPasteboard) -> [URL] {
        let found = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        return (found ?? []).filter(isDocument)
    }

    /// The file that holds document `id` in `folder`, under any of the three extensions (the legacy one first), or
    /// nil. Core uses the same order.
    package nonisolated static func existingFile(id: String, in folder: URL) -> URL? {
        ["syncr", "snote", "scanvas"].map { folder.appendingPathComponent("\(id).\($0)") }
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// Where document `id` lives, or would live if it were new: its existing file, else its kind's extension.
    package nonisolated static func file(id: String, kind: NoteKind, in folder: URL) -> URL {
        existingFile(id: id, in: folder) ?? folder.appendingPathComponent("\(id).\(documentExtension(kind: kind))")
    }
}

/// The window's root view: dropping document files anywhere on it (sidebar, canvas, status bar) imports them.
/// The text editor, which takes its own drops, forwards document files here through `onDocuments`.
final class DocumentDropView: NSView {
    var onDrop: (([URL]) -> Void)?
    override init(frame: NSRect) { super.init(frame: frame); registerForDraggedTypes([.fileURL]) }
    required init?(coder: NSCoder) { fatalError() }
    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        DocumentFiles.urls(in: sender.draggingPasteboard).isEmpty ? [] : .copy
    }
    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let urls = DocumentFiles.urls(in: sender.draggingPasteboard)
        guard !urls.isEmpty, let onDrop else { return false }
        onDrop(urls)
        return true
    }
}
