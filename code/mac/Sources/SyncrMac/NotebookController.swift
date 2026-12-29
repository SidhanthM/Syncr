import AppKit
import SyncrCore

/// Core adapter and derived notebook data. TextKit buffers are main-confined; only LibraryModel's
/// serial worker opens notes. Neither this adapter nor the editor runs on live ink's ingest queue.
@MainActor package final class NotebookController {
    let model: LibraryModel
    let workspace: Workspace
    private var sessions: [String: TextSession] = [:]
    private var blockIDs: [String: String] = [:]
    private lazy var indexUpdater = NotebookIndexUpdater(source: { [model] in
        .init(folder: model.folder, notes: model.notes.map {
            .init(id: $0.id, sequence: $0.localSequence, title: $0.title, writable: model.isWritable($0.id))
        })
    }, read: { [weak self] id, done in
        guard let self else { done(.failure(ViewerError.unavailable)); return }
        model.readSnapshot(id: id) { result in
            done(result.map { snapshot in
                IndexedNote(id: id, title: snapshot.title,
                            text: snapshot.textBlocks.first { $0.role == .document && !$0.tombstone }?.text ?? "", writable: true)
            })
        }
    }, publish: { [weak self] entries in
        guard let self else { return }
        model.notebookIndex = NotebookIndex(notes: entries); onChange?()
    })
    var onChange: (() -> Void)?
    var onState: ((String) -> Void)?
    package var onHistory: (() -> Void)?
    package var onError: ((Error) -> Void)?
    /// The library's own commands from `.mac/slash.json`; the built-ins live in `SlashCatalog`.
    private(set) var slashCommands: [SlashCommand] = []

    package init(model: LibraryModel, workspace: Workspace) {
        self.model = model; self.workspace = workspace
        loadSlashCommands()
    }
    func resetForFolder() {
        sessions = [:]; blockIDs = [:]; indexUpdater.reset(); model.notebookIndex = NotebookIndex()
        loadSlashCommands(); refreshIndex(force: true)
    }
    private func loadSlashCommands() {
        slashCommands = []
        if let data = model.readState("slash.json"), let value = try? JSONDecoder().decode([SlashCommand].self, from: data) { slashCommands = value }
    }
    private func key(_ note: String, _ block: TextBlockView?) -> String { note + ":" + (block?.role == .free ? block!.id : "document") }
    package func document(note: String, block: TextBlockView? = nil) -> TextSession {
        var key = key(note, block)
        if let block { blockIDs[key] = block.id }
        if let existing = sessions[key] {
            if let block { existing.adopt(block.text) }
            return existing
        }
        let session = TextSession(text: block?.text ?? "", writable: model.isWritable(note))
        sessions[key] = session
        session.onState = { [weak self] in self?.onState?(note) }
        session.save = { [weak self] value, done in
            guard let self else { done(.failure(ViewerError.unavailable)); return }
            let wantedBlock = self.blockIDs[key], free = block?.role == .free
            // What the buffer last agreed with. The stored text can have moved on (a sync merged), so the edit is rebased onto it.
            let agreed = self.sessions[key]?.savedText ?? ""
            // The phone lays the document in the block's width less 200: this is the Mac's column, no wider than the phone's
            // one-page column.
            let wide = min(referenceCanvas.width, Float((DocumentLayout.columnWidth() + 200).rounded()))
            let made = WorkerBox<[String]>([])
            let movedTo = WorkerBox<String?>(nil)
            self.model.editNote(id: note, work: { handle in
                var snapshot = try handle.snapshot()
                var mark: TextBlockView?
                if let wantedBlock { mark = snapshot.textBlocks.first { $0.id == wantedBlock && !$0.tombstone } }
                else { mark = snapshot.textBlocks.first { $0.role == .document && !$0.tombstone } }
                if mark == nil, free {
                    // The box was deleted elsewhere while it was typed in: the words go into a new one where it was.
                    guard let gone = snapshot.textBlocks.first(where: { $0.id == wantedBlock }),
                          let sheet = snapshot.sheets.first(where: { $0.id == gone.sheetId }) ?? snapshot.sheets.first else { throw ViewerError.unknownSheet }
                    guard !value.isEmpty else { return }
                    let id = newId(), operation = newId()
                    _ = try handle.submit(command: Command(operationId: operation, dependencies: [sheet.creationOperationId], body: .marks(mutations: [
                        .addText(markId: id, sheetId: sheet.id, role: .free, originX: gone.originX + Float(gone.transform.tx), originY: gone.originY + Float(gone.transform.ty),
                                 width: gone.width, text: value, style: gone.style)
                    ])))
                    made.set([operation]); movedTo.set(id)
                    return
                }
                if mark == nil {
                    // Empty virtual document becomes a real block only at its first saved edit.
                    guard let sheet = snapshot.sheets.first else { throw ViewerError.unknownSheet }
                    let id = newId()
                    _ = try handle.submit(command: Command(operationId: newId(), dependencies: [sheet.creationOperationId], body: .marks(mutations: [
                        .addText(markId: id, sheetId: sheet.id, role: .document, originX: 0, originY: 0, width: wide, text: "", style: TextStyle(size: .medium, colour: .ink))
                    ])))
                    snapshot = try handle.snapshot(); mark = snapshot.textBlocks.first { $0.id == id }
                }
                guard let mark else { throw ViewerError.unavailable }
                if let splice = TextSplice.rebased(base: agreed, edited: value, onto: mark.text) {
                    let command = Self.command(mark.head, .spliceText(markId: mark.id, base: Self.base(mark.head), offset: UInt32(splice.offset), delete: UInt32(splice.delete), insert: splice.insert))
                    made.set([command.operationId])
                    _ = try handle.submit(command: command)
                    // The width travels only with a text edit made here: the edit moved the block's head already, while a
                    // width alone would make sync reject an unmerged phone edit.
                    if !free, abs(mark.width - wide) > 0.5, let head = try handle.snapshot().textBlocks.first(where: { $0.id == mark.id })?.head {
                        let resize = Self.command(head, .setTextWidth(markId: mark.id, base: Self.base(head), width: wide))
                        _ = try handle.submit(command: resize)
                        made.set([command.operationId, resize.operationId])
                    }
                }
            }, completion: { [weak self] result in
                switch result {
                case .success(let snapshot):
                    // The session goes on in the new box, before the page shows it, so its editor and caret stay.
                    if let self, let id = movedTo.get() {
                        let next = note + ":" + id
                        self.sessions[next] = self.sessions.removeValue(forKey: key); self.blockIDs[next] = id; key = next
                        self.sessions[key]?.startOver()
                    }
                    self?.groupHistory(made.get())
                    for id in made.get() { self?.sessions[key]?.recordCommit(id) }
                    self?.model.publishText(snapshot); self?.refreshIndex()
                    done(.success(()))
                    // A merge can leave the stored text different from what was typed; the buffer takes it once it is not being typed in.
                    if let self, let stored = snapshot.textBlocks.first(where: { block in !block.tombstone && (wantedBlock.map { wanted in block.id == wanted } ?? (block.role == .document)) }) {
                        self.sessions[key]?.adopt(stored.text)
                    }
                case .failure(let error): done(.failure(error))
                }
            })
        }
        session.undo = { [weak self] redo, group, done in self?.history(note: note, redo: redo, group: group, done: done) }
        return session
    }
    package nonisolated static func base(_ head: EntityHead) -> Base { head.confirmedRevision.map { .confirmed(revision: $0) } ?? .operation(operationId: head.operationId) }
    package nonisolated static func command(_ head: EntityHead, _ mutation: MarkMutation) -> Command {
        Command(operationId: newId(), dependencies: [head.operationId], body: .marks(mutations: [mutation]))
    }
    func status(note: String) -> String {
        let values = sessions.filter { $0.key.hasPrefix(note + ":") }.map(\.value)
        return values.first(where: { $0.failure != nil })?.status ?? (values.contains(where: \.saving) ? "Saving…" : values.contains(where: \.dirty) ? "Unsaved" : "Saved")
    }
    /// Before judging a phone delete of a note on screen or with unsaved writing: waits for pen lift and saves what was typed
    /// or drawn, so newer writing keeps the note. False when it cannot be saved.
    package func settle(_ id: String, penDown: () -> Bool, flushShown: () -> Void) async -> Bool {
        while workspace.active == id || status(note: id) != "Saved" {
            if penDown() { try? await Task.sleep(for: .milliseconds(50)); continue }
            flushShown()
            guard await withCheckedContinuation({ done in flushAll { done.resume(returning: $0) } }) else { return false }
            await withCheckedContinuation { done in model.drainNotebookWork { done.resume() } }
            if !penDown(), status(note: id) == "Saved" { break }
        }
        // A key struck while this waited: on the worker before the judgement, which waits for the worker.
        if workspace.active == id { flushShown() }
        return true
    }
    func flushAll(done: (@MainActor (Bool) -> Void)? = nil) {
        let values = Array(sessions.values)
        guard !values.isEmpty else { done?(true); return }
        var left = values.count, ok = true
        for session in values { session.flush { success in ok = ok && success; left -= 1; if left == 0 { done?(ok) } } }
    }
    /// Operations submitted together as one gesture (a paste of moved ink is two commands), each mapped to the whole set.
    private var gestures: [String: Set<String>] = [:]
    /// Makes `operations` one undo (and redo) step.
    package func groupHistory(_ operations: [String]) {
        let set = Set(operations)
        guard set.count > 1 else { return }
        for id in set { gestures[id] = set }
    }

    /// Undo or redo for a note with several text boxes: the step goes to the box with the newest change (a typing run is taken
    /// back whole only by its session), else the document's.
    package func undoStep(note: String, redo: Bool) {
        flushAll { [weak self] ok in
            guard let self, ok else { return }
            self.model.readSnapshot(id: note) { result in
                let target = (try? result.get()).flatMap { redo ? $0.redoTarget : $0.undoTarget }
                let owner = target.flatMap { target in self.sessions.first { $0.key.hasPrefix(note + ":") && $0.value.holds(target: target, redo: redo) }?.value }
                (owner ?? self.document(note: note)).history(redo: redo)
            }
        }
    }

    /// One step. With a `group` (a typing run) takes back all, as long as each next target is in it; a target from a gesture
    /// (`groupHistory`) takes the rest of it.
    package func history(note: String, redo: Bool, group: Set<String> = [], done: (@MainActor (Bool) -> Void)? = nil) {
        let matched = WorkerBox(false), paired = WorkerBox<Set<String>>([])
        let gestures = gestures
        model.editNote(id: note, work: { handle in
            var snapshot = try handle.snapshot()
            var first = true
            var run: Set<String> = []
            while let target = redo ? snapshot.redoTarget : snapshot.undoTarget {
                if first {
                    let grouped = group.contains(target); matched.set(grouped); run = grouped ? group : gestures[target] ?? []
                    // A stroke's home is saved by a later command, so one step takes both, even after a restart. shortcut: a
                    // pair redone and then restarted takes two steps; grouping in the core would end that.
                    if !redo, run.isEmpty {
                        let tied = Set(snapshot.companionItems.filter { $0.head.operationId == target }.flatMap { item -> [MarkId] in
                            if case .ink(_, let strokes, _, _, _) = item.body { strokes } else { [] }
                        })
                        let written = snapshot.strokes.filter { tied.contains($0.id) }.map(\.head.operationId)
                        if !written.isEmpty { run = Set(written + [target]); paired.set(run) }
                    }
                }
                else if !run.contains(target) { return }
                _ = try handle.submit(command: Command(operationId: newId(), dependencies: redo ? snapshot.redoDependencies : snapshot.undoDependencies,
                                                        body: redo ? .redo(targetOperationId: target) : .undo(targetOperationId: target)))
                if run.isEmpty { return }
                first = false
                snapshot = try handle.snapshot()
            }
        }, completion: { [weak self] result in
            guard let self else { return }
            // Redo takes the pair back as one too.
            self.groupHistory(Array(paired.get()))
            switch result {
            case .success(let snapshot):
                for block in snapshot.textBlocks where !block.tombstone { self.sessions[self.key(note, block)]?.adopt(block.text) }
                if !snapshot.textBlocks.contains(where: { $0.role == .document && !$0.tombstone }) { self.sessions[note + ":document"]?.adopt("") }
                // Published like any edit, so the companion reads what came back (a sketch's record with its strokes).
                self.model.publishText(snapshot); self.model.reloadInPlace(id: note); self.refreshIndex(); self.onHistory?()
                done?(matched.get())
            case .failure(let error): self.onError?(error); done?(false)
            }
        })
    }
    package func setWidth(note: String, width: CGFloat) {
        flushAll { [weak self] ok in
            guard let self, ok else { return }
            self.model.editNote(id: note, work: { handle in
                let snapshot = try handle.snapshot()
                guard let mark = snapshot.textBlocks.first(where: { $0.role == .document && !$0.tombstone }) else {
                    guard let sheet = snapshot.sheets.first else { throw ViewerError.unknownSheet }
                    _ = try handle.submit(command: Command(operationId: newId(), dependencies: [sheet.creationOperationId], body: .marks(mutations: [.addText(markId: newId(), sheetId: sheet.id, role: .document, originX: 0, originY: 0, width: Float(width), text: "", style: TextStyle(size: .medium, colour: .ink))])))
                    return
                }
                _ = try handle.submit(command: Self.command(mark.head, .setTextWidth(markId: mark.id, base: Self.base(mark.head), width: Float(width))))
            }, completion: { [weak self] result in
                switch result { case .success(let snapshot): self?.model.publishText(snapshot); case .failure(let error): self?.onError?(error) }
            })
        }
    }
    package func addFree(note: String, x: CGFloat, y: CGFloat, text: String = "", sheet sheetId: String? = nil) {
        model.editNote(id: note, work: { handle in
            let sheets = try handle.snapshot().sheets
            guard let sheet = sheetId.flatMap({ id in sheets.first { $0.id == id } }) ?? sheets.first else { throw ViewerError.unknownSheet }
            _ = try handle.submit(command: Command(operationId: newId(), dependencies: [sheet.creationOperationId], body: .marks(mutations: [
                .addText(markId: newId(), sheetId: sheet.id, role: .free, originX: Float(x), originY: Float(y), width: 1000, text: text, style: TextStyle(size: .medium, colour: .ink))
            ])))
        }, completion: { [weak self] result in
            switch result { case .success(let snapshot): self?.model.publishText(snapshot); case .failure(let error): self?.onError?(error) }
        })
    }
    package func deleteEmptyFree(note: String, block: TextBlockView) {
        guard (sessions[key(note, block)]?.text ?? block.text).isEmpty else { return }
        model.editNote(id: note, work: { handle in
            guard let mark = try handle.snapshot().textBlocks.first(where: { $0.id == block.id && !$0.tombstone }), mark.text.isEmpty else { return }
            _ = try handle.submit(command: Self.command(mark.head, .deleteText(markId: mark.id, base: Self.base(mark.head))))
        }, completion: { [weak self] result in if case .success(let snapshot) = result { self?.model.publishText(snapshot) } })
    }
    package func moveFree(note: String, block: TextBlockView, x: CGFloat, y: CGFloat) {
        model.editNote(id: note, work: { handle in
            guard let mark = try handle.snapshot().textBlocks.first(where: { $0.id == block.id }) else { return }
            _ = try handle.submit(command: Self.command(mark.head, .transformText(markId: mark.id, base: Self.base(mark.head), transform: Affine(a: 1, b: 0, c: 0, d: 1, tx: Double(x) - Double(mark.originX), ty: Double(y) - Double(mark.originY)))))
        }, completion: { [weak self] result in
            switch result { case .success(let snapshot): self?.model.publishText(snapshot); case .failure(let error): self?.onError?(error) }
        })
    }
    package func refreshIndex(force: Bool = false) {
        indexUpdater.refresh(force: force)
    }
    package func openLink(_ title: String) throws {
        if let found = model.notebookIndex.resolve(title) { workspace.open(found.id) }
        else if let found = model.notes.sorted(by: { $0.id < $1.id }).first(where: { $0.title.caseInsensitiveCompare(title) == .orderedSame }) { workspace.open(found.id) }
        else { workspace.open(try model.createNote(title: title, notebook: workspace.selectedNotebook)) }
    }
    /// Today's note (New Note): the live note titled with today's date, else a new one in the selected notebook.
    package func openToday() throws {
        let title = NotebookIndex.dailyTitle()
        if let note = model.notes.first(where: { $0.title == title && $0.kind == .note }) { workspace.open(note.id) }
        else { workspace.open(try model.createNote(title: title, notebook: workspace.selectedNotebook)) }
    }
    /// Metadata rename remains the workspace's operation. Every rewritten document is a normal core edit.
    package func rename(_ id: String, to title: String, done: @escaping @MainActor (Bool) -> Void = { _ in }) {
        let old = workspace.title(of: id)
        // Of two notes with one title, links open the lower ID: only that one's rename takes its links with it.
        let linked = model.notebookIndex.resolve(old)?.id == id
        flushAll { [weak self] ok in
            guard let self, ok else { done(false); return }
            do { try self.workspace.rename(id, to: title) } catch { self.onError?(error); done(false); return }
            let new = self.workspace.title(of: id), notes = linked ? self.model.notes.filter { self.model.isWritable($0.id) } : []
            if !Markdown.linkable(new), linked, self.model.notebookIndex.notes.contains(where: { $0.id != id && Markdown.links($0.text, to: old) }) { self.onError?(ViewerError.unlinkable) }
            @MainActor func next(_ i: Int) {
                guard i < notes.count else { self.refreshIndex(); done(true); return }
                let note = notes[i]
                self.model.editNote(id: note.id, work: { handle in
                    let snapshot = try handle.snapshot()
                    for block in snapshot.textBlocks where !block.tombstone && block.role == .document {
                        let text = Markdown.rewriteLinks(block.text, from: old, to: new)
                        if let s = TextSplice.between(block.text, text) {
                            _ = try handle.submit(command: Self.command(block.head, .spliceText(markId: block.id, base: Self.base(block.head), offset: UInt32(s.offset), delete: UInt32(s.delete), insert: s.insert)))
                        }
                    }
                }, completion: { result in
                    if case .success(let snapshot) = result {
                        if let block = snapshot.textBlocks.first(where: { $0.role == .document && !$0.tombstone }) { self.sessions[self.key(note.id, block)]?.adopt(block.text) }
                        self.model.publishText(snapshot)
                    } else if case .failure(let error) = result { self.onError?(error); done(false); return }
                    next(i + 1)
                })
            }
            next(0)
        }
    }
    package func importMarkdown(_ source: URL, done: @escaping @MainActor (Result<MarkdownImport, Error>) -> Void) {
        // Reading a vault is independent of live ingest. Parsing happens off main; publishing notes
        // then uses the same serialized writer as normal typing and keeps the source untouched.
        DispatchQueue.global(qos: .utility).async {
            let mapped = Result { try MarkdownImport.map(source) }
            DispatchQueue.main.async { MainActor.assumeIsolated {
                switch mapped {
                case .failure(let error): done(.failure(error))
                case .success(let mapped):
                    // The lists are read once, at the end: reading them after every file grows with the square of the library.
                    var made = Set(self.model.notebooks.map(\.name))
                    @MainActor func finish(_ result: Result<MarkdownImport, Error>) {
                        try? self.model.refresh()
                        self.workspace.libraryChanged(); self.refreshIndex(); done(result)
                    }
                    @MainActor func next(_ i: Int) {
                        guard i < mapped.entries.count else { finish(.success(mapped)); return }
                        let entry = mapped.entries[i]
                        do {
                            if let notebook = entry.notebook, !made.contains(notebook) { try self.model.createNotebook(name: notebook, listed: false); made.insert(notebook) }
                            let id = try self.model.createNote(title: entry.title, notebook: entry.notebook, listed: false)
                            let doc = self.document(note: id); doc.replace(with: entry.text)
                            // An empty Markdown file still gets a document role via the adapter.
                            if entry.text.isEmpty { self.addEmptyDocument(id) { result in if case .failure(let error) = result { finish(.failure(error)) } else { next(i + 1) } } }
                            else { doc.flush { ok in if ok { next(i + 1) } else { finish(.failure(ViewerError.unavailable)) } } }
                        } catch { finish(.failure(error)) }
                    }
                    next(0)
                }
            } }
        }
    }
    private func addEmptyDocument(_ id: String, done: @escaping @MainActor (Result<NoteSnapshot, Error>) -> Void) {
        model.editNote(id: id, work: { handle in
            guard let sheet = try handle.snapshot().sheets.first else { throw ViewerError.unknownSheet }
            _ = try handle.submit(command: Command(operationId: newId(), dependencies: [sheet.creationOperationId], body: .marks(mutations: [.addText(markId: newId(), sheetId: sheet.id, role: .document, originX: 0, originY: 0, width: 1600, text: "", style: TextStyle(size: .medium, colour: .ink))])))
        }, completion: done)
    }
    package func exportMarkdown(note: String, to file: URL, done: @escaping @MainActor (Result<Void, Error>) -> Void) {
        flushAll { [weak self] ok in
            guard let self, ok else { done(.failure(ViewerError.unavailable)); return }
            self.model.readSnapshot(id: note) { result in
                switch result {
                case .failure(let error): done(.failure(error))
                case .success(let snapshot):
                    let text = snapshot.textBlocks.first { $0.role == .document && !$0.tombstone }?.text ?? ""
                    DispatchQueue.global(qos: .utility).async {
                        let written = Result { try MarkdownImport.export(text, to: file) }
                        DispatchQueue.main.async { MainActor.assumeIsolated { done(written) } }
                    }
                }
            }
        }
    }
}
