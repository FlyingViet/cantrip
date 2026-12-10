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
        XCTAssertFalse(model.homeGoalsSupported)
        XCTAssertFalse(model.homeLeasesSupported)
        XCTAssertNil(model.homeGoalsError)
        XCTAssertNil(model.homeLeasesError)
    }
}
