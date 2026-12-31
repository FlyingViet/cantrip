import Foundation
import XCTest
@testable import Cantrip

/// A Home handoff whose turn was cut. After an unexpected exit three handoffs were graded as
/// finished, not met, seconds before their tabs went on: a card posted under "Run interrupted…"
/// hid that the turn had been cut, and a wait that had exited no longer counted while its wake was
/// on its way. Real sessions, journal, Upcoming and handoff store.
@MainActor
final class CutHandoffXCTests: XCTestCase {
    private final class FixtureBackend: Backend {
        var prompts: [String] = []
        private var sink: ((BackendEvent) -> Void)?
        func send(_ request: BackendRequest, workdir: String, onEvent: @escaping (BackendEvent) -> Void) {
            prompts.append(request.prompt)
            sink = onEvent
        }
        func cancel() { sink = nil }
        func reset() {}
        func say(_ text: String) { sink?(.textDelta(text)) }
        func finish(_ text: String) {
            let current = sink
            sink = nil
            current?(.textDelta(text))
            current?(.done)
        }
    }

    @MainActor
    private final class World {
        let tabID = UUID()
        let store: URL
        var home: ChatSession, tab: ChatSession, agent = FixtureBackend(), manager: SessionManager, upcoming: HomeUpcoming
        /// The replies of each Done when check, and what it answers.
        var checked: [String] = []
        var met = false

        init(folder: URL) throws {
            store = folder.appendingPathComponent("upcoming.json")
            home = try Self.fixed(ChatSession.cantripHomeID)
            tab = Self.project(tabID, agent)
            (manager, upcoming) = try Self.host(home, tab, store)
            upcoming.start(manager: manager)
            CantripHomeDelegations.shared.attach(manager: manager)
        }

        private static func fixed(_ id: UUID) throws -> ChatSession {
            let session = ChatSession(id: id, copilotBackend: FixtureBackend(), makeJournal: { _ in try RunJournal(sessionID: UUID()) })
            session.messages = []
            return session
        }
        private static func project(_ id: UUID, _ agent: FixtureBackend) -> ChatSession {
            ChatSession(id: id, copilotBackend: agent,
                        backendOverrides: Dictionary(uniqueKeysWithValues: BackendKind.allCases.map { ($0, agent as Backend) }))
        }
        private static func host(_ home: ChatSession, _ tab: ChatSession, _ store: URL) throws -> (SessionManager, HomeUpcoming) {
            let manager = SessionManager(homeSession: home, familiarSession: try fixed(ChatSession.familiarID),
                                         homeBackgroundSession: try fixed(ChatSession.cantripHomeBackgroundID))
            manager.sessions = [tab]
            let upcoming = HomeUpcoming()
            upcoming.store = UpcomingStore(url: store)
            return (manager, upcoming)
        }

        /// Cantrip exits without a checkpoint and starts again, up to where Home reads its handoffs.
        func crashAndRelaunch(before: (World) -> Void = { _ in }) async throws {
            try await tab.flushJournal()
            upcoming.stop()
            let delegations = home.messages
            agent = FixtureBackend()
            home = try Self.fixed(ChatSession.cantripHomeID)
            home.messages = delegations
            tab = Self.project(tabID, agent)
            (manager, upcoming) = try Self.host(home, tab, store)
            before(self)
            // The order of HostServices.
            upcoming.prepare(manager: manager)
            CantripHomeDelegations.shared.attach(manager: manager)
        }

        var handoff: CantripHomeDelegation { home.messages.flatMap(\.delegations)[0] }
        func refresh() { CantripHomeDelegations.shared.refresh() }
    }

    private var folder: URL!

    override func setUp() async throws {
        try await super.setUp()
        _ = try XCTUnwrap(CantripPaths.xctestHomeDirectory, "Never use the running host's storage")
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("cantrip-cut-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
        try await super.tearDown()
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 12, line: UInt = #line, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { try? await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(condition(), "timed out waiting for \(what)", line: line)
    }

    private func makeWorld() async throws -> World {
        let settings = AppSettings.shared
        let saved = (settings.backend, settings.memoryEnabled, settings.voiceMode, settings.attachScreen, settings.childTabsAutoFork)
        (settings.backend, settings.memoryEnabled, settings.voiceMode, settings.attachScreen, settings.childTabsAutoFork) = (.copilot, false, false, false, false)
        NetworkMonitor.shared.setOnlineForTesting(true)
        let world = try World(folder: folder)
        let check = CantripHomeDoneWhen.check
        CantripHomeDoneWhen.check = { input, _ in
            await MainActor.run { world.checked.append("\(input)") }
            if await MainActor.run(body: { world.met }) { return .init(met: true, evidence: ["Peak memory 5,100 MiB"]) }
            var gap = CantripHomeDoneWhen.Verdict(met: false, missing: "The result isn't shown.", confidence: 0.9, issue: .missingEvidence)
            gap.gradedBy = "a small model" // Its gap is final; another check's goes back to the tab first.
            return gap
        }
        addTeardownBlock { @MainActor in
            CantripHomeDoneWhen.check = check
            world.upcoming.stop()
            for wait in world.upcoming.registeredWaits { _ = try? world.upcoming.cancel("wait:\(wait.id.uuidString)") }
            for session in [world.home, world.tab] { session.cancel() }
            (settings.backend, settings.memoryEnabled, settings.voiceMode, settings.attachScreen, settings.childTabsAutoFork) = saved
        }
        let prompt = try CantripHomeHandoffBrief(goal: "Use less memory", context: [], constraints: [],
                                                 doneWhen: "The run's peak memory is quoted.", provedLater: [])
            .composed(origin: .home(request: nil))
        var message = ChatMessage(role: .assistant, text: "Handing this over.")
        message.delegations = [CantripHomeDelegation(tabID: world.tabID, tabTitle: "Port", summary: "Memory", prompt: prompt, createdAt: Date())]
        world.home.messages.append(message)
        world.tab.submitRemote(prompt, mode: .queue)
        await waitUntil("the turn to start") { world.agent.prompts.count == 1 }
        world.refresh()
        XCTAssertEqual(world.handoff.status, .running)
        return world
    }

    private func addWait(_ world: World) throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["600"]
        try process.run()
        addTeardownBlock { if process.isRunning { process.terminate() } }
        var wait = RegisteredWait(title: "Waits for the long test", pid: process.processIdentifier,
                                  processStart: try XCTUnwrap(HomeUpcoming.processStart(process.processIdentifier)))
        wait.tabID = world.tabID
        wait.runID = world.tab.currentRunID
        _ = try world.upcoming.addWait(wait)
        return process
    }

    private func end(_ process: Process) {
        process.terminate()
        process.waitUntilExit()
    }

    private func assertOpen(_ world: World, _ what: String, line: UInt = #line) {
        world.refresh()
        XCTAssertEqual(world.handoff.status, .running, "\(what): \(world.handoff.doneWhenNote ?? world.handoff.error ?? "")", line: line)
        XCTAssertNil(world.handoff.doneWhenState, what, line: line)
        XCTAssertEqual(world.checked, [], "\(what): graded", line: line)
    }

    // MARK: How a cut turn is recorded

    func testATurnCutByAnExitStaysOpenUnderACardAndIsGradedAfterItEnds() async throws {
        let world = try await makeWorld()
        world.agent.say("Measuring the first start.")
        try await world.crashAndRelaunch {
            $0.tab.messages.append(ChatMessage(role: .handoff, text: "Child tab “Draws”: Nothing to merge"))
        }
        XCTAssertEqual(world.tab.messages.suffix(2).map(\.role), [.error, .handoff], "the card is under the interruption")
        assertOpen(world, "cut, with a card under the interruption")
        XCTAssertEqual(world.handoff.latestStatus, "Resuming after an interruption…")

        world.tab.continueAfterLaunch()
        await waitUntil("the resume") { world.agent.prompts.count == 1 }
        assertOpen(world, "resumed")
        world.met = true
        world.agent.finish("Peak memory 5,100 MiB.\n\nSummary: Quoted.")
        await waitUntil("the grade") { world.refresh(); return world.handoff.status == .completed }
        XCTAssertEqual(world.handoff.doneWhenState, .met)
        XCTAssertEqual(world.checked.count, 1, "graded once, on the finished turn")
    }

    func testAnExitedWaitKeepsItsHandoffOpenUntilItsWakeRan() async throws {
        let world = try await makeWorld()
        let process = try addWait(world)
        world.agent.finish("The long test runs; this goes on when it ends.")
        await waitUntil("the turn's end") { !world.tab.isStreaming }
        assertOpen(world, "waiting")
        end(process)
        assertOpen(world, "the process is gone, its wake not delivered")
        world.upcoming.tick()
        await waitUntil("the wake") { world.agent.prompts.count == 2 }
        assertOpen(world, "woken")
        world.agent.finish("The test didn't show it.\n\nSummary: Nothing.")
        await waitUntil("the grade") { world.refresh(); return world.handoff.status == .completed }
        XCTAssertEqual(world.handoff.doneWhenState, .notMet, "a handoff that really ended is graded")
    }

    func testAWaitThatEndedWhileCantripWasDownKeepsItsHandoffOpen() async throws {
        let world = try await makeWorld()
        let process = try addWait(world)
        world.agent.finish("The long test runs; this goes on when it ends.")
        await waitUntil("the turn's end") { !world.tab.isStreaming }
        world.refresh()
        try await world.crashAndRelaunch { _ in self.end(process) }
        assertOpen(world, "at launch, before Upcoming delivers")
        world.upcoming.start(manager: world.manager)
        await waitUntil("the wake") { world.agent.prompts.count == 1 }
        assertOpen(world, "woken")
    }

    func testAWakeQueuedInTheTabKeepsItsHandoffOpen() async throws {
        let world = try await makeWorld()
        let runs = Set(world.tab.messages.compactMap(\.runID)), process = try addWait(world)
        end(process)
        world.tab.childMergeHold = true // Holds the queue as a tab being restored does.
        world.agent.finish("The long test ended.")
        await waitUntil("the turn's end") { !world.tab.isStreaming }
        world.upcoming.tick()
        XCTAssertTrue(world.upcoming.registeredWaits.isEmpty)
        XCTAssertEqual(world.tab.queued.count, 1)
        assertOpen(world, "its wake is queued")
        func status(_ runs: Set<UUID>) -> String? { HomeUpcoming.handoffActiveWaitStatus(for: world.tab, spanRunIDs: runs, handoffCreatedAt: Date()) }
        XCTAssertNotNil(status(runs))
        XCTAssertNil(status([UUID()]), "another request's wait doesn't hold this handoff")
        world.tab.childMergeHold = false
    }

    func testAHandoffThatEndedIsGradedAtOnce() async throws {
        let world = try await makeWorld()
        world.agent.finish("Nothing more to do.\n\nSummary: Done.")
        await waitUntil("the grade") { world.refresh(); return world.handoff.status == .completed }
        XCTAssertEqual(world.handoff.doneWhenState, .notMet)
        XCTAssertNil(world.handoff.runHistory)
        world.tab.messages.append(ChatMessage(role: .handoff, text: "A card"))
        world.refresh()
        XCTAssertEqual(world.handoff.status, .completed)
    }

    // MARK: Handoffs graded on a cut turn before this was fixed

    private let gradedAt = Date(timeIntervalSince1970: 1_800_000_000)

    private func message(_ role: ChatMessage.Role, _ text: String, _ run: UUID?, _ offset: TimeInterval, done: TimeInterval? = nil) -> ChatMessage {
        var message = ChatMessage(role: role, text: text)
        message.runID = run
        message.createdAt = gradedAt.addingTimeInterval(offset)
        message.completedAt = done.map { gradedAt.addingTimeInterval($0) }
        return message
    }

    private func graded(_ first: ChatMessage) -> CantripHomeDelegation {
        var handoff = CantripHomeDelegation(tabID: UUID(), tabTitle: "Port", summary: "Memory", prompt: first.text,
                                            createdAt: gradedAt.addingTimeInterval(-900), status: .completed)
        handoff.tabMessageID = first.id
        handoff.finishedAt = gradedAt
        handoff.doneWhenState = .notMet
        handoff.doneWhenNote = "The replies stop mid-work."
        handoff.doneWhenRechecks = 2
        return handoff
    }

    private let wake = "(Automated: your wait “Waits for the long test” ended: process 1 exited with status 0.)"

    private func reopened(_ handoff: CantripHomeDelegation, _ messages: [ChatMessage], _ ended: [EndedWait] = []) -> CantripHomeDelegation? {
        CantripHomeDelegations.reopenedAfterCut(handoff, in: messages, endedWaits: ended, now: gradedAt.addingTimeInterval(3_600))
    }

    func testAHandoffGradedOnACutTurnOpensAgainOnce() throws {
        // As recorded: the interruption, a card, the resume in the same run, the grade, that run's
        // end, and a wait's wake.
        let run = UUID(), next = UUID()
        let messages = [message(.user, "(Handed off by Cantrip Home.)\n\nUse less memory.", run, -900),
                        message(.assistant, "Measuring.", run, -890, done: 2), message(.error, "Run interrupted when Cantrip exited.", run, -19),
                        message(.handoff, "Child tab “Draws”: Nothing to merge", nil, -9), message(.user, ChatSession.resumePrompt, run, -1),
                        message(.user, wake, next, 9), message(.assistant, "It passed.", next, 9)]
        let handoff = graded(messages[0])
        let open = try XCTUnwrap(reopened(handoff, messages))
        XCTAssertEqual(open.status, .running)
        XCTAssertNil(open.finishedAt)
        XCTAssertNil(open.doneWhenState)
        XCTAssertNil(open.doneWhenRechecks)
        XCTAssertEqual(open.runHistory?.map(\.event), ["interrupted", "resumed"])
        XCTAssertEqual(open.resumeMessageIDs, [messages[4].id])

        // Graded again: only something new would open it, never the same cut.
        var again = open
        again.status = .completed
        again.doneWhenState = .notMet
        again.finishedAt = gradedAt.addingTimeInterval(1_800)
        XCTAssertNil(reopened(again, messages))

        // Once met, or never graded this way, nothing changes.
        var met = handoff
        met.doneWhenState = .met
        XCTAssertNil(reopened(met, messages))
        var stopped = handoff
        stopped.status = .cancelled
        XCTAssertNil(reopened(stopped, messages))
    }

    func testAHandoffGradedMomentsBeforeItsWaitsWakeOpensAgain() throws {
        let run = UUID(), next = UUID()
        func talk(wakeAt offset: TimeInterval) -> [ChatMessage] {
            [message(.user, "(Handed off by Cantrip Home.)\n\nUse less memory.", run, -900),
             message(.assistant, "This goes on when the test ends.", run, -890, done: -300),
             message(.user, wake, next, offset), message(.assistant, "It passed.", next, offset)]
        }
        let messages = talk(wakeAt: 8), handoff = graded(messages[0])
        XCTAssertEqual(reopened(handoff, messages)?.resumeMessageIDs, [messages[2].id])
        func ended(by run: UUID?) -> [EndedWait] {
            [EndedWait(id: UUID(), title: "Waits for the long test", tabID: handoff.tabID, runID: run, endedAt: gradedAt)]
        }
        XCTAssertNotNil(reopened(handoff, messages, ended(by: run)))
        XCTAssertNil(reopened(handoff, messages, ended(by: UUID())), "another request's wait")
        let late = talk(wakeAt: 600)
        XCTAssertNil(reopened(graded(late[0]), late), "not on its way when it was graded")
    }

    func testAHandoffThatReallyEndedStaysGraded() {
        let run = UUID(), next = UUID()
        let start = [message(.user, "(Handed off by Cantrip Home.)\n\nUse less memory.", run, -900)]
        // Cut and resumed, then its turn ended by itself before the grade; a wake came much later.
        let resumedAndEnded = start + [message(.assistant, "Measuring.", run, -890, done: -5), message(.error, "Run interrupted.", run, -40),
                                       message(.user, ChatSession.resumePrompt, run, -30), message(.user, wake, next, 900)]
        // Ended, and the user asked for something else.
        let newWork = start + [message(.assistant, "Done.", run, -890, done: -5), message(.user, "Now update the docs.", next, 10),
                               message(.assistant, "Updated.", next, 11)]
        // Ended, with only a card after it.
        let card = start + [message(.assistant, "Done.", run, -890, done: -5), message(.handoff, "Merged.", nil, 5)]
        for messages in [resumedAndEnded, newWork, card] { XCTAssertNil(reopened(graded(messages[0]), messages)) }
    }
}
