import Foundation
import XCTest
@testable import Cantrip

/// Approving `.cantrip/gates.json`: every version the owner approved passes in every worktree of the
/// repository, anything else is refused, and a new version on the branch a merge lands on asks the
/// owner once, with what changed, after which the waiting merge goes on.
final class GatesApprovalXCTests: ReleaseTrainTestCase {
    private var storeURL: URL { tempRoot.appendingPathComponent("gates-trust.json") }
    private var store: TieredGatesTrustStore { TieredGatesTrustStore(fileURL: storeURL) }

    override func setUpWithError() throws {
        try super.setUpWithError()
        GatesApproval.trustStore = store
        ProtectedFileApproval.store = ProtectedFileStore(fileURL: tempRoot.appendingPathComponent("answers.json"))
    }

    override func tearDownWithError() throws {
        GatesApproval.trustStore = .shared
        ProtectedFileApproval.store = .shared
        try super.tearDownWithError()
    }

    private func engine(_ store: TieredGatesTrustStore? = nil) -> TieredGatesEngine {
        TieredGatesEngine(trustStore: store ?? self.store)
    }

    private func gates(_ id: String, command: String = "make") throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return String(decoding: try encoder.encode(TieredGatesConfig(shipGate: [
            TieredCommandGate(id: id, label: id, paths: ["alpha/**"], executable: command, arguments: ["test-alpha"]),
        ])), as: UTF8.self)
    }

    private func worktree(_ name: String, at ref: String, in repo: URL) throws -> URL {
        let url = tempRoot.appendingPathComponent("worktrees/\(name)", isDirectory: true)
        try git(["worktree", "add", "-q", "-b", name, url.path, ref], in: repo)
        return url
    }

    @discardableResult
    private func commitGates(_ text: String, in directory: URL) throws -> String {
        try write(text, GatesApproval.label, in: directory)
        try git(["add", "-A"], in: directory)
        try git(["commit", "-q", "-m", "Change the gates"], in: directory)
        return try git(["rev-parse", "HEAD"], in: directory)
    }

    /// Runs the trust check a merge runs: refused before any gate starts, or not refused for trust.
    private func trustRefusal(_ directory: URL) async -> String? {
        do {
            _ = try await engine().run(in: directory.path, tier: .ship, base: "HEAD", includeSpecialists: false, requireTrust: true)
            return nil
        } catch {
            let text = (error as? CantripHomeError)?.message ?? error.localizedDescription
            return text.contains("is not trusted yet") ? text : nil
        }
    }

    // MARK: - The approved set

    func testWorktreesOnAnOlderAndANewerApprovedVersionBothPass() async throws {
        let repo = try makeFixture().repo
        let old = try worktree("older", at: "main", in: repo)
        try store.trust(repoRoot: try engine().loadConfig(in: repo.path).repoRoot, configSHA256: try engine().loadConfig(in: old.path).sha256)
        try commitGates(try gates("newer"), in: repo)
        let new = try worktree("newer", at: "main", in: repo)
        // Approved from a worktree: it counts for the repository, not for that folder.
        let loaded = try engine().loadConfig(in: new.path)
        try store.trust(repoRoot: loaded.repoRoot, configSHA256: loaded.sha256)

        XCTAssertNotEqual(try engine().loadConfig(in: old.path).sha256, loaded.sha256)
        let refusals = await [trustRefusal(old), trustRefusal(new), trustRefusal(repo)]
        XCTAssertEqual(refusals, [nil, nil, nil], "older worktree, newer worktree, main checkout")
        // Taking approval back takes back all of it.
        try store.revoke(repoRoot: loaded.repoRoot)
        let revoked = await [trustRefusal(old), trustRefusal(new)]
        XCTAssertFalse(revoked.contains(nil))
    }

    func testAWorktreeWhoseVersionWasNeverApprovedIsRefused() async throws {
        let repo = try makeFixture().repo
        let child = try worktree("child", at: "main", in: repo)
        try store.trust(repoRoot: try engine().loadConfig(in: repo.path).repoRoot, configSHA256: try engine().loadConfig(in: repo.path).sha256)
        let before = await trustRefusal(child)
        XCTAssertNil(before)
        try commitGates(try gates("mine", command: "true"), in: child)
        let after = await trustRefusal(child)
        XCTAssertNotNil(after)
        let main = await trustRefusal(repo)
        XCTAssertNil(main, "the approved checkout isn't affected")
    }

    func testOlderRecordsStillCountAndRemovedWorktreesArePruned() throws {
        let repo = try makeFixture().repo
        let root = try engine().loadConfig(in: repo.path).repoRoot
        let a = String(repeating: "a", count: 64), b = String(repeating: "b", count: 64), c = String(repeating: "c", count: 64)
        let kept = tempRoot.appendingPathComponent("worktrees/kept").path
        _ = try worktree("kept", at: "main", in: repo)
        let gone = tempRoot.appendingPathComponent("worktrees/gone").path
        let unmounted = "/Volumes/not-mounted-\(UUID().uuidString)/repo"
        func old(_ path: String, _ sha: String) -> String {
            "\"\(path)\": {\"repoPath\": \"\(path)\", \"configSHA256\": \"\(sha)\", \"trustedAt\": \"2026-12-14T14:59:07Z\"}"
        }
        try "{\([old(root, a), old(kept, b), old(gone, b), old(unmounted, b)].joined(separator: ","))}"
            .write(to: storeURL, atomically: true, encoding: .utf8)
        XCTAssertTrue(store.isTrusted(repoRoot: root, configSHA256: a))
        XCTAssertTrue(store.isTrusted(repoRoot: kept, configSHA256: a), "from the repository")
        XCTAssertTrue(store.isTrusted(repoRoot: kept, configSHA256: b), "its own older record")
        XCTAssertFalse(store.isTrusted(repoRoot: root, configSHA256: b), "one folder's older record isn't the repository's")

        try store.trust(repoRoot: root, configSHA256: c)
        XCTAssertTrue(store.isTrusted(repoRoot: root, configSHA256: a), "the version approved before stays approved")
        XCTAssertTrue(store.isTrusted(repoRoot: kept, configSHA256: c))
        let saved = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: storeURL)) as? [String: [String: Any]])
        XCTAssertEqual(Set(saved.keys), [root, kept, unmounted])
        // What an older build reads: the latest version, under the same key.
        XCTAssertEqual(saved[root]?["configSHA256"] as? String, c)
    }

    // MARK: - Asking once

    @MainActor
    private func wait(_ what: String, until done: () -> Bool) async {
        let deadline = Date().addingTimeInterval(30)
        while !done(), Date() < deadline { try? await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(done(), "timed out waiting for \(what)")
    }

    @MainActor
    private func openCards() -> [ActionBrokerCard] {
        ActionBroker.shared.cards.values.filter { $0.kind == .gatesTrust && $0.isOpen }
    }

    @MainActor
    private func resetBroker() {
        ActionBroker.shared.resetForTesting(storageDir: tempRoot.appendingPathComponent("broker"), config: ActionBrokerConfig(),
                                            executor: DefaultActionBrokerExecutor())
    }

    private func check(_ directory: URL, base: String) async -> ChildTabMerge.PreMergeCheckResult {
        await Task.detached { ChildTabMerge.runPreMergeCheck(in: directory.path, baseCommit: base, sandboxModeOverride: .off) }.value
    }

    @MainActor
    func testANewVersionAsksOnceWithTheDiffAndTheWaitingMergeGoesOnAfterApproval() async throws {
        resetBroker()
        let repo = try makeFixture().repo
        let root = try engine().loadConfig(in: repo.path).repoRoot
        try store.trust(repoRoot: root, configSHA256: try engine().loadConfig(in: root).sha256)
        try commitGates(try gates("only-alpha"), in: repo)
        let base = try git(["rev-parse", "HEAD"], in: repo)
        let tabs = ChildTabStore(url: tempRoot.appendingPathComponent("child-tabs.json"))
        let manager = SessionManager()
        let coordinator = ChildTabCoordinator(manager: manager, store: tabs)
        var ids: [UUID] = []
        for name in ["one", "two"] {
            let child = try worktree(name, at: "main", in: repo)
            try write("\(name)\n", "beta/\(name).txt", in: child)
            try git(["add", "-A"], in: child)
            try git(["commit", "-q", "-m", name], in: child)
            var record = ChildTab(id: UUID(), parentID: UUID(), queueItemID: UUID(), title: name, prompt: name, parentTitle: "Parent",
                                  createdAt: Date(), updatedAt: Date())
            record.repoRoot = root
            record.worktree = child.path
            record.branch = name
            record.baseBranch = "main"
            record.baseCommit = base
            record.state = .finished
            tabs.upsert(record)
            ids.append(record.id)
        }
        for id in ids { coordinator.queueMerge(id) }
        await wait("both merges to wait") { ids.allSatisfy { tabs.record($0)?.note != nil && tabs.record($0)?.state == .finished } }
        for id in ids {
            let note = try XCTUnwrap(tabs.record(id)?.note)
            XCTAssertTrue(note.hasPrefix("Waiting for your approval: "), note)
            XCTAssertFalse(note.contains("failed"), note)
        }
        await wait("the card") { !self.openCards().isEmpty }
        // Tried again meanwhile: still one card.
        for id in ids { coordinator.queueMerge(id) }
        await wait("the retries") { coordinator.mergingChild == nil }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(ActionBroker.shared.cards.count, 1)
        let card = try XCTUnwrap(openCards().first)
        let shown = card.payload.previewLines(kind: card.kind).joined(separator: "\n")
        XCTAssertTrue(shown.contains("since the version you approved"), shown)
        XCTAssertTrue(shown.contains("+      \"id\" : \"only-alpha\""), shown)
        XCTAssertTrue(shown.contains("-      \"id\" : \"alpha-tests\""), shown)
        XCTAssertEqual(manager.homeSession.messages.filter { $0.actionCard?.id == card.id }.count, 1)
        // Nothing an agent can call answers it.
        for action in ["approve", "cancel"] {
            XCTAssertNotNil(ActionBroker.shared.handleCLI(["action": action, "id": card.id.uuidString])["error"])
        }
        XCTAssertThrowsError(try ActionBroker.shared.edit(id: card.id, newPayload: card.payload))
        XCTAssertFalse(store.isTrusted(repoRoot: root, configSHA256: try engine().loadConfig(in: root).sha256))

        let done = try await ActionBroker.shared.approve(id: card.id, revision: card.revision, payloadDigest: card.payloadDigest,
                                                         approvalNonce: card.approvalNonce, gesture: "mac_panel", executorLabel: "Test")
        XCTAssertEqual(done.state, .succeeded, done.detail ?? "")
        // No Try Again, no new commit: approval alone lets both land.
        await wait("both merges") { ids.allSatisfy { tabs.record($0)?.state == .merged } }
        XCTAssertEqual(ActionBroker.shared.cards.count, 1)
    }

    @MainActor
    func testAChildsOwnEditIsRefusedUntilItIsApprovedOnItsOwnCard() async throws {
        resetBroker()
        let manager = SessionManager()
        _ = ChildTabCoordinator(manager: manager, store: ChildTabStore(url: tempRoot.appendingPathComponent("child-tabs.json")))
        let repo = try makeFixture().repo
        let root = try engine().loadConfig(in: repo.path).repoRoot
        try store.trust(repoRoot: root, configSHA256: try engine().loadConfig(in: root).sha256)
        let base = try git(["rev-parse", "HEAD"], in: repo)
        let child = try worktree("child", at: "main", in: repo)
        try commitGates(try gates("mine", command: "true"), in: child)
        // Going back to an older approved version is an edit too: trusting the version isn't enough.
        try store.trust(repoRoot: root, configSHA256: try engine().loadConfig(in: child.path).sha256)
        for _ in 0..<2 {
            guard case .deferred(let label, _) = await check(child, base: base) else { return XCTFail("a changed file merged") }
            XCTAssertEqual(label, ProtectedFileApproval.labelPrefix + GatesApproval.label)
        }
        do {
            _ = try await engine().run(in: child.path, tier: .ship, base: base, includeSpecialists: false, baseCommitForTamperCheck: base)
            XCTFail("the engine ran a changed file")
        } catch {
            XCTAssertTrue("\((error as? CantripHomeError)?.message ?? "")".contains("was modified relative to base commit"), "\(error)")
        }
        await wait("the card") { !self.openCards().isEmpty }
        XCTAssertEqual(ActionBroker.shared.cards.count, 1)
        let card = try XCTUnwrap(openCards().first)
        XCTAssertTrue(card.payload.body?.contains("\"mine\"") == true, card.payload.body ?? "")
        _ = try await ActionBroker.shared.approve(id: card.id, revision: card.revision, payloadDigest: card.payloadDigest,
                                                  approvalNonce: card.approvalNonce, gesture: "mac_panel", executorLabel: "Test")
        guard case .passed = await check(child, base: base) else { return XCTFail("the approved change was refused") }
    }

    @MainActor
    func testADeclinedVersionIsNotAskedAgainAndAnAgentCannotProposeOne() async throws {
        resetBroker()
        let manager = SessionManager()
        _ = ChildTabCoordinator(manager: manager, store: ChildTabStore(url: tempRoot.appendingPathComponent("child-tabs.json")))
        let repo = try makeFixture().repo
        try store.revoke(repoRoot: try engine().loadConfig(in: repo.path).repoRoot)  // the fixture approved it
        let base = try git(["rev-parse", "HEAD"], in: repo)
        let child = try worktree("child", at: "main", in: repo)
        guard case .deferred = await check(child, base: base) else { return XCTFail("nothing was approved") }
        await wait("the card") { !self.openCards().isEmpty }
        let card = try XCTUnwrap(openCards().first)
        XCTAssertTrue(card.payload.subject?.hasPrefix("No earlier version is approved") == true)
        // It survives a restart, in a file older builds don't read.
        let folder = ActionBroker.shared.storageURL.deletingLastPathComponent()
        XCTAssertEqual(try JSONDecoder().decode([ActionBrokerCard].self, from: Data(contentsOf: ActionBroker.shared.storageURL)).count, 0)
        XCTAssertEqual(try JSONDecoder().decode([ActionBrokerCard].self, from: Data(contentsOf: folder.appendingPathComponent("gates-cards.json"))).map(\.id), [card.id])
        try ActionBroker.shared.cancel(id: card.id)
        guard case .deferred = await check(child, base: base) else { return XCTFail("declining approved it") }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(ActionBroker.shared.cards.count, 1)

        XCTAssertThrowsError(try ActionBroker.shared.propose(ActionBrokerProposal(
            kind: .gatesTrust, title: nil, payload: card.payload, expiresInMinutes: nil)))
    }

    // MARK: - The CLI

    func testOnlyTheOwnerAtATerminalApprovesFromTheCLI() {
        XCTAssertNil(GatesApproval.consoleRefusal(environment: [:], stdinIsTTY: true, startedByTab: { false }))
        XCTAssertNotNil(GatesApproval.consoleRefusal(environment: ["CANTRIP_TAB_ID": "x"], stdinIsTTY: true, startedByTab: { false }))
        XCTAssertNotNil(GatesApproval.consoleRefusal(environment: ["CLAUDECODE": "1"], stdinIsTTY: true, startedByTab: { false }))
        XCTAssertNotNil(GatesApproval.consoleRefusal(environment: [:], stdinIsTTY: false, startedByTab: { false }))
        // A tab that clears its own environment still has the tab above it.
        XCTAssertNotNil(GatesApproval.consoleRefusal(environment: [:], stdinIsTTY: true, startedByTab: { true }))
    }

    func testTheVersionACommitHoldsHashesLikeItsCheckedOutFile() throws {
        let repo = try makeFixture().repo
        let commit = try XCTUnwrap(GatesApproval.commit(repo.path, "origin/main"))
        XCTAssertEqual(GatesApproval.committed(repo.path, commit)?.sha256, try engine().loadConfig(in: repo.path).sha256)
        XCTAssertNil(GatesApproval.commit(repo.path, "--help"))
    }
}
