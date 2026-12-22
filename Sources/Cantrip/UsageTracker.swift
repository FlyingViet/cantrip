import Foundation

/// Tracks per-backend usage: query counts for everything, real dollar
/// cost + token counts for Claude Code (from its result events), and the
/// Claude rate-limit window status. Persisted daily in UserDefaults.
final class UsageTracker: ObservableObject {
    static let shared = UsageTracker()

    struct Summary {
        var queries = 0
        var costUSD = 0.0
        var inputTokens = 0
        var outputTokens = 0
    }

    struct RateLimit: Codable {
        let type: String        // e.g. "five_hour", "weekly"
        let resetsAt: Date
        let status: String      // "allowed" / "rejected" / …
        /// 0–100; only present when the CLI includes utilization
        /// (not guaranteed in headless mode — open upstream issue).
        let percentUsed: Double?
    }

    @Published private(set) var lastQueryCost: Double?
    @Published private(set) var rateLimit: RateLimit?
    @Published private(set) var copilotUsage = CopilotUsageSnapshot()
    var copilotQuota: String? { copilotUsage.summary }
    private var lastQuotaRefresh = Date.distantPast
    private let quotaLoader: (@escaping (Result<CopilotAccountUsage, Error>) -> Void) -> Void
    private let claudeLoader: ((@escaping (Result<ClaudeAccountUsage, Error>) -> Void) -> Void)?
    /// Asked on every refresh, so Antigravity installed after launch shows up without a restart.
    private let antigravityLoader: () -> ((@escaping (Result<AntigravityAccountUsage, Error>) -> Void) -> Void)?
    /// Asked on every refresh, like Antigravity's.
    private let codexLoader: () -> ((@escaping (Result<CodexAccountUsage, Error>) -> Void) -> Void)?
    private let quotaClock: () -> Date
    /// Where the reads' limits go, and where a read that shows room lifts them.
    private let limits: BackendLimitTracker
    private var autoRefresh: Timer?

    /// Mac and Remote share one single-flight, once-per-minute lookup of every backend's limits.
    func refreshQuotas() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { self.refreshQuotas() }
            return
        }
        guard !copilotUsage.isRefreshing, quotaClock().timeIntervalSince(lastQuotaRefresh) >= 60 else { return }
        lastQuotaRefresh = quotaClock()
        // A reading can overrule a refused run only when it was asked for after the refusal.
        let sentAt = lastQuotaRefresh
        copilotUsage.isRefreshing = true
        let group = DispatchGroup()
        group.enter()
        quotaLoader { [weak self] result in
            DispatchQueue.main.async {
                defer { group.leave() }
                guard let self else { return }
                switch result {
                case .success(let account):
                    self.copilotUsage.account = account
                    self.copilotUsage.checkedAt = ISODate.string(from: self.quotaClock())
                    self.copilotUsage.error = nil
                    // An allowance with room again lifts the limit it set; a used-up one with no
                    // overage sends new messages to the fallback first.
                    self.limits.applyReadings(.copilot, Self.copilotReadings(account), sentAt: sentAt, now: self.quotaClock())
                    if let report = Self.copilotExhaustion(account) {
                        self.limits.markLimited(
                            .copilot, message: "Copilot \(account.primary?.title.lowercased() ?? "allowance") used up",
                            report: report, predicted: true, now: self.quotaClock())
                    }
                // A failed, timed-out or signed-out read says nothing: it lifts no limit.
                case .failure(let error):
                    self.copilotUsage.error = ((error as? CopilotQuotaError) ?? .response).localizedDescription
                }
            }
        }
        if let claudeLoader {
            group.enter()
            claudeLoader { [weak self] result in
                DispatchQueue.main.async {
                    defer { group.leave() }
                    self?.apply(claude: result, sentAt: sentAt)
                }
            }
        }
        if let antigravityLoader = antigravityLoader() {
            group.enter()
            antigravityLoader { [weak self] result in
                DispatchQueue.main.async {
                    defer { group.leave() }
                    self?.apply(antigravity: result, sentAt: sentAt)
                }
            }
        }
        if let codexLoader = codexLoader() {
            group.enter()
            codexLoader { [weak self] result in
                DispatchQueue.main.async {
                    defer { group.leave() }
                    self?.applyCodex(result, sentAt: sentAt)
                }
            }
        }
        group.notify(queue: .main) { [weak self] in self?.copilotUsage.isRefreshing = false }
    }

    /// Codex's limits, from a read or a running tab's update (`merging` keeps the other limits'
    /// windows the update didn't carry). A full window sends new messages to the fallback first;
    /// a window with room lifts the limit it set, but only a window this result carries: one a
    /// merged update left out says nothing. `sentAt` is when a read was requested (nil: now, for
    /// an update Codex pushed).
    func applyCodex(_ result: Result<CodexAccountUsage, Error>, merging: Bool = false, sentAt: Date? = nil) {
        var state = copilotUsage.codex ?? CodexUsageState()
        switch result {
        case .success(var account):
            limits.applyReadings(.codex, account.windows.map {
                .init(window: $0.id, roomPercent: min(100, max(0, 100 - $0.usedPercent)), exhausted: $0.isExhausted)
            }, sentAt: sentAt ?? quotaClock(), now: quotaClock())
            if merging, let old = state.account {
                let updated = Set(account.windows.map(\.id))
                account.windows += old.windows.filter { !updated.contains($0.id) }
                account.plan = account.plan ?? old.plan
            }
            state = CodexUsageState(account: account, checkedAt: ISODate.string(from: quotaClock()), error: nil)
            if let full = account.windows.filter(\.isExhausted)
                .max(by: { (copilotDate($0.resetsAt) ?? .distantPast) < (copilotDate($1.resetsAt) ?? .distantPast) }) {
                limits.markLimited(
                    .codex, message: "Codex \(full.title.lowercased()) reached",
                    report: UsageLimitReport(code: "usage/\(full.id)", resetsAt: copilotDate(full.resetsAt), window: full.id),
                    predicted: true, now: quotaClock()
                )
            }
        case .failure(let error):
            state.error = ((error as? CodexUsageError) ?? .response).localizedDescription
        }
        copilotUsage.codex = state
    }

    private func apply(antigravity result: Result<AntigravityAccountUsage, Error>, sentAt: Date) {
        var state = copilotUsage.antigravity ?? AntigravityUsageState()
        switch result {
        case .success(let account):
            state = AntigravityUsageState(account: account, checkedAt: ISODate.string(from: quotaClock()), error: nil)
            // A group's window with room lifts that group's limit. A whole-backend limit from a
            // refused run names no group, so no reading here matches it.
            limits.applyReadings(.antigravity, account.groups.flatMap { group in
                group.buckets.map {
                    .init(window: $0.id, scope: BackendLimitTracker.antigravityScope(group: group.name),
                          roomPercent: min(100, max(0, $0.remainingPercent)), exhausted: $0.isExhausted)
                }
            }, sentAt: sentAt, now: quotaClock())
            // A model group at its limit (Argon, Gemini, Claude and GPT) sends that group's runs to
            // the next backup, another model on Antigravity included, before agy refuses one.
            for group in account.groups {
                guard let report = Self.antigravityReport(group) else { continue }
                limits.markLimited(
                    .antigravity, message: "Antigravity \(group.name) limit reached", report: report, predicted: true,
                    now: quotaClock())
            }
        case .failure(let error):
            state.error = ((error as? AntigravityUsageError) ?? .response).localizedDescription
        }
        copilotUsage.antigravity = state
    }

    private func apply(claude result: Result<ClaudeAccountUsage, Error>, sentAt: Date) {
        var state = copilotUsage.claude ?? ClaudeUsageState()
        switch result {
        case .success(let account):
            state = ClaudeUsageState(account: account, checkedAt: ISODate.string(from: quotaClock()), error: nil)
            // A window with room lifts the limit it set, a refused run's included: the 5-hour and
            // weekly windows the whole backend's, the weekly Opus or Sonnet one only that scope's.
            limits.applyReadings(.claudeCode, account.windows.map {
                .init(window: $0.id, scope: BackendLimitTracker.claudeScope(window: $0.id),
                      roomPercent: min(100, max(0, 100 - $0.percentUsed)), exhausted: $0.isExhausted)
            }, sentAt: sentAt, now: quotaClock())
            // A window at its limit sends new messages to the fallback before Claude refuses one: the
            // 5-hour and weekly windows cover every model, the weekly Opus or Sonnet one only those.
            let full = Dictionary(grouping: account.windows.filter(\.isExhausted)) { BackendLimitTracker.claudeScope(window: $0.id) }
            for (scope, windows) in full {
                guard let last = windows.max(by: { (copilotDate($0.resetsAt) ?? .distantPast) < (copilotDate($1.resetsAt) ?? .distantPast) })
                else { continue }
                limits.markLimited(
                    .claudeCode, message: "Claude \(last.title.lowercased()) reached",
                    report: UsageLimitReport(code: "usage/\(last.id)", resetsAt: copilotDate(last.resetsAt), scope: scope,
                                             window: last.id),
                    predicted: true, now: quotaClock()
                )
            }
        case .failure(let error):
            state.error = ((error as? ClaudeUsageError) ?? .response).localizedDescription
        }
        copilotUsage.claude = state
    }

    /// Copilot's main allowance used up with no overage allowed, as a limit; nil while any is left.
    static func copilotExhaustion(_ account: CopilotAccountUsage) -> UsageLimitReport? {
        guard let bucket = account.primary, !bucket.isUnlimited, bucket.overageAllowed != true,
              (bucket.remaining.map { $0 <= 0 } ?? false) || (bucket.remainingPercent.map { $0 <= 0 } ?? false)
        else { return nil }
        return UsageLimitReport(code: "usage/\(bucket.id)", resetsAt: copilotDate(bucket.resetAt), window: bucket.id)
    }

    /// Copilot's main allowance as a reading: unlimited is all room, a count or a percentage is
    /// what it says, and a bucket with neither says nothing.
    static func copilotReadings(_ account: CopilotAccountUsage) -> [BackendLimitTracker.QuotaReading] {
        guard let bucket = account.primary else { return [] }
        if bucket.isUnlimited { return [.init(window: bucket.id, roomPercent: 100, exhausted: false)] }
        let percent = bucket.remainingPercent.flatMap { $0.isFinite ? $0 : nil }
        guard bucket.remaining != nil || percent != nil else { return [] }
        let room = percent ?? bucket.entitlement.flatMap { total in
            bucket.remaining.flatMap { total > 0 ? $0 / total * 100 : nil }
        }
        return [.init(window: bucket.id, roomPercent: room.map { min(100, max(0, $0)) },
                      exhausted: copilotExhaustion(account) != nil)]
    }

    /// An Antigravity group at its limit, as a limit on that group's models (latest reset wins).
    static func antigravityReport(_ group: AntigravityLimitGroup) -> UsageLimitReport? {
        guard let full = group.buckets.filter(\.isExhausted)
            .max(by: { (copilotDate($0.resetsAt) ?? .distantPast) < (copilotDate($1.resetsAt) ?? .distantPast) }) else { return nil }
        return UsageLimitReport(code: "usage/\(full.id)", resetsAt: copilotDate(full.resetsAt),
                                scope: BackendLimitTracker.antigravityScope(group: group.name), window: full.id)
    }

    /// The last usage read's limit for the group `model` counts against, if that group is used up.
    func antigravityLimit(forModel model: String) -> UsageLimitReport? {
        copilotUsage.antigravity?.account?.group(forModel: model).flatMap(Self.antigravityReport)
    }

    /// Keeps the limits fresh without anyone looking, like Opsboard: every five minutes.
    func startAutoRefresh(every interval: TimeInterval = 300) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { self.startAutoRefresh(every: interval) }
            return
        }
        autoRefresh?.invalidate()
        refreshQuotas()
        autoRefresh = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            self?.refreshQuotas()
        }
    }
    /// Bumped on every write so views refresh.
    @Published private(set) var revision = 0

    private let dailyKey = "usageDaily"
    private let tierKey = "usageTierDaily"
    /// The tier key for runs on a model picked by name.
    static let exactModelKey = "model"
    /// Each turn's own cost. Days from before 2026-12-22 hold Claude's running session totals added
    /// up under `legacyCostField`: they stay as they are, and no total or chart reads them.
    private static let costField = "turnCost"
    private static let legacyCostField = "cost"
    private let rateLimitKey = "claudeRateLimit"
    private let d = UserDefaults.standard

    init(
        quotaLoader: @escaping (@escaping (Result<CopilotAccountUsage, Error>) -> Void) -> Void = QuotaFetcher.fetchCopilotQuota,
        claudeLoader: ((@escaping (Result<ClaudeAccountUsage, Error>) -> Void) -> Void)? = UsageTracker.defaultClaudeLoader,
        antigravityLoader: @escaping () -> ((@escaping (Result<AntigravityAccountUsage, Error>) -> Void) -> Void)?
            = UsageTracker.defaultAntigravityLoader,
        codexLoader: @escaping () -> ((@escaping (Result<CodexAccountUsage, Error>) -> Void) -> Void)?
            = UsageTracker.defaultCodexLoader,
        quotaClock: @escaping () -> Date = Date.init,
        limits: BackendLimitTracker = .shared
    ) {
        self.limits = limits
        self.quotaLoader = quotaLoader
        self.claudeLoader = claudeLoader
        self.antigravityLoader = antigravityLoader
        self.codexLoader = codexLoader
        self.quotaClock = quotaClock
        if let data = d.data(forKey: rateLimitKey),
           let saved = try? JSONDecoder().decode(RateLimit.self, from: data) {
            rateLimit = saved
        }
    }

    /// Claude's limits when Claude Code is installed; nil leaves them out.
    static var defaultClaudeLoader: ((@escaping (Result<ClaudeAccountUsage, Error>) -> Void) -> Void)? {
        ToolLocator.shared.claude(configured: AppSettings.shared.claudePath) == nil ? nil : ClaudeUsageFetcher.fetch
    }

    /// Codex's limits when the Codex CLI is installed; nil leaves them out.
    static func defaultCodexLoader() -> ((@escaping (Result<CodexAccountUsage, Error>) -> Void) -> Void)? {
        guard let executable = ToolLocator.shared.codex(configured: AppSettings.shared.codexPath, askLoginShell: false) else {
            return nil
        }
        return { completion in CodexUsage.fetch(executable: executable, completion: completion) }
    }

    /// Antigravity's limits when `agy` is installed; nil leaves them out.
    static func defaultAntigravityLoader() -> ((@escaping (Result<AntigravityAccountUsage, Error>) -> Void) -> Void)? {
        guard let command = AntigravityBackend.resolveExecutable(customPath: AppSettings.shared.agyPath) else { return nil }
        return { AntigravityUsageFetcher.fetch(command: command, completion: $0) }
    }

    // MARK: - Recording

    func recordQuery(backend: BackendKind) {
        mutateToday(backend) { $0.queries += 1 }
    }

    /// A run, counted for its backend and its model tier (`exactModelKey` when it named a model).
    func recordQuery(backend: BackendKind, tier: ModelTier?) {
        recordQuery(backend: backend)
        mutateToday(tier?.rawValue ?? Self.exactModelKey, in: tierKey) { $0.queries += 1 }
    }

    /// Spend and tokens, counted for the backend and the run's tier.
    func recordCost(backend: BackendKind, tier: ModelTier?, costUSD: Double, inputTokens: Int, outputTokens: Int) {
        recordCost(backend: backend, costUSD: costUSD, inputTokens: inputTokens, outputTokens: outputTokens)
        mutateToday(tier?.rawValue ?? Self.exactModelKey, in: tierKey) {
            $0.costUSD += costUSD
            $0.inputTokens += inputTokens
            $0.outputTokens += outputTokens
        }
    }

    func recordCost(backend: BackendKind, costUSD: Double,
                    inputTokens: Int, outputTokens: Int) {
        DispatchQueue.main.async { self.lastQueryCost = costUSD }
        mutateToday(backend) {
            $0.costUSD += costUSD
            $0.inputTokens += inputTokens
            $0.outputTokens += outputTokens
        }
    }

    func updateRateLimit(type: String, resetsAtEpoch: TimeInterval,
                         status: String, percentUsed: Double? = nil) {
        let info = RateLimit(type: type,
                             resetsAt: Date(timeIntervalSince1970: resetsAtEpoch),
                             status: status,
                             percentUsed: percentUsed ?? rateLimit?.percentUsed)
        DispatchQueue.main.async {
            self.rateLimit = info
            self.revision += 1
        }
        if let data = try? JSONEncoder().encode(info) {
            d.set(data, forKey: rateLimitKey)
        }
    }

    // MARK: - Reading

    /// Aggregate over the last N days (1 = today), per backend rawValue.
    func summary(days: Int) -> [String: Summary] {
        summary(days: days, in: dailyKey)
    }

    /// The same per model tier: "fast", "standard", "deep", and `exactModelKey` for runs on a
    /// model picked by name. Runs from before tiers aren't counted.
    func tierSummary(days: Int) -> [String: Summary] {
        summary(days: days, in: tierKey)
    }

    private func summary(days: Int, in storeKey: String) -> [String: Summary] {
        let store = d.dictionary(forKey: storeKey) as? [String: [String: [String: Any]]] ?? [:]
        var result: [String: Summary] = [:]
        for offset in 0..<days {
            guard let day = Calendar.current.date(byAdding: .day, value: -offset, to: Date())
            else { continue }
            guard let dayStore = store[Self.dayKey(day)] else { continue }
            for (backend, values) in dayStore {
                var s = result[backend] ?? Summary()
                s.queries += values["q"] as? Int ?? 0
                s.costUSD += values[Self.costField] as? Double ?? 0
                s.inputTokens += values["in"] as? Int ?? 0
                s.outputTokens += values["out"] as? Int ?? 0
                result[backend] = s
            }
        }
        return result
    }

    // MARK: - Internals

    private static func dayKey(_ date: Date) -> String {
        ISODate.localDay(date)
    }

    private func mutateToday(_ backend: BackendKind,
                             _ change: (inout Summary) -> Void) {
        mutateToday(backend.rawValue, in: dailyKey, change)
    }

    private func mutateToday(_ key: String, in storeKey: String, _ change: (inout Summary) -> Void) {
        var store = d.dictionary(forKey: storeKey) as? [String: [String: [String: Any]]] ?? [:]
        let day = Self.dayKey(Date())
        var dayStore = store[day] ?? [:]
        let values = dayStore[key] ?? [:]
        var s = Summary(queries: values["q"] as? Int ?? 0,
                        costUSD: values[Self.costField] as? Double ?? 0,
                        inputTokens: values["in"] as? Int ?? 0,
                        outputTokens: values["out"] as? Int ?? 0)
        change(&s)
        var updated: [String: Any] = ["q": s.queries, Self.costField: s.costUSD,
                                      "in": s.inputTokens, "out": s.outputTokens]
        updated[Self.legacyCostField] = values[Self.legacyCostField]
        dayStore[key] = updated
        store[day] = dayStore
        // Prune anything older than 90 days.
        if store.count > 95 {
            let cutoff = Self.dayKey(Calendar.current.date(
                byAdding: .day, value: -90, to: Date()) ?? Date())
            store = store.filter { $0.key >= cutoff }
        }
        d.set(store, forKey: storeKey)
        DispatchQueue.main.async { self.revision += 1 }
    }
}
