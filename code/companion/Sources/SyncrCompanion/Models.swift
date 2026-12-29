import Foundation

public enum CompanionError: Error, CustomStringConvertible, LocalizedError {
    public var errorDescription: String? { description }
    case invalid(String), unavailable(String), transport(Int), budget, off
    public var description: String {
        switch self {
        case .invalid(let s): return "The answer could not be used (\(s)). Ask again."
        case .unavailable(let s): return s
        case .transport(401), .transport(403): return "The sign-in or API key was refused. Check it in Settings, under Providers."
        case .transport(429): return "Too many requests just now. Try again in a minute."
        case .transport(let n): return "The service had a problem (\(n)). Try again."
        case .budget: return "Today’s limit is used up. Ask again to send this one anyway."
        case .off: return "The companion is off for this note."
        }
    }
}
public enum CompanionMode: String, Codable, CaseIterable, Sendable { case off, whenAsked, thinksWithYou }
public struct Reader: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var description: String
    public init(id: String, name: String, description: String) { self.id = id; self.name = name; self.description = description }
    public static let starters = [
        Reader(id: "staff-engineer", name: "Staff engineer", description: "A staff engineer who distrusts caches; question invariants and failure modes."),
        Reader(id: "editor", name: "Editor", description: "An editor who asks what the writer means; notice gaps in the argument."),
        Reader(id: "investor", name: "Investor", description: "An investor who tests assumptions, incentives, and evidence."),
        Reader(id: "professor", name: "Professor", description: "A professor who asks for the missing step, not the final answer.")]
    public static func load(at url: URL) throws -> [Reader] {
        if !FileManager.default.fileExists(atPath: url.path) { try save(starters, at: url); return starters }
        let data = try Data(contentsOf: url)
        guard data.count <= maxBytes else { throw CompanionError.invalid("readers file too large") }
        let file = try JSONDecoder().decode(ReaderFile.self, from: data)
        guard file.version == 1 else { throw CompanionError.invalid("readers version") }
        try validate(file.readers); return file.readers
    }
    public static func validate(_ readers:[Reader]) throws {
        guard (1...100).contains(readers.count), Set(readers.map(\.id)).count == readers.count,
              readers.allSatisfy({ !$0.id.isEmpty && $0.id.utf8.count <= 128 && !$0.name.isEmpty && $0.name.utf8.count <= 128 && $0.description.utf8.count <= 4096 && !($0.id + $0.name + $0.description).contains("\0") }) else { throw CompanionError.invalid("readers file") }
    }
    public static func save(_ readers: [Reader], at url: URL) throws {
        try validate(readers)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(ReaderFile(version: 1, readers: readers))
        // What is written must load again.
        guard data.count <= maxBytes else { throw CompanionError.unavailable("The readers are too long together. Shorten their instructions.") }
        // A file that cannot be read is the owner's all the same: it is kept beside the new one.
        if FileManager.default.fileExists(atPath: url.path), (try? load(at: url)) == nil {
            try FileManager.default.moveItem(at: url, to: url.deletingPathExtension().appendingPathExtension("unreadable-\(UUID().uuidString).json"))
        }
        try data.write(to: url, options: .atomic)
    }
    private static let maxBytes = 262144
}
private struct ReaderFile: Codable { var version: Int; var readers: [Reader] }
public struct ByteSpan: Codable, Equatable, Sendable {
    public var start: Int; public var end: Int
    public init(start: Int, end: Int) { self.start = start; self.end = end }
}
/// A rectangle on the page: canvas units, or 0–1 coordinates of the page picture in a model's region note.
public struct CanvasRegion: Codable, Equatable, Sendable {
    public var x: Double; public var y: Double; public var width: Double; public var height: Double
    public init(x:Double,y:Double,width:Double,height:Double) { self.x = x; self.y = y; self.width = width; self.height = height }
}
public enum PassageFinder {
    /// Where `quote` stands in `text`. If repeated: inside `near`, else nearest to it, else the first.
    public static func find(_ quote: String, in text: String, near: ByteSpan? = nil) -> ByteSpan? {
        guard !quote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, quote.utf8.count <= 16384 else { return nil }
        var found: [ByteSpan] = []
        var from = text.startIndex
        while let range = text.range(of: quote, range: from..<text.endIndex) {
            found.append(span(range, text)); from = range.upperBound
            if near == nil { break }
        }
        if found.isEmpty {
            let parts = quote.split(whereSeparator: { $0.isWhitespace }).map { NSRegularExpression.escapedPattern(for: String($0)) }
            guard !parts.isEmpty, let regex = try? NSRegularExpression(pattern: parts.joined(separator: "\\s+")) else { return nil }
            let all = regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
            found = (near == nil ? Array(all.prefix(1)) : all).compactMap { Range($0.range, in: text).map { span($0, text) } }
        }
        guard let near else { return found.first }
        func gap(_ s: ByteSpan) -> Int { max(0, max(s.start - near.end, near.start - s.end)) }
        return found.first { $0.start >= near.start && $0.end <= near.end } ?? found.min { gap($0) < gap($1) }
    }
    private static func span(_ range: Range<String.Index>, _ text: String) -> ByteSpan {
        ByteSpan(start: text[..<range.lowerBound].utf8.count, end: text[..<range.upperBound].utf8.count)
    }
}
public struct Source: Codable, Equatable, Sendable {
    public var title: String; public var url: String
    public init(title: String, url: String) { self.title = title; self.url = url }
}
public struct Conversation: Codable, Equatable, Sendable {
    public var id: String; public var quote: String; public var kind: String; public var text: String; public var reader: String; public var state: String; public var messages: [ConversationMessage]
    public init(id: String, quote: String, kind: String, text: String, reader: String, state: String, messages: [ConversationMessage]) {
        self.id = id; self.quote = quote; self.kind = kind; self.text = text; self.reader = reader; self.state = state; self.messages = messages
    }
}
public struct ConversationMessage: Codable, Equatable, Sendable {
    public var who: String; public var text: String; public var sources: [Source]
    public init(who: String, text: String, sources: [Source] = []) { self.who = who; self.text = text; self.sources = sources }
}
public struct RequestInput: Codable, Sendable {
    public var tell: String; public var reader: Reader; public var markdown: String
    public var changed: ByteSpan?; public var selection: ByteSpan?; public var threads: [Conversation]
    public var instruction: String; public var web: Bool; public var pagePNG: Data?
    public var pageRegion: CanvasRegion? = nil
    public var images: [NoteImage] = []
    /// A sketch over handwriting: the numbers of the core's clusters, as tagged in `pagePNG`, which is then the tagged crop.
    public var clusters: [Int] = []
    /// A direct ask with its own thread: answered by `reply` items on this ID, not margin items.
    public var askThreadID: String? = nil
    /// For a pause: one picture of what was newly written by hand, at most `writingSide` across. Only the first look gets it.
    public var writingPNG: Data? = nil
    public static let writingSide = 768
    /// For a pause: a `?` or `=` was left open, so the first look may not decide to stay quiet.
    public var mustAnswer = false
    /// For a sketch: note title and the lines of the drawing being changed, or empty. Only the host's query builder reads them.
    public var noteTitle: String = ""
    public var earlier: String = ""
    public var attachments: [NoteImage] { images + (pagePNG.map { [NoteImage(id: "ink-page", data: $0)] } ?? []) }
    /// Handwriting with nothing to quote: the page picture is all there is, so margin notes point at a region of it.
    public var isInkOnly: Bool { markdown.isEmpty && pagePNG != nil }
    public static let defaultInstruction = "Ask a question that sharpens this thought."
    public init(tell: String = "", reader: Reader = Reader.starters[0], markdown: String, changed: ByteSpan? = nil, selection: ByteSpan? = nil, threads: [Conversation] = [], instruction: String = RequestInput.defaultInstruction, web: Bool = false, pagePNG: Data? = nil, images: [NoteImage] = [], askThreadID: String? = nil, noteTitle: String = "", earlier: String = "") {
        self.askThreadID = askThreadID; self.noteTitle = noteTitle; self.earlier = earlier
        self.tell = tell; self.reader = reader; self.markdown = markdown; self.changed = changed; self.selection = selection; self.threads = threads; self.instruction = instruction; self.web = web; self.pagePNG = pagePNG; self.images = images
    }
    private enum CodingKeys: String, CodingKey { case tell, reader, markdown, changed, selection, threads, instruction, web, pagePNG, pageRegion, images, askThreadID, clusters, noteTitle, earlier, writingPNG }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        tell = try c.decodeIfPresent(String.self, forKey: .tell) ?? ""
        reader = try c.decodeIfPresent(Reader.self, forKey: .reader) ?? Reader.starters[0]
        markdown = try c.decode(String.self, forKey: .markdown)
        changed = try c.decodeIfPresent(ByteSpan.self, forKey: .changed); selection = try c.decodeIfPresent(ByteSpan.self, forKey: .selection)
        threads = try c.decodeIfPresent([Conversation].self, forKey: .threads) ?? []
        instruction = try c.decodeIfPresent(String.self, forKey: .instruction) ?? Self.defaultInstruction
        web = try c.decodeIfPresent(Bool.self, forKey: .web) ?? false
        pagePNG = try c.decodeIfPresent(Data.self, forKey: .pagePNG); pageRegion = try c.decodeIfPresent(CanvasRegion.self, forKey: .pageRegion)
        images = try c.decodeIfPresent([NoteImage].self, forKey: .images) ?? []
        askThreadID = try c.decodeIfPresent(String.self, forKey: .askThreadID)
        clusters = try c.decodeIfPresent([Int].self, forKey: .clusters) ?? []
        noteTitle = try c.decodeIfPresent(String.self, forKey: .noteTitle) ?? ""
        earlier = try c.decodeIfPresent(String.self, forKey: .earlier) ?? ""
        writingPNG = try c.decodeIfPresent(Data.self, forKey: .writingPNG)
    }
    /// The size and image limits every request obeys.
    public func validate() throws {
        guard markdown.utf8.count <= 1048576, tell.utf8.count <= 4096, instruction.utf8.count <= 131072, threads.count <= 1000, reader.description.utf8.count <= 4096, reader.name.utf8.count <= 128, (pagePNG?.count ?? 0) <= 4 * 1024 * 1024 else { throw CompanionError.invalid("request limit") }
        // The core gives at most 24 clusters, and their numbers mean nothing without the picture that shows them.
        guard clusters.isEmpty || (pagePNG != nil && clusters.count <= 24 && clusters.allSatisfy { $0 > 0 }) else { throw CompanionError.invalid("request clusters") }
        if let png = writingPNG {
            // A PNG's width and height stand at bytes 16 to 23.
            let head = [UInt8](png.prefix(24))
            func side(_ at: Int) -> Int { head[at..<at + 4].reduce(0) { $0 << 8 | Int($1) } }
            guard png.count <= 4 * 1024 * 1024, head.count == 24, head.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]),
                  (1...Self.writingSide).contains(side(16)), (1...Self.writingSide).contains(side(20)) else { throw CompanionError.invalid("writing picture") }
        }
        let sent = attachments
        guard sent.count <= 4, sent.reduce(0, { $0 + $1.data.count }) <= 12 * 1024 * 1024,
              sent.allSatisfy({ ["image/png", "image/jpeg"].contains($0.mimeType) && !$0.data.isEmpty && $0.id.utf8.count <= 128 }) else { throw CompanionError.invalid("request images") }
        let size: Int = markdown.utf8.count + noteTitle.utf8.count + earlier.utf8.count + tell.utf8.count + instruction.utf8.count + reader.description.utf8.count + threads.reduce(0) { $0 + $1.id.utf8.count + $1.quote.utf8.count + $1.text.utf8.count + $1.messages.reduce(0) { $0 + $1.text.utf8.count + 32 } + 64 }
        guard size <= 2 * 1024 * 1024 else { throw CompanionError.invalid("request context limit") }
    }
}
public struct Usage: Codable, Equatable, Sendable {
    public var input: Int; public var output: Int; public var cacheRead: Int; public var cacheWrite: Int; public var reported: Bool
    public var total: Int { input + output + cacheRead + cacheWrite }
    public init(input: Int = 0, output: Int = 0, cacheRead: Int = 0, cacheWrite: Int = 0, reported: Bool = true) {
        self.input = max(0, input); self.output = max(0, output); self.cacheRead = max(0, cacheRead); self.cacheWrite = max(0, cacheWrite); self.reported = reported
    }
}
public struct ProviderModel: Codable, Equatable, Identifiable, Sendable {
    public var id: String; public var name: String
    public var inputCost: Double?; public var outputCost: Double?
    /// The thinking levels it takes, least first; empty when it has none or none are known.
    public var levels: [String]
    public init(id: String, name: String, inputCost: Double? = nil, outputCost: Double? = nil, levels: [String] = []) {
        self.id = id; self.name = name; self.inputCost = inputCost; self.outputCost = outputCost; self.levels = levels
    }
    /// The level this model uses when `wanted` is asked for: that one, else the next above it, else its highest. pi-ai's rule.
    public func level(for wanted: String) -> String? {
        let order = ["off", "minimal", "low", "medium", "high", "xhigh", "max"]
        guard let at = order.firstIndex(of: wanted) else { return levels.first }
        return order[at...].first(where: levels.contains) ?? order[..<at].last(where: levels.contains)
    }
}
public protocol CompanionProvider: Sendable {
    func signInState() async -> String
    func models() async throws -> [ProviderModel]
    func stream(_ request: StreamRequest) -> AsyncThrowingStream<ProviderStreamEvent, Error>
    func streamPreview(_ request: StreamRequest) throws -> String
    func cancelStream() async
    func warmUp(model: String)
    func shutdown() async
    /// Whether this route can stream a follow-up sketch concurrently with an active answer stream.
    var supportsConcurrentStreams: Bool { get }
    /// How long a sketch waits on this route, when it is not the usual: an agent answers whole, not in tokens.
    func inkDeadlines(model: String) -> InkDeadlines?
}
