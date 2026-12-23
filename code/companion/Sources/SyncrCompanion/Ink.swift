import Foundation

/// What a host hands the engine so it can draw: the core's one prompt, its builder of the user message, and its reader behind
/// a small protocol. Passed per pass, so the reader can capture where this ask's sketch goes. This package never looks inside
/// what the reader makes.
public struct InkSupport: Sendable {
    /// `ink_prompt()`: for a drawing under text and for marks on handwriting.
    public var prompt: String
    /// The core's builder of a sketch's user message. A throw refuses the request ("Select some typed text to sketch.").
    public var queryBuilder: @Sendable (SketchQueryRequest) throws -> (context: String, changed: String)
    /// A new reader for one drawing, given the request it answers. A throw counts as a refusal.
    public var reader: @Sendable (RequestInput) throws -> any InkReader
    public init(prompt: String, queryBuilder: @escaping @Sendable (SketchQueryRequest) throws -> (context: String, changed: String),
                reader: @escaping @Sendable (RequestInput) throws -> any InkReader) {
        self.prompt = prompt; self.queryBuilder = queryBuilder; self.reader = reader
    }
}
/// What a sketch's user message is built from. The handwriting's clusters are in the host's own drawing request.
public struct SketchQueryRequest: Sendable {
    public var title, markdown: String
    /// UTF-8 bytes of `markdown`: the selection, else the changed passage.
    public var selection: ByteSpan?
    /// The user's words or the answer's brief, trimmed; empty when there are none. And the lines of the drawing this one
    /// changes, or empty.
    public var instruction, earlier: String
    public init(title: String, markdown: String, selection: ByteSpan?, instruction: String, earlier: String) {
        self.title = title; self.markdown = markdown; self.selection = selection
        self.instruction = instruction; self.earlier = earlier
    }
}
/// How long a sketch waits for the model, in seconds. See the README, "Ink".
public struct InkDeadlines: Sendable, Equatable {
    /// With no byte: when a second request is started beside the first, on a route that runs two at once.
    public var hedge: Double
    /// With no byte from any request: how long after the last one began before it is given up.
    public var firstByte: Double
    /// Silence after the first byte.
    public var stall: Double
    /// The most requests one sketch makes.
    public var attempts: Int
    public init(hedge: Double = 10, firstByte: Double = 20, stall: Double = 12, attempts: Int = 2) {
        self.hedge = hedge; self.firstByte = firstByte; self.stall = stall; self.attempts = attempts
    }
}
/// One drawing's bytes as they arrive, in; events, out. Called from the engine's actor, one call at a time.
public protocol InkReader: Sendable {
    func feed(_ bytes: Data) -> [InkEvent]
    /// The drawing's bytes ended: `done`, or `refused`.
    func finish() -> [InkEvent]
}
public struct InkEvent: Sendable {
    public enum Kind: Sendable, Equatable {
        /// A stage begins, with its caption; an element was drawn; the room under the text grew.
        case say, drawn, room, done, refused(String)
        /// No byte yet at `inkDeadlines.hedge`: a second request has just been started beside the first.
        case hedging
        /// The request stalled and is being made again: drop every stroke and caption of the drawing and wait for new ones.
        case restart
    }
    public var kind: Kind
    /// Whatever the host's reader made for this event (its strokes). Forwarded untouched.
    public var payload: (any Sendable)?
    public init(_ kind: Kind, payload: (any Sendable)? = nil) { self.kind = kind; self.payload = payload }
}
