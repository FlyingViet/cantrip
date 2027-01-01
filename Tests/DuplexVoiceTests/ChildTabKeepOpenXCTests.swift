import Foundation
import XCTest
@testable import Cantrip

/// When a child tab may close, on the real session manager, child-tab coordinator, Upcoming and
/// git. A child whose work is in another repository has no changes in its own checkout: a turn
/// that ended on a wait closed it as "Done · no code changes" and the wait woke another tab.
@MainActor
final class ChildTabKeepOpenXCTests: XCTestCase {
    private final class FixtureBackend: Backend {
        var prompts: [String] = []
        private var sink: ((BackendEvent) -> Void)?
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

    @MainActor
    private struct World {
        let manager: SessionManager, upcoming: HomeUpcoming, home: ChatSession, parent: ChatSession, child: ChatSession
        let backends: [UUID: FixtureBackend], repo: URL, worktree: URL
        var agent: FixtureBackend { backends[child.id]! }
        var record: ChildTab? { ChildTabStore.shared.record(child.id) }
        var isOpen: Bool { manager.sessions.contains { $0.id == child.id } }
    }

    private var folder: URL!

    override func setUp() async throws {
        try await super.setUp()
        _ = try XCTUnwrap(CantripPaths.xctestHomeDirectory, "Never use the running host's storage")
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("cantrip-keep-open-\(UUID().uuidString)")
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

    private func waitUntil(_ what: String, timeout: TimeInterval = 8, line: UInt = #line, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { try? await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(condition(), "timed out waiting for \(what)", line: line)
    }

    /// A parent in a repository, and its child with a worktree and branch of its own.
    private func makeWorld(backend: BackendKind = .copilot, repository: Bool = true) throws -> World {
        let id = UUID()
        let repo = folder.appendingPathComponent("repo-\(id.uuidString.prefix(6))"), worktree = folder.appendingPathComponent("child-\(id.uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try git(["init", "-q", "-b", "main"], in: repo)
        try git(["config", "user.name", "Fixture"], in: repo)
        try git(["config", "user.email", "fixture@example.com"], in: repo)
        try "one\n".write(to: repo.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try git(["add", "."], in: repo)
        try git(["commit", "-q", "-m", "Start"], in: repo)
        try git(["worktree", "add", "-q", "-b", "cantrip/child/fixture", worktree.path], in: repo)

        let settings = AppSettings.shared
        let saved = (settings.backend, settings.memoryEnabled, settings.voiceMode, settings.attachScreen, settings.childTabsAutoFork)
        (settings.backend, settings.memoryEnabled, settings.voiceMode, settings.attachScreen, settings.childTabsAutoFork) = (backend, false, false, false, false)
        NetworkMonitor.shared.setOnlineForTesting(true)
        var backends: [UUID: FixtureBackend] = [:]
        func session(_ id: UUID, _ title: String? = nil, in directory: URL? = nil) throws -> ChatSession {
            let agent = FixtureBackend()
            backends[id] = agent
            let made = ChatSession(id: id, copilotBackend: agent,
                                   backendOverrides: Dictionary(uniqueKeysWithValues: BackendKind.allCases.map { ($0, agent as Backend) }),
                                   makeJournal: { _ in try RunJournal(sessionID: UUID()) })
            made.messages = []
            made.workdir = (directory ?? repo).path
            if let title { try made.updateTab(name: title) }
            return made
        }
        let home = try session(ChatSession.cantripHomeID)
        let manager = SessionManager(homeSession: home, familiarSession: try session(ChatSession.familiarID),
                                     homeBackgroundSession: try session(ChatSession.cantripHomeBackgroundID))
        let parent = try session(UUID(), "Port"), child = try session(id, "Memory fix", in: worktree)
        manager.sessions = [parent, child]
        let upcoming = HomeUpcoming()
        upcoming.store = UpcomingStore(url: folder.appendingPathComponent("upcoming-\(id.uuidString).json"))
        upcoming.start(manager: manager)
        var record = ChildTab(id: id, parentID: parent.id, queueItemID: UUID(), title: "Memory fix", prompt: "Fix the memory use.",
                              parentTitle: "Port", createdAt: Date(), updatedAt: Date())
        if repository {
            record.repoRoot = repo.path
            record.worktree = worktree.path
            record.branch = "cantrip/child/fixture"
            record.baseBranch = "main"
            record.baseCommit = try git(["rev-parse", "HEAD"], in: repo)
        }
        ChildTabStore.shared.upsert(record)
        manager.childTabs.sessionOpened(child)
        CantripHomeDelegations.shared.attach(manager: manager)
        addTeardownBlock { @MainActor in
            upcoming.stop()
            for wait in upcoming.registeredWaits { _ = try? upcoming.cancel("wait:\(wait.id.uuidString)") }
            for session in manager.sessions + [home, child] { session.cancel() }
            ChildTabStore.shared.remove(id)
            (settings.backend, settings.memoryEnabled, settings.voiceMode, settings.attachScreen, settings.childTabsAutoFork) = saved
        }
        return World(manager: manager, upcoming: upcoming, home: home, parent: parent, child: child, backends: backends,
                     repo: repo, worktree: worktree)
    }

    /// Starts a turn with `prompt` and returns once the agent has it.
    private func startTurn(_ world: World, _ prompt: String, line: UInt = #line) async {
        let count = world.agent.prompts.count
        world.child.submitRemote(prompt, mode: .queue)
        await waitUntil("the turn to start", line: line) { world.agent.prompts.count > count }
    }

    private func addWait(_ world: World, _ title: String) throws -> (wait: RegisteredWait, process: Process) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["600"]
        try process.run()
        addTeardownBlock { if process.isRunning { process.terminate() } }
        var wait = RegisteredWait(title: title, pid: process.processIdentifier,
                                  processStart: try XCTUnwrap(HomeUpcoming.processStart(process.processIdentifier)))
        wait.tabID = world.child.id
        return (try world.upcoming.addWait(wait), process)
    }

    /// Long enough for a merge attempt of a child without changes (well under a second here).
    private func settle() async { try? await Task.sleep(nanoseconds: 1_000_000_000) }

    // MARK: Open waits

    func testAChildWithAnOpenWaitAndNoChangesStaysOpenAndItsWaitWakesItOnEveryBackend() async throws {
        for backend in [BackendKind.copilot, .claudeCode, .codex, .antigravity] {
            let world = try makeWorld(backend: backend)
            await startTurn(world, "Fix the memory use.")
            let (_, process) = try addWait(world, "Waits for the test slot")
            world.agent.finish("The fix is ready. This tab continues when the slot begins.")
            await waitUntil("the turn to end") { !world.child.isStreaming }
            await settle()
            XCTAssertTrue(world.isOpen, "\(backend): the child closed with its wait open: \(world.record?.statusLine ?? "")")
            XCTAssertEqual(world.record?.state, .working)
            XCTAssertEqual(world.record?.statusLine, "Waiting on “Waits for the test slot”")
            XCTAssertTrue(FileManager.default.fileExists(atPath: world.worktree.path), "its checkout stays")
            world.upcoming.tick()
            XCTAssertTrue(world.isOpen, "\(backend): Upcoming's check doesn't end it early")

            // The process is gone but Upcoming hasn't noticed: still open.
            process.terminate()
            process.waitUntilExit()
            world.manager.childTabs.recheckParkedChildren()
            await settle()
            XCTAssertTrue(world.isOpen, "\(backend): a wait whose end wasn't delivered yet is open")

            world.upcoming.tick()
            await waitUntil("the wait to wake its own tab") { world.agent.prompts.count == 2 }
            XCTAssertTrue(world.agent.prompts.last?.contains("Waits for the test slot") == true)
            XCTAssertEqual(world.record?.statusLine, "Working")
            for other in [world.home, world.parent] {
                XCTAssertEqual(world.backends[other.id]?.prompts, [], "\(backend): no other tab is woken")
                XCTAssertTrue(other.queued.isEmpty)
            }
            // With nothing left open it closes as before.
            world.agent.finish("The slot's run passed.\n\nSummary: Done.")
            await waitUntil("the child to close") { !world.isOpen }
            XCTAssertEqual(world.record?.state, .noChanges)
        }
    }

    func testAChildWhoseWaitIsCancelledClosesAtTheNextCheck() async throws {
        let world = try makeWorld()
        await startTurn(world, "Fix the memory use.")
        let (wait, _) = try addWait(world, "Waits for the test slot")
        world.agent.finish("Waiting for the slot.")
        await settle()
        XCTAssertTrue(world.isOpen)
        _ = try world.upcoming.cancel("wait:\(wait.id.uuidString)")
        world.upcoming.tick()
        await waitUntil("the child to close") { !world.isOpen }
        XCTAssertEqual(world.record?.statusLine, "Done · no code changes")
        XCTAssertEqual(world.agent.prompts.count, 1, "a cancelled wait wakes nobody")
    }

    func testAChildWithNothingOpenStillCloses() async throws {
        for repository in [true, false] {
            let world = try makeWorld(repository: repository)
            await startTurn(world, "Look into the memory use.")
            world.agent.finish("It's fine.\n\nSummary: Nothing to change.")
            await waitUntil("the child to close") { !world.isOpen }
            XCTAssertEqual(world.record?.state, .noChanges)
            XCTAssertEqual(world.record?.statusLine, repository ? "Done · no code changes" : "Done · no repository to merge")
            XCTAssertEqual(FileManager.default.fileExists(atPath: world.worktree.path), !repository)
        }
    }

    func testAChildWithCommitsMergesOnceItsWaitIsOver() async throws {
        let world = try makeWorld()
        await startTurn(world, "Fix the memory use.")
        let (_, process) = try addWait(world, "Waits for the long test")
        try "two\n".write(to: world.worktree.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try git(["commit", "-q", "-am", "Use less memory"], in: world.worktree)
        world.agent.finish("Committed; the long test still runs.")
        await settle()
        XCTAssertTrue(world.isOpen)
        XCTAssertEqual(try git(["log", "-1", "--format=%s"], in: world.repo), "Start")
        process.terminate()
        process.waitUntilExit()
        world.upcoming.tick()
        await waitUntil("the wake") { world.agent.prompts.count == 2 }
        world.agent.finish("The long test passed.\n\nSummary: Less memory.")
        await waitUntil("the merge") { !world.isOpen }
        XCTAssertEqual(world.record?.state, .merged)
        XCTAssertTrue(try git(["log", "--format=%s"], in: world.repo).contains("Use less memory"))
    }

    // MARK: Handoffs

    /// A Home handoff that is working in the child, graded by `met`.
    private func handOff(_ world: World, met: @escaping () -> Bool) throws -> CantripHomeDelegation {
        let saved = CantripHomeDoneWhen.check
        addTeardownBlock { @MainActor in CantripHomeDoneWhen.check = saved }
        CantripHomeDoneWhen.check = { _, _ in
            met() ? .init(met: true, evidence: ["Peak memory 5,100 MiB"])
                : .init(met: false, missing: "The run's result isn't shown.", confidence: 0.9, issue: .missingEvidence)
        }
        let prompt = try CantripHomeHandoffBrief(goal: "Use less memory", context: [], constraints: [],
                                                 doneWhen: "The run's peak memory is quoted.", provedLater: [])
            .composed(origin: .home(request: nil))
        var handoff = CantripHomeDelegation(tabID: world.child.id, tabTitle: "Memory fix", summary: "Memory", prompt: prompt,
                                            createdAt: Date(), anchorMessageID: nil)
        handoff.parentTabID = world.parent.id
        handoff.parentTabTitle = "Port"
        handoff.status = .running
        var message = ChatMessage(role: .assistant, text: "Handing this over.")
        message.delegations = [handoff]
        world.home.messages.append(message)
        return handoff
    }

    private func current(_ world: World, _ handoff: CantripHomeDelegation) -> CantripHomeDelegation? {
        world.home.messages.flatMap(\.delegations).first { $0.id == handoff.id }
    }

    func testAChildWithNothingToMergeStaysOpenUntilItsHandoffIsMet() async throws {
        for repository in [true, false] {
            let world = try makeWorld(repository: repository)
            var met = false
            let handoff = try handOff(world) { met }
            await startTurn(world, handoff.prompt)
            world.agent.finish("The change is made.\n\nSummary: Changed.")
            // Missing proof now sends back to the open child tab before settling as notMet.
            await waitUntil("the send-back turn") { world.agent.prompts.count == 2 }
            XCTAssertTrue(world.agent.prompts.last?.hasPrefix(CantripHomeDoneWhen.sendBackPrefix) == true)
            XCTAssertEqual(current(world, handoff)?.doneWhenSendBacks, 1)
            world.agent.finish("Still no run output.\n\nSummary: Still missing.")
            await waitUntil("the check") { self.current(world, handoff)?.doneWhenState == .notMet }
            await waitUntil("the reason") { world.record?.statusLine == "Nothing to merge; open because its handoff's Done when isn't confirmed" }
            world.manager.childTabs.queueMerge(world.child.id)
            await settle()
            XCTAssertTrue(world.isOpen, "closed with its handoff not met")
            XCTAssertEqual(world.record?.state, .finished)
            XCTAssertEqual(world.record?.actions, ["open", "discard"])
            XCTAssertTrue(FileManager.default.fileExists(atPath: world.worktree.path), "its checkout stays")

            // A later turn there brings the proof: the re-check finds it met, and the tab closes.
            met = true
            await startTurn(world, "Quote the run's peak memory.")
            await waitUntil("the child to work again") { world.record?.statusLine == "Working" }
            world.agent.finish("Peak memory 5,100 MiB.\n\nSummary: Quoted.")
            await waitUntil("the child to close") { !world.isOpen }
            XCTAssertEqual(current(world, handoff)?.doneWhenState, .met)
            XCTAssertEqual(world.record?.state, .noChanges)
        }
    }

    func testAChildWhoseHandoffIsMetClosesByItself() async throws {
        let world = try makeWorld()
        let handoff = try handOff(world) { true }
        await startTurn(world, handoff.prompt)
        world.agent.finish("Peak memory 5,100 MiB.\n\nSummary: Quoted.")
        await waitUntil("the child to close") { !world.isOpen }
        XCTAssertEqual(current(world, handoff)?.status, .completed)
        XCTAssertEqual(current(world, handoff)?.doneWhenState, .met)
        XCTAssertEqual(world.record?.statusLine, "Done · no code changes")
    }

    func testAChildWithCommitsMergesWhateverItsHandoffsCheckSays() async throws {
        let world = try makeWorld()
        let handoff = try handOff(world) { false }
        await startTurn(world, handoff.prompt)
        try "two\n".write(to: world.worktree.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try git(["commit", "-q", "-am", "Use less memory"], in: world.worktree)
        world.agent.finish("Committed.\n\nSummary: Less memory.")
        // Pre-merge check pauses landing and sends back once; once retries settle, it still merges.
        await waitUntil("the pre-merge send-back") { world.agent.prompts.count == 2 }
        XCTAssertTrue(world.isOpen, "child stays open during its pre-merge send-back")
        XCTAssertTrue(world.agent.prompts.last?.hasPrefix(CantripHomeDoneWhen.sendBackPrefix) == true)
        world.agent.finish("Still no run output.\n\nSummary: Less memory.")
        await waitUntil("the merge") { !world.isOpen }
        XCTAssertEqual(world.record?.state, .merged)
        XCTAssertNil(world.record?.keepOpen)
    }

    func testAKeptOpenChildClosesWithItsTabAndAfterTheRecheckWindow() throws {
        let world = try makeWorld()
        var handoff = try handOff(world) { false }
        let coordinator = try XCTUnwrap(world.manager.childTabs)
        let record = try XCTUnwrap(world.record)
        XCTAssertEqual(coordinator.keepOpenReason(record), "Nothing to merge; open until its handoff is done")
        world.manager.sessions.removeAll { $0.id == world.child.id }
        XCTAssertNil(coordinator.keepOpenReason(record), "a tab closed by hand isn't kept")
        handoff.status = .completed
        handoff.doneWhenState = .unchecked
        handoff.finishedAt = Date()
        XCTAssertTrue(handoff.keepsChildOpen(now: Date()))
        XCTAssertFalse(handoff.keepsChildOpen(now: Date().addingTimeInterval(CantripHomeDoneWhen.recheckWindow + 60)))
        handoff.doneWhenState = .met
        XCTAssertFalse(handoff.keepsChildOpen(now: Date()))
    }
}
