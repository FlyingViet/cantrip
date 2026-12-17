import Foundation
import SwiftUI
import XCTest
@testable import Cantrip

final class HarnessTelemetryAndEvalXCTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("cantrip-telemetry-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    func testEmptyStoreReturnsNilRatesNotFakeZeros() {
        let store = HarnessTelemetryStore(
            fileURL: tempRoot.appendingPathComponent("empty.jsonl"),
            keyURL: tempRoot.appendingPathComponent("hmac.key")
        )
        let summary = store.summary(days: 7, groupBy: .model)
        XCTAssertEqual(summary.turnCount, 0)
        XCTAssertEqual(summary.handoffCount, 0)
        XCTAssertNil(summary.totalInputTokens)
        XCTAssertNil(summary.totalCachedTokens)
        XCTAssertNil(summary.totalOutputTokens)
        XCTAssertNil(summary.cacheHitRate)
        XCTAssertNil(summary.avgTurnsToDone)
        XCTAssertNil(summary.medianWallClockMS)
        XCTAssertNil(summary.p95WallClockMS)
        XCTAssertNil(summary.fallbackRate)
        XCTAssertNil(summary.hookCatchRate)
        XCTAssertNil(summary.avgSpecialistConsultMS)
        XCTAssertNil(summary.doneWhenFirstPassRate)
        XCTAssertTrue(summary.byModel.isEmpty)
        XCTAssertTrue(summary.byTab.isEmpty)
        XCTAssertTrue(summary.byHook.isEmpty)
    }

    @MainActor
    func testProfilePanelRendersAtMinimumWindowWidth() throws {
        let store = HarnessTelemetryStore(fileURL: tempRoot.appendingPathComponent("turns"), keyURL: tempRoot.appendingPathComponent("key"))
        let route = AdaptivePrompt.Route(backend: .codex, model: "gpt-6-luna", effort: "medium", tools: true)
        let choice = AdaptivePrompt.select(route, job: .project, enabled: false)
        let request = BackendRequest(prompt: "Check the fixture", userMessage: "Check the fixture", previousTurns: [])
        var prompt = PromptEfficiency()
        prompt.record(AdaptivePrompt.build(request, materials: .init(), choice: choice), route: route,
                      choice: choice, specialistCharacters: nil, userCharacters: 17, store: store)
        store.recordTurn(tabID: UUID(), tabKind: .project, backend: "codex", model: nil, inputTokens: 100,
                         cachedTokens: nil, outputTokens: 10, costUSD: nil, wallClockMS: 2000, toolCallCount: 2,
                         fallbackCount: 0, sandboxMode: .off, sandboxViolationCount: 0, succeeded: true,
                         profile: HarnessTurnProfile(contextMS: 15, firstTokenMS: 150, toolMS: 500, prompt: prompt),
                         backendCompleted: true, acceptance: .partiallyVerified)
        let content = HarnessProfileSection(summary: store.summary()).padding(18).frame(width: 660)
            .background(Color(nsColor: .windowBackgroundColor))
        let image = try XCTUnwrap(ImageRenderer(content: content).cgImage)
        XCTAssertEqual(image.width, 660)
        XCTAssertGreaterThan(image.height, 100)
        if let file = ProcessInfo.processInfo.environment["CANTRIP_PROFILE_RENDER"] {
            let png = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
            try png.write(to: URL(fileURLWithPath: file), options: .withoutOverwriting)
        }
        let shot = XCTAttachment(image: NSImage(cgImage: image, size: .zero))
        shot.name = "Efficiency profile"
        shot.lifetime = .keepAlways
        add(shot)
    }

    func testExclusivePhasesMissingMetricsAndRepeatedReads() throws {
        let t = Date()
        let p = HarnessTurnProfiler(prompt: "Fix a crash /private/sample", started: t, queuedAt: t - 2)
        p.dispatch(at: t + 1)
        p.token(at: t + 2)
        func read(_ id: String, _ state: ToolActivityState, _ second: Double) {
            p.activity(ToolActivity(id: id, title: "sensitive", toolName: "view", state: state,
                                    input: "/private/sample", output: "do not retain", fileChanges: []), at: t + second)
        }
        read("a", .running, 3)
        read("a", .running, 3.2)
        read("b", .running, 4)
        p.inputWait(true, at: t + 5)
        read("b", .succeeded, 6)
        p.inputWait(false, at: t + 7)
        read("a", .succeeded, 8)
        p.backendDone(at: t + 9)
        let (snapshot, outcome) = p.finish(success: true, at: t + 10)
        XCTAssertEqual(snapshot.queueMS, 2000)
        XCTAssertEqual(snapshot.contextMS, 1000)
        XCTAssertEqual(snapshot.firstTokenMS, 1000)
        XCTAssertEqual(snapshot.toolMS, 3000)
        XCTAssertEqual(snapshot.waitMS, 2000)
        XCTAssertEqual(snapshot.generationEstimateMS, 2000)
        XCTAssertEqual(snapshot.verificationMS, 1000)
        XCTAssertEqual(snapshot.repeatedReads, 1)
        XCTAssertEqual(p.toolCount, 2)
        XCTAssertEqual(outcome, .unverified)
        XCTAssertTrue(p.backendCompleted)
        XCTAssertNil(p.cached)
        p.usage(.init(backend: "codex", costUSD: 0, inputTokens: 8, outputTokens: 1, reportsCached: true))
        XCTAssertEqual(p.cached, 0)
        p.usage(.init(backend: "other", costUSD: 0, inputTokens: 3, outputTokens: 1))
        XCTAssertNil(p.cached)
        let text = String(decoding: try JSONEncoder().encode(snapshot), as: UTF8.self)
        for secret in ["sample", "private", "sensitive", "retain"] { XCTAssertFalse(text.contains(secret)) }
    }

    func testAcceptanceIsNotCompletionOrBuildSuccess() throws {
        let bug = HarnessProof.required(for: "Fix a UI crash and deploy")
        XCTAssertEqual(bug, [.reproduction, .regression, .rendered, .runningVersion])
        XCTAssertEqual(HarnessProof.outcome(required: bug, observed: [], executed: true, failed: false,
                                            checked: true, edited: true), .partiallyVerified)
        XCTAssertEqual(HarnessTurnProfiler(prompt: "Explain the UI").finish(success: true).1, .notRequired)
        let valid = #"{"reproduced":"r","regression":"r","render":{"frames":2,"assertions":1},"deployment":{"expected":"a","running":"a"}}"#
        let observations = try HarnessProbeReport.parse(Data(valid.utf8)).validatedEvidence()
        XCTAssertEqual(observations, bug)
        XCTAssertEqual(HarnessProof.outcome(required: bug, observed: observations, executed: true, failed: false,
                                            checked: true, edited: true), .verified)
        for bad in [#"{"running":"build"}"#, #"{"reproduced":"x","regression":"y"}"#,
                    #"{"deployment":{"expected":"v2","running":"v1"}}"#, #"{"render":{"frames":0,"assertions":1}}"#,
                    #"{"performance":{"before":10,"after":2,"target":3,"baselineWorkload":"x","candidateWorkload":"y","samples":10,"lowerIsBetter":true}}"#] {
            XCTAssertThrowsError(try HarnessProbeReport.parse(Data(bad.utf8)).validatedEvidence())
        }
    }

    @MainActor
    func testRecheckUsesRealRunsAndReplacesDeferredOutcome() throws {
        let store = HarnessTelemetryStore(fileURL: tempRoot.appendingPathComponent("log"), keyURL: tempRoot.appendingPathComponent("key"))
        let first = UUID(), second = UUID(), tab = UUID()
        func message(_ role: ChatMessage.Role, _ run: UUID) -> ChatMessage {
            var m = ChatMessage(role: role, text: "example")
            m.runID = run
            return m
        }
        let messages = [message(.user, first), message(.assistant, first), message(.assistant, first),
                        message(.user, second), message(.assistant, second)]
        var task = CantripHomeDelegation(tabID: tab, tabTitle: "tab", summary: "", prompt: "Deploy", createdAt: Date())
        task.tabMessageID = messages[0].id
        XCTAssertEqual(CantripHomeDelegations.measuredRuns(task, messages: messages, others: []), [first])
        task.doneWhenCheckedThrough = messages[4].id
        XCTAssertEqual(CantripHomeDelegations.measuredRuns(task, messages: messages, others: []), [first, second])
        let p = HarnessTurnProfiler(prompt: "Deploy")
        p.dispatch()
        p.interrupt()
        XCTAssertEqual(p.finish(success: false).1, .unverified)
        for deferred in [true, false] {
            if !deferred { p.dispatch(); p.backendDone() }
            var profile = p.finish(success: !deferred).0
            if !deferred { profile.observed = [.runningVersion] }
            store.recordTurn(tabID: tab, tabKind: .background, backend: "codex", model: nil, inputTokens: nil,
                             cachedTokens: nil, outputTokens: nil, costUSD: nil, wallClockMS: 100, toolCallCount: 0,
                             fallbackCount: 0, sandboxMode: .off, sandboxViolationCount: 0, succeeded: !deferred,
                             runID: first, profile: profile, backendCompleted: !deferred, deferred: deferred)
            let turns = try XCTUnwrap(store.summary().recentTurns)
            let outcome = CantripHomeDelegations.handoffAcceptance(required: [.runningVersion], turns: turns,
                                                                  met: !deferred, deferred: deferred)
            store.recordHandoff(tabID: tab, handoffID: task.id, turnsToDone: deferred ? 1 : 2, wallClockMS: 10,
                                doneWhenChecked: true, doneWhenFirstPass: false, doneWhenAttempts: deferred ? 1 : 2,
                                acceptance: outcome, deferred: deferred)
        }
        let final = store.summary()
        XCTAssertEqual(final.turnCount, 1)
        XCTAssertEqual(final.handoffCount, 1)
        XCTAssertEqual(final.avgTurnsToDone, 2)
        XCTAssertEqual(final.doneWhenFirstPassCount, 0)
        XCTAssertEqual(final.handoffAcceptanceCounts, ["verified": 1])
        XCTAssertEqual(final.trends?.first?.metrics["interruptions"]?.p95, 1)
        XCTAssertNil(final.trends?.first?.metrics["cached"])
    }

    func testPrivacyAnonymizationNeverPersistsRawIDsCustomReposOrPromptText() throws {
        let fileURL = tempRoot.appendingPathComponent("telemetry.jsonl")
        let keyURL = tempRoot.appendingPathComponent("hmac.key")
        let store = HarnessTelemetryStore(fileURL: fileURL, keyURL: keyURL)
        let tabID = UUID()

        store.recordTurn(
            tabID: tabID,
            tabKind: .project,
            backend: "Copilot",
            model: "my-claude-private-repo-fast",
            inputTokens: 10_000,
            cachedTokens: 7_500,
            outputTokens: 1_200,
            costUSD: nil,
            wallClockMS: 4_200,
            toolCallCount: 6,
            fallbackCount: 1,
            sandboxMode: .workspaceWrite,
            sandboxViolationCount: 0,
            succeeded: true
        )
        store.recordHook(
            hookID: "private-repo-secret-checker",
            scope: .repo,
            event: "PreToolUse",
            passed: false,
            caught: true,
            durationMS: 42
        )
        store.recordHook(
            hookID: "builtin.pre-push-guard",
            scope: .global,
            event: "PreToolUse",
            passed: true,
            caught: false,
            durationMS: 18
        )

        let rawText = try String(contentsOf: fileURL, encoding: .utf8)
        XCTAssertFalse(rawText.contains(tabID.uuidString), "Raw tab UUID must be HMAC-anonymized")
        XCTAssertFalse(rawText.contains("my-claude-private-repo-fast"), "Custom model ID containing allowed substring must STILL be anonymized")
        XCTAssertFalse(rawText.contains("private-repo-secret-checker"), "Repo-scoped hook ID must be anonymized")
        XCTAssertTrue(rawText.contains("builtin.pre-push-guard"), "Allowlisted built-in global hook ID is preserved")
        XCTAssertTrue(rawText.contains("tab-"))
        XCTAssertTrue(rawText.contains("repo-hook-"))
        XCTAssertTrue(rawText.contains("custom-model-"))
        // Canonical provider model names pass through cleanly.
        XCTAssertEqual(store.sanitizeModel("claude-opus-5.5"), "claude-opus-5.5")
        XCTAssertEqual(store.sanitizeModel("gpt-6-sol"), "gpt-6-sol")
        XCTAssertEqual(store.sanitizeModel("gemini-4-neon"), "gemini-4-neon")
        XCTAssertTrue(store.sanitizeModel("auto-internal-corp-repo").hasPrefix("custom-model-"))
    }

    func testTelemetryAppendRefusesSymlinkFailClosed() throws {
        let victim = tempRoot.appendingPathComponent("victim.txt")
        try "keep-intact".write(to: victim, atomically: true, encoding: .utf8)
        let symlinkURL = tempRoot.appendingPathComponent("telemetry-link.jsonl")
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: victim)

        let store = HarnessTelemetryStore(
            fileURL: symlinkURL,
            keyURL: tempRoot.appendingPathComponent("hmac-sym.key")
        )
        let rec = HarnessTelemetryRecord(schemaVersion: 1, kind: .turn, timestamp: Date())
        XCTAssertFalse(store.append(rec), "append() must refuse writing through a symlink")
        XCTAssertEqual(try String(contentsOf: victim, encoding: .utf8), "keep-intact")
    }

    func testAggregationByModelTabHookAndLowROIFlag() {
        let store = HarnessTelemetryStore(
            fileURL: tempRoot.appendingPathComponent("agg.jsonl"),
            keyURL: tempRoot.appendingPathComponent("hmac.key")
        )
        let tabA = UUID()
        let tabB = UUID()
        let now = Date()

        // 2 turns on tabA with Claude, 1 turn on tabB with Copilot (with fallback & sandbox violation)
        store.recordTurn(tabID: tabA, tabKind: .project, backend: "Claude Code", model: "claude-opus-5.5",
                         inputTokens: 20_000, cachedTokens: 16_000, outputTokens: 2_000, costUSD: nil,
                         wallClockMS: 10_000, toolCallCount: 4, fallbackCount: 0,
                         sandboxMode: .workspaceWrite, sandboxViolationCount: 0, succeeded: true, timestamp: now)
        store.recordTurn(tabID: tabA, tabKind: .project, backend: "Claude Code", model: "claude-opus-5.5",
                         inputTokens: 10_000, cachedTokens: 8_000, outputTokens: 1_000, costUSD: nil,
                         wallClockMS: 20_000, toolCallCount: 3, fallbackCount: 0,
                         sandboxMode: .workspaceWrite, sandboxViolationCount: 0, succeeded: true, timestamp: now)
        store.recordTurn(tabID: tabB, tabKind: .home, backend: "Copilot", model: "gpt-6-sol",
                         inputTokens: nil, cachedTokens: nil, outputTokens: nil, costUSD: nil,
                         wallClockMS: 30_000, toolCallCount: 2, fallbackCount: 1,
                         sandboxMode: .off, sandboxViolationCount: 2, succeeded: true, timestamp: now)

        // 2 handoffs: 1 passed Done When on 1st pass, 1 needed retry
        store.recordHandoff(tabID: tabA, handoffID: UUID(), turnsToDone: 1, wallClockMS: 15_000,
                            doneWhenChecked: true, doneWhenFirstPass: true, doneWhenAttempts: 1, timestamp: now)
        store.recordHandoff(tabID: tabA, handoffID: UUID(), turnsToDone: 3, wallClockMS: 45_000,
                            doneWhenChecked: true, doneWhenFirstPass: false, doneWhenAttempts: 2, timestamp: now)

        // 10 passing evaluations on a zero-catch built-in hook -> lowROI == true
        for _ in 0..<10 {
            store.recordHook(hookID: "builtin.noisy-rule", scope: .global, event: "PreToolUse",
                             passed: true, caught: false, durationMS: 12, timestamp: now)
        }
        // 2 evaluations with 1 catch on an effective hook -> lowROI == false
        store.recordHook(hookID: "builtin.active-gate", scope: .global, event: "Stop",
                         passed: false, caught: true, durationMS: 25, timestamp: now)
        store.recordHook(hookID: "builtin.active-gate", scope: .global, event: "Stop",
                         passed: true, caught: false, durationMS: 15, timestamp: now)

        // 2 specialist consults
        store.recordConsult(tabID: tabA, specialistKind: "security", durationMS: 4_000, succeeded: true, timestamp: now)
        store.recordConsult(tabID: tabA, specialistKind: "design", durationMS: 6_000, succeeded: true, timestamp: now)

        let summary = store.summary(days: 7, groupBy: .hook, now: now)
        XCTAssertEqual(summary.turnCount, 3)
        XCTAssertEqual(summary.handoffCount, 2)
        XCTAssertEqual(summary.totalInputTokens, 30_000)
        XCTAssertEqual(summary.totalCachedTokens, 24_000)
        XCTAssertEqual(summary.totalOutputTokens, 3_000)
        XCTAssertEqual(summary.cacheHitRate ?? 0, 0.8, accuracy: 0.001)
        XCTAssertEqual(summary.avgTurnsToDone ?? 0, 2.0, accuracy: 0.001)
        XCTAssertEqual(summary.medianWallClockMS, 20_000)
        XCTAssertEqual(summary.fallbackTurnCount, 1)
        XCTAssertEqual(summary.fallbackRate ?? 0, 1.0 / 3.0, accuracy: 0.001)
        XCTAssertEqual(summary.doneWhenCheckedCount, 2)
        XCTAssertEqual(summary.doneWhenFirstPassCount, 1)
        XCTAssertEqual(summary.doneWhenFirstPassRate ?? 0, 0.5, accuracy: 0.001)
        XCTAssertEqual(summary.specialistConsultCount, 2)
        XCTAssertEqual(summary.avgSpecialistConsultMS, 5_000)
        XCTAssertEqual(summary.sandboxedTurnCount, 2)
        XCTAssertEqual(summary.sandboxViolationTotal, 2)

        let noisy = try? XCTUnwrap(summary.byHook.first(where: { $0.hookKey == "builtin.noisy-rule" }))
        XCTAssertEqual(noisy?.lowROI, true)
        let active = try? XCTUnwrap(summary.byHook.first(where: { $0.hookKey == "builtin.active-gate" }))
        XCTAssertEqual(active?.lowROI, false)
        XCTAssertEqual(active?.catchRate ?? 0, 0.5, accuracy: 0.001)

        // CLI formatter works cleanly across all 3 group dimensions
        XCTAssertTrue(CantripCLI.formatTelemetrySummary(summary).contains("low-ROI"))
    }

    @MainActor
    func testDeterministicEvalRunnerAllSuitesPass() throws {
        let reportURL = tempRoot.appendingPathComponent("eval-latest.json")
        let runner = HarnessEvalRunner(reportURL: reportURL)
        let report = try runner.run(suite: .all, persist: true)
        XCTAssertTrue(report.passed, "Eval failures: \(report.cases.filter { !$0.passed })")
        XCTAssertEqual(report.failedCount, 0)
        XCTAssertGreaterThanOrEqual(report.cases.count, 16)
        let suites = Set(report.cases.map(\.suite))
        XCTAssertEqual(suites, Set(["policy", "sandbox", "hooks", "protocol"]))

        // Latest report persisted and round-trips cleanly.
        let reloaded = runner.latestReport()
        XCTAssertEqual(reloaded?.passedCount, report.passedCount)
        XCTAssertEqual(reloaded?.cases.count, report.cases.count)
        // Default `.all` suite must stay zero-LLM, fast, and never include `.coding`.
        XCTAssertFalse(suites.contains("coding"))
        let budgetMS = ProcessInfo.processInfo.environment["CI"] != nil ? 15_000 : 5_000
        XCTAssertLessThan(report.durationMS, budgetMS)
    }

    func testPerModelAndPerTierPassRateCacheCostAndPrivacySanitization() throws {
        let fileURL = tempRoot.appendingPathComponent("tier-metrics.jsonl")
        let keyURL = tempRoot.appendingPathComponent("tier-hmac.key")
        let store = HarnessTelemetryStore(fileURL: fileURL, keyURL: keyURL)
        let tab = UUID()
        let now = Date()

        // Fast tier (Claude Haiku): 2 solved + 1 failed, real costUSD recorded
        store.recordTurn(
            tabID: tab, tabKind: .project, backend: "Claude Code", model: "claude-haiku-5.5",
            modelTier: "fast", routingKind: "gate_auto_fix", smartRouted: true,
            inputTokens: 10_000, cachedTokens: 8_000, outputTokens: 500, costUSD: 0.02,
            wallClockMS: 1_200, toolCallCount: 2, fallbackCount: 0,
            sandboxMode: .off, sandboxViolationCount: 0, succeeded: true, timestamp: now
        )
        store.recordTurn(
            tabID: tab, tabKind: .project, backend: "Claude Code", model: "claude-haiku-5.5",
            modelTier: "fast", routingKind: "lint_test_retry", smartRouted: true,
            inputTokens: 10_000, cachedTokens: 6_000, outputTokens: 500, costUSD: 0.02,
            wallClockMS: 1_800, toolCallCount: 2, fallbackCount: 0,
            sandboxMode: .off, sandboxViolationCount: 0, succeeded: true, timestamp: now
        )
        store.recordTurn(
            tabID: tab, tabKind: .project, backend: "Claude Code", model: "claude-haiku-5.5",
            modelTier: "fast", routingKind: "status_summary", smartRouted: true,
            inputTokens: 5_000, cachedTokens: 2_500, outputTokens: 200, costUSD: 0.02,
            wallClockMS: 2_400, toolCallCount: 1, fallbackCount: 0,
            sandboxMode: .off, sandboxViolationCount: 0, succeeded: false, timestamp: now
        )
        // Deep tier (Copilot Opus): 1 solved, costUSD nil -> must NOT report fake $0.00
        // Also attempt passing untrusted prompt text in modelTier / routingKind -> must be stripped!
        store.recordTurn(
            tabID: tab, tabKind: .project, backend: "Copilot", model: "claude-opus-5.5",
            modelTier: "deep", routingKind: "SECRET PROMPT /Users/private/repo", smartRouted: false,
            inputTokens: 40_000, cachedTokens: 20_000, outputTokens: 3_000, costUSD: nil,
            wallClockMS: 12_000, toolCallCount: 8, fallbackCount: 0,
            sandboxMode: .workspaceWrite, sandboxViolationCount: 0, succeeded: true, timestamp: now
        )

        let raw = try String(contentsOf: fileURL, encoding: .utf8)
        XCTAssertFalse(raw.contains("SECRET PROMPT"), "Untrusted routingKind text must never be persisted")
        XCTAssertFalse(raw.contains("/Users/private/repo"), "File paths must never be persisted")

        let summary = store.summary(days: 7, groupBy: .tier, now: now)
        XCTAssertEqual(summary.turnCount, 4)
        XCTAssertEqual(summary.succeededTurnCount, 3)
        XCTAssertEqual(summary.turnPassRate ?? 0, 0.75, accuracy: 0.001)
        XCTAssertEqual(summary.smartRoutedTurnCount, 3)
        // Total cost = 0.06 across 3 costed turns, 2 solved costed turns => $0.03/solved
        XCTAssertEqual(summary.totalCostUSD ?? 0, 0.06, accuracy: 0.0001)
        XCTAssertEqual(summary.costPerSolvedTurnUSD ?? 0, 0.03, accuracy: 0.0001)

        let fastTier = try XCTUnwrap(summary.byTier.first { $0.tier == "fast" })
        XCTAssertEqual(fastTier.label, "Fast")
        XCTAssertEqual(fastTier.turns, 3)
        XCTAssertEqual(fastTier.succeededTurns, 2)
        XCTAssertEqual(fastTier.smartRoutedTurns, 3)
        XCTAssertEqual(fastTier.passRate ?? 0, 2.0 / 3.0, accuracy: 0.001)
        XCTAssertEqual(fastTier.cacheHitRate ?? 0, 16_500.0 / 25_000.0, accuracy: 0.001)
        XCTAssertEqual(fastTier.costPerSolvedTurnUSD ?? 0, 0.03, accuracy: 0.0001)

        let deepTier = try XCTUnwrap(summary.byTier.first { $0.tier == "deep" })
        XCTAssertEqual(deepTier.turns, 1)
        XCTAssertEqual(deepTier.passRate ?? 0, 1.0, accuracy: 0.001)
        XCTAssertNil(deepTier.totalCostUSD, "Backends without real cost data must leave totalCostUSD nil")
        XCTAssertNil(deepTier.costPerSolvedTurnUSD, "Backends without real cost data must leave costPerSolvedTurnUSD nil")

        let cliText = CantripCLI.formatTelemetrySummary(summary)
        XCTAssertTrue(cliText.contains("By Tier"))
        XCTAssertTrue(cliText.contains("Fast (3 smart)"))
        XCTAssertTrue(cliText.contains("cost/success=$0.030"))
        XCTAssertFalse(cliText.contains("cost/solved"), "Backend success is not evidence of task acceptance")
    }

    @MainActor
    func testSmartRoutingEvidenceAndLookupControls() {
        let settings = AppSettings.shared
        let saved = (settings.smartTierRoutingEnabled, settings.modelTiers, settings.copilotModelCatalog)
        defer { (settings.smartTierRoutingEnabled, settings.modelTiers, settings.copilotModelCatalog) = saved }
        let store = HarnessTelemetryStore(fileURL: tempRoot.appendingPathComponent("routes.jsonl"),
                                          keyURL: tempRoot.appendingPathComponent("routes.key"))
        let astra = "gpt-6.3-astra"
        let tracker = BackendLimitTracker()
        settings.smartTierRoutingEnabled = true
        settings.modelTiers = ModelTierMap()
        settings.copilotModelCatalog = ["claude-haiku-5.5", "gpt-5.6-sol", "claude-opus-5.5", astra]
            .map { CopilotModelInfo(id: $0, reasoningEfforts: ["low", "medium", "high"]) }
        func route(_ prompt: String, tier: ModelTier? = nil, first: Bool = false,
                   pinned: Bool = false, restricted: Bool = false, attached: Bool = false) -> SmartTierRoutingDecision {
            settings.resolveSmartTier(requestedTier: tier, on: .copilot, context: .init(
                prompt: prompt, isFirstTurnInConversation: first, hasAttachments: attached,
                isPrivateOrLocal: restricted, hasExplicitConcreteTabModel: pinned
            ), effort: "medium", telemetryStore: store, tracker: tracker)
        }
        for query in ["Whats the progress of the port now", "hows the progress on the port?",
                      "Quick status recap please", "Investigate the failed build", "Compare this to last Friday",
                      "Reconcile the logs with the dashboard", "What did we decide last time?", "And now?",
                      "What about the other one?", "Is it done?", "Why did lint fail?", "What time is it vs yesterday?",
                      "How does the latest FPS compare to the baseline?"] {
            for first in [false, true] {
                let result = route(query, first: first)
                XCTAssertEqual(result.resolution?.model, astra, query)
                XCTAssertEqual(result.resolution?.effort, "medium", query)
            }
        }
        for query in ["What time is it?", "List open tabs", "What's today's date?", "Weather today?"] {
            XCTAssertEqual(route(query).resolution?.model, "claude-haiku-5.5", query)
        }
        XCTAssertEqual(route("the other one").resolution?.model, astra)
        XCTAssertNotEqual(route("List open tabs and restart the worker", first: true).effectiveTier, .fast)
        for query in ["Fix lint", "(Cantrip pre-merge gate \"lint\" failed — automatic fix attempt 1 of 2.)"] {
            XCTAssertNotEqual(route(query, tier: .standard).resolution?.model, "claude-haiku-5.5")
        }
        XCTAssertEqual(route("status", tier: .standard).resolution?.model, astra)
        XCTAssertFalse(route("status", pinned: true).smartRouted)
        XCTAssertFalse(route("List open tabs", restricted: true).smartRouted)
        XCTAssertFalse(route("status", restricted: true).smartRouted)
        XCTAssertNotEqual(route("List open tabs", attached: true).effectiveTier, .fast)
        tracker.markOutage(.copilot, model: astra, modelSpecific: true, reason: "fixture")
        XCTAssertFalse(route("status").smartRouted)
        tracker.clear()
        settings.modelTiers.set([.init(model: "claude-opus-5.5")], for: .standard, on: .copilot)
        XCTAssertEqual(route("status", tier: .standard).resolution?.model, "claude-opus-5.5")
        settings.copilotModelCatalog.removeLast()
        XCTAssertFalse(route("status").smartRouted, "No invented Astra or Fast substitution without a catalog match")
        XCTAssertEqual(route("status", tier: .deep).resolution?.model, "claude-opus-5.5")
    }

    @MainActor
    func testSmartTierClassifierAndTelemetryDrivenRouting() throws {
        let settings = AppSettings.shared
        let saved = (settings.smartTierRoutingEnabled, settings.modelTiers, settings.copilotModelCatalog)
        defer {
            settings.smartTierRoutingEnabled = saved.0
            settings.modelTiers = saved.1
            settings.copilotModelCatalog = saved.2
            BackendLimitTracker.shared.clear()
        }
        let efforts = ["low", "medium", "high", "xhigh"]
        settings.copilotModelCatalog = [
            "claude-haiku-5.5", "gpt-5.6-sol-fast", "mai-code-2-flash",
            "gpt-5.6-sol", "claude-sonnet-5.5", "gpt-6-sol",
            "claude-opus-5.5", "gpt-6.1-sol", "gpt-6-astra"
        ].map { CopilotModelInfo(id: $0, reasoningEfforts: efforts) }
        settings.modelTiers = ModelTierMap()

        // Classifier checks
        let gateAttempt1 = SmartTierClassifier.classify(SmartTierTurnContext(
            prompt: "(Cantrip pre-merge gate \"repo-lint\" failed before auto-merge — automatic fix attempt 1 of 2.)\nFix warning.",
            isFirstTurnInConversation: false
        ))
        XCTAssertEqual(gateAttempt1, .gateAutoFix)

        let gateAttempt2 = SmartTierClassifier.classify(SmartTierTurnContext(
            prompt: "(Cantrip pre-merge gate \"repo-lint\" failed before auto-merge — automatic fix attempt 2 of 2.)\nFix warning.",
            isFirstTurnInConversation: false
        ))
        XCTAssertEqual(gateAttempt2, .complexImplementation, "Attempt 2 must escalate back to standard/deep")

        let statusPrompt = SmartTierClassifier.classify(SmartTierTurnContext(
            prompt: "Give me a quick status summary of what changed so far",
            isFirstTurnInConversation: false
        ))
        XCTAssertEqual(statusPrompt, .statusSummary)

        let lintRetryFollowUp = SmartTierClassifier.classify(SmartTierTurnContext(
            prompt: "Fix the lint warning and re-run tests",
            isFirstTurnInConversation: false
        ))
        XCTAssertEqual(lintRetryFollowUp, .lintTestRetry)

        let lintFirstTurn = SmartTierClassifier.classify(SmartTierTurnContext(
            prompt: "Fix the lint warning and re-run tests",
            isFirstTurnInConversation: true
        ))
        XCTAssertEqual(lintFirstTurn, .complexImplementation, "First-pass turns must not downgrade on lint heuristics")

        let architectureTurn = SmartTierClassifier.classify(SmartTierTurnContext(
            prompt: "Design and implement the distributed WAL state engine and debug the race condition",
            isFirstTurnInConversation: false
        ))
        XCTAssertEqual(architectureTurn, .evidenceReview)

        let emptyStore = HarnessTelemetryStore(
            fileURL: tempRoot.appendingPathComponent("smart-empty.jsonl"),
            keyURL: tempRoot.appendingPathComponent("smart-empty.key")
        )

        // 1. Disabled by default -> never routes
        settings.smartTierRoutingEnabled = false
        let disabledDecision = settings.resolveSmartTier(
            requestedTier: .deep,
            on: .copilot,
            context: SmartTierTurnContext(prompt: "List open tabs", isFirstTurnInConversation: false),
            telemetryStore: emptyStore
        )
        XCTAssertFalse(disabledDecision.smartRouted)
        XCTAssertEqual(disabledDecision.effectiveTier, .deep)

        // 2. Opt-in enabled -> simple lookup routes to Fast; complex turn stays Deep
        settings.smartTierRoutingEnabled = true
        let mechDecision = settings.resolveSmartTier(
            requestedTier: .deep,
            on: .copilot,
            context: SmartTierTurnContext(prompt: "List open tabs", isFirstTurnInConversation: false),
            telemetryStore: emptyStore
        )
        XCTAssertTrue(mechDecision.smartRouted)
        XCTAssertEqual(mechDecision.effectiveTier, .fast)
        XCTAssertEqual(mechDecision.resolution?.model, "claude-haiku-5.5")
        XCTAssertNotNil(mechDecision.reason)

        let complexDecision = settings.resolveSmartTier(
            requestedTier: .deep,
            on: .copilot,
            context: SmartTierTurnContext(prompt: "Architect the migration and debug the deadlock", isFirstTurnInConversation: true),
            telemetryStore: emptyStore
        )
        XCTAssertFalse(complexDecision.smartRouted)
        XCTAssertEqual(complexDecision.effectiveTier, .deep)
        XCTAssertEqual(complexDecision.resolution?.model, "claude-opus-5.5")

        // Explicit concrete tab model pin is never overridden
        let pinnedDecision = settings.resolveSmartTier(
            requestedTier: nil,
            on: .copilot,
            context: SmartTierTurnContext(
                prompt: "List open tabs",
                isFirstTurnInConversation: false,
                hasExplicitConcreteTabModel: true
            ),
            telemetryStore: emptyStore
        )
        XCTAssertFalse(pinnedDecision.smartRouted)

        // 3. Telemetry safety floor: Fast tier pass rate 40% over 5 turns -> refuses downgrade!
        let degradedStore = HarnessTelemetryStore(
            fileURL: tempRoot.appendingPathComponent("smart-degraded.jsonl"),
            keyURL: tempRoot.appendingPathComponent("smart-degraded.key")
        )
        let tab = UUID()
        for idx in 0..<5 {
            degradedStore.recordTurn(
                tabID: tab, tabKind: .project, backend: "Copilot", model: "claude-haiku-5.5",
                modelTier: "fast", routingKind: "gate_auto_fix", smartRouted: true,
                inputTokens: 1_000, cachedTokens: 500, outputTokens: 200, costUSD: 0.01,
                wallClockMS: 1_000, toolCallCount: 1, fallbackCount: 0,
                sandboxMode: .off, sandboxViolationCount: 0, succeeded: idx < 2
            )
            // Also mark sibling fast models weak so floor guard fires deterministically
            degradedStore.recordTurn(
                tabID: tab, tabKind: .project, backend: "Copilot", model: "gpt-5.6-sol-fast",
                modelTier: "fast", routingKind: "gate_auto_fix", smartRouted: true,
                inputTokens: 1_000, cachedTokens: 500, outputTokens: 200, costUSD: 0.01,
                wallClockMS: 1_000, toolCallCount: 1, fallbackCount: 0,
                sandboxMode: .off, sandboxViolationCount: 0, succeeded: idx < 2
            )
            degradedStore.recordTurn(
                tabID: tab, tabKind: .project, backend: "Copilot", model: "mai-code-2-flash",
                modelTier: "fast", routingKind: "gate_auto_fix", smartRouted: true,
                inputTokens: 1_000, cachedTokens: 500, outputTokens: 200, costUSD: 0.01,
                wallClockMS: 1_000, toolCallCount: 1, fallbackCount: 0,
                sandboxMode: .off, sandboxViolationCount: 0, succeeded: idx < 2
            )
        }
        let guardedDecision = settings.resolveSmartTier(
            requestedTier: .standard,
            on: .copilot,
            context: SmartTierTurnContext(prompt: "List open tabs", isFirstTurnInConversation: false),
            telemetryStore: degradedStore
        )
        XCTAssertFalse(guardedDecision.smartRouted, "Degraded fast tier (<70% pass rate) must block downgrade")
        XCTAssertEqual(guardedDecision.effectiveTier, .standard)
        XCTAssertTrue(guardedDecision.reason?.contains("70% floor") == true)

        // 4. Cost-per-solved-turn optimization within unedited Standard tier:
        //    primary (gpt-5.6-sol) costs $0.20/solved (100% pass), sibling (claude-sonnet-5.5) costs $0.10/solved (100% pass)
        let costStore = HarnessTelemetryStore(
            fileURL: tempRoot.appendingPathComponent("smart-cost.jsonl"),
            keyURL: tempRoot.appendingPathComponent("smart-cost.key")
        )
        for _ in 0..<5 {
            costStore.recordTurn(
                tabID: tab, tabKind: .project, backend: "Copilot", model: "gpt-5.6-sol",
                modelTier: "standard", inputTokens: 10_000, cachedTokens: 5_000, outputTokens: 1_000,
                costUSD: 0.20, wallClockMS: 4_000, toolCallCount: 3, fallbackCount: 0,
                sandboxMode: .off, sandboxViolationCount: 0, succeeded: true
            )
            costStore.recordTurn(
                tabID: tab, tabKind: .project, backend: "Copilot", model: "claude-sonnet-5.5",
                modelTier: "standard", inputTokens: 10_000, cachedTokens: 7_000, outputTokens: 1_000,
                costUSD: 0.10, wallClockMS: 3_500, toolCallCount: 3, fallbackCount: 0,
                sandboxMode: .off, sandboxViolationCount: 0, succeeded: true
            )
        }
        let costPick = settings.resolveSmartTier(
            requestedTier: .standard,
            on: .copilot,
            context: SmartTierTurnContext(prompt: "Implement the feature cleanly", isFirstTurnInConversation: true),
            telemetryStore: costStore
        )
        XCTAssertTrue(costPick.smartRouted)
        XCTAssertEqual(costPick.effectiveTier, .standard)
        XCTAssertEqual(costPick.resolution?.model, "claude-sonnet-5.5")
    }

    func testCodingReplayWorktreeIsolationScoringAndGuaranteedCleanup() throws {
        // Build a real temporary git repository with a buggy base commit and live uncommitted edits.
        let repo = tempRoot.appendingPathComponent("replay-repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)

        func git(_ args: [String]) throws -> String {
            let res = try ProcessRunner.run("/usr/bin/git", ["-C", repo.path] + args, errorOutput: .merge, timeout: 30)
            XCTAssertTrue(res.succeeded, "git \(args.joined(separator: " ")) failed: \(res.text)")
            return res.text
        }
        _ = try git(["init"])
        _ = try git(["config", "user.email", "eval@example.com"])
        _ = try git(["config", "user.name", "Eval Test"])
        try "VALUE=broken\n".write(to: repo.appendingPathComponent("config.env"), atomically: true, encoding: .utf8)
        _ = try git(["add", "config.env"])
        _ = try git(["commit", "-m", "Base buggy commit"])
        let baseSHA = try git(["rev-parse", "HEAD"])

        // Leave an uncommitted edit in the live checkout to prove replay NEVER touches it.
        try "VALUE=live-wip\n".write(to: repo.appendingPathComponent("config.env"), atomically: true, encoding: .utf8)
        let worktreesBefore = try git(["worktree", "list", "--porcelain"])

        // Write a manifest with 2 cases: case 1 passes after executor fix; case 2 throws in executor.
        let manifest = CodingReplayManifest(version: 1, cases: [
            CodingReplayCase(
                id: "fix-config-value",
                label: "Fix config.env VALUE to fixed",
                baseCommit: baseSHA,
                prompt: "PRIVATE_PROMPT_MARKER: change VALUE=broken to VALUE=fixed",
                verifyCommand: ["/usr/bin/grep", "-q", "^VALUE=fixed$", "config.env"],
                timeoutSeconds: 30,
                maxTurns: 4,
                expectedTier: "fast"
            ),
            CodingReplayCase(
                id: "failing-throw-case",
                label: "Executor failure cleans up worktree",
                baseCommit: baseSHA,
                prompt: "PRIVATE_PROMPT_THROW_MARKER",
                verifyCommand: ["/usr/bin/grep", "-q", "^VALUE=fixed$", "config.env"],
                timeoutSeconds: 30,
                maxTurns: 4,
                expectedTier: "standard"
            )
        ])
        let manifestURL = tempRoot.appendingPathComponent("coding-evals.json")
        try JSONEncoder().encode(manifest).write(to: manifestURL)

        struct MockCodingExecutor: CodingReplayExecutor {
            let observedWorktrees = NSLock()
            func execute(evalCase: CodingReplayCase, worktreeURL: URL, options: CodingReplayOptions) throws -> CodingReplayExecutionResult {
                // Verify worktree starts cleanly at baseCommit (VALUE=broken, NOT live-wip!)
                let initial = try String(contentsOf: worktreeURL.appendingPathComponent("config.env"), encoding: .utf8)
                guard initial == "VALUE=broken\n" else {
                    throw CodingReplayError.worktreeCreationFailed("Worktree leaked live checkout content: \(initial)")
                }
                if evalCase.id == "fix-config-value" {
                    try "VALUE=fixed\n".write(to: worktreeURL.appendingPathComponent("config.env"), atomically: true, encoding: .utf8)
                    return CodingReplayExecutionResult(
                        turns: 2,
                        inputTokens: 8_000,
                        cachedTokens: 6_000,
                        outputTokens: 600,
                        costUSD: 0.04,
                        toolCallCount: 3,
                        backend: "Claude Code",
                        model: "claude-haiku-5.5",
                        tier: "fast",
                        succeeded: true
                    )
                }
                throw CodingReplayError.backendUnavailable("Simulated agent failure")
            }
        }

        let evalTempRoot = tempRoot.appendingPathComponent("ephemeral-worktrees", isDirectory: true)
        let telemetryURL = tempRoot.appendingPathComponent("coding-eval-telemetry.jsonl")
        let telemetryStore = HarnessTelemetryStore(
            fileURL: telemetryURL,
            keyURL: tempRoot.appendingPathComponent("coding-eval.key")
        )
        let runner = HarnessEvalRunner(
            reportURL: tempRoot.appendingPathComponent("det-latest.json"),
            codingReportURL: tempRoot.appendingPathComponent("coding-latest.json")
        )
        let options = CodingReplayOptions(
            repoURL: repo,
            manifestURL: manifestURL,
            backend: .claudeCode,
            model: "claude-haiku-5.5",
            tier: .fast,
            dryRun: false,
            recordTelemetry: true
        )

        let report = try CodingReplayRunner.run(
            options: options,
            executor: MockCodingExecutor(),
            telemetryStore: telemetryStore,
            tempRootOverride: evalTempRoot
        )

        XCTAssertEqual(report.suite, "coding")
        XCTAssertFalse(report.passed)
        XCTAssertEqual(report.passedCount, 1)
        XCTAssertEqual(report.failedCount, 1)
        let summary = try XCTUnwrap(report.codingSummary)
        XCTAssertEqual(summary.passRate, 0.5, accuracy: 0.001)
        XCTAssertEqual(summary.avgTurnsToDone ?? 0, 2.0, accuracy: 0.001)
        XCTAssertEqual(summary.cacheHitRate ?? 0, 0.75, accuracy: 0.001)
        XCTAssertEqual(summary.totalCostUSD ?? 0, 0.04, accuracy: 0.0001)
        XCTAssertEqual(summary.costPerSolvedCaseUSD ?? 0, 0.04, accuracy: 0.0001)
        XCTAssertEqual(report.cases.first?.metrics?.filesChanged, 1)
        XCTAssertEqual(report.cases.first?.metrics?.verifyExitCode, 0)

        // Ephemeral worktrees and temp root MUST be completely gone after both pass and throw!
        XCTAssertFalse(FileManager.default.fileExists(atPath: evalTempRoot.path), "Ephemeral worktree root must be cleaned up")
        let worktreesAfter = try git(["worktree", "list", "--porcelain"])
        XCTAssertEqual(worktreesBefore, worktreesAfter, "Live repo worktree list must remain unchanged")
        // Live repo uncommitted edit MUST remain untouched!
        XCTAssertEqual(try String(contentsOf: repo.appendingPathComponent("config.env"), encoding: .utf8), "VALUE=live-wip\n")
        XCTAssertEqual(try git(["rev-parse", "HEAD"]), baseSHA)

        // Privacy check on recorded telemetry: zero prompts, zero case IDs, zero paths, and active sandbox recorded!
        let telRaw = try String(contentsOf: telemetryURL, encoding: .utf8)
        XCTAssertFalse(telRaw.contains("PRIVATE_PROMPT_MARKER"))
        XCTAssertFalse(telRaw.contains("fix-config-value"))
        XCTAssertFalse(telRaw.contains("config.env"))
        XCTAssertFalse(telRaw.contains("replay-repo"))
        XCTAssertTrue(telRaw.contains("\"coding_eval\""))
        if WorkspaceSandbox.isAvailableOnHost {
            XCTAssertTrue(telRaw.contains("\"workspace-write\""), "Sandboxed coding replay must record active Seatbelt mode")
        }

        // AgentPolicyGate blocks disallowed out-of-workspace destructive verifyCommands fail-closed.
        let blockedManifest = CodingReplayManifest(version: 1, cases: [
            CodingReplayCase(
                id: "policy-blocked-verify",
                label: "Policy blocks out-of-workspace rm",
                baseCommit: baseSHA,
                prompt: "noop",
                verifyCommand: ["/bin/rm", "-rf", "/Users/other-dir/data"],
                timeoutSeconds: 15
            )
        ])
        let blockedManifestURL = tempRoot.appendingPathComponent("blocked-coding-evals.json")
        try JSONEncoder().encode(blockedManifest).write(to: blockedManifestURL)
        let blockedReport = try CodingReplayRunner.run(
            options: CodingReplayOptions(
                repoURL: repo,
                manifestURL: blockedManifestURL,
                dryRun: true,
                recordTelemetry: false
            ),
            telemetryStore: telemetryStore
        )
        XCTAssertFalse(blockedReport.passed)
        XCTAssertTrue(blockedReport.cases.first?.detail.contains("Blocked by AgentPolicy") == true,
                      "Expected policy block, got: \(blockedReport.cases.first?.detail ?? "")")

        // Manifest validation rejects path traversal and git option injection.
        let badID = CodingReplayCase(id: "../escape", label: "Bad", baseCommit: baseSHA, prompt: "p", verifyCommand: ["/usr/bin/true"])
        XCTAssertThrowsError(try badID.validate())
        let badCommit = CodingReplayCase(id: "ok-id", label: "Bad", baseCommit: "--upload-pack=evil", prompt: "p", verifyCommand: ["/usr/bin/true"])
        XCTAssertThrowsError(try badCommit.validate())
        let badCwd = CodingReplayCase(id: "ok-id", label: "Bad", baseCommit: baseSHA, prompt: "p", verifyCommand: ["/usr/bin/true"], verifyCwd: "../../etc")
        XCTAssertThrowsError(try badCwd.validate())
        XCTAssertFalse(CodingReplayOptions.isValidModelOrEffortToken("--dangerously-skip-permissions"))
        XCTAssertTrue(CodingReplayOptions.isValidModelOrEffortToken("claude-opus-5.5[1m]"))

        // Persisted coding report via runner.runCoding stays isolated from deterministic reportURL.
        let persisted = try runner.runCoding(options: options, executor: MockCodingExecutor(), telemetryStore: telemetryStore, persist: true)
        XCTAssertEqual(runner.latestCodingReport()?.passedCount, persisted.passedCount)
        XCTAssertNil(runner.latestReport(), "Coding replay must not overwrite deterministic latestReport")

        // CLI stream parsers extract turns, toolCalls, tokens, and costUSD cleanly.
        let claudeSample = """
        {"type":"assistant","message":{"model":"claude-sonnet-5.5","content":[{"type":"tool_use","name":"bash"}]}}
        {"type":"result","num_turns":3,"total_cost_usd":0.075,"usage":{"input_tokens":12000,"cache_read_input_tokens":9000,"output_tokens":800}}
        """
        let parsedClaude = CodingReplayCLIExecutor.parseClaudeStream(
            output: Data(claudeSample.utf8), status: 0, timedOut: false, errorText: "", requestedModel: "", tier: "standard"
        )
        XCTAssertTrue(parsedClaude.succeeded)
        XCTAssertEqual(parsedClaude.turns, 3)
        XCTAssertEqual(parsedClaude.toolCallCount, 1)
        XCTAssertEqual(parsedClaude.inputTokens, 12_000)
        XCTAssertEqual(parsedClaude.cachedTokens, 9_000)
        XCTAssertEqual(parsedClaude.costUSD ?? 0, 0.075, accuracy: 0.0001)

        // Shipped repository manifest `.cantrip/coding-evals.json` parses and validates cleanly.
        let repoManifestURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(CodingReplayManifest.defaultRelativePath)
        if FileManager.default.fileExists(atPath: repoManifestURL.path) {
            let repoManifest = try CodingReplayManifest.load(from: repoManifestURL)
            XCTAssertGreaterThanOrEqual(repoManifest.cases.count, 3)
        }
    }
}
