import Foundation
import XCTest
@testable import Cantrip

/// The release train through the real child-tab coordinator: finished children that push to one
/// branch leave together, each card says what became of its child, a returned child boards again
/// only after its branch moved, and the train's build is installed only without a deploy hold.
final class ChildTabTrainXCTests: ReleaseTrainTestCase {
    private func record(for child: ReleaseTrain.Candidate, in fixture: Fixture, base: String) -> ChildTab {
        var record = ChildTab(id: child.id, parentID: UUID(), queueItemID: UUID(), title: child.title, prompt: child.title,
                              parentTitle: "Parent", createdAt: child.finishedAt.addingTimeInterval(-60), updatedAt: child.finishedAt)
        record.repoRoot = fixture.repo.path
        record.worktree = tempRoot.appendingPathComponent("worktrees/\(child.title)").path
        record.branch = child.branch
        record.baseBranch = "main"
        record.baseCommit = base
        record.remote = "origin"
        record.state = .finished
        record.finishedAt = child.finishedAt
        return record
    }

    private func trusted(_ fixture: Fixture) throws -> TieredGatesTrustStore {
        let base = try git(["rev-parse", "origin/main"], in: fixture.repo)
        let loaded = try XCTUnwrap(try ReleaseTrainConfig.load(repo: fixture.repo.path, commit: base))
        let trust = TieredGatesTrustStore(fileURL: tempRoot.appendingPathComponent("train-trust.json"))
        try trust.trust(repoRoot: fixture.repo.path, configSHA256: loaded.sha256)
        return trust
    }

    @MainActor
    private func wait(_ what: String, timeout: TimeInterval = 60, until done: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !done(), Date() < deadline { try? await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(done(), "timed out waiting for \(what)")
    }

    @MainActor
    func testFinishedChildrenLeaveTogetherAndTheBuildWaitsForADeployHold() async throws {
        let fixture = try makeFixture()
        let base = try git(["rev-parse", "origin/main"], in: fixture.repo)
        let a = try await makeChild("raise-alpha-value", in: fixture, finished: 100) { try self.write("value=2\n", "alpha/value.txt", in: $0) }
        let b = try await makeChild("extend-beta-note", in: fixture, finished: 200) { try self.write("note\nmore\n", "beta/note.txt", in: $0) }
        let c = try await makeChild("alpha-consumer-check", in: fixture, finished: 300) { worktree in
            try self.write("grep -q 'value=1' alpha/value.txt || { echo 'FAIL: test_consumer_expects_value_one'; exit 1; }\n",
                           "alpha/tests/test_consumer.sh", in: worktree)
        }
        let store = ChildTabStore(url: tempRoot.appendingPathComponent("child-tabs.json"))
        for child in [c, a, b] { store.upsert(record(for: child, in: fixture, base: base)) }

        let counter = Counter()
        let manager = SessionManager() // the coordinator holds it weakly
        let coordinator = ChildTabCoordinator(manager: manager, store: store)
        coordinator.train.enabled = { true }
        coordinator.train.environment = environment(fixture, counter: counter)
        coordinator.train.trust = try trusted(fixture)
        coordinator.train.localConfig = { ReleaseTrainLocalConfig() }
        coordinator.train.root = tempRoot.appendingPathComponent("train", isDirectory: true)
        coordinator.train.collectWindow = 0
        var held = true
        coordinator.train.readiness = {
            held ? .held([DeployHold(id: "wait:x", source: .wait, title: "Main-thread measurement", until: nil)]) : .clear
        }
        coordinator.train.install = { pending in
            counter.add("install")
            return .success("staged \(pending.tip.prefix(7)); it installs once nothing is running")
        }
        let poll = ChildTabTrainState.deployPoll
        ChildTabTrainState.deployPoll = 30_000_000
        defer { ChildTabTrainState.deployPoll = poll }

        // The three finished children board one train.
        coordinator.attach()
        XCTAssertEqual(store.record(a.id)?.state, .merging)
        XCTAssertEqual(store.record(a.id)?.statusLine, "On the next release train to origin/main")
        await wait("the train") { coordinator.train.reports.count == 1 && coordinator.train.running == nil }
        let report = try XCTUnwrap(coordinator.train.reports.first)
        print("\n--- train through the coordinator ---\n\(report.text)\n")
        XCTAssertEqual(report.children.count, 3, "one train carried all three")
        XCTAssertEqual(counter["app"], 1, "one build")
        XCTAssertEqual(counter["check"], 1)

        // Each card says what became of its child.
        let merged = try [a, b].map { try XCTUnwrap(store.record($0.id)) }
        XCTAssertEqual(merged.map(\.state), [.merged, .merged])
        XCTAssertEqual(merged.map { $0.train?.phase }, ["merged", "merged"])
        XCTAssertEqual(try subjects(on: "refs/heads/main", in: fixture.origin),
                       ["Child extend-beta-note", "Child raise-alpha-value", "Start"])
        var returned = try XCTUnwrap(store.record(c.id))
        XCTAssertEqual(returned.state, .finished)
        XCTAssertEqual(returned.train?.phase, "returned")
        XCTAssertEqual(returned.train?.returns, 1)
        XCTAssertTrue(returned.statusLine.contains("returned it: gate alpha-tests failed with it on board (failing: test_consumer_expects_value_one)"),
                      returned.statusLine)
        XCTAssertEqual(returned.lastGateDiagnostic?.contains("FAIL: test_consumer_expects_value_one"), true)
        XCTAssertEqual(returned.actions, ["retry", "discard", "open"])
        print("returned card: \(returned.statusLine)")

        // The build is not installed over the hold, and the merged children's cards say so.
        await wait("the hold to show") { store.record(a.id)?.train?.deploy != nil }
        XCTAssertEqual(counter["install"], 0)
        XCTAssertEqual(store.record(a.id)?.train?.deploy, "install waits for deploy hold “Main-thread measurement”")
        XCTAssertTrue(store.record(b.id)?.statusLine.hasSuffix("· install waits for deploy hold “Main-thread measurement”") == true)
        print("merged card under the hold: \(store.record(a.id)?.statusLine ?? "")")
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(counter["install"], 0, "still held after several passes")
        XCTAssertEqual(ChildTabTrain.Status.load(from: ChildTabTrain.Status.url(root: coordinator.train.root)).pending.map(\.trainID), [report.trainID])

        // The hold ends: one install, and the cards follow.
        held = false
        await wait("the install") { counter["install"] == 1 && store.record(a.id)?.train?.deploy?.hasPrefix("staged") == true }
        try? await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertEqual(counter["install"], 1, "installed once")
        XCTAssertTrue(ChildTabTrain.Status.load(from: ChildTabTrain.Status.url(root: coordinator.train.root)).pending.isEmpty)
        print("merged card after the hold: \(store.record(a.id)?.statusLine ?? "")")

        // A retry of the returned child with its branch unchanged checks nothing again.
        coordinator.queueMerge(c.id)
        await wait("the retry") { coordinator.train.running == nil && coordinator.train.expected.isEmpty && coordinator.train.cars.isEmpty }
        XCTAssertEqual(coordinator.train.reports.count, 1, "no train ran for an unchanged branch")
        XCTAssertEqual(counter["check"], 1)
        XCTAssertEqual(store.record(c.id), returned)

        // Its tab fixes it on top of the new main; it ships with the next train.
        let worktree = URL(fileURLWithPath: try XCTUnwrap(returned.worktree))
        try git(["fetch", "-q", "origin"], in: worktree)
        try git(["rebase", "-q", "origin/main"], in: worktree)
        try write("grep -q 'value=2' alpha/value.txt || { echo 'FAIL: test_consumer_expects_value_two'; exit 1; }\n",
                  "alpha/tests/test_consumer.sh", in: worktree)
        try git(["commit", "-q", "-am", "Child alpha-consumer-check, for value 2"], in: worktree)
        coordinator.queueMerge(c.id)
        await wait("the second train") { coordinator.train.reports.count == 2 && coordinator.train.running == nil }
        returned = try XCTUnwrap(store.record(c.id))
        XCTAssertEqual(returned.state, .merged)
        XCTAssertEqual(returned.train?.returns, 1)
        XCTAssertEqual(try subjects(on: "refs/heads/main", in: fixture.origin).first, "Child alpha-consumer-check, for value 2")
        await wait("the second install") { counter["install"] == 2 }
        print("--- second train ---\n\(coordinator.train.reports[1].text)\n")
    }

    /// Without a trusted config on the target there is no train: nothing is checked, built or
    /// pushed by it, and the children land one at a time as before.
    func testNoTrainWithoutATrustedConfigOnTheTarget() async throws {
        let fixture = try makeFixture()
        let base = try git(["rev-parse", "origin/main"], in: fixture.repo)
        let a = try await makeChild("beta-a", in: fixture, finished: 100) { try self.write("a\n", "beta/a.txt", in: $0) }
        let counter = Counter()
        func departure(_ trust: TieredGatesTrustStore) -> ChildTabTrain.Departure {
            ChildTabTrain.Departure(
                trainID: "T-test", key: ChildTabTrain.Key(repo: fixture.repo.path, remote: "origin", branch: "main"),
                cars: [ChildTabTrain.Car(record: record(for: a, in: fixture, base: base), quiet: false)],
                checkout: fixture.checkout, trust: trust, local: ReleaseTrainLocalConfig(),
                environment: environment(fixture, counter: counter), red: nil)
        }
        let untrusted = TieredGatesTrustStore(fileURL: tempRoot.appendingPathComponent("empty-trust.json"))
        let arrival = ChildTabTrain.run(departure(untrusted))
        XCTAssertEqual(arrival.unavailable?.contains("isn't trusted on this Mac"), true, arrival.unavailable ?? "")
        XCTAssertNil(arrival.report)
        XCTAssertTrue(arrival.records.isEmpty)
        XCTAssertEqual(counter["check"] + counter["app"], 0)
        XCTAssertEqual(try git(["rev-parse", "refs/heads/main"], in: fixture.origin), base)

        // This Mac's own config with neither build nor install: the train merges and builds nothing here.
        var local = ReleaseTrainLocalConfig()
        local.repositories[fixture.repo.path] = ReleaseTrainLocalConfig.Repository(build: nil, install: nil)
        var own = departure(try trusted(fixture))
        own.local = local
        let landed = ChildTabTrain.run(own)
        XCTAssertNil(landed.unavailable)
        XCTAssertEqual(landed.records.map(\.state), [.merged])
        XCTAssertEqual(counter["check"], 1)
        XCTAssertEqual(counter["app"], 0, "the repository's build doesn't run where this Mac has its own")
        XCTAssertNil(landed.pending)
        XCTAssertEqual(try subjects(on: "refs/heads/main", in: fixture.origin).first, "Child beta-a")
    }

    /// A target that fails by itself is checked once, not once per retry.
    func testARedTargetIsNotCheckedAgainUntilItMoves() async throws {
        let fixture = try makeFixture()
        try write("echo 'FAIL: test_combo_broken_on_main'; exit 1\n", "combo/tests/test_broken.sh", in: fixture.repo)
        try git(["add", "-A"], in: fixture.repo)
        try git(["commit", "-q", "-m", "Break main"], in: fixture.repo)
        try git(["push", "-q", "origin", "main"], in: fixture.repo)
        let base = try git(["rev-parse", "origin/main"], in: fixture.repo)
        let a = try await makeChild("beta-a", in: fixture, finished: 100) { try self.write("a\n", "beta/a.txt", in: $0) }
        let counter = Counter()
        var departure = ChildTabTrain.Departure(
            trainID: "T-test", key: ChildTabTrain.Key(repo: fixture.repo.path, remote: "origin", branch: "main"),
            cars: [ChildTabTrain.Car(record: record(for: a, in: fixture, base: base), quiet: false)],
            checkout: fixture.checkout, trust: try trusted(fixture), local: ReleaseTrainLocalConfig(),
            environment: environment(fixture, counter: counter), red: nil)
        let first = ChildTabTrain.run(departure)
        let waiting = try XCTUnwrap(first.records.first)
        XCTAssertEqual(waiting.state, .finished)
        XCTAssertEqual(waiting.note?.contains("origin/main fails “make check” (test_combo_broken_on_main) by itself"), true, waiting.note ?? "")
        XCTAssertTrue(first.messages.isEmpty, "no child is told to fix a failure that isn't its own")
        XCTAssertEqual(first.red?.commit, base)
        let checks = counter["check"]
        XCTAssertGreaterThan(checks, 0)

        departure.red = first.red
        departure.cars = [ChildTabTrain.Car(record: waiting, quiet: true)]
        let second = ChildTabTrain.run(departure)
        XCTAssertEqual(second.unchanged, [a.id])
        XCTAssertTrue(second.records.isEmpty)
        XCTAssertEqual(counter["check"], checks, "nothing ran again on the same failing commit")
    }

    func testTheTrainCommandIsACommandAndShowsItsStatus() throws {
        XCTAssertTrue(CantripCLI.commands.contains("train"))
        let url = tempRoot.appendingPathComponent("status.json")
        var status = ChildTabTrain.Status()
        status.reports = [ChildTabTrain.Status.Entry(at: Date(), text: "Train T-1 onto origin/main: 2 merged")]
        status.save(to: url)
        XCTAssertEqual(ChildTabTrain.Status.load(from: url), status)
        XCTAssertEqual(try CantripCLI.train(["status"], statusURL: url, holds: { [] }), 0)
        XCTAssertThrowsError(try CantripCLI.train(["depart"], statusURL: url, holds: { [] }))
    }

    /// This repository's own train config decodes, and every command in it is one the gate engine
    /// would run (an allowlisted tool or a script in the repository): a train must not find out
    /// at its first departure that its commands aren't usable.
    func testThisRepositorysTrainConfigIsUsable() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent(ReleaseTrainConfig.relativePath))
        let config = try JSONDecoder().decode(ReleaseTrainConfig.self, from: data)
        XCTAssertEqual(config.verify.map(\.id), ["check", "tests", "verify-gate"])
        XCTAssertEqual(config.build?.id, "app")
        XCTAssertEqual(config.install?.kind, "cantrip-host")
        let engine = TieredGatesEngine(
            trustStore: TieredGatesTrustStore(fileURL: tempRoot.appendingPathComponent("gates-trust.json")),
            stampStore: TieredGateStampStore(directoryURL: tempRoot.appendingPathComponent("stamps", isDirectory: true)),
            telemetryStore: HarnessTelemetryStore(fileURL: tempRoot.appendingPathComponent("telemetry.jsonl"),
                                                  keyURL: tempRoot.appendingPathComponent("hmac.key")),
            testLogDirOverride: tempRoot.appendingPathComponent("test-logs", isDirectory: true),
            approvalOverride: .automatic,
            sandboxModeOverride: .off)
        for command in config.verify + [config.build].compactMap({ $0 }) {
            let resolved = try ReleaseTrain.liveResolve(command, checkout: root.path, engine: engine)
            XCTAssertFalse(resolved.executable.isEmpty, command.id)
            XCTAssertEqual(resolved.timeout, command.timeout)
        }
    }
}
