import Foundation
import XCTest
@testable import Cantrip

/// Focused regressions proving Done-when `.sendBack` retries enqueue and execute instead of
/// dropping on (a) busy/waiting parent tabs (streaming, queued intervening turns, active schedule
/// waits, pending inputs) and (b) open child tabs prior to landing (pausing landing up to the 2x
/// cap without deadlocking sibling child tabs, while skipping already-landed/closed/merging ones).
@MainActor
final class DoneWhenRetryXCTests: XCTestCase {
    private final class FixtureBackend: Backend {
        var prompts: [String] = []
        private var sink: ((BackendEvent) -> Void)?
        func isAvailable() -> Bool { true }
        func send(_ request: BackendRequest, workdir: String, onEvent: @escaping (BackendEvent) -> Void) {
            prompts.append(request.prompt)
            sink = onEvent
        }
        func cancel() { sink = nil }
        func reset() {}
        func finish(_ text: String) {
            let current = sink
            sink = nil
            current?(.textDelta(text))
            current?(.done)
        }
    }

    private var folder: URL!

    override func setUp() async throws {
        try await super.setUp()
        _ = try XCTUnwrap(CantripPaths.xctestHomeDirectory, "Never use the running host's storage")
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("donewhen-retry-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
        try await super.tearDown()
    }

    @discardableResult
    private func git(_ arguments: [String], in directory: URL) throws -> String {
        let result = try ProcessRunner.run("/usr/bin/git", ["-C", directory.path] + arguments, errorOutput: .merge, timeout: 30)
        XCTAssertTrue(result.succeeded, "git \(arguments.joined(separator: " ")): \(result.text)")
        return result.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func originLog(_ env: Env) throws -> String {
        let result = try ProcessRunner.run("/usr/bin/git", ["--git-dir=\(env.origin.path)", "log", "--format=%s", "main"], errorOutput: .merge, timeout: 30)
        XCTAssertTrue(result.succeeded, "git --git-dir origin log: \(result.text)")
        return result.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 12, line: UInt = #line, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { try? await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(condition(), "timed out waiting for \(what)", line: line)
    }

    @MainActor
    private struct Env {
        let manager: SessionManager
        let upcoming: HomeUpcoming
        let home: ChatSession
        let parent: ChatSession
        var backends: [UUID: FixtureBackend]
        let repo: URL
        let origin: URL

        var parentAgent: FixtureBackend { backends[parent.id]! }
        func current(_ handoffID: UUID) -> CantripHomeDelegation? {
            home.messages.flatMap(\.delegations).first { $0.id == handoffID }
        }
    }

    private func makeEnv() throws -> Env {
        let origin = folder.appendingPathComponent("origin.git")
        let repo = folder.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try git(["init", "-q", "--bare", "-b", "main", origin.path], in: folder)
        try git(["init", "-q", "-b", "main"], in: repo)
        try git(["config", "user.name", "Retry Fixture"], in: repo)
        try git(["config", "user.email", "retry@example.com"], in: repo)
        try git(["remote", "add", "origin", origin.path], in: repo)
        try "base\n".write(to: repo.appendingPathComponent("base.txt"), atomically: true, encoding: .utf8)
        try git(["add", "-A"], in: repo)
        try git(["commit", "-q", "-m", "Initial"], in: repo)
        try git(["push", "-q", "-u", "origin", "main"], in: repo)

        let settings = AppSettings.shared
        let saved = (settings.backend, settings.memoryEnabled, settings.voiceMode, settings.attachScreen, settings.childTabsAutoFork)
        (settings.backend, settings.memoryEnabled, settings.voiceMode, settings.attachScreen, settings.childTabsAutoFork) =
            (.copilot, false, false, false, false)
        NetworkMonitor.shared.setOnlineForTesting(true)

        var backends: [UUID: FixtureBackend] = [:]
        func makeSession(_ id: UUID, _ title: String? = nil, in dir: URL? = nil) throws -> ChatSession {
            let agent = FixtureBackend()
            backends[id] = agent
            let session = ChatSession(
                id: id, copilotBackend: agent,
                backendOverrides: Dictionary(uniqueKeysWithValues: BackendKind.allCases.map { ($0, agent as Backend) }),
                makeJournal: { _ in try RunJournal(sessionID: UUID()) }
            )
            session.messages = []
            session.workdir = (dir ?? repo).path
            if let title { try session.updateTab(name: title) }
            return session
        }

        let home = try makeSession(ChatSession.cantripHomeID)
        let manager = SessionManager(
            homeSession: home,
            familiarSession: try makeSession(ChatSession.familiarID),
            homeBackgroundSession: try makeSession(ChatSession.cantripHomeBackgroundID)
        )
        let parent = try makeSession(UUID(), "App")
        manager.sessions = [parent]
        let upcoming = HomeUpcoming()
        upcoming.store = UpcomingStore(url: folder.appendingPathComponent("upcoming-\(UUID().uuidString).json"))
        upcoming.start(manager: manager)
        manager.upcoming = upcoming
        parent.upcoming = upcoming
        home.upcoming = upcoming
        CantripHomeDelegations.shared.attach(manager: manager)
        let savedCheck = CantripHomeDoneWhen.check
        let savedPreMerge = ChildTabMerge.preMergeCheckEnabled
        ChildTabMerge.preMergeCheckEnabled = false

        addTeardownBlock { @MainActor in
            home.messages = []
            CantripHomeDelegations.shared.doneWhenRechecksRunning.removeAll()
            CantripHomeDelegations.shared.landingWaits.removeAll()
            CantripHomeDelegations.shared.landingProbes.removeAll()
            CantripHomeDoneWhen.check = savedCheck
            ChildTabMerge.preMergeCheckEnabled = savedPreMerge
            upcoming.stop()
            for wait in upcoming.registeredWaits { _ = try? upcoming.cancel("wait:\(wait.id.uuidString)") }
            for s in manager.sessions + [home] { s.cancel() }
            for id in Array(ChildTabStore.shared.records.keys) { ChildTabStore.shared.remove(id) }
            (settings.backend, settings.memoryEnabled, settings.voiceMode, settings.attachScreen, settings.childTabsAutoFork) = saved
        }
        return Env(manager: manager, upcoming: upcoming, home: home, parent: parent, backends: backends, repo: repo, origin: origin)
    }

    private func addChild(
        _ name: String, in env: inout Env, branch: String, file: String, content: String, prompt: String? = nil
    ) throws -> (session: ChatSession, agent: FixtureBackend, record: ChildTab, worktree: URL) {
        let id = UUID()
        let worktree = folder.appendingPathComponent("wt-\(name)-\(id.uuidString.prefix(6))")
        try git(["worktree", "add", "-q", "-b", branch, worktree.path, "origin/main"], in: env.repo)
        let agent = FixtureBackend()
        env.backends[id] = agent
        let session = ChatSession(
            id: id, copilotBackend: agent,
            backendOverrides: Dictionary(uniqueKeysWithValues: BackendKind.allCases.map { ($0, agent as Backend) }),
            makeJournal: { _ in try RunJournal(sessionID: UUID()) }
        )
        session.messages = []
        session.workdir = worktree.path
        session.upcoming = env.upcoming
        try session.updateTab(name: name)
        env.manager.sessions.append(session)
        var record = ChildTab(
            id: id, parentID: env.parent.id, queueItemID: UUID(), title: name, prompt: prompt ?? "Finish \(name)",
            parentTitle: env.parent.title, createdAt: Date(), updatedAt: Date()
        )
        record.repoRoot = env.repo.path
        record.worktree = worktree.path
        record.branch = branch
        record.remote = "origin"
        record.baseBranch = "main"
        record.baseCommit = try git(["rev-parse", "origin/main"], in: env.repo)
        ChildTabStore.shared.upsert(record)
        env.manager.childTabs.sessionOpened(session)
        try content.write(to: worktree.appendingPathComponent(file), atomically: true, encoding: .utf8)
        return (session, agent, record, worktree)
    }

    private func registerHandoff(in env: Env, tab: ChatSession, parentID: UUID? = nil, doneWhen: String, summary: String) throws -> CantripHomeDelegation {
        let prompt = try CantripHomeHandoffBrief(
            goal: summary, context: [], constraints: [], doneWhen: doneWhen, provedLater: []
        ).composed(origin: .home(request: nil))
        var handoff = CantripHomeDelegation(
            tabID: tab.id, tabTitle: tab.title, summary: summary, prompt: prompt,
            createdAt: Date(), anchorMessageID: nil
        )
        handoff.parentTabID = parentID
        handoff.parentTabTitle = parentID != nil ? env.parent.title : nil
        handoff.status = .running
        var card = ChatMessage(role: .assistant, text: "Handing off \(summary).")
        card.delegations = [handoff]
        env.home.messages.append(card)
        return handoff
    }

    // MARK: 1a — Busy and waiting parent tabs

    func testSendBackQueuesOnBusyParentTabAndUsesDisjointSpanForRetry() async throws {
        let env = try makeEnv()
        var gradedInputs: [CantripHomeDoneWhen.Input] = []
        var verdicts: [CantripHomeDoneWhen.Verdict] = [
            .init(met: false, missing: "Benchmark FPS is not quoted.", confidence: 0.9, issue: .missingEvidence),
            .init(met: true, evidence: ["Benchmark FPS: 60.0 FPS"]),
        ]
        CantripHomeDoneWhen.check = { input, _ in
            gradedInputs.append(input)
            return verdicts.removeFirst()
        }

        let handoff = try registerHandoff(
            in: env, tab: env.parent, doneWhen: "Quote the benchmark FPS.", summary: "Measure FPS"
        )
        env.parent.submitRemote(handoff.prompt, mode: .queue)
        await waitUntil("handoff turn starts") { env.parentAgent.prompts.count == 1 }
        // Queue an unrelated intervening prompt while the handoff is streaming.
        env.parent.submitRemote("Check disk usage", mode: .queue)
        XCTAssertEqual(env.parent.queued.count, 1)

        // Handoff finishes without quoting FPS -> parent immediately starts the intervening turn.
        env.parentAgent.finish("Ran the scene.\n\nOutcome: Finished scene run.")
        await waitUntil("intervening turn starts") { env.parentAgent.prompts.count == 2 }
        XCTAssertTrue(env.parent.isStreaming, "parent is busy with intervening work")

        // Done-when checks the finished handoff while parent is busy -> enqueues send-back instead of dropping.
        CantripHomeDelegations.shared.refresh()
        await waitUntil("send-back queued on busy parent") {
            env.current(handoff.id)?.doneWhenSendBacks == 1
                && env.current(handoff.id)?.doneWhenSendBackQueueItemID != nil
        }
        let queued = try XCTUnwrap(env.current(handoff.id))
        XCTAssertEqual(queued.status, .running, "must stay running instead of dropping to notMet")
        XCTAssertNil(queued.doneWhenState)
        XCTAssertTrue(env.parent.queued.contains { $0.id == queued.doneWhenSendBackQueueItemID })
        // Send-back must stay excluded from queue grouping.
        env.parent.submitRemote("Unrelated note", mode: .queue)
        XCTAssertFalse(
            env.parent.queueGroupingCandidates().contains { $0.id == queued.doneWhenSendBackQueueItemID },
            "Done-when send-back must never be grouped into unrelated queued messages"
        )
        env.parent.queued.removeAll { $0.text == "Unrelated note" }

        // Intervening turn finishes -> queued send-back runs next.
        env.parentAgent.finish("Disk free: 40 GiB.")
        await waitUntil("queued send-back turn starts") { env.parentAgent.prompts.count == 3 }
        XCTAssertTrue(env.parentAgent.prompts.last?.hasPrefix(CantripHomeDoneWhen.sendBackPrefix) == true)

        env.parentAgent.finish("Benchmark FPS: 60.0 FPS.\n\nOutcome: Benchmark FPS: 60.0 FPS.")
        await waitUntil("handoff confirmed met after queued send-back") {
            env.current(handoff.id)?.doneWhenState == .met
        }
        let final = try XCTUnwrap(env.current(handoff.id))
        XCTAssertEqual(final.status, .completed)
        XCTAssertEqual(final.doneWhenSendBacks, 1)
        XCTAssertNil(final.doneWhenSendBackQueueItemID)
        XCTAssertEqual(gradedInputs.count, 2)
        let secondReplies = gradedInputs[1].replies.joined(separator: "\n")
        XCTAssertTrue(secondReplies.contains("Ran the scene."), "keeps original handoff reply")
        XCTAssertTrue(secondReplies.contains("Benchmark FPS: 60.0 FPS."), "includes queued send-back reply")
        XCTAssertFalse(secondReplies.contains("Disk free: 40 GiB."), "excludes intervening unrelated turn")
        print("RETRY_BUSY_PARENT: sendBacks=\(final.doneWhenSendBacks ?? 0) state=\(final.doneWhenState?.rawValue ?? "nil") excludesIntervening=\(!secondReplies.contains("Disk free: 40 GiB."))")
    }

    func testSendBackQueuesOnParentWithActiveWaitAndPendingInputAndRespectsCapAndRepeatGuard() async throws {
        let env = try makeEnv()
        var verdicts: [CantripHomeDoneWhen.Verdict] = [
            .init(met: false, missing: "Missing p95 latency.", confidence: 0.9, issue: .missingEvidence),
            .init(met: false, missing: "Missing memory peak.", confidence: 0.9, issue: .missingEvidence),
            .init(met: false, missing: "Missing final summary.", confidence: 0.9, issue: .missingEvidence),
        ]
        CantripHomeDoneWhen.check = { _, _ in verdicts.removeFirst() }

        // 1) Active schedule wait holding the queue (started on the tab from an earlier run,
        //    so the handoff's own run finishes while hasQueueHoldingActiveWaits is still true).
        let sleeper = Process()
        sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleeper.arguments = ["600"]
        try sleeper.run()
        addTeardownBlock { if sleeper.isRunning { sleeper.terminate() } }
        var wait = RegisteredWait(
            title: "Waits for nightly slot", pid: sleeper.processIdentifier,
            processStart: try XCTUnwrap(HomeUpcoming.processStart(sleeper.processIdentifier))
        )
        wait.tabID = env.parent.id
        wait.createdAt = Date(timeIntervalSinceNow: -120)
        let registered = try env.upcoming.addWait(wait)
        XCTAssertTrue(env.parent.hasQueueHoldingActiveWaits)

        let handoff = try registerHandoff(
            in: env, tab: env.parent, doneWhen: "Quote p95 latency and memory peak.", summary: "Profile run"
        )
        // Start handoff directly as an existing finished turn while active wait still holds the queue.
        let runID = UUID()
        var userMsg = ChatMessage(role: .user, text: handoff.prompt, runID: runID)
        userMsg.threadID = userMsg.id
        var assistantMsg = ChatMessage(role: .assistant, text: "Profile finished.\n\nOutcome: Done.", runID: runID)
        assistantMsg.threadID = userMsg.id
        env.parent.messages = [userMsg, assistantMsg]
        CantripHomeDelegations.shared.update(handoff.id) { $0.tabMessageID = userMsg.id }
        CantripHomeDelegations.shared.refresh()

        await waitUntil("send-back 1 queued while active wait holds queue") {
            env.current(handoff.id)?.doneWhenSendBacks == 1
                && env.current(handoff.id)?.doneWhenSendBackQueueItemID != nil
        }
        XCTAssertEqual(env.current(handoff.id)?.status, .running)
        XCTAssertEqual(env.parent.queued.count, 1)

        // End the active wait -> queued send-back 1 runs.
        _ = try env.upcoming.cancel("wait:\(registered.id.uuidString)")
        sleeper.terminate()
        sleeper.waitUntilExit()
        env.upcoming.tick()
        env.parent.drainQueue()
        await waitUntil("send-back 1 runs after wait ends") { env.parentAgent.prompts.count == 1 }

        // 2) While parent also has a pending input request, send-back 2 queues instead of dropping.
        env.parent.pendingInputs = [
            InputRequestSnapshot(id: UUID(), kind: .question, source: "App", title: "Confirm?", detail: "", choices: ["Yes"], expiresAt: 0)
        ]
        env.parentAgent.finish("p95 latency is 12 ms.\n\nOutcome: p95 12 ms.")
        CantripHomeDelegations.shared.refresh()
        await waitUntil("send-back 2 queued while pending input present") {
            env.current(handoff.id)?.doneWhenSendBacks == 2
                && env.current(handoff.id)?.doneWhenSendBackQueueItemID != nil
        }
        XCTAssertEqual(env.current(handoff.id)?.status, .running)

        // Clear pending input -> send-back 2 runs; 3rd miss hits maximumSendBacks = 2 and settles notMet.
        env.parent.pendingInputs = []
        env.parent.drainQueue()
        await waitUntil("send-back 2 runs") { env.parentAgent.prompts.count == 2 }
        env.parentAgent.finish("Memory peak is 512 MiB.")
        CantripHomeDelegations.shared.refresh()
        await waitUntil("3rd miss caps at maximumSendBacks=2 and settles notMet") {
            env.current(handoff.id)?.doneWhenState == .notMet
        }
        let capped = try XCTUnwrap(env.current(handoff.id))
        XCTAssertEqual(capped.doneWhenSendBacks, CantripHomeDoneWhen.maximumSendBacks)
        XCTAssertEqual(env.parentAgent.prompts.count, 2, "never exceeds 2 retries")

        // 3) Repeated-missing guard: identical missing string on attempt 2 settles notMet after 1 send-back.
        let repeatMissing = "Missing exact test log."
        CantripHomeDoneWhen.check = { _, _ in
            .init(met: false, missing: repeatMissing, confidence: 0.9, issue: .missingEvidence)
        }
        let repeatedHandoff = try registerHandoff(
            in: env, tab: env.parent, doneWhen: "Quote test log.", summary: "Run tests"
        )
        env.parent.submitRemote(repeatedHandoff.prompt, mode: .queue)
        await waitUntil("repeat handoff starts") { env.parentAgent.prompts.count == 3 }
        env.parentAgent.finish("Tests look fine.")
        CantripHomeDelegations.shared.refresh()
        await waitUntil("repeat handoff send-back 1") { env.parentAgent.prompts.count == 4 }
        env.parentAgent.finish("Still no log.")
        CantripHomeDelegations.shared.refresh()
        await waitUntil("repeat guard stops after 1 send-back") {
            env.current(repeatedHandoff.id)?.doneWhenState == .notMet
        }
        XCTAssertEqual(env.current(repeatedHandoff.id)?.doneWhenSendBacks, 1)
        print("RETRY_WAIT_AND_CAP: activeWaitQueued=true pendingInputQueued=true cap=\(capped.doneWhenSendBacks ?? 0) repeatStoppedAt=\(env.current(repeatedHandoff.id)?.doneWhenSendBacks ?? 0)")
    }

    // MARK: 1b — Open child tabs prior to landing (and sibling non-deadlock)

    func testChildTabPausesLandingForPreMergeSendBackUpToCapAndDoesNotDeadlockSibling() async throws {
        var env = try makeEnv()
        let promptA = try CantripHomeHandoffBrief(
            goal: "Fix alpha", context: [], constraints: [],
            doneWhen: "1) Unit test output and regression count are quoted.\n2) Commit is on origin/main.",
            provedLater: []
        ).composed(origin: .home(request: nil))
        let childA = try addChild("Child A", in: &env, branch: "cantrip/child/a", file: "alpha.txt", content: "a1\n", prompt: promptA)
        let childB = try addChild("Child B", in: &env, branch: "cantrip/child/b", file: "beta.txt", content: "b1\n")

        var gradedA: [CantripHomeDoneWhen.Input] = []
        var verdictsA: [CantripHomeDoneWhen.Verdict] = [
            .init(met: false, missing: "Unit test output is not quoted.", confidence: 0.9, issue: .missingEvidence),
            .init(met: false, missing: "Regression count is not quoted.", confidence: 0.9, issue: .missingEvidence),
            // Pre-merge pass once proof arrives:
            .init(met: true, evidence: ["TestCase passed (2/2)"]),
            // Post-landing final check once Cantrip pushes Child A to origin/main:
            .init(met: true, evidence: ["TestCase passed (2/2)", "is on origin/main now"]),
        ]
        CantripHomeDoneWhen.check = { input, _ in
            gradedA.append(input)
            return verdictsA.removeFirst()
        }

        let handoffA = try registerHandoff(
            in: env, tab: childA.session, parentID: env.parent.id,
            doneWhen: "1) Unit test output and regression count are quoted.\n2) Commit is on origin/main.",
            summary: "Fix alpha"
        )
        // Start Child A and Child B.
        childA.session.submitRemote(handoffA.prompt, mode: .queue)
        await waitUntil("Child A starts") { childA.agent.prompts.count == 1 }
        try git(["add", "-A"], in: childA.worktree)
        try git(["commit", "-q", "-m", "Commit A"], in: childA.worktree)

        childB.session.submitRemote("Add beta file.", mode: .queue)
        await waitUntil("Child B starts") { childB.agent.prompts.count == 1 }
        try git(["add", "-A"], in: childB.worktree)
        try git(["commit", "-q", "-m", "Commit B"], in: childB.worktree)

        // Child A finishes without quoting test output -> pauses landing and sends back attempt 1.
        childA.agent.finish("Committed alpha fix.\n\nOutcome: Fixed alpha.")
        await waitUntil("Child A pre-merge send-back 1") { childA.agent.prompts.count == 2 }
        XCTAssertTrue(env.manager.sessions.contains { $0.id == childA.session.id }, "Child A stays open before landing")
        XCTAssertEqual(env.current(handoffA.id)?.doneWhenSendBacks, 1)
        XCTAssertTrue(gradedA[0].replies.last?.contains("pre-merge check on open child tab") == true)
        XCTAssertFalse(try originLog(env).contains("Commit A"), "Child A has not landed yet")

        // While Child A is paused for pre-merge send-back, sibling Child B finishes and MUST land without deadlocking!
        childB.agent.finish("Committed beta file.\n\nOutcome: Added beta.")
        await waitUntil("Sibling Child B merges and lands without waiting on Child A") {
            ChildTabStore.shared.record(childB.session.id)?.state == .merged
        }
        XCTAssertTrue(try originLog(env).contains("Commit B"), "Child B reached origin/main")
        XCTAssertTrue(env.manager.sessions.contains { $0.id == childA.session.id }, "Child A is still open in its retry")

        // Child A finishes send-back 1 with a different gap -> send-back 2 (still paused before landing).
        childA.agent.finish("TestCase passed.\n\nOutcome: TestCase passed.")
        await waitUntil("Child A pre-merge send-back 2") { childA.agent.prompts.count == 3 }
        XCTAssertEqual(env.current(handoffA.id)?.doneWhenSendBacks, 2)
        XCTAssertFalse(try originLog(env).contains("Commit A"))

        // Child A quotes the full proof -> pre-merge check passes -> Child A unpauses, lands on origin/main,
        // closes, and final post-landing check confirms .met!
        childA.agent.finish("TestCase passed (2/2).\n\nOutcome: TestCase passed (2/2).")
        await waitUntil("Child A merges after pre-merge pass") {
            ChildTabStore.shared.record(childA.session.id)?.state == .merged
        }
        XCTAssertTrue(try originLog(env).contains("Commit A"), "Child A landed after retry")
        let landedCommitA = try XCTUnwrap(ChildTabStore.shared.record(childA.session.id)?.mergeCommit)
        CantripHomeDelegations.shared.refresh()
        await waitUntil("Handoff A confirmed met post-landing") {
            env.current(handoffA.id)?.doneWhenState == .met
        }
        let doneA = try XCTUnwrap(env.current(handoffA.id))
        XCTAssertEqual(doneA.doneWhenSendBacks, 2)
        XCTAssertEqual(doneA.doneWhenLanded, landedCommitA)
        print("RETRY_CHILD_PREMERGE: sendBacks=\(doneA.doneWhenSendBacks ?? 0) siblingLandedFirst=true childALanded=true state=\(doneA.doneWhenState?.rawValue ?? "nil")")
    }

    func testAlreadyLandedClosedDiscardedOrMergingChildTabSkipsSendBackAndCapStillMerges() async throws {
        var env = try makeEnv()
        let delegations = CantripHomeDelegations.shared
        let promptS = try CantripHomeHandoffBrief(
            goal: "Settled check", context: [], constraints: [],
            doneWhen: "Quote verification output.", provedLater: []
        ).composed(origin: .home(request: nil))
        let child = try addChild("Settled", in: &env, branch: "cantrip/child/settled", file: "s.txt", content: "s1\n", prompt: promptS)
        let handoff = try registerHandoff(
            in: env, tab: child.session, parentID: env.parent.id,
            doneWhen: "Quote verification output.", summary: "Settled check"
        )

        // Open `.finished` child accepts send-backs prior to landing; closed/settled/merging states reject.
        var record = try XCTUnwrap(ChildTabStore.shared.record(child.session.id))
        record.state = .finished
        ChildTabStore.shared.upsert(record)
        XCTAssertTrue(delegations.canSendBack(to: handoff, target: child.session))

        for blockedState: ChildTab.State in [.merged, .discarded, .noChanges, .merging] {
            record.state = blockedState
            ChildTabStore.shared.upsert(record)
            XCTAssertFalse(delegations.canSendBack(to: handoff, target: child.session), "must skip send-back when child is \(blockedState)")
        }
        record.state = .finished
        ChildTabStore.shared.upsert(record)
        env.manager.childTabs.mergingChild = child.session.id
        XCTAssertFalse(delegations.canSendBack(to: handoff, target: child.session), "must skip send-back while actively merging")
        env.manager.childTabs.mergingChild = nil
        env.manager.childTabs.landingLine.active.append(child.session.id)
        XCTAssertFalse(delegations.canSendBack(to: handoff, target: child.session), "must skip send-back while on active landing line")
        env.manager.childTabs.landingLine.active.removeAll { $0 == child.session.id }

        // Cap check on an open child: 3 distinct misses -> caps at 2 send-backs, settles notMet, and still merges commits.
        var misses = ["Missing check 1.", "Missing check 2.", "Missing check 3."]
        CantripHomeDoneWhen.check = { _, _ in
            .init(met: false, missing: misses.removeFirst(), confidence: 0.9, issue: .missingEvidence)
        }
        child.session.submitRemote(handoff.prompt, mode: .queue)
        await waitUntil("child starts") { child.agent.prompts.count == 1 }
        try git(["add", "-A"], in: child.worktree)
        try git(["commit", "-q", "-m", "Settled commit"], in: child.worktree)
        child.agent.finish("Done without check 1.")
        await waitUntil("child retry 1") { child.agent.prompts.count == 2 }
        child.agent.finish("Still missing check 2.")
        await waitUntil("child retry 2") { child.agent.prompts.count == 3 }
        child.agent.finish("Still missing check 3.")
        await waitUntil("child settles notMet at cap=2 and unpauses landing") {
            env.current(handoff.id)?.doneWhenState == .notMet
                && ChildTabStore.shared.record(child.session.id)?.state == .merged
        }
        XCTAssertEqual(env.current(handoff.id)?.doneWhenSendBacks, CantripHomeDoneWhen.maximumSendBacks)
        XCTAssertEqual(child.agent.prompts.count, 3, "1 initial turn + 2 send-backs max")
        print("RETRY_CHILD_GUARDS: skippedStates=merged,discarded,noChanges,merging,landingLine cap=\(env.current(handoff.id)?.doneWhenSendBacks ?? 0) mergedAfterCap=true")
    }
}
