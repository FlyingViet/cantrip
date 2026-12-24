import Foundation
import XCTest
@testable import Cantrip

/// Deploy holds: a wait, a lease or a saved hold that says "don't install or restart Cantrip now",
/// and the restart path that obeys it.
final class DeployHoldXCTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("cantrip-deploy-hold-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempRoot { try? FileManager.default.removeItem(at: tempRoot) }
    }

    /// The same rule for `cantrip restart`: `--now` is refused and `--when-idle` waits while a
    /// hold is active, and the restart goes ahead when it clears.
    @MainActor
    func testRestartWaitsForADeployHold() throws {
        let manager = SessionManager()
        manager.sessions = [] // It restores what earlier tests of this process left open; a queued message there holds a restart too.
        let coordinator = GracefulRestartCoordinator.shared
        coordinator.attachForTesting(manager: manager)
        let saved = (coordinator.deployReadiness, coordinator.relaunchHandler, coordinator.stagedBuildProblem,
                     coordinator.replyGraceDelay, coordinator.policyProvider, coordinator.homeJobsProvider)
        defer {
            (coordinator.deployReadiness, coordinator.relaunchHandler, coordinator.stagedBuildProblem,
             coordinator.replyGraceDelay, coordinator.policyProvider, coordinator.homeJobsProvider) = saved
            coordinator.resetForTesting()
        }
        var held = true
        var relaunches = 0
        coordinator.deployReadiness = {
            held ? .held([DeployHold(id: "wait:x", source: .wait, title: "Measurement", until: nil)]) : .clear
        }
        coordinator.relaunchHandler = { _ in relaunches += 1 }
        coordinator.stagedBuildProblem = { nil }
        coordinator.replyGraceDelay = 0
        coordinator.policyProvider = { var policy = AgentPolicyDocument(); policy.enabled = false; return policy }
        coordinator.homeJobsProvider = { 0 }

        XCTAssertThrowsError(try coordinator.request(mode: .now, reason: "test", from: nil)) { error in
            XCTAssertTrue("\(error)".contains("deploy hold") || error.localizedDescription.contains("deploy hold"), "\(error)")
        }
        let armed = try coordinator.request(mode: .whenIdle, reason: "test", from: nil)
        XCTAssertEqual(armed["state"] as? String, "armed")
        XCTAssertTrue((armed["heldBy"] as? [String] ?? []).contains { $0.contains("deploy hold “Measurement”") }, "\(armed)")
        XCTAssertFalse(coordinator.evaluatePending())
        XCTAssertEqual(relaunches, 0)
        held = false
        XCTAssertTrue(coordinator.evaluatePending(), "\(coordinator.status())")
        XCTAssertEqual(relaunches, 1)
    }

    /// `cantrip deploy-hold`: a hold tied to a wait ends with that wait, one with a time at its
    /// time, and release ends a saved one now.
    func testDeployHoldCLIAddsListsAndReleases() throws {
        let store = DeployHoldStore(url: tempRoot.appendingPathComponent("holds.json"))
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var wait = RegisteredWait(title: "Measurement on this build", pid: 77, processStart: 1)
        wait.until = now.addingTimeInterval(86_400)
        var waits = [wait]
        func facts() -> DeployHolds.Facts {
            DeployHolds.Facts(now: now, waits: waits, leases: [], exclusiveLeaseNames: [], records: store.load())
        }
        XCTAssertEqual(try CantripCLI.deployHold(["add", "--title", "Main-thread measurement", "--wait", String(wait.id.uuidString.prefix(8))],
                                                 store: store, facts: facts), 0)
        XCTAssertEqual(DeployHolds.active(facts()).map(\.id), ["wait:\(wait.id.uuidString)"])
        XCTAssertEqual(DeployHolds.active(facts()).first?.title, "Main-thread measurement")
        // The wait ends: the hold ends with it, with nothing to clean up by hand.
        waits = []
        XCTAssertTrue(DeployHolds.active(facts()).isEmpty)
        XCTAssertThrowsError(try CantripCLI.deployHold(["add", "--title", "x", "--wait", "FFFFFFFF"], store: store, facts: facts))
        XCTAssertThrowsError(try CantripCLI.deployHold(["add", "--title", "x", "--until", "+30d"], store: store, facts: facts))

        XCTAssertEqual(try CantripCLI.deployHold(["add", "--title", "Sweep", "--until", "+2h"], store: store, facts: facts), 0)
        let active = DeployHolds.active(facts())
        XCTAssertEqual(active.map(\.source), [.manual])
        let id = try XCTUnwrap(active.first?.id.replacingOccurrences(of: "hold:", with: ""))
        XCTAssertEqual(try CantripCLI.deployHold(["release", String(id.prefix(8))], store: store, facts: facts), 0)
        XCTAssertTrue(DeployHolds.active(facts()).isEmpty)
        // The words are commands of the CLI: a word that isn't one opens the app instead.
        XCTAssertTrue(CantripCLI.commands.isSuperset(of: ["deploy-hold", "deploy-holds"]))
    }

    /// What counts as a hold: a wait that says so, a held lease the fleet calls exclusive, and a
    /// saved hold until its time. Everything else is not one.
    func testOnlyDeclaredHoldsHoldDeploys() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var holding = RegisteredWait(title: "Measurement on this build", pid: 11, processStart: 1)
        holding.holdsDeploys = true
        holding.until = now.addingTimeInterval(3_600)
        let plain = RegisteredWait(title: "Waits for a download", pid: 12, processStart: 1)
        func lease(_ name: String, expires: TimeInterval) -> ResourceLease {
            ResourceLease(id: UUID(), resource: name, ownerLabel: "bench", ownerTabID: nil, ownerGoalID: nil,
                          ownerMilestoneID: nil, ownerPID: nil, acquiredAt: now.addingTimeInterval(-60),
                          expiresAt: now.addingTimeInterval(expires), ttlSeconds: 3_600)
        }
        var facts = DeployHolds.Facts(now: now, waits: [plain, holding],
                                      leases: [lease("bench-exclusive", expires: 600), lease("ordinary-build", expires: 600),
                                               lease("bench-other", expires: -1)],
                                      exclusiveLeaseNames: ["bench-exclusive", "bench-other"], records: [])
        XCTAssertEqual(DeployHolds.active(facts).map(\.id), ["wait:\(holding.id.uuidString)", "lease:bench-exclusive"])

        // A wait without the flag, an ordinary lease and an expired exclusive lease hold nothing.
        facts.waits = [plain]
        facts.exclusiveLeaseNames = ["bench-other"]
        XCTAssertTrue(DeployHolds.active(facts).isEmpty)
        XCTAssertNil(DeployHolds.launchHold(facts))

        // A saved hold holds until its time; one with no end holds a day; one naming a lease ends with it.
        let timed = DeployHoldRecord(title: "Sweep", createdAt: now, until: now.addingTimeInterval(120))
        let open = DeployHoldRecord(title: "By hand", createdAt: now)
        var leased = DeployHoldRecord(title: "Benchmark", createdAt: now)
        leased.lease = "ordinary-build"
        facts.records = [timed, open, leased]
        XCTAssertEqual(DeployHolds.active(facts).map(\.id),
                       ["hold:\(timed.id.uuidString)", "hold:\(open.id.uuidString)", "lease:ordinary-build"])
        XCTAssertEqual(DeployHolds.launchHold(facts)?.contains("“Sweep”"), true)
        facts.now = now.addingTimeInterval(121)
        XCTAssertEqual(DeployHolds.active(facts).map(\.id), ["hold:\(open.id.uuidString)", "lease:ordinary-build"])
        facts.now = now.addingTimeInterval(601)
        XCTAssertEqual(DeployHolds.active(facts).map(\.id), ["hold:\(open.id.uuidString)"])
        facts.now = now.addingTimeInterval(DeployHoldRecord.defaultDuration + 1)
        XCTAssertTrue(DeployHolds.active(facts).isEmpty)
    }

    /// The engine's update watcher: a staged update goes in after two idle checks, and a deploy
    /// hold (or a fleet check that hasn't answered) starts the count again like running work.
    @MainActor
    func testTheUpdateWatcherCountsNoIdleCheckUnderAHold() {
        let hold = DeployHold(id: "wait:x", source: .wait, title: "Measurement", until: nil)
        var checks = 0
        checks = HeadlessHost.idleChecksAfter(checks, busyWork: 0, deploy: .clear)
        XCTAssertEqual(checks, 1)
        checks = HeadlessHost.idleChecksAfter(checks, busyWork: 0, deploy: .held([hold]))
        XCTAssertEqual(checks, 0, "a hold starts the count again")
        checks = HeadlessHost.idleChecksAfter(checks, busyWork: 0, deploy: .checking)
        XCTAssertEqual(checks, 0, "so does not knowing yet")
        checks = HeadlessHost.idleChecksAfter(checks, busyWork: 1, deploy: .clear)
        XCTAssertEqual(checks, 0)
        checks = HeadlessHost.idleChecksAfter(checks, busyWork: 0, deploy: .clear)
        checks = HeadlessHost.idleChecksAfter(checks, busyWork: 0, deploy: .clear)
        XCTAssertEqual(checks, HeadlessHost.idleChecksNeeded)

        // The update's holders name the hold.
        let updateHold = UpdateHold()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let holders = UpdateHold.deployHolders(.held([hold]))
        updateHold.check(build: "v-test", sessions: [], homeJobs: 0, deployHolds: holders, now: start)
        updateHold.check(build: "v-test", sessions: [], homeJobs: 0, deployHolds: holders,
                         now: start.addingTimeInterval(UpdateHold.noticeDelay + 1))
        XCTAssertEqual(updateHold.snapshot?["heldBy"] as? [String], ["deploy hold “Measurement”"])
        XCTAssertEqual(UpdateHold.deployHolders(.clear), [])
    }

    /// A build staged before a hold began is not swapped in by a launch during the hold.
    func testAStagedBuildStaysStagedAtLaunchUnderAHold() throws {
        let app = tempRoot.appendingPathComponent("Cantrip.app", isDirectory: true)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        XCTAssertNil(PendingUpdate.heldAtLaunch(app: app) { "a deploy hold is active: “Measurement”" }, "nothing staged, nothing held")
        try FileManager.default.createDirectory(at: PendingUpdate.pendingURL(for: app), withIntermediateDirectories: true)
        XCTAssertEqual(PendingUpdate.heldAtLaunch(app: app) { "a deploy hold is active: “Measurement”" },
                       "a deploy hold is active: “Measurement”")
        XCTAssertNil(PendingUpdate.heldAtLaunch(app: app) { nil })
        XCTAssertTrue(FileManager.default.fileExists(atPath: PendingUpdate.pendingURL(for: app).path), "the build stays staged")
    }

    /// A wait can declare that it holds deploys; one saved by a build without the field holds nothing.
    func testAWaitCanDeclareThatItHoldsDeploys() throws {
        var wait = RegisteredWait(title: "Keeps a day of measurements", pid: 5, processStart: 1)
        XCTAssertNil(wait.holdsDeploys)
        wait.holdsDeploys = true
        let decoded = try JSONDecoder().decode(RegisteredWait.self, from: JSONEncoder().encode(wait))
        XCTAssertEqual(decoded.holdsDeploys, true)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(wait)) as? [String: Any])
        object.removeValue(forKey: "holdsDeploys")
        let older = try JSONDecoder().decode(RegisteredWait.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(older.holdsDeploys)
        let facts = DeployHolds.Facts(now: Date(), waits: [older], leases: [], exclusiveLeaseNames: [], records: [])
        XCTAssertTrue(DeployHolds.active(facts).isEmpty)
    }
}
