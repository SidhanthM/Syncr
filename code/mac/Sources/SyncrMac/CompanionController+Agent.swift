import AppKit
import SyncrCompanion
import SyncrCore

/// The socket is open only while your own agent is the provider. Its answers go through the engine and `submit_agent`, like any
/// provider.
extension CompanionController {
    /// Opens or closes the socket to match the chosen provider; choosing another closes every connection.
    func updateAgentEndpoint() {
        defer { showAnswers() }
        guard preferences.provider == "agent" else {
            agentEndpoint?.stop(); agentEndpoint = nil
            return
        }
        guard agentEndpoint == nil else { return }
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
        let endpoint = AgentEndpoint(folder: agentFolder, link: agentLink, host: self, version: version)
        agentEndpoint = endpoint
        endpoint.start()
    }
}

extension CompanionController: AgentHost {
    package func agentLink(title: String?) async -> Result<AgentPlace, AgentRefusal> {
        var found = noteID
        if let title {
            switch AgentTitle.find(title, in: model.notes) {
            case .note(let id): found = id
            case .several(let lines): return .failure(AgentRefusal("Several notes have that title:\n" + lines.map(AgentEndpoint.quoted).joined(separator: "\n") + "\nGive one as notebook/title, or open it in Syncr and call link with no note."))
            case .containing(let count): return .failure(AgentRefusal("\(count) titles have those words. Give the whole title."))
            case .none: return .failure(AgentRefusal("No note has that title."))
            }
        }
        guard let id = found else { return .failure(AgentRefusal("No note is open in Syncr. Give a title.")) }
        return await agentSnapshot(id).map { AgentPlace(note: id, title: $0.title, canvas: $0.kind == .canvas, onScreen: id == noteID) }
    }

    /// The stored note, if a session may work in it.
    func agentSnapshot(_ id: String) async -> Result<NoteSnapshot, AgentRefusal> {
        guard model.isWritable(id) else { return .failure(AgentRefusal("That note is gone. Call link again.")) }
        let read: NoteSnapshot? = await withCheckedContinuation { done in model.readSnapshot(id: id) { done.resume(returning: try? $0.get()) } }
        guard let s = read else { return .failure(AgentRefusal("Syncr could not read that note.")) }
        if s.hasFixedPages { return .failure(AgentRefusal("\(AgentEndpoint.quoted(s.title)) has fixed pages, which Syncr no longer has.")) }
        if CompanionStore.settings(s).mode == .off { return .failure(AgentRefusal("The companion is off for \(AgentEndpoint.quoted(s.title)).")) }
        return .success(s)
    }

    package func agentNote(_ note: String?, toDraw: Bool) async -> Result<AgentNote, AgentRefusal> {
        if toDraw {
            guard let id = note ?? noteID ?? workspace.active else { return .failure(AgentRefusal("No note is open in Syncr.")) }
            return await agentReadToDraw(id)
        }
        if let s = snapshot, let id = noteID, (note ?? id) == id {
            guard CompanionStore.settings(s).mode != .off else { return .failure(AgentRefusal("The companion is off for this note.")) }
            // Read before the picture: another note may be shown by the time it is made.
            let text = detail.documentEditor.textView.string
            var picture: Data?
            if let drawing = model.drawing, !drawing.strokes.isEmpty {
                let sketches = drawing.sketches.values.map { (strokes: $0.strokes, offset: drawing.overlay.sketchOffsets[$0.id] ?? .zero) }
                let gaps = detail.documentEditor.imageGaps
                let region = CompanionPage.region(snapshot: s, selection: nil, strokes: drawing.strokes, visible: detail.visibleCanvas, gaps: gaps)
                picture = await CompanionPage.image(snapshot: s, selection: nil, strokes: drawing.strokes, sketches: sketches, region: region, gaps: gaps)
            }
            return .success(AgentNote(note: id, title: s.title, text: text, canvas: s.kind == .canvas, png: picture))
        }
        guard let note else { return .failure(AgentRefusal("No note is open in Syncr.")) }
        if note == noteID { return .failure(AgentRefusal("Syncr is still opening that note. Try again in a moment.")) }
        return await agentSnapshot(note).map { s in
            AgentNote(note: note, title: s.title, text: s.textBlocks.first { $0.role == .document && !$0.tombstone }?.text ?? "", canvas: s.kind == .canvas, onScreen: false)
        }
    }

    package func agentDraw(_ drawing: AgentDrawing) async -> Result<String, AgentRefusal> { await agentDrawInTurn(drawing) }

    package func agentStart(note: String?, kind: String, about: String, under: String?, starting: (String) -> Void) -> String? {
        if let note, note != noteID { return "That note is not on screen. Use draw, or open it in Syncr." }
        guard let s = snapshot, let id = noteID, model.isWritable(id) else { return "No note is open in Syncr." }
        guard CompanionStore.settings(s).mode != .off else { return "The companion is off for this note." }
        guard canBeAsked else { return "Syncr is still answering. Try again in a moment." }
        let text = detail.documentEditor.textView.string, ink = under == nil ? detail.companionPage.ink : nil
        let passage = selection(in: text, under: under)
        if under != nil, passage == nil { return "Those words are not in the note." }
        if kind == "sketch" {
            guard passage != nil || ink != nil else { return "The note has no typed text to draw under. Choose the handwriting in Syncr first." }
            starting(id)
            sketch(instructed: about, over: ink, under: under)
        } else {
            guard passage != nil || s.strokes.contains(where: { !$0.tombstone }) else { return "The note is empty: there is nothing to answer." }
            starting(id)
            ask(all: false, under: under, about: about)
        }
        return nil
    }
}

/// Which note the words given to `link` mean. Case and accents do not count, and an archived note does not exist.
package enum AgentTitle: Equatable {
    /// `several`: notes with that whole title, as `notebook/title`. `containing`: how many titles have the words; never which.
    case note(String), several([String]), containing(Int), none

    package static func find(_ words: String, in notes: [NoteSummary]) -> AgentTitle {
        func plain(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines).folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil) }
        func path(_ note: NoteSummary) -> String { "\(note.notebook ?? "Inbox")/\(note.title)" }
        let wanted = plain(words), live = notes.filter { !$0.archived }
        let whole = live.filter { plain($0.title) == wanted || plain(path($0)) == wanted }
        if whole.count > 1 { return .several(whole.prefix(5).map(path)) }
        if let one = whole.first { return .note(one.id) }
        let containing = live.filter { plain($0.title).contains(wanted) }
        if containing.count == 1 { return .note(containing[0].id) }
        return containing.isEmpty ? .none : .containing(containing.count)
    }
}
