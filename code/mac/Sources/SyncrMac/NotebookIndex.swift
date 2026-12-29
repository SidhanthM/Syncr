import Foundation

package struct IndexedNote: Equatable, Sendable {
    package var id: String
    package var title: String
    package var text: String
    package var writable: Bool
    package init(id: String, title: String, text: String, writable: Bool) {
        self.id = id; self.title = title; self.text = text; self.writable = writable
    }
}
/// Disposable per-note snapshot cache. Ownership and publication are main-confined; the supplied
/// reader keeps note handles on LibraryModel's worker. At most one read is queued per pass.
@MainActor package final class NotebookIndexUpdater {
    package struct Revision: Equatable {
        var id: String
        package var sequence: UInt64
        package var title: String
        package var writable: Bool
        package init(id: String, sequence: UInt64, title: String, writable: Bool) {
            self.id = id; self.sequence = sequence; self.title = title; self.writable = writable
        }
    }
    package struct Source: Equatable {
        package var folder: URL; package var notes: [Revision]
        package init(folder: URL, notes: [Revision]) { self.folder = folder; self.notes = notes }
    }
    package typealias Reader = (String, @escaping @MainActor (Result<IndexedNote, Error>) -> Void) -> Void
    private let source: () -> Source
    private let read: Reader
    private let publish: ([IndexedNote]) -> Void
    private var cache: [String: (revision: Revision, note: IndexedNote)] = [:]
    private var published: Source?
    private var cacheFolder: URL?
    private var pass: UUID?
    private var recover = false

    package init(source: @escaping () -> Source, read: @escaping Reader, publish: @escaping ([IndexedNote]) -> Void) {
        self.source = source; self.read = read; self.publish = publish
    }
    package func reset() {
        // Invalidate even an A -> B -> A folder switch while an old read is returning.
        pass = nil; published = nil; cacheFolder = nil; cache = [:]; recover = false
    }
    package func refresh(force: Bool = false) {
        if pass != nil { recover = recover || force; return }
        let wanted = source()
        guard force || wanted != published else { return }
        if force || wanted.folder != cacheFolder { cache = [:] }
        cacheFolder = wanted.folder
        let ids = Set(wanted.notes.map(\.id))
        cache = cache.filter { ids.contains($0.key) }
        let token = UUID(); pass = token
        var entries: [IndexedNote] = []
        func next(_ start: Int) {
            guard pass == token else { return }
            var i = start
            while i < wanted.notes.count {
                let revision = wanted.notes[i]
                if let cached = cache[revision.id], cached.revision == revision {
                    entries.append(cached.note); i += 1; continue
                }
                if !revision.writable {
                    let note = IndexedNote(id: revision.id, title: revision.title, text: "", writable: false)
                    cache[revision.id] = (revision, note); entries.append(note); i += 1; continue
                }
                let following = i + 1
                read(revision.id) { [self] result in
                    guard pass == token else { return }
                    // Never carry a previous successful entry across a failed changed-note read.
                    cache[revision.id] = nil
                    if case .success(let note) = result {
                        cache[revision.id] = (revision, note); entries.append(note)
                    }
                    next(following)
                }
                return
            }
            pass = nil
            let forceNext = recover; recover = false
            // Edits/deletes arriving during the pass must not publish stale entries. Reconcile
            // from live metadata even if no refresh notification was delivered during the read.
            guard source() == wanted else { refresh(force: forceNext); return }
            published = wanted; publish(entries)
            if forceNext { refresh(force: true) }
        }
        next(0)
    }
}

package struct NotebookMatch: Equatable {
    package var id: String
    var title: String
    package var line: String
    var offset: Int
}
package struct OutlineHeading: Equatable {
    var title: String; var level: Int; var offset: Int
    package init(title: String, level: Int, offset: Int) { self.title = title; self.level = level; self.offset = offset }
}
package struct NotebookIndex {
    package var notes: [IndexedNote] = [] { didSet { rebuildTagCache() } }
    /// Precomputed once per index build so reading the sidebar never re-parses Markdown across the whole library.
    package private(set) var tags: [(String, Int)] = []
    private var noteTags: [String: Set<String>] = [:]
    package init(notes: [IndexedNote] = []) {
        self.notes = notes
        rebuildTagCache()
    }
    private mutating func rebuildTagCache() {
        var counts: [String: Int] = [:]
        var byNote: [String: Set<String>] = [:]
        byNote.reserveCapacity(notes.count)
        for note in notes {
            let found = Set(Self.extractTags(in: note.text))
            if !found.isEmpty {
                byNote[note.id] = found
                for tag in found { counts[tag, default: 0] += 1 }
            }
        }
        noteTags = byNote
        tags = counts.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
    }
    package func resolve(_ title: String) -> IndexedNote? {
        // Duplicate titles resolve deterministically, never by index enumeration order.
        notes.sorted { $0.id < $1.id }.first { $0.title.caseInsensitiveCompare(title) == .orderedSame }
    }
    package func completions(_ prefix: String) -> [IndexedNote] {
        notes.filter { $0.title.lowercased().hasPrefix(prefix.lowercased()) }.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
    }
    private static func extractTags(in text: String) -> [String] {
        Markdown.lines(text).flatMap(\.spans).compactMap { if case .tag(let t) = $0.kind { return t }; return nil }
    }
    package func tagged(_ tag: String) -> [IndexedNote] { notes.filter { noteTags[$0.id]?.contains(tag) == true } }
    package func search(_ query: String) -> [NotebookMatch] {
        guard !query.isEmpty else { return [] }
        return notes.flatMap { note -> [NotebookMatch] in
            let lines = Markdown.lines(note.writable ? note.text : "").filter { $0.text.localizedCaseInsensitiveContains(query) }
            if lines.isEmpty && note.title.localizedCaseInsensitiveContains(query) { return [NotebookMatch(id: note.id, title: note.title, line: note.title, offset: 0)] }
            return lines.map { NotebookMatch(id: note.id, title: note.title, line: $0.text, offset: $0.range.location) }
        }
    }
    package static func outline(_ text: String) -> [OutlineHeading] {
        Markdown.lines(text).compactMap { line in
            guard case .heading(let level) = line.kind else { return nil }
            return OutlineHeading(title: String(line.text.dropFirst(line.prefix.length)), level: level, offset: line.range.location)
        }
    }
    /// Logseq's default journal title, `MMM do, yyyy`: "Dec 4th, 2026".
    package static func dailyTitle(_ date: Date = Date(), timeZone: TimeZone = .current) -> String {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = timeZone
        let day = calendar.component(.day, from: date)
        let ordinal = (11...13).contains(day) ? "th" : [1: "st", 2: "nd", 3: "rd"][day % 10] ?? "th"
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.calendar = calendar; f.timeZone = timeZone
        f.dateFormat = "MMM d'\(ordinal)', yyyy"
        return f.string(from: date)
    }
}

package struct MarkdownImport {
    package struct Entry: Equatable { var file: URL; package var title: String; package var notebook: String?; package var text: String }
    package var entries: [Entry] = []
    package var skipped: [String] = []
    package static func map(_ source: URL) throws -> MarkdownImport {
        let fm = FileManager.default
        let values = try source.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isSymbolicLink != true else { throw CocoaError(.fileReadNoPermission) }
        let directory = values.isDirectory == true
        let files: [URL]
        if directory {
            files = (fm.enumerator(at: source, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles])?.allObjects as? [URL] ?? []).sorted { $0.path < $1.path }
        } else { files = [source] }
        var result = MarkdownImport()
        for file in files {
            let v = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .isDirectoryKey])
            let rootPath = source.resolvingSymlinksInPath().path
            let filePath = file.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(file.lastPathComponent).path
            let relative = directory ? String(filePath.dropFirst(rootPath.count + 1)) : file.lastPathComponent
            if v.isSymbolicLink == true { result.skipped.append(relative); continue }
            if v.isDirectory == true { continue }
            guard v.isRegularFile == true, v.isSymbolicLink != true, file.pathExtension.lowercased() == "md" else { result.skipped.append(relative); continue }
            let data = try Data(contentsOf: file)
            guard String(data: data, encoding: .utf8) != nil, data.count <= 1_048_576 else { result.skipped.append(relative); continue }
            // The standard-library decoder retains an initial U+FEFF; Foundation's decoder may
            // consume it as a BOM. Stored Markdown must round-trip its actual UTF-8 bytes.
            let text = String(decoding: data, as: UTF8.self)
            guard !text.contains("\u{0}") else { result.skipped.append(relative); continue }
            let path = (relative as NSString).deletingLastPathComponent
            let notebook = directory ? notebookName(([source.lastPathComponent] + (path.isEmpty ? [] : path.components(separatedBy: "/"))).joined(separator: " › ")) : nil
            // Core stores LF only. LF documents round-trip byte-for-byte; CRLF input is normalized once.
            result.entries.append(Entry(file: file, title: file.deletingPathExtension().lastPathComponent, notebook: notebook,
                                        text: text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")))
        }
        return result
    }
    /// The core's rules for a notebook name (`validation.rs`), met here so that no folder name stops an import half way:
    /// no slash or control character, trimmed, at most 100 bytes, not a dot name, not Inbox.
    private static func notebookName(_ folders: String) -> String {
        var name = String(String.UnicodeScalarView(folders.unicodeScalars.map { $0 == "\\" || $0 == "/" || $0.properties.generalCategory == .control ? "-" : $0 }))
        name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        while name.utf8.count > 100 || name.last?.isWhitespace == true { name.removeLast() }
        if name.isEmpty || name == "." || name == ".." { return "Imported" }
        return name.lowercased() == "inbox" ? name + " (imported)" : name
    }
    package static func export(_ text: String, to file: URL) throws { try Data(text.utf8).write(to: file, options: .atomic) }
}
