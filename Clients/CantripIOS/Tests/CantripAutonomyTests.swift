import XCTest
@testable import Hermes

private final class AutonomyTestURLProtocol: URLProtocol {
    struct StubResponse {
        let status: Int
        let body: Data
    }

    static var handler: ((URLRequest) throws -> StubResponse)?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let reply = try handler(request)
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: reply.status,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: reply.body)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

@MainActor
final class CantripAutonomyTests: XCTestCase {
    private let goalID = "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA"
    private let leaseID = "BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB"

    override func tearDown() {
        AutonomyTestURLProtocol.handler = nil
        super.tearDown()
    }

    private func makeModel() async throws -> (CantripRemoteModel, URLSession) {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AutonomyTestURLProtocol.self]
        let client = URLSession(configuration: config)
        let suite = "CantripAutonomyTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        var secrets: [String: String] = [:]
        let credentials = ServerCredentialStore(
            read: { secrets[$0] },
            write: { secrets[$0] = $1 },
            remove: { secrets[$0] = nil }
        )
        let servers = ServerProfiles(kind: .cantrip, defaults: defaults, credentials: credentials)
        let model = CantripRemoteModel(
            urlSession: client,
            servers: servers,
            savedCopy: CantripSavedCopy(directory: nil),
            outboxStore: CantripOutboxStore(directory: nil),
            networkMonitor: CantripNetworkMonitor(startMonitoring: false)
        )
        let ok = await model.configure(
            url: "https://cantrip.example",
            pairingToken: "autonomy-token",
            tailscaleOnly: true,
            startPollingImmediately: false
        )
        XCTAssertTrue(ok)
        return (model, client)
    }

    private func goalsPayload(status: String, revision: String) -> Data {
        let obj: [String: Any] = [
            "revision": revision,
            "goals": [[
                "id": goalID,
                "schemaVersion": 1,
                "title": "Build & verify pipeline",
                "summary": "Multi-stage milestone DAG",
                "status": status,
                "iterations": 2,
                "consecutiveSameErrorCount": status == "blocked" ? 3 : 0,
                "passedCount": 1,
                "totalMilestones": 2,
                "tripReason": status == "blocked" ? "consecutiveSameErrorLimit" : NSNull(),
                "tripDetail": status == "blocked" ? "Repeated error 3x [abcd1234]" : NSNull(),
                "createdAt": 1_700_000_000,
                "updatedAt": 1_700_000_060,
                "preMergePolicyRef": "policy-v1",
                "telemetryBaselineRef": "baseline-v1",
                "budget": [
                    "maxIterations": 12,
                    "maxWallMinutes": 120,
                    "maxConsecutiveSameError": 3,
                ],
                "milestones": [
                    [
                        "id": "m1",
                        "title": "Build",
                        "summary": "Compile target",
                        "dependsOn": [],
                        "status": "passed",
                        "requiredLeases": ["build-slot"],
                        "activeLeaseIDs": [],
                        "iterations": 1,
                        "consecutiveSameErrorCount": 0,
                    ],
                    [
                        "id": "m2",
                        "title": "Verify",
                        "summary": "Run integration suite",
                        "dependsOn": ["m1"],
                        "status": status == "blocked" ? "blocked" : "ready",
                        "requiredLeases": ["remote-gpu"],
                        "activeLeaseIDs": [leaseID],
                        "iterations": 1,
                        "consecutiveSameErrorCount": status == "blocked" ? 3 : 0,
                        "preMergeGateID": "gate-1",
                        "telemetrySnapshotRef": "snap-1",
                    ],
                ],
            ]],
        ]
        return try! JSONSerialization.data(withJSONObject: obj)
    }

    private func leasesPayload(includeLease: Bool, revision: String) -> Data {
        let leases: [[String: Any]] = includeLease ? [[
            "id": leaseID,
            "resource": "remote-gpu",
            "ownerLabel": "Goal: Build & verify pipeline",
            "ownerGoalID": goalID,
            "ownerMilestoneID": "m2",
            "acquiredAt": 1_700_000_000,
            "expiresAt": 1_700_001_800,
            "ttlSeconds": 1800,
        ]] : []
        let obj: [String: Any] = [
            "revision": revision,
            "leases": leases,
            "definitions": [[
                "name": "build-slot",
                "capacity": 2,
                "defaultTTLSeconds": 1800,
                "requiresMemoryAdmission": true,
                "minFreeMemoryGB": 3.0,
            ]],
            "memory": [
                "pressureLevel": "normal",
                "availableGB": 9.4,
                "minFreeGB": 3.0,
                "admitsBuildSlot": true,
            ],
        ]
        return try! JSONSerialization.data(withJSONObject: obj)
    }

    func testGoalsAndLeasesSyncPauseResumeCancelAndRelease() async throws {
        let (model, client) = try await makeModel()
        defer { client.invalidateAndCancel() }

        var goalStatus = "active"
        var goalRev = "g1"
        var hasLease = true
        var leaseRev = "l1"
        var sawRevisionRevalidation = false

        AutonomyTestURLProtocol.handler = { [unowned self] request in
            let path = request.url?.path ?? ""
            let query = request.url?.query ?? ""
            if request.httpMethod == "GET", path == "/api/v1/home/goals" {
                if query.contains("revision=\(goalRev)") {
                    sawRevisionRevalidation = true
                    return .init(status: 200, body: Data(#"{"unchanged":true,"revision":"\#(goalRev)"}"#.utf8))
                }
                return .init(status: 200, body: self.goalsPayload(status: goalStatus, revision: goalRev))
            }
            if request.httpMethod == "POST", path == "/api/v1/home/goals/\(self.goalID)/pause" {
                goalStatus = "paused"; goalRev = "g2"
                return .init(status: 200, body: self.goalsPayload(status: goalStatus, revision: goalRev))
            }
            if request.httpMethod == "POST", path == "/api/v1/home/goals/\(self.goalID)/resume" {
                goalStatus = "active"; goalRev = "g3"
                return .init(status: 200, body: self.goalsPayload(status: goalStatus, revision: goalRev))
            }
            if request.httpMethod == "POST", path == "/api/v1/home/goals/\(self.goalID)/cancel" {
                goalStatus = "cancelled"; goalRev = "g4"; hasLease = false; leaseRev = "l2"
                return .init(status: 200, body: self.goalsPayload(status: goalStatus, revision: goalRev))
            }
            if request.httpMethod == "GET", path == "/api/v1/home/leases" {
                return .init(status: 200, body: self.leasesPayload(includeLease: hasLease, revision: leaseRev))
            }
            if request.httpMethod == "POST", path == "/api/v1/home/leases/\(self.leaseID)/release" {
                hasLease = false; leaseRev = "l3"
                return .init(status: 200, body: self.leasesPayload(includeLease: false, revision: leaseRev))
            }
            return .init(status: 404, body: Data(#"{"error":"not found"}"#.utf8))
        }

        await model.refreshHomeGoals()
        XCTAssertTrue(model.homeGoalsSupported)
        XCTAssertEqual(model.homeGoals.count, 1)
        XCTAssertEqual(model.homeGoals.first?.progressFraction, 0.5)
        XCTAssertEqual(model.homeGoals.first?.preMergePolicyRef, "policy-v1")
        XCTAssertEqual(model.homeGoals.first?.milestones.last?.telemetrySnapshotRef, "snap-1")

        await model.refreshHomeGoals()
        XCTAssertTrue(sawRevisionRevalidation, "Unchanged Goals poll must send ?revision= and accept 304/unchanged")

        await model.refreshHomeLeases()
        XCTAssertTrue(model.homeLeasesSupported)
        XCTAssertEqual(model.homeLeases.count, 1)
        XCTAssertEqual(model.homeLeaseMemory?.admitsBuildSlot, true)

        let paused = await model.pauseGoal(id: goalID)
        XCTAssertTrue(paused)
        XCTAssertEqual(model.homeGoals.first?.status, "paused")

        let resumed = await model.resumeGoal(id: goalID)
        XCTAssertTrue(resumed)
        XCTAssertEqual(model.homeGoals.first?.status, "active")

        let released = await model.releaseResourceLease(id: leaseID)
        XCTAssertTrue(released)
        XCTAssertTrue(model.homeLeases.isEmpty)

        let cancelled = await model.cancelGoal(id: goalID)
        XCTAssertTrue(cancelled)
        XCTAssertEqual(model.homeGoals.first?.status, "cancelled")
        XCTAssertEqual(model.homeGoals.first?.isTerminal, true)
    }

    func testOlderHost404HidesGoalsAndLeasesCleanly() async throws {
        let (model, client) = try await makeModel()
        defer { client.invalidateAndCancel() }
        AutonomyTestURLProtocol.handler = { _ in
            .init(status: 404, body: Data(#"{"error":"not found"}"#.utf8))
        }
        await model.refreshHomeGoals()
        await model.refreshHomeLeases()
        await model.refreshHomeDecisions()
        XCTAssertFalse(model.homeGoalsSupported)
        XCTAssertFalse(model.homeLeasesSupported)
        XCTAssertFalse(model.homeDecisionsSupported)
        XCTAssertNil(model.homeGoalsError)
        XCTAssertNil(model.homeLeasesError)
        XCTAssertNil(model.homeDecisionsError)
    }

    func testPhase2DecisionQueueAndTelemetryFlow() async throws {
        let (model, client) = try await makeModel()
        defer { client.invalidateAndCancel() }

        let decisionID = "CCCCCCCC-CCCC-CCCC-CCCC-CCCCCCCCCCCC"
        var decisionPending = true
        var decisionRev = "d1"
        var sawDecisionRevision = false
        var sawTelemetryCapture = false

        func decisionsPayload(pending: Bool, revision: String) -> Data {
            let items: [[String: Any]] = pending ? [[
                "id": decisionID,
                "goalID": goalID,
                "goalTitle": "Build & verify pipeline",
                "milestoneID": "m2",
                "title": "Choose test verbosity",
                "contextSummary": "Verbose logs make triage faster.",
                "options": [
                    ["id": "verbose", "label": "Verbose", "detail": "Include stdout", "recommended": true],
                    ["id": "quiet", "label": "Quiet", "recommended": false],
                ],
                "recommendedOptionID": "verbose",
                "riskLevel": "low",
                "timeoutMinutes": 15,
                "allowTimeoutDefault": true,
                "expiresAt": 1_900_000_000,
                "status": "pending",
                "createdAt": 1_700_000_000,
            ]] : []
            return try! JSONSerialization.data(withJSONObject: [
                "revision": revision,
                "decisions": items,
            ])
        }

        func telemetryGoalsPayload(captured: Bool) -> Data {
            let samples: [[String: Any]] = [[
                "collectorID": "fps",
                "label": "Frame Rate",
                "unit": "fps",
                "direction": "higherIsBetter",
                "value": captured ? 52.0 : 60.0,
                "baselineValue": 60.0,
                "deltaPercent": captured ? -13.3 : 0.0,
                "regressed": captured,
            ]]
            let goalObj: [String: Any] = [
                "id": goalID,
                "schemaVersion": 2,
                "title": "Build & verify pipeline",
                "summary": "Multi-stage milestone DAG",
                "status": captured ? "blocked" : "active",
                "iterations": 2,
                "consecutiveSameErrorCount": 0,
                "passedCount": 1,
                "totalMilestones": 2,
                "tripReason": captured ? "telemetryRegression" : NSNull(),
                "tripDetail": captured ? "Telemetry regression: Frame Rate: 52.0 fps (-13.3%)" : NSNull(),
                "createdAt": 1_700_000_000,
                "updatedAt": 1_700_000_120,
                "budget": ["maxIterations": 12, "maxWallMinutes": 120, "maxConsecutiveSameError": 3],
                "milestones": [[
                    "id": "m2",
                    "title": "Verify",
                    "summary": "Run checks",
                    "dependsOn": [],
                    "status": decisionPending ? "waitingDecision" : "running",
                    "requiredLeases": [],
                    "activeLeaseIDs": [],
                    "iterations": 0,
                    "consecutiveSameErrorCount": 0,
                ]],
                "telemetryCollectors": [[
                    "id": "fps",
                    "label": "Frame Rate",
                    "unit": "fps",
                    "direction": "higherIsBetter",
                    "tolerancePercent": 5.0,
                    "onRegression": "tripMilestone",
                    "fieldPath": "perf.fps",
                ]],
                "telemetrySnapshots": [[
                    "id": "DDDDDDDD-DDDD-DDDD-DDDD-DDDDDDDDDDDD",
                    "milestoneID": "m2",
                    "commitSHA": "abc1234",
                    "capturedAt": 1_700_000_120,
                    "samples": samples,
                    "hasRegression": captured,
                    "summary": captured ? "Regression: Frame Rate" : "Frame Rate: 60.0 fps",
                ]],
            ]
            return try! JSONSerialization.data(withJSONObject: [
                "revision": captured ? "g-tel-2" : "g-tel-1",
                "goals": [goalObj],
            ])
        }

        AutonomyTestURLProtocol.handler = { [weak self] request in
            guard let self, let url = request.url else {
                return .init(status: 500, body: Data())
            }
            let path = url.path
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            if request.httpMethod == "GET", path == "/api/v1/home/decisions" {
                if query.first(where: { $0.name == "revision" })?.value == decisionRev {
                    sawDecisionRevision = true
                    return .init(status: 200, body: Data(#"{"unchanged":true,"revision":"\#(decisionRev)"}"#.utf8))
                }
                return .init(status: 200, body: decisionsPayload(pending: decisionPending, revision: decisionRev))
            }
            if request.httpMethod == "POST", path == "/api/v1/home/decisions/\(decisionID)/resolve" {
                decisionPending = false
                decisionRev = "d2"
                return .init(status: 200, body: decisionsPayload(pending: false, revision: decisionRev))
            }
            if request.httpMethod == "GET", path == "/api/v1/home/goals" {
                return .init(status: 200, body: telemetryGoalsPayload(captured: sawTelemetryCapture))
            }
            if request.httpMethod == "POST", path == "/api/v1/home/goals/\(self.goalID)/telemetry" {
                sawTelemetryCapture = true
                return .init(status: 200, body: telemetryGoalsPayload(captured: true))
            }
            if request.httpMethod == "GET", path == "/api/v1/home/leases" {
                return .init(status: 200, body: self.leasesPayload(includeLease: false, revision: "l0"))
            }
            return .init(status: 404, body: Data(#"{"error":"not found"}"#.utf8))
        }

        await model.refreshHomeDecisions()
        XCTAssertTrue(model.homeDecisionsSupported)
        XCTAssertEqual(model.homeDecisions.count, 1)
        XCTAssertEqual(model.homeDecisions.first?.canAutoDefault, true)

        await model.refreshHomeDecisions()
        XCTAssertTrue(sawDecisionRevision, "Unchanged Decisions poll must send ?revision= and handle unchanged:true")

        let resolved = await model.resolveDecision(id: decisionID, optionID: "verbose", source: "Familiar")
        XCTAssertTrue(resolved)
        XCTAssertTrue(model.homeDecisions.isEmpty)
        XCTAssertEqual(model.homeGoals.first?.milestones.first?.status, "running")

        let captured = await model.captureGoalTelemetry(id: goalID)
        XCTAssertTrue(captured)
        XCTAssertEqual(model.homeGoals.first?.latestTelemetrySnapshot?.hasRegression, true)
        XCTAssertEqual(model.homeGoals.first?.tripReason, "telemetryRegression")
    }

    func testEfficiencyTelemetryPerModelTierAndCodingReplayDecoding() async throws {
        let (model, client) = try await makeModel()
        defer { client.invalidateAndCancel() }

        let summaryJSON: [String: Any] = [
            "days": 7,
            "groupBy": "tier",
            "generatedAt": "2026-12-13T12:00:00Z",
            "turnCount": 5,
            "succeededTurnCount": 4,
            "turnPassRate": 0.8,
            "handoffCount": 1,
            "totalInputTokens": 50_000,
            "totalCachedTokens": 35_000,
            "totalOutputTokens": 4_000,
            "cacheHitRate": 0.7,
            "turnsWithTokenData": 5,
            "totalCostUSD": 0.12,
            "costPerSolvedTurnUSD": 0.03,
            "smartRoutedTurnCount": 2,
            "avgTurnsToDone": 1.5,
            "medianWallClockMS": 2_400,
            "p95WallClockMS": 8_000,
            "fallbackTurnCount": 0,
            "fallbackRate": 0.0,
            "hookEvaluations": 4,
            "hookPasses": 3,
            "hookCatches": 1,
            "hookCatchRate": 0.25,
            "specialistConsultCount": 0,
            "doneWhenCheckedCount": 1,
            "doneWhenFirstPassCount": 1,
            "doneWhenFirstPassRate": 1.0,
            "sandboxedTurnCount": 2,
            "sandboxViolationTotal": 0,
            "byModel": [[
                "model": "claude-haiku-5.5",
                "backend": "claude",
                "turns": 3,
                "succeededTurns": 3,
                "passRate": 1.0,
                "inputTokens": 20_000,
                "cachedTokens": 16_000,
                "outputTokens": 1_500,
                "cacheHitRate": 0.8,
                "totalCostUSD": 0.03,
                "costPerSolvedTurnUSD": 0.01,
                "medianWallClockMS": 1_500,
                "fallbackCount": 0,
            ]],
            "byTier": [[
                "tier": "fast",
                "label": "Fast",
                "turns": 3,
                "succeededTurns": 3,
                "passRate": 1.0,
                "smartRoutedTurns": 2,
                "inputTokens": 20_000,
                "cachedTokens": 16_000,
                "outputTokens": 1_500,
                "cacheHitRate": 0.8,
                "totalCostUSD": 0.03,
                "costPerSolvedTurnUSD": 0.01,
                "medianWallClockMS": 1_500,
                "fallbackCount": 0,
            ]],
            "byTab": [],
            "byHook": [],
        ]

        let evalLatestJSON: [String: Any] = [
            "running": false,
            "report": [
                "ranAt": "2026-12-13T12:00:00Z",
                "suite": "all",
                "passed": true,
                "passedCount": 16,
                "failedCount": 0,
                "durationMS": 420,
                "cases": [],
            ],
            "codingRunning": false,
            "codingReport": [
                "ranAt": "2026-12-13T12:05:00Z",
                "suite": "coding",
                "passed": true,
                "passedCount": 2,
                "failedCount": 0,
                "durationMS": 45_000,
                "cases": [[
                    "id": "coding.sse-replay-ring-purge",
                    "suite": "coding",
                    "label": "Purge SSE replay ring",
                    "passed": true,
                    "durationMS": 22_000,
                    "detail": "turns=2 · verify=exit 0",
                    "metrics": [
                        "turns": 2,
                        "wallClockMS": 22_000,
                        "verifyDurationMS": 4_000,
                        "inputTokens": 15_000,
                        "cachedTokens": 10_000,
                        "outputTokens": 900,
                        "costUSD": 0.05,
                        "toolCallCount": 4,
                        "backend": "Claude Code",
                        "model": "claude-sonnet-5.5",
                        "tier": "standard",
                        "filesChanged": 3,
                        "verifyExitCode": 0,
                    ],
                ]],
                "codingSummary": [
                    "passRate": 1.0,
                    "avgTurnsToDone": 2.0,
                    "totalWallClockMS": 45_000,
                    "medianWallClockMS": 22_000,
                    "totalInputTokens": 30_000,
                    "totalCachedTokens": 20_000,
                    "totalOutputTokens": 1_800,
                    "cacheHitRate": 0.667,
                    "totalCostUSD": 0.10,
                    "costPerSolvedCaseUSD": 0.05,
                    "backend": "Claude Code",
                    "model": "claude-sonnet-5.5",
                    "tier": "standard",
                    "dryRun": false,
                ],
            ],
        ]

        AutonomyTestURLProtocol.handler = { request in
            guard let path = request.url?.path else { return .init(status: 500, body: Data()) }
            if path == "/api/v1/telemetry/summary" {
                return .init(status: 200, body: try JSONSerialization.data(withJSONObject: summaryJSON))
            }
            if path == "/api/v1/eval/latest" {
                return .init(status: 200, body: try JSONSerialization.data(withJSONObject: evalLatestJSON))
            }
            return .init(status: 404, body: Data(#"{"error":"not found"}"#.utf8))
        }

        let summary = try await model.telemetrySummary(days: 7, by: "tier")
        XCTAssertEqual(summary.turnPassRate, 0.8)
        XCTAssertEqual(summary.costPerSolvedTurnUSD, 0.03)
        XCTAssertEqual(summary.smartRoutedTurnCount, 2)
        XCTAssertEqual(summary.byModel.first?.passRate, 1.0)
        XCTAssertEqual(summary.byModel.first?.costPerSolvedTurnUSD, 0.01)
        XCTAssertEqual(summary.byTier?.first?.tier, "fast")
        XCTAssertEqual(summary.byTier?.first?.smartRoutedTurns, 2)

        let latest = try await model.latestEvalReport()
        XCTAssertEqual(latest.report?.passedCount, 16)
        XCTAssertEqual(latest.codingReport?.suite, "coding")
        XCTAssertEqual(latest.codingReport?.codingSummary?.costPerSolvedCaseUSD, 0.05)
        XCTAssertEqual(latest.codingReport?.cases.first?.metrics?.turns, 2)

        // Older Mac payload omitting new optional fields must still decode cleanly.
        var legacyJSON = summaryJSON
        legacyJSON.removeValue(forKey: "byTier")
        legacyJSON.removeValue(forKey: "turnPassRate")
        legacyJSON.removeValue(forKey: "costPerSolvedTurnUSD")
        legacyJSON.removeValue(forKey: "smartRoutedTurnCount")
        let legacyData = try JSONSerialization.data(withJSONObject: legacyJSON)
        let decodedLegacy = try JSONDecoder().decode(CantripTelemetrySummary.self, from: legacyData)
        XCTAssertNil(decodedLegacy.byTier)
        XCTAssertNil(decodedLegacy.costPerSolvedTurnUSD)

        XCTAssertEqual(CantripEfficiencyFormat.usd(0.012), "$0.012")
        XCTAssertEqual(CantripEfficiencyFormat.usd(0.25), "$0.25")
    }
}
