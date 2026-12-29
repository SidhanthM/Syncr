import AppKit
import SyncrCore
import UniformTypeIdentifiers

/// What moves in and out of the library: documents and Markdown imported or exported, and the library folder itself.
@MainActor final class LibraryTransfer {
    private let model: LibraryModel
    private let workspace: Workspace
    private let notebook: NotebookController
    private let detail: NoteDetailView
    private unowned let window: NSWindow
    private let flush: (@escaping @MainActor (Bool) -> Void) -> Void
    private let fail: (Error) -> Void
    /// The library is another folder now (the phone link has to be told).
    var onFolderChanged: (() -> Void)?

    init(model: LibraryModel, workspace: Workspace, notebook: NotebookController, detail: NoteDetailView, window: NSWindow,
         flush: @escaping (@escaping @MainActor (Bool) -> Void) -> Void, fail: @escaping (Error) -> Void) {
        self.model = model; self.workspace = workspace; self.notebook = notebook; self.detail = detail
        self.window = window; self.flush = flush; self.fail = fail
    }

    // MARK: Markdown

    func importMarkdown() {
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        importMarkdown([url])
    }

    /// Settings' one Import: Syncr documents, and Markdown files or folders of them.
    func importFiles() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = DocumentFiles.contentTypes + [UTType(filenameExtension: "md")!]
        panel.canChooseDirectories = true; panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        let isDocument = { (url: URL) in DocumentFiles.contentTypes.contains { $0.preferredFilenameExtension == url.pathExtension.lowercased() } }
        importAndOpen(panel.urls.filter(isDocument))
        importMarkdown(panel.urls.filter { !isDocument($0) })
    }

    /// One after another; each says what it brought in.
    private func importMarkdown(_ urls: [URL]) {
        guard let url = urls.first else { return }
        notebook.importMarkdown(url) { [weak self] result in
            switch result {
            case .failure(let error): self?.fail(error)
            case .success(let mapped):
                if let entry = mapped.entries.first, let note = self?.model.notes.first(where: { $0.title == entry.title && $0.notebook == entry.notebook }) { self?.workspace.open(note.id) }
                SheetDialog.notice(over: self?.window, title: "Imported \(mapped.entries.count) Markdown notes",
                                   detail: mapped.skipped.isEmpty ? "Every file came in." : "Skipped:\n" + mapped.skipped.joined(separator: "\n"))
                self?.importMarkdown(Array(urls.dropFirst()))
            }
        }
    }

    func exportMarkdown() {
        guard let id = workspace.active else { return }
        let panel = NSSavePanel(); panel.allowedContentTypes = [UTType(filenameExtension: "md")!]
        panel.nameFieldStringValue = workspace.title(of: id) + ".md"
        guard panel.runModal() == .OK, let file = panel.url else { return }
        notebook.exportMarkdown(note: id, to: file) { [weak self] result in if case .failure(let error) = result { self?.fail(error) } }
    }

    // MARK: Documents

    func importNote() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = DocumentFiles.contentTypes
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        importAndOpen(panel.urls)
    }

    /// Imports each file, opening the last one. Finder's Open, a drop and the Import panel all come here.
    func importAndOpen(_ urls: [URL]) {
        for url in urls { importAndOpen(url) }
    }

    func importAndOpen(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        model.importCopy(from: url) { [weak self] result in
            if scoped { url.stopAccessingSecurityScopedResource() }
            guard let self else { return }
            switch result {
            case .failure(let error): self.fail(error)
            case .success(let added):
                self.workspace.libraryChanged()
                if self.workspace.active == added.id { self.model.openAsync(id: added.id); self.detail.resetViewport() }
                else { self.workspace.open(added.id) }
            }
        }
    }

    /// File > Export a Copy…: the open document as a standalone file (`<Title>.snote` or `.scanvas`). The library is not
    /// touched.
    func exportCopy() {
        guard let id = workspace.active, let summary = workspace.note(id) else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = DocumentFiles.contentTypes.filter { $0.preferredFilenameExtension == documentExtension(kind: summary.kind) }
        panel.nameFieldStringValue = documentFileName(title: summary.title, kind: summary.kind)
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        flush { [weak self] ok in
            guard let self, ok else { return }
            // The panel already asked about replacing; the core never overwrites, so export beside it and swap.
            let staged = destination.deletingLastPathComponent().appendingPathComponent(".syncr-export-\(UUID().uuidString)")
            self.model.exportCopy(id: id, to: staged) { [weak self] result in
                switch result {
                case .failure(let error): try? FileManager.default.removeItem(at: staged); self?.fail(error)
                case .success:
                    do {
                        if FileManager.default.fileExists(atPath: destination.path) { _ = try FileManager.default.replaceItemAt(destination, withItemAt: staged) }
                        else { try FileManager.default.moveItem(at: staged, to: destination) }
                    } catch { try? FileManager.default.removeItem(at: staged); self?.fail(error) }
                }
            }
        }
    }

    // MARK: Folder

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Use Folder"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        flush { [weak self] ok in
            guard let self, ok else { return }
            self.workspace.saveSession()
            self.model.setFolder(url)
            self.notebook.resetForFolder()
            self.detail.documentEditor.slashCommands = self.notebook.slashCommands
            self.onFolderChanged?()
            self.workspace.restoreSession()
            if self.workspace.active == nil { self.model.clearDrawing() }
            if let error = self.model.error { self.fail(NSError(domain: "Syncr", code: 1, userInfo: [NSLocalizedDescriptionKey: error])) }
        }
    }
}
