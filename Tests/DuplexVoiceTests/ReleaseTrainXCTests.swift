import Foundation
import XCTest
@testable import Cantrip

/// What the release train's tests share: a repository with an `origin`, two gated folders, a
/// combined check wider than the gates, a counted build, and child branches in their own worktrees.
class ReleaseTrainTestCase: XCTestCase {
    var tempRoot: URL!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("cantrip-train-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempRoot { try? FileManager.default.removeItem(at: tempRoot) }
    }

    // MARK: - Fixture

    @discardableResult
    func git(_ arguments: [String], in directory: URL, file: StaticString = #filePath, line: UInt = #line) throws -> String {
        let result = try ProcessRunner.run("/usr/bin/git", ["-C", directory.path] + arguments, errorOutput: .merge, timeout: 30)
        XCTAssertTrue(result.succeeded, "git \(arguments.joined(separator: " ")): \(result.text)", file: file, line: line)
        return result.text
    }

    func write(_ text: String, _ path: String, in directory: URL) throws {
        let url = directory.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    struct Fixture {
        var repo: URL
        var origin: URL
        var engine: TieredGatesEngine
        var checkout: String
        var target: ChildTabGit.RemoteBranch
        var config: ReleaseTrainConfig
    }

    /// A repository with an `origin`, two gates (one per folder), a combined `make check` and a
    /// `make app` that appends a line to `build.log` in the checkout it runs in.
    func makeFixture(gatedFolders: [String] = ["alpha", "beta"]) throws -> Fixture {
        let repo = tempRoot.appendingPathComponent("repo", isDirectory: true)
        let origin = tempRoot.appendingPathComponent("origin.git", isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try git(["init", "-q", "--bare", "-b", "main", origin.path], in: tempRoot)
        try git(["init", "-q", "-b", "main"], in: repo)
        try git(["config", "user.name", "Train Test"], in: repo)
        try git(["config", "user.email", "train@example.com"], in: repo)
        try git(["remote", "add", "origin", origin.path], in: repo)

        let gates = TieredGatesConfig(shipGate: gatedFolders.map {
            TieredCommandGate(id: "\($0)-tests", label: "\($0) tests", paths: ["\($0)/**"], executable: "make", arguments: ["test-\($0)"])
        })
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try write(String(decoding: try encoder.encode(gates), as: UTF8.self), ".cantrip/gates.json", in: repo)
        let config = ReleaseTrainConfig(
            verify: [ReleaseTrainCommand(id: "check", label: "make check", executable: "make", arguments: ["check"], timeoutSeconds: 60)],
            build: ReleaseTrainCommand(id: "app", label: "make app", executable: "make", arguments: ["app"], timeoutSeconds: 60),
            install: ReleaseTrainConfig.Install(kind: "cantrip-host", product: "Cantrip.app"),
            collectSeconds: 0)
        try write(String(decoding: try encoder.encode(config), as: UTF8.self), ReleaseTrainConfig.relativePath, in: repo)
        try write("""
        test-alpha:
        \t@for t in alpha/tests/*.sh; do sh "$$t" || exit 1; done
        test-beta:
        \t@for t in beta/tests/*.sh; do sh "$$t" || exit 1; done
        test-combo:
        \t@for t in combo/tests/*.sh; do sh "$$t" || exit 1; done
        check: test-alpha test-beta test-combo
        app:
        \t@echo built >> build.log

        """, "Makefile", in: repo)
        try write("value=1\n", "alpha/value.txt", in: repo)
        try write("grep -q 'value=' alpha/value.txt || { echo 'FAIL: test_alpha_has_a_value'; exit 1; }\n", "alpha/tests/test_value.sh", in: repo)
        try write("note\n", "beta/note.txt", in: repo)
        try write("test -s beta/note.txt || { echo 'FAIL: test_beta_note_is_written'; exit 1; }\n", "beta/tests/test_note.sh", in: repo)
        try write("limit=10\n", "combo/limit.txt", in: repo)
        try write("test -f combo/limit.txt || { echo 'FAIL: test_combo_has_a_limit'; exit 1; }\n", "combo/tests/test_limit.sh", in: repo)
        try git(["add", "-A"], in: repo)
        try git(["commit", "-q", "-m", "Start"], in: repo)
        try git(["push", "-q", "-u", "origin", "main"], in: repo)

        let engine = TieredGatesEngine(
            trustStore: TieredGatesTrustStore(fileURL: tempRoot.appendingPathComponent("gates-trust.json")),
            stampStore: TieredGateStampStore(directoryURL: tempRoot.appendingPathComponent("stamps", isDirectory: true)),
            telemetryStore: HarnessTelemetryStore(fileURL: tempRoot.appendingPathComponent("telemetry.jsonl"),
                                                  keyURL: tempRoot.appendingPathComponent("hmac.key")),
            testLogDirOverride: tempRoot.appendingPathComponent("test-logs", isDirectory: true),
            approvalOverride: .automatic,
            sandboxModeOverride: .off)
        let loaded = try engine.loadConfig(in: repo.path)
        try engine.trustStore.trust(repoRoot: loaded.repoRoot, configSHA256: loaded.sha256)
        return Fixture(repo: URL(fileURLWithPath: loaded.repoRoot), origin: origin, engine: engine,
                       checkout: tempRoot.appendingPathComponent("train/checkout").path,
                       target: ChildTabGit.RemoteBranch(remote: "origin", branch: "main"), config: config)
    }

    /// A child tab's branch in its own worktree, with `edit` committed on it, and (as a child's own
    /// pre-merge check does) its gates run there so their passes are stamped.
    func makeChild(_ name: String, in fixture: Fixture, finished: TimeInterval, stampGates: Bool = true,
                           edit: (URL) throws -> Void) async throws -> ReleaseTrain.Candidate {
        let branch = "cantrip/child/\(name)"
        let worktree = tempRoot.appendingPathComponent("worktrees/\(name)", isDirectory: true)
        try git(["worktree", "add", "-q", "-b", branch, worktree.path, "origin/main"], in: fixture.repo)
        try edit(worktree)
        try git(["add", "-A"], in: worktree)
        try git(["commit", "-q", "-m", "Child \(name)"], in: worktree)
        if stampGates {
            let own = try await fixture.engine.run(in: worktree.path, tier: .ship, base: "origin/main", includeSpecialists: false)
            XCTAssertTrue(own.passed, "child \(name) passes its own gates: \(own.entries.map { "\($0.id)=\($0.status.rawValue)" })")
        }
        return ReleaseTrain.Candidate(id: UUID(), title: name, branch: branch, finishedAt: Date(timeIntervalSince1970: finished))
    }

    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var counts: [String: Int] = [:]
        func add(_ key: String) { lock.withLock { counts[key, default: 0] += 1 } }
        subscript(_ key: String) -> Int { lock.withLock { counts[key, default: 0] } }
    }

    /// The real gate engine and real commands, with every command counted.
    func environment(_ fixture: Fixture, counter: Counter) -> ReleaseTrain.Environment {
        let engine = fixture.engine
        return ReleaseTrain.Environment(
            gates: { checkout, base in
                final class Box: @unchecked Sendable { var report: TieredGateRunReport?; var error: String? }
                let box = Box()
                let done = DispatchSemaphore(value: 0)
                Task.detached {
                    do { box.report = try await engine.run(in: checkout, tier: .ship, base: base, includeSpecialists: false) }
                    catch { box.error = error.localizedDescription }
                    done.signal()
                }
                done.wait()
                guard let report = box.report else {
                    return ReleaseTrain.GateOutcome(verdict: .failed(gate: "gates", output: box.error ?? "no report"))
                }
                let ran = report.entries.filter { $0.status == .passed || $0.status == .failed }.map(\.id)
                let reused = report.entries.filter { $0.status == .cached }.map(\.id)
                if let failed = report.entries.first(where: { $0.status == .failed }) {
                    return ReleaseTrain.GateOutcome(verdict: .failed(gate: failed.id, output: failed.output ?? failed.summary),
                                                    ran: ran, reused: reused)
                }
                return ReleaseTrain.GateOutcome(verdict: .passed, ran: ran, reused: reused)
            },
            resolve: { try ReleaseTrain.liveResolve($0, checkout: $1, engine: engine) },
            run: { command, extra in
                counter.add(command.id)
                return ReleaseTrain.liveRun(command, environment: extra)
            },
            log: { _ in })
    }

    func plan(_ fixture: Fixture, _ children: [ReleaseTrain.Candidate]) -> ReleaseTrain.Plan {
        ReleaseTrain.Plan(trainID: "T-test", repo: fixture.repo.path, checkout: fixture.checkout, target: fixture.target,
                          children: children.sorted { $0.finishedAt < $1.finishedAt }, config: fixture.config)
    }

    func subjects(on ref: String, in directory: URL) throws -> [String] {
        try git(["log", "--format=%s", ref], in: directory).split(separator: "\n").map(String.init)
    }

}

/// The release train on real git repositories and the real gate engine: finished child branches
/// applied in finish order, verified as they board with their own gate stamps reused, one combined
/// check and one build, a child that breaks the train in combination taken off with the failing
/// test named, and an install that waits for deploy holds.
final class ReleaseTrainXCTests: ReleaseTrainTestCase {

    /// Three children finish close together. A and B are fine; C passes its own gates on the old
    /// main but its test fails once A is on board. A and B ship together in one push after one
    /// combined check and one build; C comes back with its failing test named; gates whose inputs
    /// did not change in combination keep their stamps.
    func testThreeChildrenShipAsOneTrainAndTheOneThatBreaksInCombinationIsReturned() async throws {
        let fixture = try makeFixture()
        let a = try await makeChild("raise-alpha-value", in: fixture, finished: 100) { worktree in
            try self.write("value=2\n", "alpha/value.txt", in: worktree)
        }
        let b = try await makeChild("extend-beta-note", in: fixture, finished: 200) { worktree in
            try self.write("note\nmore\n", "beta/note.txt", in: worktree)
        }
        let c = try await makeChild("alpha-consumer-check", in: fixture, finished: 300) { worktree in
            try self.write("grep -q 'value=1' alpha/value.txt || { echo 'FAIL: test_consumer_expects_value_one'; exit 1; }\n",
                           "alpha/tests/test_consumer.sh", in: worktree)
        }
        let counter = Counter()
        let report = await Task.detached { [self] in
            ReleaseTrain.run(plan(fixture, [c, a, b]), environment: environment(fixture, counter: counter))
        }.value
        print("\n--- release train report ---\n\(report.text)\n--- log ---\n\(report.log.joined(separator: "\n"))\n")

        // The two good children merged, in finish order, in one push.
        XCTAssertEqual(report.merged.map(\.child.title), ["raise-alpha-value", "extend-beta-note"])
        let tip = try XCTUnwrap(report.tip)
        XCTAssertEqual(try git(["rev-parse", "refs/heads/main"], in: fixture.origin), tip, "origin/main is the train's tip")
        XCTAssertEqual(try subjects(on: "refs/heads/main", in: fixture.origin),
                       ["Child extend-beta-note", "Child raise-alpha-value", "Start"])

        // One build invocation, one combined check: the bad child fell out at its gate.
        XCTAssertEqual(report.buildRuns, 1)
        XCTAssertEqual(counter["app"], 1, "make app ran once")
        XCTAssertEqual(counter["check"], 1, "make check ran once on the whole train")
        XCTAssertTrue(report.built)
        let buildLog = try String(contentsOfFile: fixture.checkout + "/build.log", encoding: .utf8)
        XCTAssertEqual(buildLog.split(separator: "\n").count, 1, "the build command really ran once: \(buildLog)")

        // The bad child is returned, with its failing test named and the output it needs.
        XCTAssertEqual(report.returned.map(\.child.title), ["alpha-consumer-check"])
        guard case .returned(let stage, _, let tests, let output)? = report.returned.first?.outcome else {
            return XCTFail("alpha-consumer-check wasn't returned")
        }
        XCTAssertEqual(stage, "gate alpha-tests")
        XCTAssertEqual(tests, ["test_consumer_expects_value_one"])
        XCTAssertTrue(output.contains("FAIL: test_consumer_expects_value_one"), output)
        XCTAssertFalse(try subjects(on: "refs/heads/main", in: fixture.origin).contains("Child alpha-consumer-check"))
        // Its branch is untouched, so its tab can fix it there.
        XCTAssertEqual(try subjects(on: c.branch, in: fixture.repo).first, "Child alpha-consumer-check")

        // Gate stamps: A's own pass covers alpha as A boards; B's and A's cover both as B boards
        // (nothing ran); only C changed alpha's inputs in combination, so only alpha ran again.
        let byTitle = Dictionary(uniqueKeysWithValues: report.children.map { ($0.child.title, $0) })
        XCTAssertEqual(byTitle["raise-alpha-value"]?.gatesReused, ["alpha-tests"])
        XCTAssertEqual(byTitle["raise-alpha-value"]?.gatesRan, [])
        XCTAssertEqual(byTitle["extend-beta-note"]?.gatesReused.sorted(), ["alpha-tests", "beta-tests"])
        XCTAssertEqual(byTitle["extend-beta-note"]?.gatesRan, [])
        XCTAssertEqual(byTitle["alpha-consumer-check"]?.gatesRan, ["alpha-tests"])
        XCTAssertEqual(byTitle["alpha-consumer-check"]?.gatesReused, ["beta-tests"])
        XCTAssertTrue(report.text.contains("reused stamps for alpha-tests, beta-tests"), report.text)
        XCTAssertTrue(report.text.contains("build invocations: 1"), report.text)
    }

    /// A break no gate covers (the combined check is wider than the gates, as CI's whole test run
    /// is wider than the gate filter): the combined check fails on the full train, the train finds
    /// the child that brought it in by halving, takes it off, and the rest pass and ship. The
    /// build still runs once, after the check passes.
    func testACombinedCheckFailureIsTracedToTheChildThatBroughtItIn() async throws {
        let fixture = try makeFixture()
        let a = try await makeChild("lower-combo-limit", in: fixture, finished: 100) { worktree in
            try self.write("limit=5\n", "combo/limit.txt", in: worktree)
        }
        let b = try await makeChild("beta-wording", in: fixture, finished: 200) { worktree in
            try self.write("note, reworded\n", "beta/note.txt", in: worktree)
        }
        let c = try await makeChild("combo-needs-ten", in: fixture, finished: 300) { worktree in
            try self.write("grep -q 'limit=10' combo/limit.txt || { echo 'FAIL: test_combo_limit_is_ten'; exit 1; }\n",
                           "combo/tests/test_ten.sh", in: worktree)
        }
        let d = try await makeChild("alpha-three", in: fixture, finished: 400) { worktree in
            try self.write("value=3\n", "alpha/value.txt", in: worktree)
        }
        let counter = Counter()
        let report = await Task.detached { [self] in
            ReleaseTrain.run(plan(fixture, [a, b, c, d]), environment: environment(fixture, counter: counter))
        }.value
        print("\n--- release train report ---\n\(report.text)\n")

        XCTAssertEqual(report.merged.map(\.child.title), ["lower-combo-limit", "beta-wording", "alpha-three"])
        XCTAssertEqual(report.returned.map(\.child.title), ["combo-needs-ten"])
        guard case .returned(let stage, let reason, let tests, _)? = report.returned.first?.outcome else {
            return XCTFail("combo-needs-ten wasn't returned")
        }
        XCTAssertEqual(stage, "check “make check”")
        XCTAssertEqual(tests, ["test_combo_limit_is_ten"])
        XCTAssertTrue(reason.contains("passes without it and fails with it"), reason)
        XCTAssertEqual(counter["app"], 1, "the build waits for a passing combined check, and runs once")
        XCTAssertEqual(try subjects(on: "refs/heads/main", in: fixture.origin),
                       ["Child alpha-three", "Child beta-wording", "Child lower-combo-limit", "Start"])
        XCTAssertNil(report.targetFailure)
    }

    /// When the target branch fails the combined check by itself, no child is blamed and nothing
    /// is pushed onto it.
    func testATargetThatFailsByItselfBlamesNoChildAndGetsNoPush() async throws {
        let fixture = try makeFixture()
        try write("exit 1 # always\necho 'FAIL: test_combo_broken_on_main'\n", "combo/tests/test_broken.sh", in: fixture.repo)
        try write("echo 'FAIL: test_combo_broken_on_main'; exit 1\n", "combo/tests/test_broken.sh", in: fixture.repo)
        try git(["add", "-A"], in: fixture.repo)
        try git(["commit", "-q", "-m", "Break main"], in: fixture.repo)
        try git(["push", "-q", "origin", "main"], in: fixture.repo)
        let before = try git(["rev-parse", "refs/heads/main"], in: fixture.origin)
        let a = try await makeChild("beta-a", in: fixture, finished: 100) { try self.write("a\n", "beta/a.txt", in: $0) }
        let b = try await makeChild("beta-b", in: fixture, finished: 200) { try self.write("b\n", "beta/b.txt", in: $0) }
        let counter = Counter()
        let report = await Task.detached { [self] in
            ReleaseTrain.run(plan(fixture, [a, b]), environment: environment(fixture, counter: counter))
        }.value
        print("\n--- release train report ---\n\(report.text)\n")
        XCTAssertTrue(report.merged.isEmpty)
        XCTAssertTrue(report.returned.isEmpty, "no child is returned for a failure that is the target's own")
        XCTAssertEqual(report.children.count, 2)
        XCTAssertNotNil(report.targetFailure)
        XCTAssertTrue(report.targetFailure?.contains("test_combo_broken_on_main") == true, report.targetFailure ?? "")
        XCTAssertNil(report.tip)
        XCTAssertEqual(counter["app"], 0, "nothing is built on a failing check")
        XCTAssertEqual(try git(["rev-parse", "refs/heads/main"], in: fixture.origin), before)
    }

    /// A child that conflicts with one ahead of it is returned at once; the others ship.
    func testAChildThatConflictsWithOneAheadIsReturnedAndTheRestShip() async throws {
        let fixture = try makeFixture()
        let a = try await makeChild("alpha-two", in: fixture, finished: 100) { try self.write("value=2\n", "alpha/value.txt", in: $0) }
        let b = try await makeChild("alpha-nine", in: fixture, finished: 200) { try self.write("value=9\n", "alpha/value.txt", in: $0) }
        let c = try await makeChild("beta-more", in: fixture, finished: 300) { try self.write("note\nmore\n", "beta/note.txt", in: $0) }
        let report = await Task.detached { [self] in
            ReleaseTrain.run(plan(fixture, [a, b, c]), environment: environment(fixture, counter: Counter()))
        }.value
        print("\n--- release train report ---\n\(report.text)\n")
        XCTAssertEqual(report.merged.map(\.child.title), ["alpha-two", "beta-more"])
        guard case .returned(let stage, let reason, _, _)? = report.returned.first?.outcome else { return XCTFail("no child returned") }
        XCTAssertEqual(report.returned.first?.child.title, "alpha-nine")
        XCTAssertEqual(stage, "apply")
        XCTAssertTrue(reason.contains("alpha/value.txt") && reason.contains("alpha-two"), reason)
    }

    /// The train's config is read from the branch it lands on and is used only once trusted.
    func testTheConfigComesFromTheTargetAndNeedsTrust() async throws {
        let fixture = try makeFixture()
        let base = try git(["rev-parse", "origin/main"], in: fixture.repo)
        let loaded = try XCTUnwrap(try ReleaseTrainConfig.load(repo: fixture.repo.path, commit: base))
        XCTAssertEqual(loaded.config, fixture.config)
        XCTAssertEqual(loaded.config.collectWindow, 0)
        let trust = TieredGatesTrustStore(fileURL: tempRoot.appendingPathComponent("train-trust.json"))
        XCTAssertFalse(trust.isTrusted(repoRoot: fixture.repo.path, configSHA256: loaded.sha256))
        try trust.trust(repoRoot: fixture.repo.path, configSHA256: loaded.sha256)
        XCTAssertTrue(trust.isTrusted(repoRoot: fixture.repo.path, configSHA256: loaded.sha256))
        // A child that rewrites the config on its branch changes nothing the train reads.
        let child = try await makeChild("rewrite-train", in: fixture, finished: 100, stampGates: false) { worktree in
            try self.write("{\"verify\":[],\"build\":null}\n", ReleaseTrainConfig.relativePath, in: worktree)
        }
        let again = try XCTUnwrap(try ReleaseTrainConfig.load(repo: fixture.repo.path, commit: base))
        XCTAssertEqual(again.sha256, loaded.sha256)
        let onBranch = try XCTUnwrap(try ReleaseTrainConfig.load(repo: fixture.repo.path, commit: child.branch))
        XCTAssertNotEqual(onBranch.sha256, loaded.sha256)
        XCTAssertFalse(trust.isTrusted(repoRoot: fixture.repo.path, configSHA256: onBranch.sha256))
        // A shell is not a train command.
        let shell = ReleaseTrainCommand(id: "sh", executable: "/bin/sh", arguments: ["-c", "true"])
        XCTAssertThrowsError(try ReleaseTrain.liveResolve(shell, checkout: fixture.repo.path, engine: fixture.engine))
    }

    func testFailingTestNamesAreReadFromCommonRunners() {
        XCTAssertEqual(ReleaseTrain.failingTests(in: """
        Test Case '-[DuplexVoiceTests.HomeFTS5RetrievalXCTests testStaticPrefix]' failed (0.2 seconds).
        Test Case '-[DuplexVoiceTests.HomeFTS5RetrievalXCTests testOther]' passed (0.1 seconds).
        """), ["testStaticPrefix"])
        XCTAssertEqual(ReleaseTrain.failingTests(in: "FAILED tests/test_api.py::test_login - AssertionError\n"), ["tests/test_api.py::test_login"])
        XCTAssertEqual(ReleaseTrain.failingTests(in: "--- FAIL: TestParse (0.00s)\nFAIL: test_shell_case\n"), ["TestParse", "test_shell_case"])
        XCTAssertEqual(ReleaseTrain.failingTests(in: "all 12 tests passed\n"), [])
    }

    // MARK: - Installing

    /// A train's build is not installed while a deploy hold is active, and is installed once, as
    /// soon as the hold clears.
    @MainActor
    func testTheTrainDoesNotInstallOverADeployHoldAndInstallsOnceItClears() throws {
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        let waitID = UUID()
        var wait = RegisteredWait(title: "Keeps a day of measurements from this build", pid: 4_242, processStart: 1)
        wait.id = waitID
        wait.until = now.addingTimeInterval(3 * 86_400)
        wait.holdsDeploys = true
        var waits = [wait]
        var leases: [ResourceLease] = []
        let store = DeployHoldStore(url: tempRoot.appendingPathComponent("deploy-holds.json"))
        let monitor = DeployHoldMonitor()
        monitor.now = { now }
        monitor.waits = { waits }
        monitor.store = store
        monitor.savedFacts = { date, waits, store in
            DeployHolds.Facts(now: date, waits: waits, leases: leases, exclusiveLeaseNames: ["bench-exclusive"], records: store.load())
        }
        monitor.probeRemote = { [] }
        monitor.setRemote([])

        let pending = ReleaseTrainDeploy.Pending(trainID: "T-1", repo: "/repo", checkout: "/checkout", target: "origin/main",
                                                 tip: "abc1234", builtAt: now, children: [UUID(), UUID()])
        var installs = 0
        func step() -> ReleaseTrainDeploy.State {
            ReleaseTrainDeploy.step(pending, readiness: monitor.readiness()) { _ in
                installs += 1
                return .success("Staged v-test; it installs once nothing is running.")
            }
        }

        // 1. The measurement wait holds deploys: nothing is installed, and the state names it.
        guard case .waitingForHold(let holds) = step() else { return XCTFail("expected a hold") }
        XCTAssertEqual(holds.map(\.id), ["wait:\(waitID.uuidString)"])
        XCTAssertEqual(holds.first?.source, .wait)
        XCTAssertEqual(installs, 0)
        print("held: \(holds.map(\.summary))")

        // 2. A benchmark lease taken meanwhile holds too; the wait ending alone doesn't clear it.
        leases = [ResourceLease(id: UUID(), resource: "bench-exclusive", ownerLabel: "benchmark", ownerTabID: nil, ownerGoalID: nil,
                                ownerMilestoneID: nil, ownerPID: nil, acquiredAt: now, expiresAt: now.addingTimeInterval(3_600), ttlSeconds: 3_600)]
        waits = []
        guard case .waitingForHold(let leaseHolds) = step() else { return XCTFail("expected the lease to hold") }
        XCTAssertEqual(leaseHolds.map(\.id), ["lease:bench-exclusive"])
        XCTAssertEqual(installs, 0)

        // 3. A saved hold (cantrip deploy-hold add) holds until its time.
        leases = []
        try store.add(DeployHoldRecord(title: "Sweep on the build Mac", createdAt: now, until: now.addingTimeInterval(600))) { _ in false }
        guard case .waitingForHold(let saved) = step() else { return XCTFail("expected the saved hold") }
        XCTAssertEqual(saved.map(\.source), [.manual])
        XCTAssertEqual(installs, 0)

        // 4. A protected process on a fleet worker holds too.
        now = now.addingTimeInterval(601)
        monitor.setRemote([DeployHold(id: "fleet:studio", source: .fleet, title: "bench running on studio", until: nil)])
        guard case .waitingForHold(let fleet) = step() else { return XCTFail("expected the fleet hold") }
        XCTAssertEqual(fleet.map(\.id), ["fleet:studio"])
        XCTAssertEqual(installs, 0)

        // 5. Everything cleared: the build installs, once.
        monitor.setRemote([])
        guard case .installed(let detail) = step() else { return XCTFail("expected the install") }
        XCTAssertEqual(installs, 1)
        XCTAssertTrue(detail.contains("Staged v-test"))
        print("installed after the holds cleared: \(detail)")

        // A fleet answer that has gone stale is asked again before anything installs.
        now = now.addingTimeInterval(DeployHoldMonitor.remoteFreshness + 1)
        XCTAssertEqual(step(), .checking)
        XCTAssertEqual(installs, 1)
    }
}
