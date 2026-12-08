import Foundation

/// What a host hands the engine so it can draw: the core's frozen prompt and schema, and the core's reader behind a small protocol.
/// Passed per pass, so the reader can capture where this ask's sketch goes. This package never looks inside what the reader makes.
public struct InkSupport: Sendable {
    /// `ink_prompt().bytes` and `ink_schema().bytes`, sent unchanged.
    public var prompt: Data
    public var schema: Data
    /// A new reader for one ink item, given the request it answers. A throw counts as a refusal.
    public var reader: @Sendable (RequestInput) throws -> any InkReader
    public init(prompt: Data, schema: Data, reader: @escaping @Sendable (RequestInput) throws -> any InkReader) {
        self.prompt = prompt; self.schema = schema; self.reader = reader
    }
}
/// One ink item's bytes as they arrive, in; events, out. Called from the engine's actor, one call at a time.
public protocol InkReader: Sendable {
    func feed(_ bytes: Data) -> [InkEvent]
    /// The item's bytes ended. An item that has not closed answers `.refused`; one that has answers nothing.
    func finish() -> [InkEvent]
}
public struct InkEvent: Sendable {
    public enum Kind: Sendable, Equatable { case skeletonReady, step, callout, done, refused(String) }
    public var kind: Kind
    /// Whatever the host's reader made for this event (its strokes). Forwarded untouched.
    public var payload: (any Sendable)?
    public init(_ kind: Kind, payload: (any Sendable)? = nil) { self.kind = kind; self.payload = payload }
}
