import Foundation

/// What a host hands the engine so it can draw: the core's prompts and schemas (diagram + handwriting marks),
/// and the core's reader behind a small protocol. Passed per pass, so the reader can capture where this ask's
/// sketch goes. This package never looks inside what the reader makes.
public struct InkSupport: Sendable {
    /// `ink_prompt().bytes` and `ink_schema().bytes` for diagram frames (`graph`, `grid`, `axes`).
    public var prompt: Data
    public var schema: Data
    /// `ink_marks_prompt().bytes` and `ink_marks_schema().bytes` for handwriting marks (`canvas_anchor`).
    /// Falls back to `prompt` / `schema` when nil.
    public var marksPrompt: Data?
    public var marksSchema: Data?
    /// The core's builder of a sketch's user message. Nil: this package sends the passage and its paragraph.
    /// A throw refuses the request ("Select some typed text to sketch.").
    public var queryBuilder: (@Sendable (SketchQueryRequest) throws -> (context: String, changed: String))?
    /// A new reader for one ink item, given the request it answers. A throw counts as a refusal.
    public var reader: @Sendable (RequestInput) throws -> any InkReader
    public init(prompt: Data, schema: Data, marksPrompt: Data? = nil, marksSchema: Data? = nil,
                queryBuilder: (@Sendable (SketchQueryRequest) throws -> (context: String, changed: String))? = nil,
                reader: @escaping @Sendable (RequestInput) throws -> any InkReader) {
        self.prompt = prompt; self.schema = schema; self.marksPrompt = marksPrompt; self.marksSchema = marksSchema; self.queryBuilder = queryBuilder; self.reader = reader
    }
}
/// What a sketch's user message is built from.
public struct SketchQueryRequest: Sendable {
    public var title, markdown: String
    /// UTF-8 bytes of `markdown`: the selection, else the changed passage.
    public var selection: ByteSpan?
    public var clusters: [Int]
    /// The user's words or the answer's brief, trimmed; empty when there are none. And the frame asked for, or empty.
    public var instruction, preferredFrame: String
    public init(title: String, markdown: String, selection: ByteSpan?, clusters: [Int], instruction: String, preferredFrame: String) {
        self.title = title; self.markdown = markdown; self.selection = selection; self.clusters = clusters
        self.instruction = instruction; self.preferredFrame = preferredFrame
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
    public init(hedge: Double = 6, firstByte: Double = 12, stall: Double = 12, attempts: Int = 2) {
        self.hedge = hedge; self.firstByte = firstByte; self.stall = stall; self.attempts = attempts
    }
}
/// One ink item's bytes as they arrive, in; events, out. Called from the engine's actor, one call at a time.
public protocol InkReader: Sendable {
    func feed(_ bytes: Data) -> [InkEvent]
    /// The item's bytes ended. Parses/synthesizes the item or returns `.refused`.
    func finish() -> [InkEvent]
}
public struct InkEvent: Sendable {
    public enum Kind: Sendable, Equatable {
        case skeletonReady, step, callout, done, refused(String)
        /// What the item is so far (the host reader's own payload). Arrives before `skeletonReady`; the newest replaces the others.
        case header
        /// No byte yet at `inkDeadlines.hedge`: a second request has just been started beside the first.
        case hedging
        /// The request stalled and is being made again: drop every stroke and header of the item and wait for new ones.
        case restart
    }
    public var kind: Kind
    /// Whatever the host's reader made for this event (its strokes). Forwarded untouched.
    public var payload: (any Sendable)?
    public init(_ kind: Kind, payload: (any Sendable)? = nil) { self.kind = kind; self.payload = payload }
}
