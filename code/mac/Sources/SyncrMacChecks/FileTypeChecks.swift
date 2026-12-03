import AppKit
import Foundation
import SyncrCore
import SyncrMacKit

/// File types: notes are `.snote`, canvases `.scanvas`; anything else in the library folder is ignored and left alone.
/// Only temporary folders are used; the owner's `~/Documents/Syncr` is never touched.
@MainActor func fileTypeChecks() throws {
    let fm = FileManager.default
    let temp = fm.temporaryDirectory.appendingPathComponent("syncr-filetypes-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: temp) }
    try fm.createDirectory(at: temp, withIntermediateDirectories: true)
    func bring(_ model: LibraryModel, _ url: URL) throws -> NoteSummary {
        do { return try model.importCopy(from: url) } catch { throw CheckFailure(description: "import of \(url.lastPathComponent) failed: \(error)") }
    }

    // 1. New documents are named by kind; a retired `.syncr` file in the folder is neither listed, imported nor touched.
    let seedSource = try openLibrary(rootPath: temp.appendingPathComponent("seed").path)
    let retiredId = newId()
    _ = try seedSource.createNote(request: CreateNoteRequest(operationId: newId(), noteId: retiredId, firstSheetId: newId(), title: "Retired", notebook: nil, kind: .note))
    let folder = temp.appendingPathComponent("library")
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    let retired = folder.appendingPathComponent("\(retiredId).syncr")
    let seedHandle = try seedSource.openNote(noteId: retiredId)
    _ = try seedHandle.exportCopy(destinationPath: retired.path); try seedHandle.closeNote()
    let retiredBytes = try Data(contentsOf: retired)
    let model = LibraryModel(folder: folder)
    try check(model.error == nil && model.notes.isEmpty, "a .syncr file is not listed")
    let note = try model.createNote(title: "Fresh note", notebook: nil)
    let canvas = try model.createCanvas(title: "Fresh canvas", notebook: nil)
    try check(fm.fileExists(atPath: folder.appendingPathComponent("\(note).snote").path) && fm.fileExists(atPath: folder.appendingPathComponent("\(canvas).scanvas").path), "new documents are named by kind")
    try expectError({ _ = try model.importCopy(from: retired) }, "a .syncr file is not imported")
    try check(try Data(contentsOf: retired) == retiredBytes, "the .syncr file is left byte for byte")

    // 2. Import by the kind inside, whatever the extension; each lands under its kind's name.
    let source = try openLibrary(rootPath: temp.appendingPathComponent("source").path)
    func makeCopy(kind: NoteKind, title: String, as name: String) throws -> (id: String, url: URL) {
        let id = newId(), op = newId()
        _ = try source.createNote(request: CreateNoteRequest(operationId: op, noteId: id, firstSheetId: newId(), title: title, notebook: nil, kind: kind))
        let handle = try source.openNote(noteId: id)
        let url = temp.appendingPathComponent(name)
        _ = try handle.exportCopy(destinationPath: url.path); try handle.closeNote()
        return (id, url)
    }
    let importFolder = temp.appendingPathComponent("imports")
    let target = LibraryModel(folder: importFolder)
    let cases: [(NoteKind, String, String, String)] = [
        (.note, "Physics", "a.snote", "snote"), (.canvas, "Ideas", "b.scanvas", "scanvas"),
        (.canvas, "Mislabelled canvas", "c.snote", "scanvas"), (.note, "Mislabelled note", "d.scanvas", "snote")]
    for (kind, title, name, expected) in cases {
        let made = try makeCopy(kind: kind, title: title, as: name)
        let added = try bring(target, made.url)
        try check(added.id == made.id && added.kind == kind, "\(name) imports as its own kind")
        try check(fm.fileExists(atPath: importFolder.appendingPathComponent("\(made.id).\(expected)").path), "\(name) lands as .\(expected)")
        try check(try Data(contentsOf: made.url).count > 0, "the source file is left alone")
    }
    try check(target.notes.count == 4, "four documents imported")
    try expectError({ _ = try target.importCopy(from: temp.appendingPathComponent("nothing.snote")) }, "a missing file is refused")
    let junk = temp.appendingPathComponent("junk.scanvas"); try Data("not a database".utf8).write(to: junk)
    try expectError({ _ = try target.importCopy(from: junk) }, "a damaged file is refused")
    let wrong = temp.appendingPathComponent("picture.png"); try Data([1, 2, 3]).write(to: wrong)
    try expectError({ _ = try target.importCopy(from: wrong) }, "other file types are refused")

    // 3. Export a Copy: the core's own export, named by the core's rule, readable as an import elsewhere.
    let exported = temp.appendingPathComponent("Ideas.scanvas")
    let first = target.notes.first { $0.title == "Ideas" }!
    var failure: Error?; var finished = false
    target.exportCopy(id: first.id, to: exported) { result in if case .failure(let error) = result { failure = error }; finished = true }
    let deadline = Date().addingTimeInterval(10)
    while !finished && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    try check(finished && failure == nil, "export a copy finishes")
    let elsewhere = LibraryModel(folder: temp.appendingPathComponent("elsewhere"))
    try check(try bring(elsewhere, exported).id == first.id, "an exported copy imports elsewhere")
    try check(documentFileName(title: "Ideas", kind: .canvas) == "Ideas.scanvas" && documentFileName(title: "a/b", kind: .note) == "a b.snote", "the core names exports")

    // 4. One id under both extensions: the note file is the one the Mac looks at first, none is deleted.
    let twins = temp.appendingPathComponent("twins"); try fm.createDirectory(at: twins, withIntermediateDirectories: true)
    for ext in ["scanvas", "snote"] { try Data([1]).write(to: twins.appendingPathComponent("X.\(ext)")) }
    try check(DocumentFiles.existingFile(id: "X", in: twins)?.pathExtension == "snote", "the note file wins")
    try check(DocumentFiles.file(id: "Y", kind: .canvas, in: twins).lastPathComponent == "Y.scanvas", "a new id is named by kind")

    // 5. The sidebar knows each row's kind; drops carry only document files; Info.plist declares the types.
    let workspace = Workspace(model: target)
    let kinds = Dictionary(uniqueKeysWithValues: workspace.sidebar.flatMap(\.notes).map { ($0.title, $0.kind) })
    try check(kinds["Physics"] == .note && kinds["Ideas"] == .canvas, "sidebar rows carry the document kind")
    let board = NSPasteboard(name: NSPasteboard.Name("syncr.filetypes.\(UUID().uuidString)"))
    board.clearContents()
    board.writeObjects([URL(fileURLWithPath: "/tmp/a.snote") as NSURL, URL(fileURLWithPath: "/tmp/b.png") as NSURL, URL(fileURLWithPath: "/tmp/c.SCANVAS") as NSURL, URL(fileURLWithPath: "/tmp/d.syncr") as NSURL])
    try check(DocumentFiles.urls(in: board).map(\.lastPathComponent) == ["a.snote", "c.SCANVAS"], "a drop keeps only note and canvas files")
    let plist = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Info.plist").standardizedFileURL
    let info = try PropertyListSerialization.propertyList(from: Data(contentsOf: plist), format: nil) as? [String: Any] ?? [:]
    let exportedTypes = info["UTExportedTypeDeclarations"] as? [[String: Any]] ?? []
    let tags = exportedTypes.reduce(into: [String: String]()) { found, type in
        let spec = type["UTTypeTagSpecification"] as? [String: Any]
        found[type["UTTypeIdentifier"] as? String ?? ""] = (spec?["public.filename-extension"] as? [String])?.first
    }
    try check(tags == ["dev.syncr.note": "snote", "dev.syncr.canvas": "scanvas"], "Info.plist exports the two types")
    let handled = (info["CFBundleDocumentTypes"] as? [[String: Any]] ?? []).flatMap { $0["LSItemContentTypes"] as? [String] ?? [] }
    try check(Set(handled) == Set(DocumentFiles.typeIdentifiers), "Info.plist opens the two types")
}
