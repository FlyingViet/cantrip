import Foundation

/// Codex's limits for the signed-in ChatGPT account, from the app server's
/// `account/rateLimits/read` (no quota spent): each limit's windows (a 5-hour and a weekly one
/// on paid plans, a 30-day one on the free plan), how much is used and when each resets.
struct CodexAccountUsage: Codable, Equatable {
    var plan: String?
    var windows: [CodexLimitWindow]

    /// The window closest to its limit, for one-line summaries.
    var primary: CodexLimitWindow? { windows.max { $0.usedPercent < $1.usedPercent } }
}

struct CodexLimitWindow: Codable, Equatable, Identifiable {
    /// "codex/primary", "codex/secondary", or another limit's ID and slot.
    let id: String
    let usedPercent: Double
    let windowMinutes: Int?
    let resetsAt: String?
    /// A limit other than the main Codex one (a model's own quota), by its name.
    var limitName: String?

    var isExhausted: Bool { usedPercent >= 100 }

    var title: String {
        let window: String
        switch windowMinutes {
        case 300?: window = "5-hour limit"
        case 10_080?: window = "Weekly limit"
        case let minutes? where minutes >= 40_000: window = "Monthly limit"
        case let minutes? where minutes % 1_440 == 0: window = "\(minutes / 1_440)-day limit"
        case let minutes? where minutes % 60 == 0: window = "\(minutes / 60)-hour limit"
        default: window = "Usage limit"
        }
        return limitName.map { "\($0) \(window.lowercased())" } ?? window
    }
}

struct CodexUsageState: Codable, Equatable {
    var account: CodexAccountUsage?
    var checkedAt: String?
    var error: String?

    /// Older than ten minutes, or a window has reset since it was read.
    func isStale(at now: Date = Date()) -> Bool {
        guard account != nil, let checked = copilotDate(checkedAt), now.timeIntervalSince(checked) < 600 else { return true }
        return account?.windows.contains { copilotDate($0.resetsAt).map { now >= $0 } ?? false } ?? true
    }
}

enum CodexUsageError: String, Error, LocalizedError {
    case unavailable, response

    var errorDescription: String? {
        switch self {
        case .unavailable: return "Couldn't start the Codex CLI. Check its path in Settings."
        case .response: return "Codex didn't return its limits. Run `codex login`, then check again."
        }
    }
}

enum CodexUsage {
    /// `account/rateLimits/read`'s result or an `account/rateLimits/updated` snapshot as windows:
    /// every limit in `rateLimitsByLimitId` (else the single `rateLimits`), primary and secondary.
    static func parse(_ result: [String: Any]) -> CodexAccountUsage? {
        var snapshots: [(String, [String: Any])] = []
        if let byID = result["rateLimitsByLimitId"] as? [String: [String: Any]], !byID.isEmpty {
            snapshots = byID.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
        } else if let single = result["rateLimits"] as? [String: Any] {
            snapshots = [(single["limitId"] as? String ?? "codex", single)]
        } else if result["primary"] != nil || result["secondary"] != nil {
            snapshots = [(result["limitId"] as? String ?? "codex", result)]
        }
        var plan: String?
        var windows: [CodexLimitWindow] = []
        for (id, snapshot) in snapshots {
            plan = plan ?? snapshot["planType"] as? String
            let name = id == "codex" ? nil : (snapshot["limitName"] as? String ?? id)
            for slot in ["primary", "secondary"] {
                guard let window = snapshot[slot] as? [String: Any],
                      let used = (window["usedPercent"] as? NSNumber)?.doubleValue else { continue }
                let reset = (window["resetsAt"] as? NSNumber).map { ISODate.string(from: Date(timeIntervalSince1970: $0.doubleValue)) }
                windows.append(CodexLimitWindow(id: "\(id)/\(slot)", usedPercent: min(100, max(0, used)),
                                                windowMinutes: (window["windowDurationMins"] as? NSNumber)?.intValue,
                                                resetsAt: reset, limitName: name))
            }
        }
        return windows.isEmpty ? nil : CodexAccountUsage(plan: plan, windows: windows)
    }

    /// When a full window lifts (the latest reset among full windows), from a rate-limit snapshot.
    static func limitedUntil(_ rateLimits: [String: Any]?) -> Date? {
        guard let rateLimits, let account = parse(rateLimits) else { return nil }
        return account.windows.filter(\.isExhausted).compactMap { copilotDate($0.resetsAt) }.max()
    }

    private static let resetPattern = try! NSRegularExpression(
        pattern: #"try again at (?:([A-Z][a-z]{2}) (\d{1,2})(?:st|nd|rd|th), (\d{4}) )?(\d{1,2}):(\d{2}) ([AP]M)"#)

    /// "try again at Jan 9th, 2027 10:53 AM", or "try again at 3:05 PM" for the next such time: the
    /// Mac's own time zone. A plan without rate-limit windows says when it resets only this way.
    static func resetDate(in message: String, now: Date = Date(), calendar base: Calendar = .current) -> Date? {
        guard let match = resetPattern.firstMatch(in: message, range: NSRange(message.startIndex..., in: message)) else { return nil }
        func part(_ index: Int) -> String? { Range(match.range(at: index), in: message).map { String(message[$0]) } }
        guard let hour = part(4).flatMap(Int.init), (1...12).contains(hour), let minute = part(5).flatMap(Int.init), minute < 60 else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = base.timeZone
        var wanted = DateComponents(hour: hour % 12 + (part(6) == "PM" ? 12 : 0), minute: minute)
        guard let name = part(1) else { return calendar.nextDate(after: now, matching: wanted, matchingPolicy: .nextTime) }
        let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
        guard let month = months.firstIndex(of: name), let day = part(2).flatMap(Int.init), let year = part(3).flatMap(Int.init) else { return nil }
        (wanted.year, wanted.month, wanted.day) = (year, month + 1, day)
        return calendar.date(from: wanted)
    }

    /// The full window `limitedUntil` takes its time from, so a later usage read can tell when
    /// that window has room again; nil when no full window says when it resets.
    static func limitingWindow(_ rateLimits: [String: Any]?) -> String? {
        guard let rateLimits, let account = parse(rateLimits) else { return nil }
        return account.windows.filter { $0.isExhausted && copilotDate($0.resetsAt) != nil }
            .max { (copilotDate($0.resetsAt) ?? .distantPast) < (copilotDate($1.resetsAt) ?? .distantPast) }?.id
    }

    /// Reads the limits through a short-lived app server.
    static func fetch(executable: String, completion: @escaping (Result<CodexAccountUsage, Error>) -> Void) {
        Task.detached(priority: .utility) {
            do {
                let result = try await CodexAppServer.withServer(executable: executable) { server in
                    try await server.request("account/rateLimits/read", [:], timeout: 30)
                }
                guard let usage = parse(result) else { return completion(.failure(CodexUsageError.response)) }
                completion(.success(usage))
            } catch {
                completion(.failure(error is CodexAppServer.Failure ? CodexUsageError.response : CodexUsageError.unavailable))
            }
        }
    }

    /// A tab's live `account/rateLimits/updated`: refreshes the usage screen and marks Codex
    /// limited as soon as a window fills, before Codex refuses a message.
    static func record(rateLimits: [String: Any]) {
        guard let account = parse(["rateLimits": rateLimits]) else { return }
        DispatchQueue.main.async { UsageTracker.shared.applyCodex(.success(account), merging: true) }
    }
}
