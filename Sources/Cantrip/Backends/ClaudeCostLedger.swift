import Foundation

/// What each Claude Code turn cost, from the running total its `result` events report.
///
/// `total_cost_usd` is the session's total, not the turn's: it grows over a live process, and a
/// process that resumes the session continues from the total the CLI saved when an earlier one
/// exited. One that was killed saved nothing, so the next one starts from an older total. Checked
/// against CLI 2.1.354. Each turn's cost is therefore the total minus the one its process started
/// from, and when that isn't known the cost is unknown (nil), never the whole total.
struct ClaudeCostLedger: Codable, Equatable {
    /// A total as reported, with the session's token count at that point (`modelUsage`).
    struct Total: Codable, Equatable {
        var cost: Double
        var tokens: Int?
    }

    private(set) var session: String?
    /// The session's costs were followed from its first turn, so a total no earlier one explains
    /// began at zero. False for a session from before this ledger.
    private(set) var fromStart = true
    /// The last total of each process that ran this session, the current one's at the end.
    private(set) var totals: [Total] = []
    /// The current process has reported a total: the next one continues from it.
    private var reported = false

    /// Its defaults key, after the backend's session key.
    static let keySuffix = ".costTotals"
    private static let kept = 12
    private enum CodingKeys: String, CodingKey { case session, fromStart, totals }

    /// A process starts, resuming `resumed` (nil: a new session).
    mutating func processStarted(resuming resumed: String?) {
        if resumed == nil || resumed != session {
            self = ClaudeCostLedger()
            session = resumed
            fromStart = resumed == nil
        }
        reported = false
    }

    /// The cost of the turn that ended with this `result`, or nil when it can't be told.
    mutating func turnCost(of result: [String: Any], session current: String?) -> Double? {
        guard let cost = (result["total_cost_usd"] as? NSNumber)?.doubleValue, cost.isFinite, cost >= 0 else { return nil }
        if let current, current != session {
            // A new session's first turn, or `/clear`: a new session in the same process, whose
            // count begins at zero (the last total stays, in case a CLI carries it over).
            if session != nil { (totals, fromStart, reported) = (totals.suffix(reported ? 1 : 0), true, false) }
            session = current
        }
        let tokens = Self.sessionTokens(result), turn = Self.turnTokens(result)
        // The total this turn started from. A live process continues its last one; a new process
        // starts from the largest saved one that leaves room for the turn's own tokens.
        let start = (reported ? totals.suffix(1) : totals[...]).filter { known in
            guard known.cost <= cost + 1e-9 else { return false }
            guard !reported, let before = known.tokens, let tokens, let turn else { return true }
            return before + turn <= tokens
        }.max { $0.cost < $1.cost }
        defer {
            if reported { totals.removeLast() }
            totals = (totals + [Total(cost: cost, tokens: tokens)]).suffix(Self.kept)
            reported = true
        }
        if let start { return max(0, cost - start.cost) }
        // Nothing before this turn is in the total: the count began with it.
        if fromStart || reported || (tokens != nil && tokens == turn) { return cost }
        return nil
    }

    private static func sessionTokens(_ result: [String: Any]) -> Int? {
        guard let models = result["modelUsage"] as? [String: [String: Any]], !models.isEmpty else { return nil }
        return models.values.reduce(0) { sum, model in
            ["inputTokens", "cacheReadInputTokens", "cacheCreationInputTokens", "outputTokens"]
                .reduce(sum) { $0 + (model[$1] as? Int ?? 0) }
        }
    }

    private static func turnTokens(_ result: [String: Any]) -> Int? {
        guard let usage = result["usage"] as? [String: Any], usage["input_tokens"] is Int else { return nil }
        return ["input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens", "output_tokens"]
            .reduce(0) { $0 + (usage[$1] as? Int ?? 0) }
    }
}
