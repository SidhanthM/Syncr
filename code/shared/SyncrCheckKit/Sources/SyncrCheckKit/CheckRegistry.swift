import Foundation

// The check registry of `SyncrMacChecks` and `SyncrCompanionChecks` (no XCTest or Testing in Command Line Tools). A check is a
// name and a block that throws on failure. Failures are printed and the run goes on; a crash ends it.

public protocol NamedCheck {
    /// `area.what`, unique in its registry.
    var name: String { get }
    /// The command-line flags that run this check with the rest of its group (`--link` runs the group `link`).
    var groups: [String] { get }
    /// False for a check that runs only when its group or its name is asked for.
    var inFullRun: Bool { get }
}

/// A check that runs on the main thread and does not suspend: it may turn the main run loop itself.
public struct Check: NamedCheck {
    public let name: String
    public let groups: [String]
    public let inFullRun: Bool
    public let run: @MainActor () throws -> Void
    public init(_ name: String, _ groups: String..., inFullRun: Bool = true, run: @escaping @MainActor () throws -> Void) {
        self.name = name; self.groups = groups; self.inFullRun = inFullRun; self.run = run
    }
}

public struct AsyncCheck: NamedCheck {
    public let name: String
    public let groups: [String]
    public let inFullRun: Bool
    public let run: () async throws -> Void
    public init(_ name: String, _ groups: String..., inFullRun: Bool = true, run: @escaping () async throws -> Void) {
        self.name = name; self.groups = groups; self.inFullRun = inFullRun; self.run = run
    }
}

/// What the command line asks for: nothing (full run), `--<group>`, `--only <pattern>` (exact name, else substring) or
/// `--list`.
public struct CheckSelection<C: NamedCheck> {
    public let checks: [C]
    /// The arguments that chose them, as the summary line shows them.
    public let asked: String
    public let listOnly: Bool

    public struct Unknown: Error, CustomStringConvertible { public let description: String }

    public init(_ all: [C], arguments: [String]) throws {
        let names = all.map(\.name)
        precondition(Set(names).count == names.count, "two checks share a name")
        asked = arguments.joined(separator: " ")
        listOnly = arguments == ["--list"]
        if arguments.isEmpty || listOnly {
            checks = listOnly ? all : all.filter(\.inFullRun)
        } else if arguments.count == 2, arguments[0] == "--only" {
            let pattern = arguments[1]
            let exact = all.filter { $0.name == pattern }
            checks = exact.isEmpty ? all.filter { $0.name.contains(pattern) } : exact
            if checks.isEmpty { throw Unknown(description: "no check's name contains \"\(pattern)\"; --list shows the names") }
        } else {
            let group = arguments.count == 1 && arguments[0].hasPrefix("--") ? String(arguments[0].dropFirst(2)) : ""
            checks = all.filter { $0.groups.contains(group) }
            if checks.isEmpty {
                let groups = Set(all.flatMap(\.groups)).sorted().map { "--" + $0 }
                throw Unknown(description: "unknown arguments \"\(asked)\"; use --list, --only <pattern>, or one of \(groups.joined(separator: " "))")
            }
        }
    }

    public var listing: String {
        checks.map { $0.name + ($0.groups.isEmpty ? "" : "  [\($0.groups.joined(separator: ", "))]") + ($0.inFullRun ? "" : "  (not in the full run)") }
            .joined(separator: "\n")
    }
}

/// The failures of a run.
private struct Results {
    private(set) var failed = 0

    mutating func record(_ name: String, _ error: any Error) {
        failed += 1
        let reason = "\(error)".split(whereSeparator: \.isNewline).joined(separator: " | ")
        fflush(stdout)
        fputs("FAILED \(name): \(reason)\n", stderr)
    }

    /// Prints the summary line and returns the exit status.
    func finish(_ title: String, _ asked: String, ran: Int) -> Int32 {
        let what = asked.isEmpty ? title : "\(title) \(asked)"
        if failed == 0 { print("\(what): OK (\(ran) checks)"); return 0 }
        fflush(stdout)
        fputs("\(what): FAILED (\(failed) of \(ran) checks)\n", stderr)
        return 1
    }
}

private func select<C: NamedCheck>(_ all: [C], _ arguments: [String]) -> CheckSelection<C>? {
    do { return try CheckSelection(all, arguments: arguments) }
    catch { fputs("\(error)\n", stderr); return nil }
}

extension Check {
    /// Runs what `arguments` (without the program name) ask of `all`; returns 0, 1 for failures, 2 when nothing is selected.
    @MainActor public static func runAll(_ all: [Check], title: String, arguments: [String]) -> Int32 {
        guard let selection = select(all, arguments) else { return 2 }
        if selection.listOnly { print(selection.listing); return 0 }
        var results = Results()
        for check in selection.checks {
            do { try check.run() } catch { results.record(check.name, error) }
        }
        return results.finish(title, selection.asked, ran: selection.checks.count)
    }
}

extension AsyncCheck {
    /// As `Check.runAll`.
    public static func runAll(_ all: [AsyncCheck], title: String, arguments: [String]) async -> Int32 {
        guard let selection = select(all, arguments) else { return 2 }
        if selection.listOnly { print(selection.listing); return 0 }
        var results = Results()
        for check in selection.checks {
            do { try await check.run() } catch { results.record(check.name, error) }
        }
        return results.finish(title, selection.asked, ran: selection.checks.count)
    }
}
