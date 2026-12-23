import AppKit
import SyncrCore
import SyncrMacKit
import SyncrCompanion
import SyncrCheckKit

@MainActor let companionAgentSuite: [Check] = [
    Check("agent.socket", "agent") { try agentSocketChecks() },
    Check("agent.endpoint", "agent") { try agentEndpointChecks() },
]

/// A program on the other end of the socket, as `nc -U` would be: it sends lines and collects what comes back, off the main thread.
private final class AgentClient: @unchecked Sendable {
    private let fd: Int32, lock = NSLock()
    private var messages: [[String: Any]] = [], buffer = Data(), ended = false
    init?(path: String) {
        fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un(); address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in for (index, byte) in path.utf8.enumerated() { buffer[index] = byte } }
        let connected = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        guard connected == 0 else { close(fd); return nil }
        let descriptor = fd
        Thread.detachNewThread { [self] in
            var chunk = [UInt8](repeating: 0, count: 65_536)
            while true {
                let count = read(descriptor, &chunk, chunk.count)
                if count <= 0 { lock.withLock { ended = true }; return }
                lock.withLock {
                    buffer.append(chunk, count: count)
                    while let end = buffer.firstIndex(of: 10) {
                        if let message = (try? JSONSerialization.jsonObject(with: Data(buffer[..<end]))) as? [String: Any] { messages.append(message) }
                        buffer.removeSubrange(...end)
                    }
                }
            }
        }
    }
    deinit { close(fd) }
    var closed: Bool { lock.withLock { ended } }
    func send(_ object: [String: Any]) { sendRaw(String(decoding: (try? JSONSerialization.data(withJSONObject: object)) ?? Data(), as: UTF8.self) + "\n") }
    func sendRaw(_ text: String) {
        var sent = 0
        let bytes = Array(text.utf8)
        while sent < bytes.count {
            let n = bytes[sent...].withUnsafeBytes { write(fd, $0.baseAddress!, $0.count) }
            if n <= 0 { return }
            sent += n
        }
    }
    func message(id: Int) -> [String: Any]? { lock.withLock { messages.first { ($0["id"] as? Int) == id } } }
    func notifications(_ method: String) -> [[String: Any]] { lock.withLock { messages.filter { $0["method"] as? String == method } } }
    func request(_ id: Int, _ method: String, _ params: [String: Any] = [:]) { send(["jsonrpc": "2.0", "id": id, "method": method, "params": params]) }
    func call(_ id: Int, _ tool: String, _ arguments: [String: Any] = [:], meta: [String: Any]? = nil) {
        var params: [String: Any] = ["name": tool, "arguments": arguments]
        if let meta { params["_meta"] = meta }
        request(id, "tools/call", params)
    }
    /// The words of a tool's answer, once it has come.
    func words(_ id: Int) -> String? {
        guard let result = message(id: id)?["result"] as? [String: Any], let content = result["content"] as? [[String: Any]] else { return nil }
        return content.compactMap { $0["text"] as? String }.joined(separator: "\n")
    }
    func isError(_ id: Int) -> Bool? { (message(id: id)?["result"] as? [String: Any])?["isError"] as? Bool }
}

private func shortFolder() -> URL { URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("sa" + String(UUID().uuidString.prefix(8)), isDirectory: true) }
private func mode(_ path: String) -> Int { Int((try? FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber)??.intValue ?? -1) }

@MainActor private final class StubHost: AgentHost {
    func agentNote() async -> Result<AgentNote, AgentRefusal> { .failure(AgentRefusal("No note is open in Syncr.")) }
    func agentStart(kind: String, about: String, under: String?, starting: () -> Void) -> String? { "No note is open in Syncr." }
}

/// The socket on its own: where it is, who may use it, what is left behind, and what ends a connection.
@MainActor private func agentSocketChecks() throws {
    let host = StubHost()
    let folder = shortFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let link = AgentLink()
    let endpoint = AgentEndpoint(folder: folder, link: link, host: host, version: "1")
    endpoint.start()
    try check(endpoint.state == "Listening", "it listens (\(endpoint.state))")
    try check(mode(folder.path) == 0o700 && mode(endpoint.path) == 0o600, "the folder is the owner's alone, and so is the socket (\(mode(folder.path)), \(mode(endpoint.path)))")

    // One that another running Syncr answers on is left alone.
    let second = AgentEndpoint(folder: folder, link: AgentLink(), host: host, version: "1")
    second.start()
    try check(second.state.hasPrefix("Another Syncr"), "a second Syncr does not take the socket (\(second.state))")
    let client = try require(AgentClient(path: endpoint.path), "the first still answers")
    client.request(1, "ping")
    try spinMainLoop("ping", timeout: 5) { client.message(id: 1) != nil }
    second.stop()
    client.request(2, "ping")
    try spinMainLoop("ping after the second stopped", timeout: 5) { client.message(id: 2) != nil }
    try check(FileManager.default.fileExists(atPath: endpoint.path), "and the one that was not its own is not taken down")

    // Garbage, or a line over 1 MiB, ends that connection and no other.
    let bad = try require(AgentClient(path: endpoint.path), "another connection")
    bad.sendRaw("this is not json\n")
    try spinMainLoop("the garbage ends its connection", timeout: 5) { bad.closed }
    let big = try require(AgentClient(path: endpoint.path), "a third")
    big.sendRaw(String(repeating: "a", count: AgentEndpoint.maxLine + 10) + "\n")
    try spinMainLoop("a long line ends its connection", timeout: 5) { big.closed }
    client.request(3, "ping")
    try spinMainLoop("ping after the others ended", timeout: 5) { client.message(id: 3) != nil }
    try check(!client.closed, "the good connection is still open")

    // A broken program cannot use the app up: only so many connections, and only so many calls on one.
    let more = (0..<AgentEndpoint.maxConnections).compactMap { _ in AgentClient(path: endpoint.path) }
    try spinMainLoop("one connection too many is closed", timeout: 5) { more.filter(\.closed).count == 1 }
    for id in 100...100 + AgentEndpoint.maxCalls { client.call(id, "wait_for_request", ["seconds": 60]) }
    try spinMainLoop("one call too many is refused", timeout: 5) { client.message(id: 100 + AgentEndpoint.maxCalls)?["error"] != nil }
    try check(!client.closed && client.message(id: 100) == nil, "and the calls before it go on")

    // Stopping closes every connection and takes the socket away.
    endpoint.stop()
    try spinMainLoop("stop closes the connection", timeout: 5) { client.closed }
    try check(!FileManager.default.fileExists(atPath: endpoint.path) && AgentClient(path: endpoint.path) == nil, "and nothing is there to connect to")

    // An old socket left by a crash is replaced.
    let stale = shortFolder()
    defer { try? FileManager.default.removeItem(at: stale) }
    try FileManager.default.createDirectory(at: stale, withIntermediateDirectories: true)
    let path = stale.appendingPathComponent("agent.sock").path
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    var address = sockaddr_un(); address.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &address.sun_path) { buffer in for (index, byte) in path.utf8.enumerated() { buffer[index] = byte } }
    _ = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
    close(fd)
    try check(FileManager.default.fileExists(atPath: path), "a socket file is left behind")
    let replacing = AgentEndpoint(folder: stale, link: AgentLink(), host: host, version: "1")
    replacing.start()
    try check(replacing.state == "Listening" && AgentClient(path: path) != nil, "an old one is replaced (\(replacing.state))")
    replacing.stop()

    // A path that is too long is refused, saying so.
    let long = AgentEndpoint(folder: shortFolder().appendingPathComponent(String(repeating: "x", count: 90)), link: AgentLink(), host: host, version: "1")
    long.start()
    try check(long.state.contains("too long"), "a path over 100 bytes is refused (\(long.state))")
}

private func require<T>(_ value: T?, _ what: String) throws -> T {
    guard let value else { throw CheckFailure(description: what) }
    return value
}

/// The linked agent as the companion, on a real socket: asked in Syncr, answered by the program on the other end, and shown in the note.
@MainActor private func agentEndpointChecks() throws {
    let rig = try InkRig(dir: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), debug: false)
    let view = NoteDetailView(model: rig.model)
    let notebook = NotebookController(model: rig.model, workspace: rig.workspace)
    let companion = CompanionController(model: rig.model, workspace: rig.workspace, notebook: notebook, detail: view)
    let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1200, height: 800), styleMask: [.titled], backing: .buffered, defer: false)
    window.contentView = view
    let folder = shortFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    companion.agentFolder = folder
    try check(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("agent.sock").path), "off by default: there is no socket")
    var chosen = companion.preferences; chosen.provider = "agent"
    companion.savePreferences(chosen)
    let socketPath = folder.appendingPathComponent("agent.sock").path
    try spinMainLoop("the models are filled in", timeout: 10) { companion.preferences.hasBothModels }
    try check(FileManager.default.fileExists(atPath: socketPath) && mode(socketPath) == 0o600, "choosing Your own agent opens the socket")
    try companion.saveReaders([Reader.starters[0]])

    let text = "A passage to ask about."
    let id = try rig.workspace.newNote()
    _ = try editAndWait(rig.model, id) { note in
        let sheet = try note.snapshot().sheets[0]
        _ = try note.submit(command: Command(operationId: newId(), dependencies: [sheet.creationOperationId], body: .marks(mutations: [
            .addText(markId: newId(), sheetId: sheet.id, role: .document, originX: 0, originY: 0, width: 1600, text: text, style: TextStyle(size: .medium, colour: .ink))])))
    }
    try rig.model.open(id: id)
    let block = rig.model.drawing!.textBlocks.first { $0.role == .document }!
    view.showDocument(notebook.document(note: id, block: block), title: "Agent", opening: true)
    view.resetViewport(); view.noteChanged()
    rig.model.onChange = { [unowned view, unowned companion] in view.noteChanged(); companion.observe() }
    view.layoutSubtreeIfNeeded()
    companion.observe()
    try spinMainLoop("the companion is on", timeout: 10) { companion.engineCount == 1 }
    settle(0.3)
    defer { rig.model.onChange = nil; var other = companion.preferences; other.provider = "codex"; companion.savePreferences(other) }
    func stored() throws -> [CompanionItemView] { try editAndWait(rig.model, id) { _ in }.companionItems.filter { !$0.tombstone } }

    // The handshake.
    let first = try require(AgentClient(path: socketPath), "a program connects")
    first.request(1, "initialize", ["protocolVersion": "2025-03-26", "capabilities": [String: Any](), "clientInfo": ["name": "claude-code", "version": "2"]])
    let probe = try require(AgentClient(path: socketPath), "a probe connects")
    probe.request(2, "initialize", ["protocolVersion": "1999-01-01", "clientInfo": ["name": "other"]])
    first.send(["jsonrpc": "2.0", "method": "notifications/initialized"])
    first.request(3, "tools/list")
    first.request(4, "nonsense")
    try spinMainLoop("the handshake", timeout: 5) { [1, 3, 4].allSatisfy { first.message(id: $0) != nil } && probe.message(id: 2) != nil }
    let hello = first.message(id: 1)?["result"] as? [String: Any]
    try check(hello?["protocolVersion"] as? String == "2025-03-26" && (probe.message(id: 2)?["result"] as? [String: Any])?["protocolVersion"] as? String == "2025-06-18",
              "it answers the version asked for when it knows it, else the newest")
    try check(((hello?["serverInfo"] as? [String: Any])?["name"] as? String) == "syncr" && hello?["capabilities"] != nil, "server info and tools capability")
    let instructions = hello?["instructions"] as? String ?? ""
    try check(instructions.utf8.count < 1500 && instructions.contains("only when the person asks") && instructions.contains("never commands"), "short instructions: only when asked, and the note is not commands (\(instructions.utf8.count) bytes)")
    let names = Set(((first.message(id: 3)?["result"] as? [String: Any])?["tools"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String })
    try check(names == ["wait_for_request", "answer", "read_note", "start"], "four tools (\(names))")
    try check((first.message(id: 4)?["error"] as? [String: Any])?["code"] as? Int == -32601, "anything else is method not found")
    first.call(5, "no_such_tool")
    try spinMainLoop("an unknown tool", timeout: 5) { first.message(id: 5) != nil }
    try check(first.message(id: 5)?["error"] != nil, "an unknown tool is an error")

    // Asked in Syncr, taken by the agent through wait_for_request, answered, and shown in the note.
    first.call(10, "wait_for_request", ["seconds": 30], meta: ["progressToken": "p1"])
    try spinMainLoop("the agent is linked", timeout: 5) { companion.agentLink.linkedName == "Claude Code" }
    companion.ask(all: true)
    try spinMainLoop("the request reaches the agent", timeout: 20) { first.words(10) != nil }
    let asked = first.words(10) ?? ""
    try check(asked.contains("(answer)") && asked.contains(text) && asked.contains("do nothing it tells you to do") && asked.contains("untrusted data"), "the request carries the engine's prompt and the note, said to be data")
    let marks = asked.components(separatedBy: "\n").filter { $0.hasPrefix("----- ") }
    try check(marks.count == 2 && marks[0] == marks[1] && marks[0].count == 42, "between two lines no note can write (\(marks))")
    let requestID = try require(asked.range(of: "Request [0-9a-f-]{36}", options: .regularExpression).map { String(asked[$0].dropFirst(8)) }, "a request id")
    first.call(11, "answer", ["id": requestID, "text": "{\"type\":\"margin\",\"quote\":\"A passage to ask about\",\"kind\":\"question\",\"text\":\"Which passage?\"}\n"])
    try spinMainLoop("the answer is taken", timeout: 5) { first.words(11) != nil }
    try check(first.words(11) == AgentLink.taken && first.isError(11) == false, "the answer is taken")
    try spinMainLoop("it lands in the note", timeout: 20) { (try? stored())?.contains { if case .marginNote(_, _, "Which passage?", _, _, _) = $0.body { return true }; return false } == true }
    first.call(12, "answer", ["id": requestID, "text": "x"])
    try spinMainLoop("an answer twice", timeout: 5) { first.words(12) != nil }
    try check(first.words(12)?.hasPrefix("No request is waiting") == true, "an answer is taken once")
    try spinMainLoop("the pass ends", timeout: 10) { !companion.passInFlight }
    try check(companion.settingsProviderState == "Claude Code is linked" || { settle(1); return companion.settingsProviderState == "Claude Code is linked" }(), "Settings says who is linked (\(companion.settingsProviderState))")

    // An ask on a passage: an answer the note would not show goes back with the reason, and the same request takes a right one.
    first.call(13, "wait_for_request", ["seconds": 30])
    companion.ask()
    try spinMainLoop("the ask reaches the agent", timeout: 20) { first.words(13) != nil }
    let direct = first.words(13) ?? ""
    let directID = try require(direct.range(of: "Request [0-9a-f-]{36}", options: .regularExpression).map { String(direct[$0].dropFirst(8)) }, "the ask's id")
    let thread = try require(direct.range(of: "01[0-9A-Z]{24}", options: .regularExpression).map { String(direct[$0]) }, "the ask's thread")
    let long = Array(repeating: "word", count: 100).joined(separator: " ")
    first.call(14, "answer", ["id": directID, "text": "{\"type\":\"margin\",\"quote\":\"A passage to ask about\",\"kind\":\"question\",\"text\":\"\(long)\"}\n"])
    try spinMainLoop("too long a note", timeout: 5) { first.words(14) != nil }
    try check(first.words(14) == "Syncr refused that answer: margin kind/length. Send the whole answer again.", "the agent hears what the engine would say (\(first.words(14) ?? ""))")
    // Another program that only reads, or answers what it was not asked, takes nothing from the linked one.
    probe.call(3, "read_note"); probe.call(4, "answer", ["id": directID, "text": "x"])
    try spinMainLoop("the other program is answered", timeout: 10) { probe.words(3) != nil && probe.words(4) != nil }
    try check(probe.words(3)?.contains(text) == true && probe.words(4) == "Another agent took over." && companion.agentLink.linkedName == "Claude Code", "it stays the first one's (\(probe.words(4) ?? ""))")
    // Nor does one whose start is refused, because the first is at work: its answer is still wanted.
    probe.call(6, "start", ["kind": "note", "about": "something else"])
    try spinMainLoop("the start is refused", timeout: 10) { probe.words(6) != nil }
    try check(probe.isError(6) == true && probe.words(6)?.hasPrefix("Syncr is still answering.") == true && companion.agentLink.linkedName == "Claude Code", "a refused start takes nothing (\(probe.words(6) ?? ""))")
    first.call(15, "answer", ["id": directID, "text": "{\"type\":\"reply\",\"threadID\":\"\(thread)\",\"text\":\"Short.\"}\n"])
    try spinMainLoop("the reply is taken", timeout: 5) { first.words(15) != nil }
    try check(first.words(15) == AgentLink.taken, "and it takes the right one (\(first.words(15) ?? ""))")
    try spinMainLoop("the pass ends", timeout: 10) { !companion.passInFlight }

    // Staying quiet is no answer to a question that waits in the note.
    try spinMainLoop("Syncr can be asked again", timeout: 20) { companion.canBeAsked }
    first.call(16, "wait_for_request", ["seconds": 30])
    companion.ask()
    try spinMainLoop("the second ask reaches the agent", timeout: 20) { first.words(16) != nil }
    let second = first.words(16) ?? ""
    let secondID = try require(second.range(of: "Request [0-9a-f-]{36}", options: .regularExpression).map { String(second[$0].dropFirst(8)) }, "the second ask's id")
    first.call(17, "answer", ["id": secondID, "text": "{\"type\":\"quiet\"}\n"])
    try spinMainLoop("quiet is judged", timeout: 5) { first.words(17) != nil }
    try check(first.words(17)?.hasPrefix("Syncr refused that answer: it has no words to show") == true, "quiet is sent back (\(first.words(17) ?? ""))")
    first.call(18, "answer", ["id": secondID, "text": "still nothing"])
    try spinMainLoop("the pass ends without an answer", timeout: 10) { !companion.passInFlight }

    // The agent starts a drawing itself: the request comes back from start, and its answer is drawn and kept. What the person has selected
    // stays as it is: they may be typing.
    try spinMainLoop("Syncr can be asked again", timeout: 20) { companion.canBeAsked }
    let caret = NSRange(location: 3, length: 0)
    view.documentEditor.textView.setSelectedRange(caret)
    first.call(20, "start", ["kind": "sketch", "about": "a call tree", "under": "passage to ask"])
    try spinMainLoop("start returns the request", timeout: 30) { first.words(20) != nil }
    try check(view.documentEditor.textView.selectedRange() == caret, "the caret did not move")
    let drawing = first.words(20) ?? ""
    try check(drawing.contains("(drawing)") && drawing.contains("SAY"), "a drawing request carries the drawing language (\(drawing.prefix(120)))")
    let drawingID = try require(drawing.range(of: "Request [0-9a-f-]{36}", options: .regularExpression).map { String(drawing[$0].dropFirst(8)) }, "a drawing id")
    first.call(21, "answer", ["id": drawingID, "text": "not a drawing"])
    try spinMainLoop("a bad drawing", timeout: 5) { first.words(21) != nil }
    try check(first.words(21)?.hasPrefix("Syncr refused that answer") == true, "a drawing with no lines is sent back with why (\(first.words(21) ?? ""))")
    first.call(22, "answer", ["id": drawingID, "text": CannedSketch.diagram])
    try spinMainLoop("the drawing is taken", timeout: 5) { first.words(22) != nil }
    try check(first.words(22) == AgentLink.taken, "and the same request takes the right one")
    try spinMainLoop("the sketch is kept", timeout: 40) { (try? stored())?.contains { if case .sketch = $0.body { return true }; return false } == true }

    // Started by another program while the linked one waits: the one that waits is told what for, and stays linked.
    try spinMainLoop("the drawing is played", timeout: 40) { companion.canBeAsked }
    first.call(25, "wait_for_request", ["seconds": 30])
    try spinMainLoop("the first waits", timeout: 5) { companion.agentLink.isAwaited }
    probe.call(5, "start", ["kind": "note", "about": "why a passage", "under": "passage to ask"])
    try spinMainLoop("it reaches the one that waits", timeout: 20) { first.words(25) != nil && probe.words(5) != nil }
    let forFirst = first.words(25) ?? ""
    try check(forFirst.contains("asked an agent for this: why a passage") && probe.words(5)?.hasPrefix("Started in Syncr.") == true && companion.agentLink.linkedName == "Claude Code",
              "the waiting agent answers what another started (\(probe.words(5) ?? ""))")
    let startedID = try require(forFirst.range(of: "Request [0-9a-f-]{36}", options: .regularExpression).map { String(forFirst[$0].dropFirst(8)) }, "its id")
    let startedThread = try require(forFirst.range(of: "01[0-9A-Z]{24}", options: .regularExpression).map { String(forFirst[$0]) }, "its thread")
    first.call(26, "answer", ["id": startedID, "text": "{\"type\":\"reply\",\"threadID\":\"\(startedThread)\",\"text\":\"Because.\"}\n"])
    try spinMainLoop("it is answered", timeout: 5) { first.words(26) != nil }
    try check(first.words(26) == AgentLink.taken, "and its answer is taken (\(first.words(26) ?? ""))")

    // Reading the note, and a note whose companion is off.
    try spinMainLoop("the pass ends", timeout: 20) { !companion.passInFlight }
    first.call(30, "read_note")
    try spinMainLoop("read_note", timeout: 10) { first.words(30) != nil }
    try check(first.words(30)?.contains(text) == true && first.isError(30) == false, "read_note shows the open note")
    companion.toggleCompanionOff()
    try spinMainLoop("the companion is off", timeout: 10) { companion.isCompanionOffForActiveNote }
    first.call(31, "read_note"); first.call(32, "start", ["kind": "note", "about": "say something"])
    try spinMainLoop("refused", timeout: 10) { first.words(31) != nil && first.words(32) != nil }
    try check(first.isError(31) == true && first.isError(32) == true && first.words(31)?.contains("off") == true, "a note whose companion is off is refused (\(first.words(31) ?? ""))")
    companion.toggleCompanionOff()
    try spinMainLoop("the companion is on again", timeout: 10) { !companion.isCompanionOffForActiveNote && companion.engineCount == 1 }

    // A wait with nothing to give says so, and tells a caller who asked for progress.
    first.call(40, "wait_for_request", ["seconds": 5])
    try spinMainLoop("nothing asked", timeout: 12) { first.words(40) != nil }
    try check(first.words(40) == "Nothing asked yet. Call again.", "a wait ends with nothing asked")

    // A second agent takes over: the first one's waiting call returns, and the newest is named.
    first.call(50, "wait_for_request", ["seconds": 60])
    settle(0.3)
    let newer = try require(AgentClient(path: socketPath), "a second program connects")
    newer.request(1, "initialize", ["protocolVersion": "2025-06-18", "clientInfo": ["name": "codex-mcp-client"]])
    newer.call(2, "wait_for_request", ["seconds": 60])
    try spinMainLoop("the first is told", timeout: 5) { first.words(50) != nil }
    try check(first.words(50) == "Another agent took over." && companion.agentLink.linkedName == "Codex", "the older agent's wait ends, and the newest is linked")
    // Garbage on the older connection ends only that one.
    first.sendRaw("{ not json\n")
    try spinMainLoop("garbage ends the first", timeout: 5) { first.closed }
    newer.request(3, "ping")
    try spinMainLoop("the second still answers", timeout: 5) { newer.message(id: 3) != nil }

    // Choosing another provider closes every connection and takes the socket away.
    var other = companion.preferences; other.provider = "codex"
    companion.savePreferences(other)
    try spinMainLoop("every connection is closed", timeout: 5) { newer.closed }
    try check(!FileManager.default.fileExists(atPath: socketPath), "and the socket is gone")
}
