import Foundation

/// The one table of what each route is told about effort. The key routes: the lowest a model allows for
/// the gate, `low` for words and for a drawing, which may think briefly; a model that is not listed is sent nothing, since some refuse the parameter.
enum Effort {
    /// `output_config.effort`, and the `thinking.type` that turns thinking off where the model allows that.
    static func claude(_ model: String, _ purpose: StreamPurpose) -> (effort: String?, thinkingOff: String?) {
        // First match wins, so a longer name comes before its prefix.
        // Sonnet 5.6 refuses `disabled` at every effort, so it has no way to turn thinking off.
        let rows: [(String, String?)] = [("claude-haiku-5", "disabled"), ("claude-sonnet-5-6", nil), ("claude-sonnet-5-5", "between_tools"), ("claude-sonnet-5", "disabled"), ("claude-sonnet-4-6", "disabled"),
            ("claude-opus-5", nil), ("claude-opus-4-5", nil), ("claude-opus-4-6", nil), ("claude-opus-4-7", nil), ("claude-opus-4-8", nil), ("claude-fable-", nil), ("claude-mythos-", nil)]
        guard let row = rows.first(where: { model.hasPrefix($0.0) }) else { return (nil, nil) }
        return ("low", purpose == .gate ? row.1 : nil)
    }
    /// `reasoning.effort`.
    static func openAI(_ model: String, _ purpose: StreamPurpose) -> String? {
        if model.contains("chat") || model.contains("-pro") { return nil }
        if purpose == .gate && ["gpt-6-luna", "gpt-6.1-terra", "gpt-5.6"].contains(where: model.hasPrefix) { return "none" }
        return ["gpt-5", "gpt-6", "o3", "o4"].contains(where: model.hasPrefix) ? "low" : nil
    }
    /// The pi route (Codex sign-in): `low` unless `SYNCR_CODEX_THINKING` names another pi level (off, minimal, low, medium, high), for
    /// trying whether less reasoning gets the first words out sooner. Unlike the pi-ai route, the gate is not `off`.
    static let piDefault: String = {
        let value = ProcessInfo.processInfo.environment["SYNCR_CODEX_THINKING"] ?? ""
        return ["off", "minimal", "low", "medium", "high"].contains(value) ? value : "low"
    }()
    /// The pi-ai route: the least the model takes for the gate, `low` for words and drawings.
    static func piAI(_ purpose: StreamPurpose) -> String { purpose == .gate ? "off" : "low" }
    /// The native Codex CLI (Web fallback): always `low`.
    static let codexCLI = "low"
}
