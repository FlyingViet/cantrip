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
}
