import Foundation

/// Only dimensions, locally sanitized model IDs and counts. No text, paths or content digests.
struct PromptEfficiency: Codable, Equatable, Sendable {
    struct HomeOptions: Codable, Equatable, Sendable {
        let transitionReuse: Bool
        let selectiveContext: Bool
        let toolPreviews: Bool

        var label: String {
            let enabled = [transitionReuse ? "reuse" : nil, selectiveContext ? "context" : nil,
                           toolPreviews ? "tools" : nil].compactMap { $0 }
            return enabled.isEmpty ? "off" : enabled.joined(separator: "+")
        }
    }

    struct Dispatch: Codable, Equatable, Sendable {
        let backend: String
        let model: String
        let effort: String
        let choice: AdaptivePrompt.Choice
        let estimatedUser: Int?
        let estimatedAdded: Int?
        let estimatedMessage: Int
        let estimatedMemory: Int?
        let estimatedRetrieval: Int?
        let estimatedHandoff: Int?
        let estimatedSpecialists: Int?
        let changedCharacters: Int
        var estimatedProjectRules: Int?
        var estimatedReplay: Int?
        var homeOptions: HomeOptions?
        var selectedHomeContext: Bool?
        var homeStyleChanged: Bool?
        var homeRepeatedCharactersSaved: Int?
        var scopedContext: Bool?
    }

    var dispatches: [Dispatch] = []
    var calls: [BackendCallUsage] = []
    var omittedCalls = 0
    var omittedDispatches = 0
    var observedToolResultTokens: Int?
    var lastContextLimit: Int?
    var measuredSchemaTokens: Int?
    var estimatedSchemaTokens: Int?
    var estimatedToolHistoryTokens: Int?
    var statusPreviewBytesSaved: Int?

    var latest: Dispatch? { dispatches.last }

    func total(_ key: KeyPath<Dispatch, Int?>) -> Int? {
        guard !dispatches.isEmpty, omittedDispatches == 0 else { return nil }
        var total = 0
        for dispatch in dispatches {
            guard let count = dispatch[keyPath: key] else { return nil }
            total += count
        }
        return total
    }

    mutating func record(_ built: AdaptivePrompt.Built, route: AdaptivePrompt.Route, choice: AdaptivePrompt.Choice,
                         specialistCharacters: Int?, userCharacters: Int?, store: HarnessTelemetryStore,
                         homeOptions: HomeOptions? = nil, selectedHomeContext: Bool? = nil,
                         homeStyleChanged: Bool? = nil, homeRepeatedCharactersSaved: Int? = nil, scopedContext: Bool? = nil) {
        guard dispatches.count < 12 else { omittedDispatches += 1; return }
        let estimate = PromptUsage.estimatedTokens(characters:)
        let sent = estimate(built.request.prompt.count)
        let user = userCharacters.map(estimate)
        let effort = ["none", "low", "medium", "high", "xhigh", "max"].contains(route.effort) ? route.effort : "unspecified"
        dispatches.append(Dispatch(backend: store.sanitizeBackend(route.backend.rawValue),
                                   model: store.sanitizeModel(route.model), effort: effort, choice: choice,
                                   estimatedUser: user, estimatedAdded: user.map { max(0, sent - $0) },
                                   estimatedMessage: sent, estimatedMemory: built.memoryCharacters.map(estimate),
                                   estimatedRetrieval: built.retrievedCharacters.map(estimate),
                                   estimatedHandoff: built.handoffCharacters.map(estimate),
                                   estimatedSpecialists: specialistCharacters.map(estimate),
                                   changedCharacters: built.changedCharacters,
                                   homeOptions: homeOptions, selectedHomeContext: selectedHomeContext,
                                   homeStyleChanged: homeStyleChanged, homeRepeatedCharactersSaved: homeRepeatedCharactersSaved,
                                   scopedContext: scopedContext))
    }

    mutating func context(_ context: BackendContextUsage) {
        if let limit = context.limit { lastContextLimit = limit }
        if let schemas = context.toolTokens { measuredSchemaTokens = schemas }
        if let bytes = context.schemaBytes { estimatedSchemaTokens = (bytes + 3) / 4 }
        if let bytes = context.toolResultBytes { estimatedToolHistoryTokens = (bytes + 3) / 4 }
        guard let i = dispatches.indices.last, omittedDispatches == 0 else { return }
        if let count = context.projectRuleCharacters {
            dispatches[i].estimatedProjectRules = PromptUsage.estimatedTokens(characters: count)
        }
        if let count = context.replayCharacters, dispatches[i].estimatedReplay == nil {
            dispatches[i].estimatedReplay = PromptUsage.estimatedTokens(characters: count)
        }
    }

    mutating func append(_ call: BackendCallUsage) {
        guard calls.count < 64 else { omittedCalls += 1; return }
        var call = call
        call.dispatchIndex = omittedDispatches == 0 ? dispatches.indices.last : nil
        calls.append(call)
    }
}

extension HarnessTelemetryRecord {
    var uncachedInput: Int? { PromptUsage.uncached(input: inputTokens, cached: cachedTokens) }
}

struct PromptComparison: Codable, Equatable, Identifiable, Sendable {
    let backend: String
    let model: String
    let effort: String
    let style: AdaptivePrompt.Style
    let job: AdaptivePrompt.Job
    let turns: Int
    let cacheSamples: Int
    let cacheReuse: Double?
    let uncached: HarnessQuantiles?
    let firstTokenMS: HarnessQuantiles?
    let verified: Int
    let workTurns: Int
    let workSamples: Int
    let uncachedPerVerified: Double?
    var tabKind: HarnessTabKind?
    var homeOptions: PromptEfficiency.HomeOptions?
    var scopedContext: Bool?
    var wallClockMS: HarnessQuantiles?
    var estimatedAdded: HarnessQuantiles?
    var repeatedReads: HarnessQuantiles?

    private static func cohort(_ tab: HarnessTabKind?, _ options: PromptEfficiency.HomeOptions?) -> String {
        [tab?.rawValue, options?.label].compactMap { $0 }.joined(separator: "/")
    }

    var id: String {
        [backend, model, effort, style.rawValue, job.rawValue, Self.cohort(tabKind, homeOptions), scopedContext == true ? "scoped" : ""]
            .filter { !$0.isEmpty }.joined(separator: "/")
    }

    var detail: String {
        let rate = cacheReuse.map { String(format: "%.1f%%", $0 * 100) } ?? "n/a"
        let time = firstTokenMS.map { "\($0.p50)/\($0.p95) ms (n=\($0.count))" } ?? "n/a"
        let cost = uncachedPerVerified.map { String(format: "%.0f", $0) } ?? "n/a"
        let input = uncached.map { "\($0.p50)/\($0.p95)" } ?? "n/a"
        let wall = wallClockMS.map { "\($0.p50)/\($0.p95) ms (n=\($0.count))" } ?? "n/a"
        return "Cache \(rate) (\(cacheSamples)/\(turns)) · Uncached p50/p95 \(input) · First token p50/p95 \(time) · Wall p50/p95 \(wall) · Uncached input per verified outcome: \(cost) (\(verified) verified / \(workTurns) work turns · token data \(workSamples)/\(workTurns))"
    }

    static func reuse(_ rows: [HarnessTelemetryRecord]) -> Double? {
        var input = 0.0, cached = 0.0
        for row in rows where row.uncachedInput != nil {
            input += Double(row.inputTokens ?? 0)
            cached += Double(row.cachedTokens ?? 0)
        }
        return input > 0 ? cached / input : nil
    }

    static func aggregate(_ records: [HarnessTelemetryRecord]) -> [Self] {
        // Never credit the final backend with earlier providers' tokens, nor include legacy
        // records or informational turns in a verified-work denominator.
        var groups: [String: [HarnessTelemetryRecord]] = [:]
        for row in records {
            guard let prompt = row.profile?.prompt, let d = prompt.latest,
                  prompt.omittedDispatches == 0, (row.fallbackCount ?? 0) == 0,
                  prompt.dispatches.allSatisfy({ $0.backend == d.backend && $0.model == d.model && $0.effort == d.effort
                      && $0.choice == d.choice && $0.homeOptions == d.homeOptions && $0.scopedContext == d.scopedContext })
            else { continue }
            let key = [d.backend, d.model, d.effort, d.choice.style.rawValue, d.choice.job.rawValue,
                       cohort(row.tabKind, d.homeOptions), d.scopedContext == true ? "scoped" : ""].joined(separator: "/")
            groups[key, default: []].append(row)
        }
        return groups.compactMap { _, rows -> Self? in
            guard let d = rows.first?.profile?.prompt?.latest else { return nil }
            let work = rows.filter { $0.acceptance != nil && $0.acceptance != .notRequired }
            let verified = work.filter { $0.acceptance == .verified }.count
            let tokens = work.compactMap(\.uncachedInput)
            let cost = verified > 0 && tokens.count == work.count
                ? tokens.reduce(0.0) { $0 + Double($1) } / Double(verified) : nil
            let uncached = rows.compactMap(\.uncachedInput)
            return Self(backend: d.backend, model: d.model, effort: d.effort, style: d.choice.style, job: d.choice.job,
                        turns: rows.count, cacheSamples: uncached.count, cacheReuse: reuse(rows),
                        uncached: HarnessQuantiles(uncached),
                        firstTokenMS: HarnessQuantiles(rows.compactMap { $0.profile?.firstTokenMS }),
                        verified: verified, workTurns: work.count, workSamples: tokens.count, uncachedPerVerified: cost,
                        tabKind: rows.first?.tabKind, homeOptions: d.homeOptions, scopedContext: d.scopedContext,
                        wallClockMS: HarnessQuantiles(rows.compactMap(\.wallClockMS)),
                        estimatedAdded: HarnessQuantiles(rows.compactMap { $0.profile?.prompt?.total(\.estimatedAdded) }),
                        repeatedReads: HarnessQuantiles(rows.compactMap { $0.profile?.repeatedReads }))
        }.sorted { $0.id < $1.id }
    }
}
