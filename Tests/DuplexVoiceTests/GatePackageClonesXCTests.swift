import Foundation
import XCTest
@testable import Cantrip

/// SwiftPM folders shared between a checkout and the gate snapshot cloned from it. SwiftPM records
/// binary packages by absolute path, so a snapshot's copy used the main checkout's files; the
/// nightly cleanup removed those as unused, and the next merge check failed on a missing framework.
final class GatePackageClonesXCTests: XCTestCase {
    private var root: URL!
    private let fm = FileManager.default
    private let framework = "artifacts/kit/Kit/Kit.xcframework"
    private let longAgo = Date().addingTimeInterval(-30 * 86_400)

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("cantrip-gate-packages-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        root = URL(fileURLWithPath: StorageUpkeep.resolved(root.path), isDirectory: true)
    }

    override func tearDownWithError() throws { try? fm.removeItem(at: root) }

    // MARK: - Helpers

    private final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String] = []
        func add(_ line: String) { lock.withLock { values.append(line) } }
        var all: [String] { lock.withLock { values } }
    }

    private var agentCache: URL { root.appendingPathComponent("cache") }
    private var coding: URL { root.appendingPathComponent("Coding") }

    private func write(_ text: String, to url: URL) throws {
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    @discardableResult
    private func git(_ args: [String], in repo: URL) throws -> String {
        let res = try ProcessRunner.run("/usr/bin/git", ["-C", repo.path, "-c", "user.name=Test", "-c", "user.email=test@example.com"] + args,
                                        errorOutput: .merge, timeout: 20)
        XCTAssertTrue(res.succeeded, "git \(args) failed: \(res.text)")
        return res.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A clones folder as SwiftPM leaves it, whose binary package is recorded at `recorded`.
    private func packageClones(_ folder: URL, recorded: String? = nil, checksum: String = "c1", withFramework: Bool = true) throws {
        for name in ["checkouts/Kit", "repositories/Kit-1"] {
            try fm.createDirectory(at: folder.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        if withFramework { try write(checksum, to: folder.appendingPathComponent(framework + "/Info.plist")) }
        let state: [String: Any] = ["version": 7, "object": ["dependencies": [], "artifacts": [[
            "path": recorded ?? folder.appendingPathComponent(framework).path, "targetName": "Kit",
            "source": ["type": "remote", "checksum": checksum, "url": "https://example.com/Kit.xcframework.zip"],
        ]]]]
        try JSONSerialization.data(withJSONObject: state).write(to: folder.appendingPathComponent("workspace-state.json"))
    }

    private func age(_ folder: URL) throws {
        for case let item as URL in fm.enumerator(at: folder, includingPropertiesForKeys: nil)! {
            try fm.setAttributes([.modificationDate: longAgo], ofItemAtPath: item.path)
        }
        try fm.setAttributes([.modificationDate: longAgo], ofItemAtPath: folder.path)
    }

    /// A repository in Coding with `App/.spm` ignored and one ship gate, `Scripts/build.sh`.
    private func makeRepo(_ name: String, script: String) throws -> URL {
        let repo = coding.appendingPathComponent(name)
        try write(".spm/\n", to: repo.appendingPathComponent(".gitignore"))
        try write("one\n", to: repo.appendingPathComponent("App/app.swift"))
        try write(script, to: repo.appendingPathComponent("Scripts/build.sh"))
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: repo.appendingPathComponent("Scripts/build.sh").path)
        let gate = TieredCommandGate(id: "app-build", label: "App build", paths: ["App/**"], script: "Scripts/build.sh")
        try fm.createDirectory(at: repo.appendingPathComponent(".cantrip"), withIntermediateDirectories: true)
        try JSONEncoder().encode(TieredGatesConfig(shipGate: [gate])).write(to: repo.appendingPathComponent(".cantrip/gates.json"))
        try git(["init", "-q", "-b", "main"], in: repo)
        try git(["add", "-A"], in: repo)
        try git(["commit", "-q", "-m", "initial"], in: repo)
        try write("two\n", to: repo.appendingPathComponent("App/app.swift"))
        try git(["commit", "-q", "-am", "change"], in: repo)
        return repo
    }

    /// Stands in for xcodebuild: fails as it does when a recorded framework isn't on disk.
    private let build = """
    #!/bin/sh
    path=$(tr ',{' '\\n\\n' < App/.spm/workspace-state.json | sed -n 's/.*"path" *: *"\\([^"]*\\)".*/\\1/p' | sed 's#\\\\/#/#g')
    if [ -z "$path" ]; then echo "error: Could not resolve package dependencies: failed downloading Kit.xcframework.zip"; exit 74; fi
    if [ ! -d "$path" ]; then echo "error: There is no XCFramework found at '$path'."; exit 65; fi
    echo "built with $path"
    """

    private func makeEngine(_ log: Lines) throws -> TieredGatesEngine {
        let engine = TieredGatesEngine(
            trustStore: TieredGatesTrustStore(fileURL: root.appendingPathComponent("trust.json")),
            stampStore: TieredGateStampStore(directoryURL: root.appendingPathComponent("stamps")),
            telemetryStore: HarnessTelemetryStore(fileURL: root.appendingPathComponent("telemetry.jsonl"),
                                                  keyURL: root.appendingPathComponent("hmac.key")),
            testLogDirOverride: root.appendingPathComponent("logs"), approvalOverride: .automatic, sandboxModeOverride: .off)
        engine.snapshotRoot = agentCache.appendingPathComponent("gate-snapshots", isDirectory: true)
        engine.buildSlots = { _, _, _, _ in GateBuildSlots.Hold(index: 0, descriptors: []) }
        engine.cantripBinary = nil
        engine.logSink = { log.add($0) }
        return engine
    }

    private func runGate(_ engine: TieredGatesEngine, _ repo: URL) async throws -> (report: TieredGateRunReport, gate: TieredGateRunEntry) {
        let loaded = try engine.loadConfig(in: repo.path)
        try engine.trustStore.trust(repoRoot: loaded.repoRoot, configSHA256: loaded.sha256)
        let report = try await engine.run(in: repo.path, tier: .ship, base: "HEAD~1", useCache: false, includeSpecialists: false,
                                          requireTrust: true, options: TieredGateRunOptions(snapshot: true))
        return (report, try XCTUnwrap(report.entries.first { $0.id == "app-build" }))
    }

    private func snapshot(of repo: URL) throws -> GateSnapshot {
        try GateSnapshotPool.acquire(sourceRoot: repo.path, commit: try git(["rev-parse", "HEAD"], in: repo),
                                     root: agentCache.appendingPathComponent("gate-snapshots"))
    }

    private func sweep(_ log: Lines = Lines()) -> Set<String> {
        let options = BuildCaches.SweepOptions(home: root, agentCache: agentCache, repositoryParents: [coding],
                                               buildRoots: [], sharedCaches: [])
        let idle = StorageUpkeep.ProcessSnapshot(workingDirectories: [], commandLines: [])
        return Set(BuildCaches.sweep(options, processes: idle, dryRun: false, log: { log.add($0) }).removed.map(\.path))
    }

    // MARK: - Cleanup

    func testCleanupKeepsAPackageFolderAGateSnapshotPointsIntoAndRemovesAnUnusedOne() throws {
        let used = try makeRepo("used", script: build), unused = try makeRepo("unused", script: build)
        let usedClones = used.appendingPathComponent("App/.spm"), unusedClones = unused.appendingPathComponent("App/.spm")
        try packageClones(usedClones)
        try packageClones(unusedClones)
        // A snapshot from before clones were repaired: its own copy, recorded in the main checkout.
        let snapshot = try snapshot(of: used)
        snapshot.release()
        let copy = URL(fileURLWithPath: snapshot.path).appendingPathComponent("App/.spm")
        try packageClones(copy, recorded: usedClones.appendingPathComponent(framework).path)
        // Nothing has used any of them for a month, so only the recorded path can keep the folder.
        for folder in [usedClones, unusedClones, copy, URL(fileURLWithPath: snapshot.path).appendingPathComponent(".git")] { try age(folder) }

        let log = Lines()
        XCTAssertEqual(sweep(log), [unusedClones.path])
        XCTAssertTrue(fm.fileExists(atPath: usedClones.appendingPathComponent(framework).path))
        XCTAssertTrue(log.all.contains { $0.contains("\(usedClones.path) kept: \(snapshot.path) uses it") }, "\(log.all)")
    }

    func testUseThroughASnapshotOrWorktreeCountsAndStopsCountingWhenItEnds() throws {
        let repo = try makeRepo("app", script: build)
        let clones = repo.appendingPathComponent("App/.spm")
        try packageClones(clones)
        let snapshot = try snapshot(of: repo)
        snapshot.release()
        let slot = URL(fileURLWithPath: snapshot.path), copy = slot.appendingPathComponent("App/.spm")
        XCTAssertEqual(BuildCaches.recordedArtifacts(of: copy), [copy.appendingPathComponent(framework).path], "the copy uses its own files")
        try age(clones)
        try age(copy)
        XCTAssertEqual(sweep(), [], "a gate run checked a commit out beside its copy today")

        try age(slot.appendingPathComponent(".git"))
        let worktree = root.appendingPathComponent("worktree")
        try git(["worktree", "add", "-q", "--detach", worktree.path], in: repo)
        try packageClones(worktree.appendingPathComponent("App/.spm"))
        XCTAssertEqual(sweep(), [], "a worktree's copy was used today")

        try age(worktree.appendingPathComponent("App/.spm"))
        XCTAssertEqual(sweep(), [clones.path], "once no copy is used, the folder goes")
    }

    // MARK: - Before and after a gate

    func testAMissingPackageFolderIsRestoredBeforeTheGateBuilds() async throws {
        let repo = try makeRepo("app", script: build)
        let clones = repo.appendingPathComponent("App/.spm")
        try packageClones(clones)
        let log = Lines(), engine = try makeEngine(log)
        let first = try await runGate(engine, repo)
        XCTAssertEqual(first.gate.status, .passed, first.gate.summary)
        let copy = URL(fileURLWithPath: try XCTUnwrap(first.report.snapshotPath)).appendingPathComponent("App/.spm")

        // The 2026-12-22 failure: the snapshot's record names a folder the cleanup removed.
        try packageClones(copy, recorded: root.appendingPathComponent("removed/.spm/\(framework)").path)
        let own = try await runGate(engine, repo)
        XCTAssertEqual(own.gate.status, .passed, own.gate.output ?? own.gate.summary)

        // The snapshot's file is gone too: it comes back from the main checkout.
        try fm.removeItem(at: copy.appendingPathComponent(framework))
        let cloned = try await runGate(engine, repo)
        XCTAssertEqual(cloned.gate.status, .passed, cloned.gate.output ?? cloned.gate.summary)
        XCTAssertEqual(try String(contentsOf: copy.appendingPathComponent(framework + "/Info.plist"), encoding: .utf8), "c1")
        XCTAssertTrue(log.all.contains { $0.contains("restored 1 missing package file(s) in App/.spm") }, "\(log.all)")
    }

    func testAPackageNobodyHasIsReportedAsThisMacsProblemUntilItIsBack() async throws {
        let repo = try makeRepo("app", script: build)
        let clones = repo.appendingPathComponent("App/.spm")
        try packageClones(clones)
        let engine = try makeEngine(Lines())
        let first = try await runGate(engine, repo)
        let copy = URL(fileURLWithPath: try XCTUnwrap(first.report.snapshotPath)).appendingPathComponent("App/.spm")
        try fm.removeItem(at: copy.appendingPathComponent(framework))
        try packageClones(clones, checksum: "another version")

        for attempt in 1...2 {
            let (report, gate) = try await runGate(engine, repo)
            XCTAssertEqual(gate.status, .deferred, "try \(attempt): \(gate.summary)")
            XCTAssertEqual(report.failedCount, 0)
            XCTAssertFalse(report.passed, "a deferred gate never merges")
            XCTAssertTrue(gate.summary.contains("Kit.xcframework") && gate.summary.contains("not with the change being checked"), gate.summary)
        }
        try packageClones(copy)
        let back = try await runGate(engine, repo)
        XCTAssertEqual(back.gate.status, .passed, back.gate.summary)
    }

    func testACodeFailureStaysAFailureWhateverIsMissing() async throws {
        let repo = try makeRepo("app", script: "#!/bin/sh\necho \"App/app.swift:1: error: cannot find 'two' in scope\"\nexit 65\n")
        let clones = repo.appendingPathComponent("App/.spm")
        try packageClones(clones)
        let engine = try makeEngine(Lines())
        let whole = try await runGate(engine, repo)
        XCTAssertEqual(whole.gate.status, .failed)
        let copy = URL(fileURLWithPath: try XCTUnwrap(whole.report.snapshotPath)).appendingPathComponent("App/.spm")
        try fm.removeItem(at: clones)
        try fm.removeItem(at: copy.appendingPathComponent(framework))
        let missing = try await runGate(engine, repo)
        XCTAssertEqual(missing.gate.status, .failed, "the output doesn't blame the package")
    }
}
