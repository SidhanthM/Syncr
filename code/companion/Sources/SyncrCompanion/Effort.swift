import Foundation

/// The one table of what the key routes are told about effort (D6 of Companion ink v1): the lowest a model allows for the gate
/// and for ink, `low` for words. A model that is not listed is sent nothing, since some refuse the parameter.
enum Effort {
    /// `output_config.effort`, and the `thinking.type` that turns thinking off where the model allows that.
    static func claude(_ model: String, _ purpose: StreamPurpose) -> (effort: String?, thinkingOff: String?) {
        // First match wins, so a longer name comes before its prefix.
        let rows: [(String, String?)] = [("claude-haiku-5", "disabled"), ("claude-sonnet-5-5", "between_tools"), ("claude-sonnet-5", "disabled"), ("claude-sonnet-4-6", "disabled"),
            ("claude-opus-5", nil), ("claude-opus-4-5", nil), ("claude-opus-4-6", nil), ("claude-opus-4-7", nil), ("claude-opus-4-8", nil), ("claude-fable-", nil), ("claude-mythos-", nil)]
        guard let row = rows.first(where: { model.hasPrefix($0.0) }) else { return (nil, nil) }
        return ("low", purpose == .answer ? nil : row.1)
    }
    /// `reasoning.effort`.
    static func openAI(_ model: String, _ purpose: StreamPurpose) -> String? {
        if model.contains("chat") || model.contains("-pro") { return nil }
        if purpose != .answer && ["gpt-6-luna", "gpt-6.1-terra", "gpt-5.6"].contains(where: model.hasPrefix) { return "none" }
        return ["gpt-5", "gpt-6", "o3", "o4"].contains(where: model.hasPrefix) ? "low" : nil
    }
}
