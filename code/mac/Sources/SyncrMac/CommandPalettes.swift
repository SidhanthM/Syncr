import AppKit
import SyncrCore

/// The pickers a command opens over the window: what each lists, and what choosing a row does.
@MainActor final class CommandPalettes {
    let palette = PaletteController()
    private let model: LibraryModel
    private let workspace: Workspace
    private let notebook: NotebookController
    private let detail: NoteDetailView
    private unowned let window: NSWindow

    init(model: LibraryModel, workspace: Workspace, notebook: NotebookController, detail: NoteDetailView, window: NSWindow) {
        self.model = model; self.workspace = workspace; self.notebook = notebook; self.detail = detail; self.window = window
    }

    private func present(_ placeholder: String, items: @escaping (String) -> [PaletteItem], choose: @escaping (PaletteItem, Bool) -> Void) {
        palette.present(over: window, placeholder: placeholder, items: items, choose: choose)
    }

    /// `hint` is what a command's row shows beside its name.
    func commands(hint: @escaping (AppCommand) -> String, run: @escaping (AppCommand) -> Void) {
        present("Type a command", items: { [weak self] query in
            guard let self else { return [] }
            return AppCommand.matching(query, available: self.workspace.availableCommands()).map {
                PaletteItem(id: $0.rawValue, title: $0.title, detail: hint($0))
            }
        }, choose: { item, _ in
            if let command = AppCommand(rawValue: item.id) { run(command) }
        })
    }

    func tags() {
        present("Choose a tag", items: { [weak self] query in
            self?.model.notebookIndex.tags.filter { Matching.score(query, in: $0.0) != nil }.map { PaletteItem(id: $0.0, title: "#" + $0.0, detail: String($0.1) + " notes") } ?? []
        }, choose: { [weak self] item, _ in self?.tagged(item.id) })
    }

    /// The notes that carry `tag`.
    func tagged(_ tag: String) {
        present("#" + tag, items: { [weak self] query in
            self?.model.notebookIndex.tagged(tag).filter { Matching.score(query, in: $0.title) != nil }.map { PaletteItem(id: $0.id, title: $0.title, detail: "#" + tag) } ?? []
        }, choose: { [weak self] item, newTab in self?.workspace.open(item.id, newTab: newTab) })
    }

    func outline() {
        present("Go to heading", items: { [weak self] query in
            NotebookIndex.outline(self?.detail.documentEditor.textView.string ?? "").filter { Matching.score(query, in: $0.title) != nil }.map { PaletteItem(id: String($0.offset), title: $0.title, detail: "H" + String($0.level)) }
        }, choose: { [weak self] item, _ in if let offset = Int(item.id) { self?.detail.revealText(offset) } })
    }

    func switcher() {
        present("Open note…  (⌘↩ opens in a new tab)", items: { [weak self] query in
            guard let self else { return [] }
            return self.workspace.switcherResults(query).map {
                PaletteItem(id: $0.id, title: self.workspace.displayTitle($0.title), detail: $0.notebook ?? "Inbox")
            }
        }, choose: { [weak self] item, newTab in self?.workspace.open(item.id, newTab: newTab) })
    }

    func moveToNotebook(fail: @escaping (Error) -> Void) {
        guard let id = workspace.active else { return }
        present("Move to notebook", items: { [weak self] query in
            guard let self else { return [] }
            let names: [(String?, String)] = [(nil, "Inbox")] + self.model.notebooks.map { ($0.name, $0.name) }
            return names.filter { Matching.score(query, in: $0.1) != nil }.map { PaletteItem(id: $0.0 ?? "", title: $0.1, detail: "") }
        }, choose: { [weak self] item, _ in
            guard let self else { return }
            do { try self.workspace.move(id, to: item.id.isEmpty ? nil : item.id) } catch { fail(error) }
        })
    }

    func restoreDeleted(fail: @escaping (Error) -> Void) {
        present("Restore deleted note", items: { [weak self] query in
            guard let self else { return [] }
            return self.model.deleted.compactMap { note in
                Matching.score(query, in: self.workspace.displayTitle(note.title)) == nil ? nil
                    : PaletteItem(id: note.id, title: self.workspace.displayTitle(note.title), detail: note.notebook ?? "Inbox")
            }
        }, choose: { [weak self] item, _ in
            guard let self else { return }
            do { try self.workspace.restore(item.id) } catch { fail(error) }
        })
    }

    func find(in editor: DocumentEditor) {
        present("Find in this note", items: { query in
            guard !query.isEmpty else { return [] }
            return Markdown.lines(editor.textView.string).enumerated().filter { $0.element.text.localizedCaseInsensitiveContains(query) }.map {
                PaletteItem(id: String($0.element.range.location), title: $0.element.text, detail: "Line \($0.offset + 1)")
            }
        }, choose: { [weak self] item, _ in
            guard let self, let offset = Int(item.id) else { return }
            if editor === self.detail.documentEditor { self.detail.revealText(offset) } else { editor.reveal(offset) }
        })
    }

    /// `open` goes to the match: the note's ID and the UTF-16 offset in it.
    func searchNotes(open: @escaping (String, Int) -> Void) {
        present("Search every note", items: { [weak self] query in
            self?.model.notebookIndex.search(query).map { PaletteItem(id: $0.id + ":" + String($0.offset), title: $0.title, detail: $0.line) } ?? []
        }, choose: { item, _ in
            let pieces = item.id.split(separator: ":")
            if pieces.count == 2 { open(String(pieces[0]), Int(pieces[1]) ?? 0) }
        })
    }

    func slashCommands() {
        present("Insert slash command", items: { [weak self] query in
            SlashEngine.match(query.trimmingCharacters(in: CharacterSet(charactersIn: "/")), in: SlashCatalog.all(user: self?.notebook.slashCommands ?? [])).map { PaletteItem(id: $0.name, title: "/" + $0.name, detail: $0.title) }
        }, choose: { [weak self] item, _ in
            guard let self, let cmd = SlashCatalog.all(user: self.notebook.slashCommands).first(where: { $0.name == item.id }) else { return }
            self.detail.documentEditor.insertSlash(cmd)
        })
    }

    func forgetPhone(_ link: LinkController, forgotten: @escaping () -> Void) {
        present("Forget phone", items: { query in
            link.store.all.filter { Matching.score(query, in: $0.name) != nil }.map { PaletteItem(id: $0.phoneId, title: $0.name, detail: "paired") }
        }, choose: { item, _ in
            link.forget(phoneId: item.id)
            forgotten()
        })
    }
}
