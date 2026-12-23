import AppKit
import SyncrCompanion

/// Your own agent as the companion: the socket is open only while that provider is chosen, and the agent's tools reach the open note
/// through here. Everything it answers goes through the engine and `submit_agent`, as for any provider.
extension CompanionController {
    /// Opens or closes the socket to match the chosen provider; choosing another closes every connection.
    func updateAgentEndpoint() {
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
    package func agentNote() async -> Result<AgentNote, AgentRefusal> {
        guard let s = snapshot, noteID != nil else { return .failure(AgentRefusal("No note is open in Syncr.")) }
        guard CompanionStore.settings(s).mode != .off else { return .failure(AgentRefusal("The companion is off for this note.")) }
        var picture: Data?
        if let drawing = model.drawing, !drawing.strokes.isEmpty {
            let sketches = drawing.sketches.values.map { (strokes: $0.strokes, offset: drawing.overlay.sketchOffsets[$0.id] ?? .zero) }
            let gaps = detail.documentEditor.imageGaps
            let region = CompanionPage.region(snapshot: s, selection: nil, strokes: drawing.strokes, visible: detail.visibleCanvas, gaps: gaps)
            picture = await CompanionPage.image(snapshot: s, selection: nil, strokes: drawing.strokes, sketches: sketches, region: region, gaps: gaps)
        }
        return .success(AgentNote(title: s.title, text: detail.documentEditor.textView.string, png: picture))
    }

    package func agentStart(kind: String, about: String, under: String?, starting: () -> Void) -> String? {
        guard let s = snapshot, let id = noteID, model.isWritable(id) else { return "No note is open in Syncr." }
        guard CompanionStore.settings(s).mode != .off else { return "The companion is off for this note." }
        guard canBeAsked else { return "Syncr is still answering. Try again in a moment." }
        let text = detail.documentEditor.textView.string, ink = under == nil ? detail.companionPage.ink : nil
        let passage = selection(in: text, under: under)
        if under != nil, passage == nil { return "Those words are not in the note." }
        if kind == "sketch" {
            guard passage != nil || ink != nil else { return "The note has no typed text to draw under. Choose the handwriting in Syncr first." }
            starting()
            sketch(instructed: about, over: ink, under: under)
        } else {
            guard passage != nil || s.strokes.contains(where: { !$0.tombstone }) else { return "The note is empty: there is nothing to answer." }
            starting()
            ask(all: false, under: under, about: about)
        }
        return nil
    }
}
