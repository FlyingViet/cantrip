import Foundation
import XCTest
@preconcurrency @testable import Cantrip

/// A child tab's handoff is graded when the child finishes its turn, before its commits reach
/// origin/main. On the real delegations: one graded not met only for that flips to met once
/// Cantrip sees the commits there (one re-check, nothing sent to any tab), and nothing is
/// re-checked while they aren't there.
@MainActor
final class DoneWhenLandingXCTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        try await super.setUp()
        _ = try XCTUnwrap(CantripPaths.xctestHomeDirectory, "Never use the running host's storage")
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("landing-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
        try await super.tearDown()
    }

    @discardableResult
    private func git(_ arguments: [String], in directory: URL) throws -> String {
        let result = try ProcessRunner.run("/usr/bin/git", ["-C", directory.path] + arguments, errorOutput: .merge, timeout: 30)
        XCTAssertTrue(result.succeeded, "git \(arguments.joined(separator: " ")): \(result.text)")
        return result.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private final class TabBackend: Backend {
        let kind: BackendKind = .copilot
        func isAvailable() -> Bool { true }
        func send(_ request: BackendRequest, workdir: String, onEvent: @escaping (BackendEvent) -> Void) {}
        func cancel() {}
        func reset() {}
    }

    /// Grades like the model would: met only when a reply shows the commit on origin/main.
    private final class Checker {
        var inputs: [CantripHomeDoneWhen.Input] = []
        func answer(_ input: CantripHomeDoneWhen.Input) -> CantripHomeDoneWhen.Verdict {
            inputs.append(input)
            if let line = input.replies.first(where: { $0.contains("is on origin/main now") }) {
                return .init(met: true, evidence: [String(line.prefix(120))])
            }
            return .init(met: false, missing: "The commit is still on the child branch and has not been pushed to origin/main.",
                         confidence: 0.9, issue: .missingEvidence)
        }
    }

    private struct World {
        var home: ChatSession
        var manager: SessionManager
        var delegations: CantripHomeDelegations
        var checker: Checker
    }

    private func world() -> World {
        func session(_ id: UUID) -> ChatSession {
            let backend = TabBackend()
            let overrides = Dictionary(uniqueKeysWithValues: BackendKind.allCases.map { ($0, backend as Backend) })
            let made = ChatSession(id: id, copilotBackend: backend, backendOverrides: overrides)
            made.messages = []
            return made
        }
        let home = session(ChatSession.cantripHomeID)
        let manager = SessionManager(homeSession: home, familiarSession: session(ChatSession.familiarID),
                                     homeBackgroundSession: session(ChatSession.cantripHomeBackgroundID))
        manager.sessions = []
        let upcoming = HomeUpcoming()
        upcoming.store = UpcomingStore(url: directory.appendingPathComponent("upcoming.json"))
        manager.upcoming = upcoming
        let delegations = CantripHomeDelegations.shared
        delegations.attach(manager: manager)
        delegations.landingProbes = [:]
        let checker = Checker()
        CantripHomeDoneWhen.check = { input, _ in checker.answer(input) }
        return World(home: home, manager: manager, delegations: delegations, checker: checker)
    }

    /// The handoff as the turn-end check left it: completed, not met because the commit wasn't on
    /// origin/main yet, in a child tab whose record says what became of it.
    private func handoff(_ world: World, child: ChildTab, prompt: String) -> CantripHomeDelegation {
        var handoff = CantripHomeDelegation(tabID: child.id, tabTitle: child.title, summary: "Fix CI", prompt: prompt,
                                            createdAt: Date(), anchorMessageID: nil)
        handoff.parentTabID = child.parentID
        handoff.status = .completed
        handoff.finishedAt = Date()
        handoff.doneWhenState = .notMet
        handoff.doneWhenNote = "c7ec64d3 is still on the child branch and has not been pushed."
        handoff.doneWhenHistory = [.init(at: Date(), state: "missingEvidence", note: handoff.doneWhenNote, recheck: false)]
        var message = ChatMessage(role: .assistant, text: "Handing this to Cantrip.")
        message.delegations = [handoff]
        world.home.messages.append(message)
        return handoff
    }

    private func current(_ world: World, _ id: UUID) -> CantripHomeDelegation? {
        world.home.messages.flatMap(\.delegations).first { $0.id == id }
    }

    private func waitUntil(timeout: TimeInterval = 20, line: UInt = #line, _ condition: @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { return XCTFail("Timed out waiting", line: line) }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
    }

    func testNotMetOnlyBecauseTheCommitWasntOnMainFlipsToMetOnceItLands() async throws {
        let savedCheck = CantripHomeDoneWhen.check
        let interval = CantripHomeLanding.probeInterval
        CantripHomeLanding.probeInterval = 0
        let world = world()
        defer {
            CantripHomeDoneWhen.check = savedCheck
            CantripHomeLanding.probeInterval = interval
            world.home.cancel()
        }

        // A repository with an origin, and a child branch with one commit not pushed yet.
        let origin = directory.appendingPathComponent("origin.git")
        let repo = directory.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try git(["init", "-q", "--bare", "-b", "main", origin.path], in: directory)
        try git(["init", "-q", "-b", "main"], in: repo)
        try git(["config", "user.name", "Landing Test"], in: repo)
        try git(["config", "user.email", "landing@example.com"], in: repo)
        try git(["remote", "add", "origin", origin.path], in: repo)
        try "one\n".write(to: repo.appendingPathComponent("ci.yml"), atomically: true, encoding: .utf8)
        try git(["add", "-A"], in: repo)
        try git(["commit", "-q", "-m", "Start"], in: repo)
        try git(["push", "-q", "-u", "origin", "main"], in: repo)
        try git(["checkout", "-q", "-b", "cantrip/child/fix-ci"], in: repo)
        try "two\n".write(to: repo.appendingPathComponent("ci.yml"), atomically: true, encoding: .utf8)
        try git(["commit", "-q", "-am", "Fix CI"], in: repo)
        let commit = try git(["rev-parse", "HEAD"], in: repo)
        try git(["checkout", "-q", "main"], in: repo)

        let prompt = try CantripHomeHandoffBrief(goal: "Fix CI", context: [], constraints: [],
                                                 doneWhen: "The fix commit is on origin/main.", provedLater: [])
            .composed(origin: .home(request: nil))
        var child = ChildTab(id: UUID(), parentID: UUID(), queueItemID: UUID(), title: "Fix CI", prompt: prompt,
                             parentTitle: "Cantrip", createdAt: Date(), updatedAt: Date())
        child.repoRoot = repo.path
        child.remote = "origin"
        child.baseBranch = "main"
        child.branch = "cantrip/child/fix-ci"
        child.state = .finished
        child.summary = "Fixed CI in \(commit.prefix(8)); it pushes to origin/main when it merges."
        child.commits = ["\(commit.prefix(7)) Fix CI"]
        let store = world.delegations.childStore
        store.upsert(child)
        defer { store.remove(child.id) }
        let handoff = handoff(world, child: child, prompt: prompt)

        // 1. Not landed: refreshing re-checks nothing.
        world.delegations.refresh()
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(world.checker.inputs.isEmpty, "nothing to re-check before it lands")
        XCTAssertEqual(current(world, handoff.id)?.doneWhenState, .notMet)

        // 2. Merged in the record but not on origin/main (a push that didn't happen): still nothing.
        child.state = .merged
        child.mergeCommit = commit
        store.upsert(child)
        world.delegations.refresh()
        // The look at origin/main has started by the time `refresh` returns. Wait for it to end: a
        // refresh while it runs starts no second one, so step 3's would be skipped.
        XCTAssertEqual(world.delegations.landingProbes.count, 1, "origin/main is looked at")
        try await waitUntil { world.delegations.doneWhenRechecksRunning.isEmpty }
        XCTAssertTrue(world.checker.inputs.isEmpty, "Cantrip doesn't take the record's word: the commit isn't on origin/main")
        XCTAssertNil(current(world, handoff.id)?.doneWhenLanded)

        // 3. The commit reaches origin/main: one re-check with the fact, and the handoff is met.
        try git(["push", "-q", "origin", "\(commit):refs/heads/main"], in: repo)
        world.delegations.landingProbes = [:]
        world.delegations.refresh()
        try await waitUntil { self.current(world, handoff.id)?.doneWhenState == .met }
        let after = try XCTUnwrap(current(world, handoff.id))
        print("before: notMet (\(handoff.doneWhenNote ?? "")) -> after: \(after.doneWhenState?.rawValue ?? "nil"); "
              + "landed at \(after.doneWhenLanded?.prefix(9) ?? "nil"); history: \(after.doneWhenHistory?.map(\.state) ?? [])")
        XCTAssertEqual(world.checker.inputs.count, 1)
        let fact = try XCTUnwrap(world.checker.inputs.first?.replies.last)
        XCTAssertTrue(fact.hasPrefix("(Cantrip, not the tab: checked with git on this Mac"), fact)
        XCTAssertTrue(fact.contains("is on origin/main now, at \(commit.prefix(9))"), fact)
        XCTAssertEqual(after.doneWhenLanded, commit)
        XCTAssertEqual(after.doneWhenHistory?.last?.recheck, true)
        XCTAssertEqual(after.doneWhenHistory?.last?.state, "met")
        XCTAssertNil(after.doneWhenNote)
        XCTAssertEqual(after.doneWhenSendBacks ?? 0, 0, "no send-back")
        XCTAssertTrue(world.manager.sessions.isEmpty, "no tab was opened or told anything")

        // 4. Once is enough.
        world.delegations.refresh()
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(world.checker.inputs.count, 1)
    }

    // MARK: The first check

    /// A child whose turn just ended, its commit not landed: a repository with an origin, or none.
    private func finishedChild(remote: Bool) throws -> (child: ChildTab, repo: URL, commit: String) {
        let repo = directory.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try git(["init", "-q", "-b", "main"], in: repo)
        try git(["config", "user.name", "Landing Test"], in: repo)
        try git(["config", "user.email", "landing@example.com"], in: repo)
        try "one\n".write(to: repo.appendingPathComponent("ci.yml"), atomically: true, encoding: .utf8)
        try git(["add", "-A"], in: repo)
        try git(["commit", "-q", "-m", "Start"], in: repo)
        if remote {
            let origin = directory.appendingPathComponent("origin.git")
            try git(["init", "-q", "--bare", "-b", "main", origin.path], in: directory)
            try git(["remote", "add", "origin", origin.path], in: repo)
            try git(["push", "-q", "-u", "origin", "main"], in: repo)
        }
        try git(["checkout", "-q", "-b", "cantrip/child/fix-ci"], in: repo)
        try "two\n".write(to: repo.appendingPathComponent("ci.yml"), atomically: true, encoding: .utf8)
        try git(["commit", "-q", "-am", "Fix CI"], in: repo)
        let commit = try git(["rev-parse", "HEAD"], in: repo)
        try git(["checkout", "-q", "main"], in: repo)
        let prompt = try CantripHomeHandoffBrief(goal: "Fix CI", context: [], constraints: [],
                                                 doneWhen: "The fix commit is on main.", provedLater: [])
            .composed(origin: .home(request: nil))
        var child = ChildTab(id: UUID(), parentID: UUID(), queueItemID: UUID(), title: "Fix CI", prompt: prompt,
                             parentTitle: "Cantrip", createdAt: Date(), updatedAt: Date())
        child.repoRoot = repo.path
        child.remote = remote ? "origin" : nil
        child.baseBranch = "main"
        child.branch = "cantrip/child/fix-ci"
        child.state = .finished
        child.summary = "Fixed CI in \(commit.prefix(8)); all 12 tests pass."
        child.commits = ["\(commit.prefix(7)) Fix CI"]
        return (child, repo, commit)
    }

    /// The handoff as it is while its child works: running, never checked.
    private func running(_ world: World, child: ChildTab) -> UUID {
        let id = handoff(world, child: child, prompt: child.prompt).id
        world.delegations.update(id) {
            $0.status = .running
            $0.finishedAt = nil
            $0.doneWhenState = nil
            $0.doneWhenNote = nil
            $0.doneWhenHistory = nil
        }
        return id
    }

    /// Runs `body` in a fresh world with `child`'s record stored, and puts everything back after.
    private func inWorld(_ child: ChildTab, _ body: (World) async throws -> Void) async throws {
        let savedCheck = CantripHomeDoneWhen.check
        let world = world()
        let store = world.delegations.childStore
        store.upsert(child)
        defer {
            CantripHomeDoneWhen.check = savedCheck
            store.remove(child.id)
            world.home.cancel()
        }
        try await body(world)
    }

    /// The most common first check that wasn't met (12-16 to 12-23): it ran before Cantrip had
    /// landed the child's commit, which the child can't do itself.
    func testTheFirstCheckWaitsForTheChildsCommitAndIsMetOnTheFirstTry() async throws {
        var (child, repo, commit) = try finishedChild(remote: true)
        try await inWorld(child) { world in
            let id = running(world, child: child)
            for state in [ChildTab.State.finished, .merging] {
                child.state = state
                world.delegations.childStore.upsert(child)
                world.delegations.refresh()
                try await Task.sleep(nanoseconds: 300_000_000)
                let waiting = try XCTUnwrap(current(world, id))
                XCTAssertTrue(world.checker.inputs.isEmpty, "\(state): nothing is checked before Cantrip lands the commit")
                XCTAssertEqual(waiting.status, .running)
                XCTAssertNil(waiting.doneWhenHistory)
                XCTAssertTrue(waiting.latestStatus?.contains("once its commits land on origin/main") == true, "\(waiting.latestStatus ?? "nil")")
            }
            try git(["push", "-q", "origin", "\(commit):refs/heads/main"], in: repo)
            child.state = .merged
            child.mergeCommit = commit
            world.delegations.childStore.upsert(child)
            world.delegations.refresh()
            try await waitUntil { self.current(world, id)?.isActive == false }
            let after = try XCTUnwrap(current(world, id))
            print("first check: \(after.doneWhenHistory?.map(\.state) ?? []) after \(world.checker.inputs.count) call")
            XCTAssertEqual(after.doneWhenState, .met, after.doneWhenNote ?? "")
            XCTAssertEqual(after.doneWhenHistory?.map(\.state), ["met"], "met on the first try")
            XCTAssertEqual(after.doneWhenHistory?.first?.recheck, false)
            XCTAssertEqual(after.doneWhenLanded, commit, "it isn't looked for again")
            XCTAssertEqual(world.checker.inputs.count, 1)
            XCTAssertTrue(world.checker.inputs[0].replies.first?.contains("all 12 tests pass") == true, "the child's own proof is still read")
        }
    }

    /// Waiting is no pass: a record that says merged while the commit isn't on the branch adds no
    /// fact, and the check reads only the child's words, as before.
    func testAMergedRecordWithoutTheCommitOnTheBranchAddsNoFact() async throws {
        var (child, _, commit) = try finishedChild(remote: true)
        child.state = .merged
        child.mergeCommit = commit
        try await inWorld(child) { world in
            let id = running(world, child: child)
            world.delegations.refresh()
            try await waitUntil { self.current(world, id)?.isActive == false }
            XCTAssertEqual(current(world, id)?.doneWhenState, .notMet)
            XCTAssertNil(current(world, id)?.doneWhenLanded)
            XCTAssertFalse(world.checker.inputs.flatMap(\.replies).contains { $0.contains("(Cantrip, not the tab") })
        }
    }

    /// A merge that needs somebody is never waited for, and a slow one only so long.
    func testWhatCantLandByItselfIsCheckedAsItStands() async throws {
        var (child, _, _) = try finishedChild(remote: true)
        for state in [ChildTab.State.conflict, .unmerged, .noChanges] {
            child.state = state
            try await inWorld(child) { world in
                let id = running(world, child: child)
                world.delegations.refresh()
                try await waitUntil { self.current(world, id)?.isActive == false }
                XCTAssertEqual(current(world, id)?.doneWhenState, .notMet, "\(state)")
                XCTAssertEqual(world.checker.inputs.count, 1, "\(state)")
            }
        }
        child.state = .finished
        try await inWorld(child) { world in
            let id = running(world, child: child)
            let start = Date()
            world.delegations.refresh(now: start)
            world.delegations.refresh(now: start.addingTimeInterval(CantripHomeLanding.firstCheckLimit - 60))
            XCTAssertEqual(current(world, id)?.status, .running)
            XCTAssertNil(current(world, id)?.doneWhenState)
            world.delegations.refresh(now: start.addingTimeInterval(CantripHomeLanding.firstCheckLimit + 1))
            try await waitUntil { self.current(world, id)?.isActive == false }
            XCTAssertEqual(current(world, id)?.doneWhenState, .notMet)
            XCTAssertNil(current(world, id)?.doneWhenLanded, "still re-checked when it lands later")
        }
        // Its merge checks wait for the user's approval on a card.
        child.lastGateLabel = GatesApproval.label
        child.note = "Approve this repository's merge checks."
        XCTAssertFalse(CantripHomeLanding.isLanding(child, idle: true))
    }

    /// A child merged into the parent's own checkout: the fact says where, and that it isn't pushed.
    func testALocalMergeIsAFactToo() async throws {
        var (child, repo, commit) = try finishedChild(remote: false)
        child.state = .merged
        child.mergeCommit = commit
        XCTAssertNil(CantripHomeLanding.probe(child, replies: []), "not merged yet, whatever the record says")
        try git(["merge", "-q", "--ff-only", commit], in: repo)
        let landed = try XCTUnwrap(CantripHomeLanding.probe(child, replies: []))
        XCTAssertEqual(landed.tip, commit)
        XCTAssertTrue(CantripHomeLanding.fact(landed, child: "Fix CI", at: Date()).contains("main in this Mac's checkout (not pushed) now"))
    }

    /// A child with no repository of its own pushed from a checkout of one: the commits its reply
    /// names are looked for on that repository's origin default branch.
    func testAChildWithoutARepositoryIsFoundByTheCommitsItNames() async throws {
        let origin = directory.appendingPathComponent("origin.git")
        let repo = directory.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try git(["init", "-q", "--bare", "-b", "main", origin.path], in: directory)
        try git(["init", "-q", "-b", "main"], in: repo)
        try git(["config", "user.name", "Landing Test"], in: repo)
        try git(["config", "user.email", "landing@example.com"], in: repo)
        try git(["remote", "add", "origin", origin.path], in: repo)
        try "a\n".write(to: repo.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try git(["add", "-A"], in: repo)
        try git(["commit", "-q", "-m", "Start"], in: repo)
        try git(["push", "-q", "-u", "origin", "main"], in: repo)
        try "b\n".write(to: repo.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try git(["commit", "-q", "-am", "Checkpoint long turns"], in: repo)
        var commit = try git(["rev-parse", "HEAD"], in: repo), tries = 0
        // One ID in about 40 starts with eight digits, and a number without a letter is never taken for a commit.
        while !commit.prefix(8).contains(where: \.isLetter) {
            tries += 1
            try git(["commit", "-q", "--amend", "-m", "Checkpoint long turns", "-m", "Try \(tries)"], in: repo)
            commit = try git(["rev-parse", "HEAD"], in: repo)
        }

        let saved = CantripHomeLanding.repositories
        let path = repo.path
        CantripHomeLanding.repositories = { ["/nonexistent", path] }
        defer { CantripHomeLanding.repositories = saved }
        var child = ChildTab(id: UUID(), parentID: UUID(), queueItemID: UUID(), title: "Checkpoint", prompt: "x",
                             parentTitle: "Cantrip", createdAt: Date(), updatedAt: Date())
        child.state = .noChanges
        let replies = ["Committed \(commit.prefix(8)) (tests 12 passed in 2026 runs); pushing next."]
        XCTAssertEqual(CantripHomeLanding.commitHashes(in: replies), [String(commit.prefix(8))], "2026 is not a commit")
        XCTAssertNil(CantripHomeLanding.probe(child, replies: replies), "not pushed yet")
        try git(["push", "-q", "origin", "main"], in: repo)
        let landed = try XCTUnwrap(CantripHomeLanding.probe(child, replies: replies))
        XCTAssertEqual(landed.target, "origin/main")
        XCTAssertEqual(landed.tip, commit)
        XCTAssertEqual(landed.commits, ["\(commit.prefix(7)) Checkpoint long turns"])
        // A child that has a repository is judged by its record, never by hashes in its replies.
        child.repoRoot = path
        XCTAssertNil(CantripHomeLanding.probe(child, replies: replies))
    }
}
