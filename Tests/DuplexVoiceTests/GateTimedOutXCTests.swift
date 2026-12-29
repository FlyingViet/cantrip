import Foundation
import XCTest
@testable import Cantrip

/// A pre-merge gate stopped at its time limit is reported as timed out, never as failed, and not
/// with whatever its compiler was printing when it was stopped. It still holds the merge.
final class GateTimedOutXCTests: ReleaseTrainTestCase {
    private var actedBefore = false

    override func setUpWithError() throws {
        try super.setUpWithError()
        actedBefore = AppSettings.shared.allowActions
        AppSettings.shared.allowActions = true
        GatesApproval.trustStore = TieredGatesTrustStore(fileURL: tempRoot.appendingPathComponent("gates-trust.json"))
    }

    override func tearDownWithError() throws {
        GatesApproval.trustStore = .shared
        AppSettings.shared.allowActions = actedBefore
        try super.tearDownWithError()
    }

    /// What the merge check says about a commit whose ship gates are these make targets, each with a 5 s limit.
    private func check(_ targets: [String: String]) async throws -> ChildTabMerge.PreMergeCheckResult {
        let repo = try makeFixture().repo, names = targets.keys.sorted()
        try write(names.map { "\($0):\n\t@\(targets[$0]!)\n" }.joined(), "Makefile", in: repo)
        let config = TieredGatesConfig(shipGate: names.map {
            TieredCommandGate(id: $0, label: $0, paths: ["alpha/**"], executable: "make", arguments: [$0], timeoutSeconds: 5)
        })
        try write(String(decoding: try JSONEncoder().encode(config), as: UTF8.self), GatesApproval.label, in: repo)
        try git(["add", "-A"], in: repo)
        try git(["commit", "-q", "-m", "Gates"], in: repo)
        let loaded = try TieredGatesEngine(trustStore: GatesApproval.trustStore).loadConfig(in: repo.path), base = try git(["rev-parse", "HEAD"], in: repo)
        try GatesApproval.trustStore.trust(repoRoot: loaded.repoRoot, configSHA256: loaded.sha256)
        try write("changed\n", "alpha/changed.txt", in: repo)
        try git(["add", "-A"], in: repo)
        try git(["commit", "-q", "-m", "Work"], in: repo)
        return await Task.detached { ChildTabMerge.runPreMergeCheck(in: repo.path, baseCommit: base, sandboxModeOverride: .off) }.value
    }

    private let slow = "echo 'App.swift:9:5: warning: variable was never mutated'; exec sleep 60"

    func testAGateStoppedAtItsLimitTimedOut() async throws {
        let result = try await check(["test-slow": slow])
        guard case .timedOut(let label, let detail) = result else { return XCTFail("\(result)") }
        XCTAssertEqual(label, "gates:test-slow")
        XCTAssertEqual(detail, "it was stopped after 5s, so it says nothing about the change")
        XCTAssertTrue(result.heldNote.hasPrefix("pre-merge check (gates:test-slow) timed out: "), result.heldNote)
        XCTAssertFalse(result.heldNote.contains("failed") || result.heldNote.contains("never mutated"), result.heldNote)
    }

    func testARealFailureBesideItIsTheOneReported() async throws {
        let result = try await check(["test-a-slow": slow, "test-broken": "echo 'test_one failed'; exit 1"])
        guard case .failed(let label, let detail) = result else { return XCTFail("\(result)") }
        XCTAssertEqual(label, "gates:test-broken")
        XCTAssertTrue(detail.contains("Also not passed: test-a-slow"), detail)
    }

    func testAReleaseTrainSaysSoToo() {
        XCTAssertEqual(ReleaseTrain.ended(ReleaseTrain.timedOutReason + ChildTabMerge.timeoutDetail(240)), "timed out")
        XCTAssertEqual(ReleaseTrain.ended("its pre-merge gate x fails on top of main"), "failed")
    }
}
