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
            let region = CompanionPage.region(snapshot: s, selection: nil, strokes: drawing.strokes, visible: detail.visibleCanvas)
            picture = await CompanionPage.image(snapshot: s, selection: nil, strokes: drawing.strokes, sketches: sketches, region: region)
        }
        return .success(AgentNote(title: s.title, text: detail.documentEditor.textView.string, png: picture))
    }

    package func agentStart(kind: String, about: String, under: String?) -> String? {
        guard let s = snapshot, let id = noteID, model.isWritable(id) else { return "No note is open in Syncr." }
        guard CompanionStore.settings(s).mode != .off else { return "The companion is off for this note." }
        guard canBeAsked else { return "Syncr is still answering. Try again in a moment." }
        let view = detail.documentEditor.textView, text = view.string
        if let under {
            guard let span = PassageFinder.find(under, in: text) else { return "Those words are not in the note." }
            let bytes = Array(text.utf8)
            let start = String(decoding: bytes[..<span.start], as: UTF8.self).utf16.count
            view.setSelectedRange(NSRange(location: start, length: String(decoding: bytes[span.start..<span.end], as: UTF8.self).utf16.count))
        }
        if kind == "sketch" {
            guard !text.isEmpty || detail.companionPage.ink != nil else { return "The note has no typed text to draw under. Choose the handwriting in Syncr first." }
            sketch(instructed: about, over: detail.companionPage.ink)
        } else { ask() }
        return nil
    }
}
