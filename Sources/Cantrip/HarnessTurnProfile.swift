import Foundation

enum HarnessAcceptance: String, Codable, Sendable {
    case verified, partiallyVerified, unverified, notRequired

    var label: String {
        switch self {
        case .verified: "Verified"
        case .partiallyVerified: "Partially verified"
        case .unverified: "Unverified"
        case .notRequired: "Not required"
        }
    }
}

enum HarnessProof: String, Codable, CaseIterable, Sendable {
    case reproduction, regression, behavior, boundary, rendered, performance, runningVersion

    static func required(for prompt: String) -> Set<Self> {
        let text = (CantripHomeDoneWhen.goal(in: prompt) ?? String(prompt.prefix(1500))).lowercased()
        if text.range(
            of: #"^(explain|summarize|what is|what are|why is|how does|have we|is there|show me)\b"#,
            options: .regularExpression) != nil
        {
            return []
        }
        func has(_ pattern: String) -> Bool {
            text.range(of: pattern, options: .regularExpression) != nil
        }
        var proofs = Set<Self>()
        if has(#"\b(fix|bug|regression|reproduce|broken|crash|incorrect)\b"#) {
            proofs.formUnion([.reproduction, .regression])
        }
        if has(#"\b(add|implement|change|build|create|support|feature|improve|refactor|update)\b"#) {
            proofs.formUnion([.behavior, .boundary])
        }
        if has(#"\b(optimise|optimize|speed up|faster|latency|throughput|performance|benchmark)\b"#) {
            proofs.insert(.performance)
        }
        if has(#"\b(deploy|release|ship|publish|roll out|install)\b"#) {
            proofs.insert(.runningVersion)
        }
        if has(#"\b(ui|ux|layout|screen|button|swiftui|render|screenshot|visual)\b"#), !proofs.isEmpty {
            proofs.insert(.rendered)
        }
        return proofs
    }

    static func outcome(
        required: Set<Self>, observed: Set<Self>, executed: Bool, failed: Bool,
        checked: Bool, edited: Bool
    ) -> HarnessAcceptance {
        guard executed, !failed else { return .unverified }
        if required.isEmpty && !edited && !checked && observed.isEmpty { return .notRequired }
        let needed: Set<Self> = required.isEmpty ? [.behavior, .boundary] : required
        if needed.isSubset(of: observed) { return .verified }
        return checked || !observed.isEmpty ? .partiallyVerified : .unverified
    }
}

/// No text, tool IDs or read fingerprints cross the persistence boundary.
struct HarnessTurnProfile: Codable, Equatable, Sendable {
    var queueMS: Int?
    var contextMS: Int?
    var firstTokenMS: Int?
    var backendMS: Int?
    var generationEstimateMS: Int?
    var toolMS: Int?
    var waitMS: Int?
    var verificationMS: Int?
    var repairMS: Int?
    var repeatedReads: Int?
    var modelCalls: Int?
    var interruptions: Int = 0
    var repairTurns: Int = 0
    var required: [HarnessProof] = []
    var observed: [HarnessProof] = []
}

/// One event sweep: parallel calls count once; explicit waits take precedence over tool execution.
/// TTFT and repairs are overlapping views of the same timeline, not extra wall time.
final class HarnessTurnProfiler {
    let started: Date
    private var last: Date
    private var dispatched: Date?
    private var first: Date?
    private var verification: Date?
    private var tools = Set<String>()
    private var seen = Set<String>()
    private var reads = Set<Int>()
    private var repeats = 0
    private var toolTime: TimeInterval = 0
    private var waiting: TimeInterval = 0
    private var generation: TimeInterval = 0
    private var waitingForInput = false
    private var waitingForBackground = false
    private var paused = false
    private var missingToolStart = false
    private var repairStart: Date?
    private var checkPassed = false
    private var edited = false
    private var checkedFailure = false
    private var profile = HarnessTurnProfile()
    private(set) var required: Set<HarnessProof>
    private(set) var observed = Set<HarnessProof>()
    private(set) var backendCompleted = false
    private(set) var input: Int?
    private(set) var cached: Int?
    private(set) var output: Int?
    private var missingCache = false
    private var missingInput = false
    private var missingOutput = false
    var toolCount: Int? { dispatched == nil ? nil : seen.count }

    init(
        prompt: String, started: Date = Date(), queuedAt: Date? = nil, queued: Bool = false,
        repairRequirements: Set<HarnessProof>? = nil
    ) {
        self.started = started
        last = started
        required = repairRequirements ?? HarnessProof.required(for: prompt)
        profile.queueMS = queuedAt.map { Self.ms(started.timeIntervalSince($0)) } ?? (queued ? nil : 0)
        if repairRequirements != nil { repair(at: started) }
    }

    private static func ms(_ interval: TimeInterval) -> Int {
        max(0, Int((interval * 1000).rounded()))
    }

    private func advance(_ now: Date) {
        let dt = max(0, now.timeIntervalSince(last))
        last = max(now, last)
        guard dispatched != nil, verification == nil else { return }
        if waitingForInput || waitingForBackground || paused {
            waiting += dt
        } else if !tools.isEmpty {
            toolTime += dt
        } else if first != nil {
            generation += dt
        }
    }

    func dispatch(at now: Date = Date()) {
        advance(now)
        if dispatched == nil { dispatched = now }
        paused = false
        backendCompleted = false
    }

    func token(at now: Date = Date()) {
        guard first == nil, dispatched != nil else { return }
        advance(now)
        first = now
    }

    func usage(_ usage: BackendUsage) {
        if !usage.reportsInput { missingInput = true }
        if !usage.reportsOutput { missingOutput = true }
        input = missingInput ? nil : (input ?? 0) + usage.inputTokens
        output = missingOutput ? nil : (output ?? 0) + usage.outputTokens
        if !usage.reportsCached { missingCache = true }
        cached = missingCache ? nil : (cached ?? 0) + usage.cachedInputTokens
        profile.modelCalls = (profile.modelCalls ?? 0) + usage.modelCalls
    }
}

struct HarnessQuantiles: Codable, Equatable, Sendable {
    let count: Int
    let p50: Int
    let p95: Int

    init?(_ samples: [Int]) {
        guard !samples.isEmpty else { return nil }
        let sorted = samples.sorted()
        count = samples.count
        p50 = sorted[(count - 1) / 2]
        p95 = sorted[Int(ceil(Double(count) * 0.95)) - 1]
    }
}

struct HarnessProfileTrend: Codable, Equatable, Sendable {
    let lane: HarnessTabKind
    let count: Int
    let metrics: [String: HarnessQuantiles]

    static func aggregate(_ records: [HarnessTelemetryRecord]) -> [Self] {
        let profiled = records.filter { $0.profile != nil && $0.tabKind != nil }
        return Dictionary(grouping: profiled, by: \.tabKind).compactMap { lane, rows -> Self? in
            guard let lane else { return nil }
            let values = rows.map(\.measurements)
            let keys = Set(values.flatMap(\.keys))
            let metrics = Dictionary(
                uniqueKeysWithValues: keys.map { key in
                    (key, HarnessQuantiles(values.compactMap { $0[key] }))
                }
            ).compactMapValues { $0 }
            return Self(lane: lane, count: rows.count, metrics: metrics)
        }.sorted { $0.lane.rawValue < $1.lane.rawValue }
    }
}

extension HarnessTelemetryRecord {
    var measurements: [String: Int] {
        [
            "wallMS": wallClockMS, "input": inputTokens, "cached": cachedTokens, "output": outputTokens,
            "tools": toolCallCount, "queueMS": profile?.queueMS, "contextMS": profile?.contextMS,
            "firstTokenMS": profile?.firstTokenMS, "backendMS": profile?.backendMS,
            "generationEstimateMS": profile?.generationEstimateMS, "toolMS": profile?.toolMS,
            "waitMS": profile?.waitMS, "verificationMS": profile?.verificationMS,
            "repairMS": profile?.repairMS,
            "repeatedReads": profile?.repeatedReads, "modelCalls": profile?.modelCalls,
            "interruptions": profile?.interruptions, "repairs": profile?.repairTurns,
        ].compactMapValues { $0 }
    }
}

extension HarnessTurnProfiler {
    func activity(_ step: ToolActivity, at now: Date = Date()) {
        let isNew = seen.insert(step.id).inserted
        if isNew {
            let name = step.toolName.lowercased()
            if !step.fileChanges.isEmpty || LSPPostEditDiagnostics.isEditToolName(name) {
                edited = true
                reads.removeAll(keepingCapacity: true)
            } else if ["read", "view", "read_file", "readfile"].contains(name), let input = step.input,
                !input.isEmpty, !reads.insert(input.hashValue).inserted
            {
                repeats += 1
            }
        }
        if step.state == .running {
            guard !tools.contains(step.id) else { return }
            advance(now)
            tools.insert(step.id)
        } else {
            advance(now)
            if tools.remove(step.id) == nil && isNew { missingToolStart = true }
            if !step.fileChanges.isEmpty {
                edited = true
                reads.removeAll(keepingCapacity: true)
            }
        }
    }

    func inputWait(_ active: Bool, at now: Date = Date()) {
        advance(now)
        waitingForInput = active
    }
    func backgroundWait(_ active: Bool, at now: Date = Date()) {
        advance(now)
        waitingForBackground = active
    }
    func interrupt(at now: Date = Date()) {
        advance(now)
        paused = true
        tools.removeAll()
        waitingForBackground = false
        profile.interruptions += 1
    }
    func repair(at now: Date = Date()) {
        profile.repairTurns += 1
        repairStart = repairStart ?? now
    }
    func backendDone(at now: Date = Date()) {
        advance(now)
        verification = now
        backendCompleted = true
    }
    func gate(_ result: MainTabGateExecutionResult) {
        guard !result.skippedBecauseClean else { return }
        checkPassed = result.status == .passed
        checkedFailure = !checkPassed
        observed = checkPassed ? result.evidence : []
    }
    func finish(success: Bool, at now: Date = Date()) -> (HarnessTurnProfile, HarnessAcceptance) {
        advance(now)
        if let dispatched {
            profile.contextMS = Self.ms(dispatched.timeIntervalSince(started))
            profile.firstTokenMS = first.map { Self.ms($0.timeIntervalSince(dispatched)) }
            profile.backendMS = Self.ms((verification ?? now).timeIntervalSince(dispatched))
            profile.toolMS = missingToolStart ? nil : Self.ms(toolTime)
            profile.waitMS = Self.ms(waiting)
            profile.generationEstimateMS = first == nil || missingToolStart ? nil : Self.ms(generation)
            profile.repeatedReads = repeats
        }
        profile.verificationMS = verification.map { Self.ms(now.timeIntervalSince($0)) }
        profile.repairMS = repairStart.map { Self.ms(now.timeIntervalSince($0)) } ?? 0
        profile.required = HarnessProof.allCases.filter(required.contains)
        profile.observed = HarnessProof.allCases.filter(observed.contains)
        let acceptance = HarnessProof.outcome(
            required: required, observed: observed, executed: success,
            failed: checkedFailure || paused, checked: checkPassed, edited: edited)
        return (profile, acceptance)
    }
}
