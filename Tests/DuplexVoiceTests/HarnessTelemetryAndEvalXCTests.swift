import Foundation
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
    }
}
