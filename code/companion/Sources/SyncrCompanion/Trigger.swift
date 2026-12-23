import Foundation

public struct TriggerMachine {
    public var mode: CompanionMode = .whenAsked
    public var undismissedUnpinned = 0
    public var budgetReached = false
    public private(set) var inFlight = false
    public private(set) var changed = false
    public private(set) var lastActivity: TimeInterval = -.infinity
    public private(set) var lastPass: TimeInterval = -.infinity
    private var generation: UInt64 = 0
    private var sentGeneration: UInt64 = 0
    public init() {}
    public mutating func activity(at time: TimeInterval) { lastActivity = time; changed = true; generation &+= 1 }
    public mutating func idleActivity(at time: TimeInterval) { lastActivity = time }
    /// The timing rule alone: a pause of 3 s after the last change and 20 s since the last pass, in the mode that reads along.
    /// A host that keeps its own clock asks this too, so the numbers are in one place.
    public static func pauseDue(now: TimeInterval, lastActivity: TimeInterval, lastPause: TimeInterval, changed: Bool, mode: CompanionMode) -> Bool {
        mode == .thinksWithYou && changed && now - lastActivity >= 3 && now - lastPause >= 20
    }
    public func ready(at time: TimeInterval) -> Bool {
        !inFlight && !budgetReached && undismissedUnpinned < 3
            && Self.pauseDue(now: time, lastActivity: lastActivity, lastPause: lastPass, changed: changed, mode: mode)
    }
    public mutating func tick(at time: TimeInterval) -> Bool {
        guard ready(at: time) else { return false }
        begin(time); return true
    }
    public mutating func ask(at time: TimeInterval, confirmedBudget: Bool = false) throws {
        guard mode != .off else { throw CompanionError.off }
        guard !inFlight else { throw CompanionError.unavailable("Syncr is still answering. Try again in a moment.") }
        guard !budgetReached || confirmedBudget else { throw CompanionError.budget }
        begin(time)
    }
    private mutating func begin(_ time: TimeInterval) { inFlight = true; lastPass = time; sentGeneration = generation }
    public mutating func finish() { inFlight = false; changed = generation != sentGeneration }
}
public struct BudgetMeter: Codable, Sendable {
    public var day: String
    public var tokenLimit: Int; public var requestLimit: Int
    public private(set) var tokens: Int = 0; public private(set) var requests: Int = 0
    public private(set) var unmeteredRequests: Int = 0
    public var reached: Bool { tokens >= tokenLimit || unmeteredRequests >= requestLimit }
    public init(day: String, tokenLimit: Int = 100000, requestLimit: Int = 100) {
        self.day = day; self.tokenLimit = max(1, tokenLimit); self.requestLimit = max(1, requestLimit)
    }
    public mutating func record(_ usage: Usage, day newDay: String) {
        rollover(day: newDay); requests += 1
        if usage.reported { tokens += usage.total } else { unmeteredRequests += 1 }
    }
    public mutating func rollover(day newDay: String) { if day != newDay { day = newDay; tokens = 0; requests = 0; unmeteredRequests = 0 } }
    public static func dayKey(_ date: Date = Date()) -> String { let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; return f.string(from: date) }
}
