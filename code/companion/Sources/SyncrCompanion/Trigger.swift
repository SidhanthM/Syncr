import Foundation

/// When Syncr may speak by itself (answers-v1, "Asked, or inferred"). The one rule both hosts ask while a note is set to
/// "when I pause"; its cases are in `code/shared/companion/pause-v1.json`, which the phone's copy of it runs too.
public enum PauseRule {
    /// The last thing written: a `?` or `=` typed, or told by the core's `written_sign`.
    public enum Sign: String, Codable, Sendable { case none, question, equals }
    /// Why Syncr may speak by itself. A host passes it on to the anchor it stores (the core's `Began`; none there means asked).
    /// A question or a sum opens an answer; `noticed` is one folded line, "Syncr noticed".
    public enum Began: String, Codable, Sendable { case question, sum, noticed }
    /// Seconds without a pen lift or a key before each: after `?`, after `=`, and with neither (`noticeStill`, twice as long
    /// after each noticed read that had nothing to say, up to `longestStill`).
    public static let questionStill = 2.5, equalsStill = 6.0, noticeStill = 30.0, longestStill = 240.0
    public static let betweenReads = 20.0
    /// How much new writing with no sign is worth a read: either.
    public static let enoughStrokes = 12, enoughLetters = 40

    /// What the host knows at one moment. Only writing made on this device counts.
    public struct Moment: Codable, Sendable {
        /// Seconds since the pen lifted or the last key, and since the last read (nil before the first).
        public var still: Double; public var sinceRead: Double?
        /// The noticed reads in a row that stayed quiet: see `nothingToSay(_:after:spoke:)`.
        public var nothingToSay: Int
        public var sign: Sign
        /// New since the last read.
        public var strokes: Int; public var letters: Int
        /// The pen is down or hovering, keys are going, another app is in front, or there is no network.
        public var busy: Bool
        /// A noticed line has not been opened.
        public var unopened: Bool
        /// Syncr's own share of the day is used: `BudgetMeter.reached(byItself: true)`.
        public var shareUsed: Bool
        public init(still: Double, sinceRead: Double? = nil, nothingToSay: Int = 0, sign: Sign = .none, strokes: Int = 0, letters: Int = 0, busy: Bool = false, unopened: Bool = false, shareUsed: Bool = false) {
            self.still = still; self.sinceRead = sinceRead; self.nothingToSay = nothingToSay; self.sign = sign; self.strokes = strokes
            self.letters = letters; self.busy = busy; self.unopened = unopened; self.shareUsed = shareUsed
        }
    }

    /// What may be read for now, or nil: Syncr stays silent.
    public static func due(_ m: Moment) -> Began? {
        guard !m.busy, !m.unopened, !m.shareUsed, m.strokes > 0 || m.letters > 0, m.sinceRead.map({ $0 >= betweenReads }) ?? true else { return nil }
        switch m.sign {
        case .question: return m.still >= questionStill ? .question : nil
        case .equals: return m.still >= equalsStill ? .sum : nil
        case .none:
            let wait = min(noticeStill * pow(2, Double(m.nothingToSay)), longestStill)
            return (m.strokes >= enoughStrokes || m.letters >= enoughLetters) && m.still >= wait ? .noticed : nil
        }
    }
    /// `Moment.nothingToSay` once a read has come back. A read for a sign changes nothing.
    public static func nothingToSay(_ count: Int, after began: Began, spoke: Bool) -> Int {
        began != .noticed ? count : spoke ? 0 : count + 1
    }
}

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
    public func ready(at time: TimeInterval) -> Bool {
        // The floor under `PauseRule`, which the host asks: nothing is read sooner than these, whatever it says.
        mode == .thinksWithYou && changed && !inFlight && !budgetReached && undismissedUnpinned < 3
            && time - lastActivity >= PauseRule.questionStill && time - lastPass >= PauseRule.betweenReads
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
    /// No limit and no half. The limits stay as they are, for when this is switched off again.
    public var unlimited = false
    public private(set) var tokens: Int = 0; public private(set) var requests: Int = 0
    public private(set) var unmeteredRequests: Int = 0
    /// Of the two counts above, what was spent on answers Syncr began by itself.
    public private(set) var selfTokens: Int = 0; public private(set) var selfUnmetered: Int = 0
    public var reached: Bool { !unlimited && (tokens >= tokenLimit || unmeteredRequests >= requestLimit) }
    /// Whether one more request may not be made. What Syncr begins by itself also stops at half of either limit,
    /// so that it never uses up what is asked for.
    public func reached(byItself: Bool) -> Bool {
        reached || byItself && !unlimited && (selfTokens >= tokenLimit - tokenLimit / 2 || selfUnmetered >= requestLimit - requestLimit / 2)
    }
    public init(day: String, tokenLimit: Int = 100000, requestLimit: Int = 100) {
        self.day = day; self.tokenLimit = max(1, tokenLimit); self.requestLimit = max(1, requestLimit)
    }
    /// A meter saved before a field existed keeps the day's count: the field reads as off, or as nothing spent.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(day: c.decode(String.self, forKey: .day), tokenLimit: c.decode(Int.self, forKey: .tokenLimit), requestLimit: c.decode(Int.self, forKey: .requestLimit))
        tokens = try c.decode(Int.self, forKey: .tokens); requests = try c.decode(Int.self, forKey: .requests)
        unmeteredRequests = try c.decode(Int.self, forKey: .unmeteredRequests)
        unlimited = try c.decodeIfPresent(Bool.self, forKey: .unlimited) ?? false
        selfTokens = try c.decodeIfPresent(Int.self, forKey: .selfTokens) ?? 0
        selfUnmetered = try c.decodeIfPresent(Int.self, forKey: .selfUnmetered) ?? 0
    }
    public mutating func record(_ usage: Usage, day newDay: String, byItself: Bool = false) {
        rollover(day: newDay); requests += 1
        if usage.reported { tokens += usage.total; if byItself { selfTokens += usage.total } }
        else { unmeteredRequests += 1; if byItself { selfUnmetered += 1 } }
    }
    public mutating func rollover(day newDay: String) {
        if day != newDay { day = newDay; tokens = 0; requests = 0; unmeteredRequests = 0; selfTokens = 0; selfUnmetered = 0 }
    }
    public static func dayKey(_ date: Date = Date()) -> String { let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; return f.string(from: date) }
}
