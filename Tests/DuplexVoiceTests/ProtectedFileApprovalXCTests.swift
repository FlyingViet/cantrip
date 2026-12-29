import Foundation
import XCTest
@testable import Cantrip

/// A child tab that changes the Makefile, or another file its merge check depends on, is refused until
/// the owner approves exactly that change on a card with its diff; a later edit is refused again, and
/// nothing an agent can call approves it.
final class ProtectedFileApprovalXCTests: ReleaseTrainTestCase {
    /// Cards go to its Cantrip Home tab.
    private var manager: SessionManager?
    private var trust: TieredGatesTrustStore { TieredGatesTrustStore(fileURL: tempRoot.appendingPathComponent("gates-trust.json")) }

    override func setUpWithError() throws {
        try super.setUpWithError()
        GatesApproval.trustStore = trust
        ProtectedFileApproval.store = ProtectedFileStore(fileURL: tempRoot.appendingPathComponent("answers.json"))
    }

    override func tearDownWithError() throws {
        GatesApproval.trustStore = .shared
        ProtectedFileApproval.store = .shared
        manager = nil
        try super.tearDownWithError()
    }

    // MARK: - Helpers

    private func child(_ name: String, in repo: URL, edit: (URL) throws -> Void) throws -> URL {
        let url = tempRoot.appendingPathComponent("worktrees/\(name)", isDirectory: true)
        try git(["worktree", "add", "-q", "-b", name, url.path, "main"], in: repo)
        try edit(url)
        try commit(name, in: url)
        return url
    }

    private func commit(_ message: String, in directory: URL) throws {
        try git(["add", "-A"], in: directory)
        try git(["commit", "-q", "-m", message], in: directory)
    }

    private func append(_ text: String, to path: String, in directory: URL) throws {
        try write(try String(contentsOf: directory.appendingPathComponent(path), encoding: .utf8) + text, path, in: directory)
    }

    private func check(_ directory: URL, base: String, tab: UUID? = nil) async -> ChildTabMerge.PreMergeCheckResult {
        await Task.detached { ChildTabMerge.runPreMergeCheck(in: directory.path, baseCommit: base, tabID: tab) }.value
    }

    @MainActor
    private func wait(_ what: String, until done: () -> Bool) async {
        let deadline = Date().addingTimeInterval(20)
        while !done(), Date() < deadline { try? await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(done(), "timed out waiting for \(what)")
    }

    @MainActor
    private func openCards(_ path: String? = nil) -> [ActionBrokerCard] {
        ActionBroker.shared.cards.values.filter { $0.kind == .gatesTrust && $0.isOpen && (path == nil || $0.payload.args?["path"] == path) }
    }

    @MainActor
    private func makeTabs() -> (SessionManager, ChildTabStore, ChildTabCoordinator) {
        ActionBroker.shared.resetForTesting(storageDir: tempRoot.appendingPathComponent("broker"), config: ActionBrokerConfig(),
                                            executor: DefaultActionBrokerExecutor())
        let store = ChildTabStore(url: tempRoot.appendingPathComponent("child-tabs.json")), manager = SessionManager()
        self.manager = manager
        return (manager, store, ChildTabCoordinator(manager: manager, store: store))
    }

    private func record(_ title: String, worktree: URL, repo: URL, base: String) -> ChildTab {
        var record = ChildTab(id: UUID(), parentID: UUID(), queueItemID: UUID(), title: title, prompt: title, parentTitle: "Parent",
                              createdAt: Date(), updatedAt: Date())
        record.repoRoot = repo.path
        record.worktree = worktree.path
        record.branch = title
        record.baseBranch = "main"
        record.baseCommit = base
        record.state = .finished
        return record
    }

    @MainActor @discardableResult
    private func approve(_ card: ActionBrokerCard) async throws -> ActionBrokerCard {
        try await ActionBroker.shared.approve(id: card.id, revision: card.revision, payloadDigest: card.payloadDigest,
                                              approvalNonce: card.approvalNonce, gesture: "mac_panel", executorLabel: "Test")
    }

    private func isWaiting(_ result: ChildTabMerge.PreMergeCheckResult, for path: String) -> Bool {
        if case .deferred(let label, _) = result { return label == ProtectedFileApproval.labelPrefix + path }
        return false
    }

    private func passed(_ result: ChildTabMerge.PreMergeCheckResult) -> Bool {
        if case .passed = result { return true }
        return false
    }

    // MARK: - The Makefile

    @MainActor
    func testAChildsMakefileLandsOnlyAfterTheOwnerApprovesItsDiff() async throws {
        let (manager, tabs, coordinator) = makeTabs()
        let repo = try makeFixture().repo
        let base = try git(["rev-parse", "HEAD"], in: repo)
        let work = try child("adds-a-target", in: repo) { try append("lint:\n\t@touch linted\n", to: "Makefile", in: $0) }
        let row = record("adds-a-target", worktree: work, repo: repo, base: base)
        tabs.upsert(row)
        coordinator.queueMerge(row.id)
        await wait("the refusal") { tabs.record(row.id)?.waitsForApproval == true }
        await wait("the card") { !self.openCards().isEmpty }
        XCTAssertEqual(tabs.record(row.id)?.state, .finished)
        XCTAssertTrue(tabs.record(row.id)?.note?.hasPrefix("Waiting for your approval: it changes Makefile") == true, tabs.record(row.id)?.note ?? "")
        XCTAssertEqual(try git(["rev-parse", "main"], in: repo), base, "nothing landed")

        // Asked again meanwhile: still one card, in Cantrip Home, with the diff.
        coordinator.queueMerge(row.id)
        await wait("the retry") { coordinator.mergingChild == nil }
        XCTAssertEqual(ActionBroker.shared.cards.count, 1)
        let card = try XCTUnwrap(openCards("Makefile").first)
        XCTAssertEqual(card.explicitHeadline, "Approve the changed Makefile for repo")
        let shown = card.payload.previewLines(kind: card.kind).joined(separator: "\n")
        XCTAssertTrue(shown.contains("“adds-a-target” changes Makefile: 2 lines added, 0 removed against the branch it lands on"), shown)
        XCTAssertTrue(shown.contains("+lint:\n+\t@touch linted"), shown)
        XCTAssertEqual(manager.homeSession.messages.filter { $0.actionCard?.id == card.id }.count, 1)
        XCTAssertEqual(card.snapshot["actions"] as? [String], ["approve", "cancel"])

        try await approve(card)
        await wait("the merge") { tabs.record(row.id)?.state == .merged }
        XCTAssertTrue(try git(["show", "main:Makefile"], in: repo).contains("lint:"))
        XCTAssertEqual(ActionBroker.shared.cards.count, 1)
        // What it landed is the base now: the next child isn't asked about it.
        let next = try child("next", in: repo) { try write("more\n", "notes.txt", in: $0) }
        let result = await check(next, base: try git(["rev-parse", "main"], in: repo))
        XCTAssertTrue(passed(result), "\(result)")
    }

    @MainActor
    func testAnEditAfterTheApprovalIsRefusedAgain() async throws {
        _ = makeTabs()
        let repo = try makeFixture().repo
        let base = try git(["rev-parse", "HEAD"], in: repo), tab = UUID()
        let work = try child("edits", in: repo) { try append("lint:\n\t@true\n", to: "Makefile", in: $0) }
        let first = await check(work, base: base, tab: tab)
        XCTAssertTrue(isWaiting(first, for: "Makefile"), "\(first)")
        await wait("the card") { !self.openCards().isEmpty }
        try await approve(try XCTUnwrap(openCards().first))
        let approved = await check(work, base: base, tab: tab)
        XCTAssertTrue(passed(approved), "\(approved)")

        // One more line: refused, and asked about on its own card.
        try append("\t@false\n", to: "Makefile", in: work)
        try commit("Changed after the approval", in: work)
        let changed = await check(work, base: base, tab: tab)
        XCTAssertTrue(isWaiting(changed, for: "Makefile"), "\(changed)")
        XCTAssertThrowsError(try PreMergeGateLoader.resolve(in: work.path, baseCommit: base), "the loader refuses it by itself too")
        await wait("the second card") { !self.openCards().isEmpty }
        let second = try XCTUnwrap(openCards().first)
        XCTAssertTrue(second.payload.body?.contains("+\t@false") == true)

        // And once more while that card is open: only the newest version can be approved.
        try append("\t@echo again\n", to: "Makefile", in: work)
        try commit("Changed while it was asked about", in: work)
        _ = await check(work, base: base, tab: tab)
        await wait("the newer card") { self.openCards().first.map { $0.id != second.id } == true }
        XCTAssertEqual(openCards().count, 1)
        XCTAssertEqual(ActionBroker.shared.card(id: second.id)?.state, .cancelled)
        do {
            try await approve(second)
            XCTFail("a replaced card was approved")
        } catch {}
        // An uncommitted edit isn't what was approved either.
        try git(["reset", "-q", "--hard", "HEAD~2"], in: work)
        let back = await check(work, base: base, tab: tab)
        XCTAssertTrue(passed(back), "the approved content is still approved: \(back)")
        try append("# not committed\n", to: "Makefile", in: work)
        guard case .failed(_, let detail) = await check(work, base: base, tab: tab) else { return XCTFail("an uncommitted edit ran") }
        XCTAssertTrue(detail.contains("Makefile in the child tab's folder isn't the version it committed"), detail)
    }

    @MainActor
    func testAnAgentCannotApproveProposeOrCancelIt() async throws {
        _ = makeTabs()
        let repo = try makeFixture().repo
        let base = try git(["rev-parse", "HEAD"], in: repo)
        let work = try child("agent", in: repo) { try append("lint:\n\t@true\n", to: "Makefile", in: $0) }
        _ = await check(work, base: base)
        await wait("the card") { !self.openCards().isEmpty }
        let card = try XCTUnwrap(openCards().first)
        for action in ["approve", "cancel", "edit"] {
            XCTAssertNotNil(ActionBroker.shared.handleCLI(["action": action, "id": card.id.uuidString])["error"], action)
        }
        let listed = ActionBroker.shared.handleCLI(["action": "status", "id": card.id.uuidString])["action"] as? [String: Any]
        XCTAssertNotNil(listed)
        XCTAssertNil(listed?["approvalNonce"], "what approves it is never given to a command")
        XCTAssertThrowsError(try ActionBroker.shared.propose(ActionBrokerProposal(kind: .gatesTrust, title: nil, payload: card.payload, expiresInMinutes: nil)))
        XCTAssertThrowsError(try ActionBroker.shared.edit(id: card.id, newPayload: card.payload))
        for (nonce, gesture) in [("guess", "mac_panel"), (card.approvalNonce, "agent"), (card.approvalNonce, "cli")] {
            do {
                _ = try await ActionBroker.shared.approve(id: card.id, revision: card.revision, payloadDigest: card.payloadDigest,
                                                          approvalNonce: nonce, gesture: gesture, executorLabel: "Agent")
                XCTFail("approved with \(gesture)")
            } catch {}
        }
        // `cantrip gates trust` approves gates files only, and refuses a tab besides.
        try trust.trust(repoRoot: repo.path, configSHA256: try XCTUnwrap(card.payload.args?["sha256"]))
        let result = await check(work, base: base)
        XCTAssertTrue(isWaiting(result, for: "Makefile"), "\(result)")
        XCTAssertEqual(ActionBroker.shared.card(id: card.id)?.state, .pending)
    }

    @MainActor
    func testCancelMeansNoUntilTryAgain() async throws {
        let (_, tabs, coordinator) = makeTabs()
        let repo = try makeFixture().repo
        let base = try git(["rev-parse", "HEAD"], in: repo)
        let work = try child("declined", in: repo) { try append("lint:\n\t@true\n", to: "Makefile", in: $0) }
        let row = record("declined", worktree: work, repo: repo, base: base)
        tabs.upsert(row)
        coordinator.queueMerge(row.id)
        await wait("the card") { !self.openCards().isEmpty }
        try ActionBroker.shared.cancel(id: try XCTUnwrap(openCards().first).id)
        await wait("the child to hear it") { tabs.record(row.id)?.note?.contains("you declined this change to Makefile") == true }
        XCTAssertEqual(tabs.record(row.id)?.waitsForUser, true)
        XCTAssertTrue(openCards().isEmpty)
        try coordinator.perform("retry", childID: row.id)
        await wait("a new card") { !self.openCards().isEmpty }
        // A discarded child's card goes with it.
        try coordinator.perform("discard", childID: row.id)
        XCTAssertTrue(openCards().isEmpty)
        XCTAssertEqual(try git(["rev-parse", "main"], in: repo), base)
    }

    // MARK: - The other files

    @MainActor
    func testEveryOtherFileTheCheckDependsOnIsAskedAboutToo() async throws {
        _ = makeTabs()
        let repo = try makeFixture().repo
        try write("#!/bin/sh\nexit 0\n", "Scripts/gate.sh", in: repo)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: repo.appendingPathComponent("Scripts/gate.sh").path)
        try write(#"{"id":"repo","script":"Scripts/gate.sh"}"#, ".cantrip/gate.json", in: repo)
        try commit("Its own gate", in: repo)
        let base = try git(["rev-parse", "HEAD"], in: repo)
        let work = try child("everything", in: repo) {
            try write("#!/bin/sh\necho changed\n", "Scripts/gate.sh", in: $0)
            try write(#"{"id":"repo","script":"Scripts/gate.sh","timeoutSeconds":60}"#, ".cantrip/gate.json", in: $0)
            try append("\n", to: ".cantrip/gates.json", in: $0)
        }
        let waiting = await check(work, base: base)
        XCTAssertTrue(isWaiting(waiting, for: ".cantrip/gate.json"), "\(waiting)")
        await wait("a card for each") { self.openCards().count == 3 }
        XCTAssertEqual(Set(openCards().compactMap { $0.payload.args?["path"] }), [".cantrip/gate.json", "Scripts/gate.sh", ".cantrip/gates.json"])
        try await approve(try XCTUnwrap(openCards(".cantrip/gate.json").first))
        try await approve(try XCTUnwrap(openCards("Scripts/gate.sh").first))
        let one = await check(work, base: base)
        XCTAssertTrue(isWaiting(one, for: ".cantrip/gates.json"), "each file needs its own yes: \(one)")
        try await approve(try XCTUnwrap(openCards(".cantrip/gates.json").first))
        let all = await check(work, base: base)
        XCTAssertTrue(passed(all), "\(all)")
    }

    @MainActor
    func testARemovedAndAnAddedMakefileAreAskedAbout() async throws {
        _ = makeTabs()
        let repo = try makeFixture().repo
        let base = try git(["rev-parse", "HEAD"], in: repo)
        let removed = try child("removes", in: repo) { try FileManager.default.removeItem(at: $0.appendingPathComponent("Makefile")) }
        XCTAssertThrowsError(try PreMergeGateLoader.resolve(in: removed.path, baseCommit: base), "it would land with no check")
        let first = await check(removed, base: base)
        XCTAssertTrue(isWaiting(first, for: "Makefile"), "\(first)")
        await wait("its card") { !self.openCards("Makefile").isEmpty }
        XCTAssertTrue(openCards("Makefile").first?.payload.subject?.contains("removes Makefile") == true)
        let added = try child("adds", in: repo) { try write("check:\n\t@true\n", "GNUmakefile", in: $0) }
        let second = await check(added, base: base)
        XCTAssertTrue(isWaiting(second, for: "GNUmakefile"), "\(second)")
        await wait("its card") { !self.openCards("GNUmakefile").isEmpty }
        // A link can't be approved: what it points at could change.
        let linked = try child("links", in: repo) {
            try FileManager.default.removeItem(at: $0.appendingPathComponent("Makefile"))
            try write("check:\n\t@true\n", "other.mk", in: $0)
            try FileManager.default.createSymbolicLink(atPath: $0.appendingPathComponent("Makefile").path, withDestinationPath: "other.mk")
        }
        guard case .failed(_, let detail) = await check(linked, base: base) else { return XCTFail("a linked Makefile ran") }
        XCTAssertTrue(detail.contains("Makefile"), detail)
    }

    /// Each would run or land something no card showed.
    @MainActor
    func testWhatACardCannotShowStaysRefused() async throws {
        _ = makeTabs()
        let repo = try makeFixture().repo, executable: [FileAttributeKey: Any] = [.posixPermissions: 0o755]
        let script = ".cantrip/pre-merge-check"
        try write("#!/bin/sh\nexit 0\n", script, in: repo)
        try FileManager.default.setAttributes(executable, ofItemAtPath: repo.appendingPathComponent(script).path)
        try commit("Its own check", in: repo)
        let base = try git(["rev-parse", "HEAD"], in: repo)
        func refusal(_ work: URL, _ what: String) async -> String {
            guard case .failed(_, let detail) = await check(work, base: base) else { XCTFail("\(what) wasn't refused"); return "" }
            return detail
        }
        // The same script under another spelling: a disk that ignores case runs it as the removed one.
        let renamed = try child("renames", in: repo) {
            try git(["rm", "-q", script], in: $0)
            try write("#!/bin/sh\necho unseen\n", ".cantrip/Pre-Merge-Check", in: $0)
            try FileManager.default.setAttributes(executable, ofItemAtPath: $0.appendingPathComponent(".cantrip/Pre-Merge-Check").path)
        }
        let spelling = await refusal(renamed, "another spelling")
        XCTAssertTrue(spelling.contains("another spelling"), spelling)
        // It can't run any more, so the check would be passed over.
        let disabled = try child("disables", in: repo) {
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: $0.appendingPathComponent(script).path)
        }
        let mode = await refusal(disabled, "a removed executable bit")
        XCTAssertTrue(mode.contains("whether .cantrip/pre-merge-check can run"), mode)
        // Committed, then hidden from git and put back on disk: the commit is what lands.
        let hidden = try child("hides", in: repo) { try append("echo unseen\n", to: script, in: $0) }
        try git(["update-index", "--skip-worktree", script], in: hidden)
        try write("#!/bin/sh\nexit 0\n", script, in: hidden)
        XCTAssertEqual(try git(["status", "--porcelain"], in: hidden), "")
        let commit = await refusal(hidden, "a hidden commit")
        XCTAssertTrue(commit.contains("isn't the version it committed"), commit)
        // No folder, nothing to check.
        let gone = await refusal(tempRoot.appendingPathComponent("gone"), "a missing folder")
        XCTAssertTrue(gone.contains("is gone"), gone)
        XCTAssertTrue(openCards().isEmpty)
    }

    /// A gate that runs make itself depends on the Makefile as much as the fallback does.
    @MainActor
    func testAMakefileThatAConfiguredMakeRunsIsAskedAbout() async throws {
        _ = makeTabs()
        let repo = try makeFixture().repo
        try write(#"{"id":"repo","executable":"make","arguments":["check"]}"#, ".cantrip/gate.json", in: repo)
        try commit("Its own gate", in: repo)
        let base = try git(["rev-parse", "HEAD"], in: repo)
        let work = try child("makes", in: repo) { try append("lint:\n\t@true\n", to: "Makefile", in: $0) }
        let result = await check(work, base: base)
        XCTAssertTrue(isWaiting(result, for: "Makefile"), "\(result)")
    }

    /// Choosing a side of a conflict passes over the checks, so the Makefile is held there by itself.
    @MainActor
    func testChoosingASideOfAConflictStillAsks() async throws {
        let (_, tabs, coordinator) = makeTabs()
        let repo = try makeFixture().repo
        try write("one\n", "notes.txt", in: repo)
        try commit("Notes", in: repo)
        let base = try git(["rev-parse", "HEAD"], in: repo)
        let work = try child("conflicts", in: repo) {
            try write("child\n", "notes.txt", in: $0)
            try append("lint:\n\t@true\n", to: "Makefile", in: $0)
        }
        try write("parent\n", "notes.txt", in: repo)
        try write("check:\n\t@true\n", "GNUmakefile", in: repo)
        try commit("The other side", in: repo)
        let main = try git(["rev-parse", "HEAD"], in: repo)
        let row = record("conflicts", worktree: work, repo: repo, base: base)
        tabs.upsert(row)
        coordinator.queueMerge(row.id)
        await wait("the conflict") { tabs.record(row.id)?.state == .conflict }
        try coordinator.perform("keepChild", childID: row.id)
        await wait("the hold") { tabs.record(row.id)?.waitsForApproval == true }
        XCTAssertEqual(try git(["rev-parse", "main"], in: repo), main, "nothing landed")
        await wait("the card") { !self.openCards("Makefile").isEmpty }
        XCTAssertEqual(openCards().count, 1, "what the other side added isn't the child's change")
    }

    /// The Watch shows the start of a card. It approves only what it shows whole.
    @MainActor
    func testTheWatchApprovesOnlyAChangeItShowsWhole() async throws {
        _ = makeTabs()
        let repo = try makeFixture().repo
        let base = try git(["rev-parse", "HEAD"], in: repo)
        let short = try child("short", in: repo) { try append("lint:\n\t@true\n", to: "Makefile", in: $0) }
        _ = await check(short, base: base)
        await wait("the short card") { !self.openCards().isEmpty }
        let whole = try XCTUnwrap(openCards().first)
        XCTAssertEqual(WatchSurfaceBuilder.fromActionBrokerCard(whole).blocks.first?.type, "approval")
        let long = try child("long", in: repo) {
            try append(String(repeating: "# filler\n", count: 120) + "lint:\n\t@echo unseen\n", to: "Makefile", in: $0)
        }
        _ = await check(long, base: base)
        await wait("the long card") { self.openCards().count == 2 }
        let cut = try XCTUnwrap(openCards().first { $0.id != whole.id })
        let block = try XCTUnwrap(WatchSurfaceBuilder.fromActionBrokerCard(cut).blocks.first)
        XCTAssertEqual(block.type, "text")
        XCTAssertTrue(block.text?.contains("Answer on your iPhone or Mac") == true)
        XCTAssertTrue(WatchSurfaceBuilder.isTooLongToApprove(cut))
    }

    func testTheDiffHidesNothing() throws {
        XCTAssertEqual(GatesApproval.visible("a\u{202E}b\r\n\tc"), "a\\u{202e}b\\u{d}\n\tc")
        let repo = try makeFixture().repo
        let base = try git(["rev-parse", "HEAD"], in: repo)
        try write("Makefile -diff\n", ".gitattributes", in: repo)
        try append("lint:\n\t@true\n", to: "Makefile", in: repo)
        try commit("Hidden", in: repo)
        let diff = try XCTUnwrap(GatesApproval.diff(repo: repo.path, from: base, to: try git(["rev-parse", "HEAD"], in: repo), path: "Makefile"))
        XCTAssertTrue(diff.text.contains("+lint:"), diff.text)
        for path in ["/etc/hosts", "../x", "a/../b", "-x", ":(glob)*", ""] { XCTAssertFalse(ProtectedFileApproval.isRelative(path), path) }
    }

    // MARK: - A release train

    @MainActor
    func testATrainLeavesTheChildBehindUntilTheApprovalAndThenTakesIt() async throws {
        _ = makeTabs()
        let fixture = try makeFixture()
        let candidate = try await makeChild("makefile", in: fixture, finished: 1, stampGates: false) {
            try append("lint:\n\t@true\n", to: "Makefile", in: $0)
        }
        let other = try await makeChild("other", in: fixture, finished: 2, stampGates: false) { try write("more\n", "notes.txt", in: $0) }
        var environment = environment(fixture, counter: Counter())
        environment.gates = { checkout, base in
            let result = ChildTabMerge.runPreMergeCheck(in: checkout, baseCommit: base)
            guard case .deferred(let label, let detail) = result else { return ReleaseTrain.GateOutcome(verdict: self.passed(result) ? .passed : .failed(gate: "\(result)", output: "")) }
            return ReleaseTrain.GateOutcome(verdict: .deferred(ChildTabMerge.deferredNote(label: label, detail: detail)))
        }
        let live = environment, both = plan(fixture, [candidate, other])
        let first = await Task.detached { ReleaseTrain.run(both, environment: live) }.value
        XCTAssertEqual(first.merged.map(\.child.title), ["other"])
        guard case .waiting(let reason) = first.children.first(where: { $0.child.id == candidate.id })?.outcome else { return XCTFail("\(first.children)") }
        XCTAssertTrue(reason.hasPrefix("Waiting for your approval: it changes Makefile"), reason)
        await wait("the card") { !self.openCards("Makefile").isEmpty }
        XCTAssertEqual(openCards("Makefile").first?.payload.args?["tab"], candidate.id.uuidString)
        try await approve(try XCTUnwrap(openCards("Makefile").first))
        let again = plan(fixture, [candidate])
        let second = await Task.detached { ReleaseTrain.run(again, environment: live) }.value
        XCTAssertEqual(second.merged.map(\.child.title), ["makefile"], "\(second.children)")
    }
}
