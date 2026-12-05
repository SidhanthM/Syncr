import Foundation
import SyncrCore

package struct SidebarNote: Equatable {
    package let id: String
    package let title: String
    package let readOnly: Bool
    /// Shown small at the row's right, such as a tag's note count.
    var detail: String? = nil
    /// Note or canvas, for the small glyph at the row's left; nil for rows that are not documents.
    package var kind: NoteKind? = nil
}

package struct SidebarSection: Equatable {
    package enum Kind: Hashable { case inbox, notebook(String), tags, trash }
    package let kind: Kind
    package let title: String
    package let notes: [SidebarNote]
    package let expanded: Bool
    var key: String {
        switch kind {
        case .inbox: "inbox"
        case .notebook(let name): "nb:\(name)"
        case .tags: "tags"
        case .trash: "trash"
        }
    }
}

/// What is restored at next launch. Only IDs and names: titles and permissions are re-read.
struct SessionState: Codable, Equatable {
    var active: String?
    var notebook: String?
    var collapsed: [String] = ["trash"]
}

/// Notebook, shown note, Back/Forward and filter state over a `LibraryModel`; no window involved. The UI mirrors it
/// through `onChange` and reacts to the open note changing through `onActivate`.
@MainActor package final class Workspace {
    let model: LibraryModel
    package private(set) var active: String?
    /// The notes Back and Forward go to, the nearest last. Not saved.
    package private(set) var back: [String] = []
    package private(set) var forward: [String] = []
    /// Where a new note goes; nil is the Inbox.
    package private(set) var selectedNotebook: String?
    private(set) var collapsed: Set<String> = ["trash"]
    package var filter = "" { didSet { if filter != oldValue { changed(save: false) } } }
    package var onChange: (() -> Void)?
    /// The note to show changed (nil = nothing open).
    package var onActivate: ((String?) -> Void)?
    /// Lists the debug live-ink replay commands. Set by the app only when launched with the debug flag.
    var debugCommands = false
    /// At least one phone is paired (the link controller sets it): Forget Phone is listed.
    var hasPairedPhones = false
    static let sessionFile = "session.json"
    /// Where the per-note Reading choice is kept (the app's presentation preferences).
    package var preferences = AppPreferences.shared

    package init(model: LibraryModel) { self.model = model }

    // MARK: Lookup

    package func note(_ id: String) -> NoteSummary? { model.notes.first { $0.id == id } }
    package func title(of id: String) -> String { displayTitle(note(id)?.title ?? "") }
    func displayTitle(_ title: String) -> String { title.isEmpty ? "Untitled" : title }
    func isReadOnly(_ id: String) -> Bool { !model.isWritable(id) }
    package var activeIsWritable: Bool { active.map(model.isWritable) ?? false }
    package func isReading(_ id: String) -> Bool { preferences.values.readingNotes.contains(id) }
    var activeIsReading: Bool { active.map(isReading) ?? false }
    /// Reading view for a note on or off; kept across restarts. Returns false when the preference file could not be written.
    @discardableResult package func setReading(_ id: String, _ on: Bool) -> Bool {
        guard isReading(id) != on else { return true }
        do { try preferences.update { $0.readingNotes.removeAll { $0 == id }; if on { $0.readingNotes.append(id) } } } catch { return false }
        changed(save: false)
        return true
    }

    // MARK: Sidebar

    package var sidebar: [SidebarSection] {
        let filtering = !filter.trimmingCharacters(in: .whitespaces).isEmpty
        let kinds = Dictionary(model.notes.map { ($0.id, $0.kind) }, uniquingKeysWith: { a, _ in a })
        func rows(_ items: [(id: String, title: String, readOnly: Bool)]) -> [SidebarNote] {
            let scored = items.compactMap { item -> (Int, SidebarNote)? in
                let shown = displayTitle(item.title)
                guard let score = Matching.score(filter, in: shown) else { return nil }
                return (filtering ? score : 0, SidebarNote(id: item.id, title: shown, readOnly: item.readOnly, kind: kinds[item.id]))
            }
            return scored.sorted {
                $0.0 != $1.0 ? $0.0 < $1.0 : $0.1.title.localizedCaseInsensitiveCompare($1.1.title) == .orderedAscending
            }.map { $0.1 }
        }
        func section(_ kind: SidebarSection.Kind, _ title: String, _ items: [(id: String, title: String, readOnly: Bool)]) -> SidebarSection? {
            let notes = rows(items)
            if filtering && notes.isEmpty { return nil }
            let key = SidebarSection(kind: kind, title: title, notes: [], expanded: true).key
            return SidebarSection(kind: kind, title: title, notes: notes, expanded: filtering || !collapsed.contains(key))
        }
        var byNotebook: [String?: [(id: String, title: String, readOnly: Bool)]] = [:]
        for n in model.notes { byNotebook[n.notebook, default: []].append((n.id, n.title, !model.isWritable(n.id))) }
        var result = [section(.inbox, "Inbox", byNotebook[nil] ?? [])].compactMap { $0 }
        for notebook in model.notebooks {
            if let s = section(.notebook(notebook.name), notebook.name, byNotebook[notebook.name] ?? []) { result.append(s) }
        }
        let tags = model.notebookIndex.tags
        if !tags.isEmpty {
            result.append(SidebarSection(kind: .tags, title: "Tags", notes: tags.map {
                SidebarNote(id: "tag:" + $0.0, title: "#" + $0.0, readOnly: false, detail: String($0.1))
            }, expanded: !collapsed.contains("tags")))
        }
        let trash = model.deleted.map { (id: $0.id, title: $0.title, readOnly: false) }
        if let s = section(.trash, "Recently deleted", trash), !(trash.isEmpty && !filtering) { result.append(s) }
        return result
    }

    package func setExpanded(_ key: String, _ expanded: Bool) {
        if expanded { collapsed.remove(key) } else { collapsed.insert(key) }
        saveSession()
    }

    package func selectNotebook(_ name: String?) { selectedNotebook = name; changed() }

    // MARK: Quick switcher

    /// Live notes matching the query. Empty query lists recently modified first.
    package func switcherResults(_ query: String) -> [NoteSummary] {
        model.notes.compactMap { note -> (Int, NoteSummary)? in
            Matching.score(query, in: displayTitle(note.title)).map { ($0, note) }
        }.sorted {
            if $0.0 != $1.0 { return $0.0 < $1.0 }
            if $0.1.modifiedAtMs != $1.1.modifiedAtMs { return $0.1.modifiedAtMs > $1.1.modifiedAtMs }
            return displayTitle($0.1.title).localizedCaseInsensitiveCompare(displayTitle($1.1.title)) == .orderedAscending
        }.map { $0.1 }
    }

    package func availableCommands() -> Set<AppCommand> {
        var set: Set<AppCommand> = [.newNote, .newPagedNote, .newCanvas, .newNotebook, .quickSwitcher, .toggleSidebar, .importExport, .chooseFolder, .pairPhone, .phoneLink, .followPhone]
        set.formUnion([.settings, .hotkeys, .commandPalette,
                       .searchNotes, .importMarkdown, .browseTags])
        if active != nil { set.formUnion([.findInNote, .exportMarkdown, .exportCopy, .documentView, .outline, .toggleReading]) }
        let editing = activeIsWritable && !activeIsReading
        if editing { set.formUnion([.askSyncr, .drawSelection, .askAllReaders, .undoCompanion, .redoCompanion, .undo, .redo, .bold, .italic, .insertLink, .toggleTask, .slashMenu, .freeText]) }
        if hasPairedPhones { set.insert(.forgetPhone) }
        if active != nil { set.formUnion([.deleteNote, .zoomIn, .zoomOut, .fit, .toggleThumbnails, .fitPage, .fitPageWidth, .fitPageHeight,
                                           .layoutSingle, .layoutDouble, .layoutCover, .toggleFlip, .nextPage, .previousPage]) }
        if editing { set.insert(.addPage) }
        if editing { set.formUnion([.renameNote, .moveNote]) }
        if debugCommands && active != nil { set.formUnion([.replayTestStroke, .replayHighlighter, .replayCancelled, .replayViewRelative, .simulateDisconnect]) }
        if !back.isEmpty { set.insert(.goBack) }
        if !forward.isEmpty { set.insert(.goForward) }
        if !model.deleted.isEmpty { set.insert(.restoreNote) }
        return set
    }

    // MARK: The shown note

    /// Shows a note in place of the one shown, which goes onto the Back list.
    package func open(_ id: String) {
        guard note(id) != nil else { return }
        if active != id {
            if let active { back.append(active) }
            forward = []
        }
        show(id)
    }

    package func goBack() {
        guard let id = back.popLast() else { return }
        if let active { forward.append(active) }
        show(id)
    }

    package func goForward() {
        guard let id = forward.popLast() else { return }
        if let active { back.append(active) }
        show(id)
    }

    #if SYNCR_DEBUG_CONTROL
    /// Debug tools and checks only: no note shown and no history.
    package func closeNote() {
        guard active != nil else { return }
        active = nil; back = []; forward = []
        changed(); onActivate?(nil)
    }
    #endif

    private func show(_ id: String) {
        let changedNote = active != id
        active = id
        if let nb = note(id) { selectedNotebook = nb.notebook }
        changed()
        if changedNote { onActivate?(id) }
    }

    // MARK: Operations (each keeps history, selection and sidebar consistent)

    @discardableResult package func newNote() throws -> String {
        let id = try model.createNote(notebook: selectedNotebook)
        open(id)
        return id
    }

    /// A paged note, as the New note sheet chose it.
    @discardableResult package func newNote(_ options: NewNoteOptions) throws -> String {
        let id = try model.createPagedNote(options, notebook: selectedNotebook)
        open(id)
        return id
    }

    /// A canvas: name only, opened (xnotes does not open it; Syncr does).
    @discardableResult package func newCanvas(title: String) throws -> String {
        let id = try model.createCanvas(title: title, notebook: selectedNotebook)
        open(id)
        return id
    }

    package func rename(_ id: String, to title: String) throws { try model.renameNote(id: id, title: title); changed() }

    package func move(_ id: String, to notebook: String?) throws {
        try model.moveNote(id: id, to: notebook)
        if active == id { selectedNotebook = notebook }
        changed()
    }

    package func delete(_ id: String) throws {
        try model.deleteNote(id: id)
        changed()
    }

    package func restore(_ id: String, open reopen: Bool = true) throws {
        try model.restoreNote(id: id)
        if reopen { open(id) } else { changed() }
    }

    package func purge(_ id: String) throws { try model.purgeNote(id: id); changed() }

    package func createNotebook(_ name: String) throws {
        try model.createNotebook(name: name)
        selectedNotebook = name.trimmingCharacters(in: .whitespacesAndNewlines)
        changed()
    }

    package func renameNotebook(_ old: String, to new: String) throws {
        try model.renameNotebook(old, to: new)
        let name = new.trimmingCharacters(in: .whitespacesAndNewlines)
        if selectedNotebook == old { selectedNotebook = name }
        if collapsed.remove("nb:\(old)") != nil { collapsed.insert("nb:\(name)") }
        changed()
    }

    package func deleteNotebook(_ name: String) throws {
        try model.deleteNotebook(name)
        if selectedNotebook == name { selectedNotebook = nil }
        changed()
    }

    /// After an import: the library changed underneath the shown note.
    package func libraryChanged() { changed() }

    // MARK: Session

    /// Drops notes that are gone from Back and Forward. A shown note that is gone gives way to the one Back
    /// would reach, or to nothing; true then.
    private func reconcile() -> Bool {
        let live = Set(model.notes.map(\.id))
        back.removeAll { !live.contains($0) }
        forward.removeAll { !live.contains($0) }
        let gone = active.map { !live.contains($0) } ?? false
        if gone { active = back.popLast() }
        // A removal can leave a note next to itself: a step that would show the same note is no step.
        back = Self.steps(back, from: active)
        forward = Self.steps(forward, from: active)
        return gone
    }

    private static func steps(_ list: [String], from shown: String?) -> [String] {
        var result: [String] = []
        for id in list where id != result.last { result.append(id) }
        if !result.isEmpty, result.last == shown { result.removeLast() }
        return result
    }

    private func changed(save: Bool = true) {
        let moved = reconcile()
        if let nb = selectedNotebook, !model.notebooks.contains(where: { $0.name == nb }) { selectedNotebook = nil }
        if save { saveSession() }
        onChange?()
        if moved { onActivate?(active) }
    }

    var session: SessionState {
        SessionState(active: active, notebook: selectedNotebook, collapsed: collapsed.sorted())
    }

    package func saveSession() {
        if let data = try? JSONEncoder().encode(session) { model.writeState(Self.sessionFile, data) }
    }

    /// Applies the saved state, dropping notes that no longer exist. Call once after init, and
    /// after the library folder changes (resets first).
    package func restoreSession() {
        active = nil; back = []; forward = []; selectedNotebook = nil; collapsed = ["trash"]; filter = ""
        guard let data = model.readState(Self.sessionFile),
              let saved = try? JSONDecoder().decode(SessionState.self, from: data) else { changed(save: false); return }
        collapsed = Set(saved.collapsed)
        selectedNotebook = saved.notebook
        changed(save: false)
        if let target = saved.active, note(target) != nil { show(target) }
        selectedNotebook = saved.notebook
        changed(save: false)
    }
}
