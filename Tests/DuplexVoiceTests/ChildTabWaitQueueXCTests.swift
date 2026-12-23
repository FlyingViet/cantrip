import Foundation
import XCTest
@testable import Cantrip

/// A tab parked on a `cantrip schedule wait`: independent Home handoffs start in child tabs as
/// `ChildTabCapacity` allows, while handoffs marked `dependsOn` that wait (and the user's own
/// queued messages, or work touching dirty files in the parent checkout) stay queued.
final class ChildTabWaitQueueXCTests: XCTestCase {
    private var tempRoot: URL!

    private final class FixtureBackend: Backend {
        var prompts: [String] = []
        var sink: ((BackendEvent) -> Void)?

        func send(_ request: BackendRequest, workdir: String, onEvent: @escaping (BackendEvent) -> Void) {
            prompts.append(request.prompt)
            sink = onEvent
        }
        var takesInput = false
        var injected: [String] = []
        var cancelled = 0
        var supportsMidTurnInjection: Bool { takesInput && sink != nil }
        func injectMidTurn(_ prompt: String, completion: @escaping (MidTurnDelivery) -> Void) {
            injected.append(prompt)
            completion(.accepted(messageID: nil))
        }
        func cancel() { cancelled += 1 }
        func reset() {}
        func finish(_ text: String) {
            let current = sink
            sink = nil
            current?(.textDelta(text))
            current?(.done)
        }
    }

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("cantrip-wait-queue-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempRoot { try? FileManager.default.removeItem(at: tempRoot) }
    }

    @discardableResult
    private func git(_ arguments: [String], in directory: URL, file: StaticString = #filePath, line: UInt = #line) throws -> String {
        let result = try ProcessRunner.run("/usr/bin/git", ["-C", directory.path] + arguments, errorOutput: .merge, timeout: 30)
        XCTAssertTrue(result.succeeded, "git \(arguments.joined(separator: " ")): \(result.text)", file: file, line: line)
        return result.text
    }

    @MainActor
    private func waitUntil(_ what: String, timeout: TimeInterval = 20, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(condition(), "timed out waiting for \(what)")
    }

    /// Done-when (2): a tab parked on a waiter lets an independent queued handoff start as a child
    /// tab while a handoff marked `dependsOn` that waiter stays queued (with the wait named on its
    /// row), and respects `ChildTabCapacity` and the user's own queued messages.
    @MainActor
    func testIndependentHandoffStartsAsChildTabWhileDependsOnWaitStaysQueued() async throws {
        let settings = AppSettings.shared
        let savedSettings = (
            settings.backend, settings.memoryEnabled, settings.voiceMode, settings.attachScreen,
            settings.childTabsAutoFork, settings.childTabsPerParentLimit, settings.childTabsOverallLimit,
            settings.copilotPath, settings.claudePath, settings.codexPath, ChatSession.queueGroupingDelay
        )
        // Stub router CLIs so queue planning never calls a real external CLI in tests.
        let stubRouter = tempRoot.appendingPathComponent("router-stub.sh")
        try "#!/bin/sh\nexit 9\n".write(to: stubRouter, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stubRouter.path)
        settings.backend = .copilot
        settings.memoryEnabled = false
        settings.voiceMode = false
        settings.attachScreen = false
        settings.childTabsAutoFork = true
        settings.childTabsPerParentLimit = 2
        settings.childTabsOverallLimit = 6
        settings.copilotPath = stubRouter.path
        settings.claudePath = stubRouter.path
        settings.codexPath = stubRouter.path
        ChatSession.queueGroupingDelay = 20_000_000

        let repo = tempRoot.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try git(["init", "-q", "-b", "main"], in: repo)
        try git(["config", "user.name", "Wait Queue Test"], in: repo)
        try git(["config", "user.email", "wait-queue@example.com"], in: repo)
        try "initial\n".write(to: repo.appendingPathComponent("app.txt"), atomically: true, encoding: .utf8)
        try "clean\n".write(to: repo.appendingPathComponent("dirty.swift"), atomically: true, encoding: .utf8)
        try git(["add", "-A"], in: repo)
        try git(["commit", "-q", "-m", "Start"], in: repo)

        let savedContext = ChatSession.tabContextProvider
        let savedClaim = ChatSession.queuedItemClaimedElsewhere
        let savedChildRecords = ChildTabStore.shared.records

        func makeTestSession(id: UUID = UUID(), backend: FixtureBackend = FixtureBackend()) -> ChatSession {
            let overrides = Dictionary(uniqueKeysWithValues: BackendKind.allCases.map { ($0, backend as Backend) })
            let session = ChatSession(
                id: id,
                copilotBackend: backend,
                backendOverrides: overrides,
                makeJournal: { _ in try RunJournal(sessionID: UUID()) }
            )
            session.messages = []
            return session
        }

        let home = makeTestSession(id: ChatSession.cantripHomeID)
        let familiar = makeTestSession(id: ChatSession.familiarID)
        let bg = makeTestSession(id: ChatSession.cantripHomeBackgroundID)
        let parentBackend = FixtureBackend()
        let parent = makeTestSession(backend: parentBackend)
        parent.workdir = repo.path
        try parent.updateTab(name: "Cantrip")

        let manager = SessionManager(homeSession: home, familiarSession: familiar, homeBackgroundSession: bg)
        let coordinator: ChildTabCoordinator = manager.childTabs
        var childBackends: [UUID: FixtureBackend] = [:]
        coordinator.worktreesRoot = tempRoot.appendingPathComponent("worktrees", isDirectory: true)
        coordinator.sampleResources = { _ in .idle }
        coordinator.makeSession = { id in
            let backend = FixtureBackend()
            childBackends[id] = backend
            let child = makeTestSession(id: id, backend: backend)
            return child
        }

        let upcoming = HomeUpcoming()
        upcoming.store = UpcomingStore(url: tempRoot.appendingPathComponent("upcoming.json"))
        manager.upcoming = upcoming
        parent.upcoming = upcoming
        manager.sessions = [parent]
        manager.select(parent.id)
        let delegations = CantripHomeDelegations.shared
        delegations.attach(manager: manager)

        defer {
            for session in manager.sessions { session.cancel() }
            home.messages = []
            home.persistTranscript()
            home.cancel()
            familiar.cancel()
            bg.cancel()
            for id in Set(ChildTabStore.shared.records.keys).subtracting(savedChildRecords.keys) {
                if let rec = ChildTabStore.shared.record(id), let r = rec.repoRoot {
                    ChildTabGit.cleanup(repo: r, worktree: rec.worktree, branch: rec.branch, force: true)
                }
                ChildTabStore.shared.remove(id)
            }
            ChatSession.tabContextProvider = savedContext
            ChatSession.queuedItemClaimedElsewhere = savedClaim
            (
                settings.backend, settings.memoryEnabled, settings.voiceMode, settings.attachScreen,
                settings.childTabsAutoFork, settings.childTabsPerParentLimit, settings.childTabsOverallLimit,
                settings.copilotPath, settings.claudePath, settings.codexPath, ChatSession.queueGroupingDelay
            ) = savedSettings
        }

        // Park the parent tab on a running waiter (`!parent.isStreaming`, `parent.isWaitingOnActiveWait`).
        var activeWait = RegisteredWait(
            title: "Keeps a day of main-thread measurements from the new host",
            pid: getpid(),
            processStart: try XCTUnwrap(HomeUpcoming.processStart(getpid()))
        )
        activeWait.tabID = parent.id
        activeWait.until = Date().addingTimeInterval(2 * 86_400)
        let savedWait = try upcoming.addWait(activeWait)
        let waitTag = "wait:\(savedWait.id.uuidString.prefix(8))"
        XCTAssertFalse(parent.isStreaming)
        XCTAssertTrue(parent.isWaitingOnActiveWait)
        XCTAssertEqual(parent.queueHoldingActiveWaits.map(\.id), [savedWait.id])

        func dispatchHandoff(_ goal: String, dependsOn: String? = nil) throws -> CantripHomeDelegation {
            let prompt = try CantripHomeHandoffBrief(
                goal: goal, context: [], constraints: [], doneWhen: "Tests pass.", dependsOn: dependsOn
            ).composed(origin: .home(request: nil))
            let delegation = try delegations.dispatch(.init(tabID: parent.id, summary: goal, prompt: prompt))
            var reply = ChatMessage(role: .assistant, text: "Handing to Cantrip.")
            reply.delegations = [delegation]
            home.messages.append(reply)
            return delegation
        }
        func childRecord(for delegation: CantripHomeDelegation) -> ChildTab? {
            ChildTabStore.shared.children(of: parent.id).first { $0.prompt == delegation.prompt }
        }
        func current(_ delegation: CantripHomeDelegation) -> CantripHomeDelegation? {
            home.messages.flatMap(\.delegations).first { $0.id == delegation.id }
        }

        // 1. Queue a handoff that depends on the waiter, an independent handoff, and a manual user message.
        let dependent = try dispatchHandoff("Rank main-thread callers from the measurement", dependsOn: waitTag)
        let independent = try dispatchHandoff("Fix red CI static-prefix test")
        parent.submitRemote("User manual follow-up after measurement", mode: .queue)
        let userQueued = try XCTUnwrap(parent.queued.last { $0.text == "User manual follow-up after measurement" })

        await waitUntil("independent handoff auto-forks into a child tab") {
            childRecord(for: independent) != nil
        }
        let forked = try XCTUnwrap(childRecord(for: independent))
        await waitUntil("child tab receives its prompt") {
            childBackends[forked.id]?.prompts.count == 1
        }
        delegations.refresh()

        // The independent handoff started in its own child tab with a git worktree; the parent never started a turn.
        XCTAssertEqual(parentBackend.prompts.count, 0, "parent stays parked on its waiter")
        XCTAssertEqual(forked.autoStarted, true)
        XCTAssertEqual(forked.state, .working)
        XCTAssertNotNil(forked.branch)
        XCTAssertNotNil(forked.worktree)
        XCTAssertFalse(parent.queued.contains { $0.text == independent.prompt })
        XCTAssertEqual(current(independent)?.isInChildTab, true)
        XCTAssertEqual(current(independent)?.tabID, forked.id)

        // The handoff marked `dependsOn` that waiter stays queued, naming the wait; so does the user's message.
        let dependentQueued = try XCTUnwrap(parent.queued.first { $0.text == dependent.prompt })
        let dependentPlan = try XCTUnwrap(parent.queuePlans[dependentQueued.id])
        XCTAssertNil(childRecord(for: dependent), "dependsOn handoff must stay queued behind the wait")
        XCTAssertEqual(dependentPlan.kind, .queue)
        XCTAssertTrue(dependentPlan.reason.contains("Keeps a day of main-thread measurements"), dependentPlan.reason)
        XCTAssertTrue(dependentPlan.reason.contains("dependsOn"), dependentPlan.reason)
        XCTAssertEqual(current(dependent)?.isInChildTab, false)
        XCTAssertEqual(current(dependent)?.status, .queued)
        XCTAssertTrue(parent.queued.contains { $0.id == userQueued.id }, "explicit user Queue stays queued")

        print("""

        --- wait-parked queue check ---
        wait: \(waitTag) “\(savedWait.title)”
        independent handoff: started in child tab \(forked.id.uuidString.prefix(8)) on \(forked.branch ?? "?") (autoStarted=\(forked.autoStarted == true))
        dependsOn handoff: stayed queued (#1), reason: \(dependentPlan.reason)
        parent prompts sent: \(parentBackend.prompts.count)
        """)

        // 2. Even when the planner already rated an independent handoff `.queue` ("Runs after the current task"
        // because the tab's current task is its wait), `planQueueOfWaitingParent` promotes it to a child tab.
        let second = try dispatchHandoff("Add checkpoint telemetry counters")
        await waitUntil("second independent handoff starts (2 of 2 per-parent limit)") {
            childRecord(for: second) != nil
        }
        let secondChild = try XCTUnwrap(childRecord(for: second))
        XCTAssertEqual(secondChild.state, .working)

        // 3. Capacity boundary (perParentLimit = 2 here): a third independent handoff stays queued until a child finishes.
        let third = try dispatchHandoff("Document cluster standby topology")
        let thirdQueued = try XCTUnwrap(parent.queued.first { $0.text == third.prompt })
        await waitUntil("third handoff notes it waits for capacity") {
            parent.queuePlans[thirdQueued.id]?.autoFork == .waiting
        }
        XCTAssertNil(childRecord(for: third), "capacity limit keeps the third handoff queued")
        XCTAssertTrue(parent.queuePlans[thirdQueued.id]?.reason.contains("2 of 2 running for this tab") == true,
                      parent.queuePlans[thirdQueued.id]?.reason ?? "")

        // One child finishes (discarded here): the wait-parked parent wakes up and forks the waiting third handoff.
        try coordinator.perform("discard", childID: secondChild.id)
        await waitUntil("freed capacity starts the waiting independent handoff") {
            childRecord(for: third) != nil
        }
        XCTAssertNotNil(childRecord(for: third))
        XCTAssertTrue(parent.queued.contains { $0.id == dependentQueued.id }, "dependsOn handoff still waits for the waiter")

        // 4. Dirty-file overlap boundary: an independent handoff naming an uncommitted file in the parent checkout stays queued.
        try coordinator.perform("discard", childID: try XCTUnwrap(childRecord(for: third)).id)
        try "dirty edit\n".write(to: repo.appendingPathComponent("dirty.swift"), atomically: true, encoding: .utf8)
        let clashing = try dispatchHandoff("Clean up warnings in dirty.swift")
        let clashingQueued = try XCTUnwrap(parent.queued.first { $0.text == clashing.prompt })
        await waitUntil("dirty-file overlap stays queued") {
            parent.queuePlans[clashingQueued.id]?.reason.contains("dirty.swift") == true
        }
        XCTAssertNil(childRecord(for: clashing))
        XCTAssertEqual(parent.queuePlans[clashingQueued.id]?.kind, .queue)
    }

    @MainActor
    func testPlannerAfterCurrentTaskBecomesForkOnlyOnWaitParkedParent() throws {
        let waitA = RegisteredWait(title: "Main-thread measurement", pid: getpid(),
                                   processStart: try XCTUnwrap(HomeUpcoming.processStart(getpid())))
        let dependentText = "Goal: Rank results\n\nDepends on: wait:\(waitA.id.uuidString.prefix(8))"
        XCTAssertEqual(
            ChildTabCoordinator.dependsOnWaitReason(dependentText, waits: [waitA]),
            "Waits for “Main-thread measurement” to end: its handoff depends on that wait (dependsOn)"
        )
        let otherDependent = "Goal: Follow-up\n\nDepends on: earlier refactor"
        XCTAssertEqual(
            ChildTabCoordinator.dependsOnWaitReason(otherDependent, waits: [waitA]),
            "Runs in order when this tab's wait ends (“Main-thread measurement”): its handoff depends on other work here (dependsOn)"
        )
        XCTAssertEqual(ChildTabCoordinator.handoffTitle("(Handed off by Cantrip Home.)\n\nGoal: Fix red CI test\n"), "Fix red CI test")

        // A planner verdict of `.queue` ("Runs after the current task") becomes `.fork` on a wait-parked
        // parent for an independent handoff, while `.wait` ("Waits: deploys run one at a time") stays `.wait`.
        let upcoming = HomeUpcoming()
        upcoming.store = UpcomingStore(url: tempRoot.appendingPathComponent("upcoming-unit.json"))
        let backend = FixtureBackend()
        let parent = ChatSession(copilotBackend: backend, makeJournal: { _ in try RunJournal(sessionID: UUID()) })
        parent.upcoming = upcoming
        defer { parent.cancel() }
        var ownedWait = waitA
        ownedWait.tabID = parent.id
        _ = try upcoming.addWait(ownedWait)

        let independentPrompt = try CantripHomeHandoffBrief(goal: "Fix prompt-prefix test", doneWhen: "Tests pass.")
            .composed(origin: .home(request: nil))
        let deployPrompt = try CantripHomeHandoffBrief(goal: "Deploy production service", doneWhen: "Live.")
            .composed(origin: .home(request: nil))
        let itemA = QueuedPrompt(text: independentPrompt, includesAmbientContext: false)
        let itemB = QueuedPrompt(text: deployPrompt, includesAmbientContext: false)
        parent.queued = [itemA, itemB]
        parent.queuePlans = [
            itemA.id: QueuePlan(kind: .queue, reason: "Runs after the current task", title: "Fix prefix", repo: nil, touches: ["Tests/Prefix.swift"]),
            itemB.id: QueuePlan(kind: .wait, reason: "Waits: deploys run one at a time", title: "Deploy service", repo: nil, touches: []),
        ]
        let manager = SessionManager()
        let coordinator = ChildTabCoordinator(manager: manager, store: ChildTabStore(url: tempRoot.appendingPathComponent("child-unit.json")))
        coordinator.planQueueOfWaitingParent(parent)
        XCTAssertEqual(parent.queuePlans[itemA.id]?.kind, .fork)
        XCTAssertEqual(parent.queuePlans[itemA.id]?.reason, ChildTabCoordinator.independentOfWaitReason)
        XCTAssertEqual(parent.queuePlans[itemB.id]?.kind, .wait, "exclusive deploy wait stays .wait")
    }

    /// A tab whose waits follow each other for hours: its turn never ends, so its queue never runs
    /// by itself. What doesn't depend on a running wait goes in once it has waited half an hour;
    /// what does stays held. (Bound: `ChatSession.waitHoldLimit`, checked every 15 s.)
    @MainActor
    func testBackToBackWaitsHoldIndependentWorkNoLongerThanTheLimit() async throws {
        let setup = try holdSetup()
        defer { setup.restore() }
        let (manager, upcoming, tab, backend) = (setup.manager, setup.upcoming, setup.tab, setup.backend)
        tab.submitRemote("Run the overnight benchmarks", mode: .queue)
        await waitUntil("the turn starts") { backend.prompts.count == 1 && tab.isStreaming }

        // One wait ends (its notice joins the turn), the next is already running.
        let first = try addWait("Waits for benchmark one to finish", to: tab, upcoming)
        let independent = try queueHandoff("Fix the red parser test", in: tab, minutesAgo: 29)
        let onEnded = try queueHandoff("Rank the first results", dependsOn: "the wait “\(first.title)”", in: tab, minutesAgo: 300)
        let second = try addWait("Waits for benchmark two to finish", to: tab, upcoming)
        let onRunning = try queueHandoff("Rank the second results", dependsOn: "wait:\(second.id.uuidString.prefix(8))", in: tab, minutesAgo: 300)
        let onOther = try queueHandoff("Publish it", dependsOn: "the parser rewrite in this tab", in: tab, minutesAgo: 300)
        tab.queued.append(QueuedPrompt(text: "And then clean up", includesAmbientContext: false, queuedAt: Date().addingTimeInterval(-300 * 60)))
        _ = try upcoming.cancel("wait:\(first.id.uuidString)")

        upcoming.tick()
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(backend.injected.count, 0, "29 minutes: still within the limit")

        // Two minutes later the independent handoff is past it. The benchmark isn't interrupted.
        upcoming.now = { Date().addingTimeInterval(2 * 60) }
        upcoming.tick()
        await waitUntil("the independent handoff joins the running turn", timeout: 5) { backend.injected.count == 1 }
        XCTAssertTrue(backend.injected.first?.contains(independent.text) == true)
        XCTAssertTrue(backend.injected.first?.contains(second.title) == true, "it names the wait to leave running")
        XCTAssertTrue(tab.isStreaming)
        XCTAssertEqual(backend.prompts.count, 1, "the running turn went on")
        XCTAssertEqual(backend.cancelled, 0)

        await waitUntil("that delivery is recorded", timeout: 5) { tab.pendingInjections.isEmpty }

        // The handoff whose wait ended counts from that end; the others stay however long it takes.
        upcoming.now = { Date().addingTimeInterval(31 * 60) }
        upcoming.tick()
        await waitUntil("the handoff whose wait ended joins the turn", timeout: 5) { backend.injected.count == 2 }
        XCTAssertTrue(backend.injected.last?.contains(onEnded.text) == true)
        for hours in 1...6 {
            upcoming.now = { Date().addingTimeInterval(Double(hours) * 3_600) }
            upcoming.tick()
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(backend.injected.count, 2)
        XCTAssertEqual(tab.queued.map(\.id).prefix(2), [onRunning.id, onOther.id])
        XCTAssertEqual(tab.queued.last?.text, "And then clean up", "the user's own message still means after this")
        XCTAssertEqual(manager.sessions.count, 1)
    }

    /// The same tab between turns: parked on a wait, with a queue that would only move once it ends.
    @MainActor
    func testAParkedTabStartsIndependentWorkAtTheLimitAndKeepsDependentWork() async throws {
        let setup = try holdSetup()
        defer { setup.restore() }
        let (upcoming, tab, backend) = (setup.upcoming, setup.tab, setup.backend)
        let wait = try addWait("Waits for the nightly benchmark", to: tab, upcoming)
        let dependent = try queueHandoff("Rank the results", dependsOn: "wait:\(wait.id.uuidString.prefix(8))", in: tab, minutesAgo: 300)
        let independent = try queueHandoff("Fix the red parser test", in: tab, minutesAgo: 31)
        upcoming.tick()
        await waitUntil("the independent handoff starts", timeout: 5) { backend.prompts.count == 1 }
        XCTAssertTrue(backend.prompts.first?.contains(independent.text) == true)
        XCTAssertTrue(backend.prompts.first?.contains(wait.title) == true, "it names the wait to leave running")
        XCTAssertEqual(tab.queued.map(\.id), [dependent.id])
        XCTAssertEqual(tab.queueHoldReason, "waiting on “\(wait.title)”")
        XCTAssertEqual(tab.activeWaits.map(\.id), [wait.id], "the wait goes on")
    }

    private struct HoldSetup {
        let manager: SessionManager, upcoming: HomeUpcoming, tab: ChatSession, backend: FixtureBackend
        let restore: () -> Void
    }

    /// One throwaway project tab without child tabs, and its own Upcoming list.
    @MainActor
    private func holdSetup() throws -> HoldSetup {
        let settings = AppSettings.shared
        let saved = (settings.backend, settings.memoryEnabled, settings.voiceMode, settings.attachScreen, settings.childTabsAutoFork,
                     settings.copilotPath, settings.claudePath, settings.codexPath)
        let stub = tempRoot.appendingPathComponent("router-stub.sh")
        try "#!/bin/sh\nexit 9\n".write(to: stub, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stub.path)
        (settings.backend, settings.memoryEnabled, settings.voiceMode, settings.attachScreen, settings.childTabsAutoFork) = (.copilot, false, false, false, false)
        (settings.copilotPath, settings.claudePath, settings.codexPath) = (stub.path, stub.path, stub.path)
        NetworkMonitor.shared.setOnlineForTesting(true)
        func session(_ id: UUID, _ backend: FixtureBackend) -> ChatSession {
            let session = ChatSession(id: id, copilotBackend: backend,
                                      backendOverrides: Dictionary(uniqueKeysWithValues: BackendKind.allCases.map { ($0, backend as Backend) }),
                                      makeJournal: { _ in try RunJournal(sessionID: UUID()) })
            session.messages = []
            return session
        }
        let backend = FixtureBackend()
        backend.takesInput = true
        let tab = session(UUID(), backend)
        tab.workdir = tempRoot.path
        let home = session(ChatSession.cantripHomeID, FixtureBackend())
        let manager = SessionManager(homeSession: home, familiarSession: session(ChatSession.familiarID, FixtureBackend()),
                                     homeBackgroundSession: session(ChatSession.cantripHomeBackgroundID, FixtureBackend()))
        manager.sessions = [tab]
        let upcoming = HomeUpcoming()
        upcoming.store = UpcomingStore(url: tempRoot.appendingPathComponent("upcoming-hold.json"))
        upcoming.start(manager: manager)
        tab.upcoming = upcoming
        return HoldSetup(manager: manager, upcoming: upcoming, tab: tab, backend: backend) {
            upcoming.stop()
            for wait in upcoming.registeredWaits { _ = try? upcoming.cancel("wait:\(wait.id.uuidString)") }
            for session in manager.sessions { session.cancel() }
            home.cancel()
            (settings.backend, settings.memoryEnabled, settings.voiceMode, settings.attachScreen, settings.childTabsAutoFork,
             settings.copilotPath, settings.claudePath, settings.codexPath) = saved
        }
    }

    /// A real process to wait for; cancelling the wait stops it.
    @MainActor
    private func addWait(_ title: String, to tab: ChatSession, _ upcoming: HomeUpcoming) throws -> RegisteredWait {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["600"]
        try process.run()
        var wait = RegisteredWait(title: title, pid: process.processIdentifier,
                                  processStart: try XCTUnwrap(HomeUpcoming.processStart(process.processIdentifier)))
        wait.tabID = tab.id
        return try upcoming.addWait(wait)
    }

    @MainActor
    private func queueHandoff(_ goal: String, dependsOn: String? = nil, in tab: ChatSession, minutesAgo: Double) throws -> QueuedPrompt {
        let text = try CantripHomeHandoffBrief(goal: goal, context: [], constraints: [], doneWhen: "Tests pass.", dependsOn: dependsOn)
            .composed(origin: .home(request: nil))
        let item = QueuedPrompt(text: text, includesAmbientContext: false, queuedAt: Date().addingTimeInterval(-minutesAgo * 60))
        tab.queued.append(item)
        return item
    }
}
