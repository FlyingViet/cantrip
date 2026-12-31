import Foundation
import XCTest
@testable import Cantrip

/// Closing a tab doesn't orphan what it set to run later: its scheduled steps and running waits go
/// to the open tab it worked for (a child tab's parent), or to Home, and say where they come from.
final class ClosedTabUpcomingXCTests: XCTestCase {
    private final class QuietBackend: Backend {
        var prompts: [String] = []
        func send(_ request: BackendRequest, workdir: String, onEvent: @escaping (BackendEvent) -> Void) { prompts.append(request.prompt) }
        func cancel() {}
        func reset() {}
    }

    @MainActor
    private struct Setup {
        let manager: SessionManager, upcoming: HomeUpcoming, home: ChatSession, parent: ChatSession, child: ChatSession, other: ChatSession
        let backends: [UUID: QuietBackend]
        func prompts(_ tab: ChatSession) -> [String] { (backends[tab.id]?.prompts ?? []) + tab.queued.map(\.text) }
    }

    @MainActor
    private func setup() throws -> Setup {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("cantrip-closed-tab-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let settings = AppSettings.shared
        let saved = (settings.backend, settings.memoryEnabled, settings.voiceMode, settings.attachScreen, settings.childTabsAutoFork)
        (settings.backend, settings.memoryEnabled, settings.voiceMode, settings.attachScreen, settings.childTabsAutoFork) = (.copilot, false, false, false, false)
        NetworkMonitor.shared.setOnlineForTesting(true)
        var backends: [UUID: QuietBackend] = [:]
        func session(_ id: UUID = UUID(), _ title: String? = nil) throws -> ChatSession {
            let backend = QuietBackend()
            backends[id] = backend
            let session = ChatSession(id: id, copilotBackend: backend,
                                      backendOverrides: Dictionary(uniqueKeysWithValues: BackendKind.allCases.map { ($0, backend as Backend) }),
                                      makeJournal: { _ in try RunJournal(sessionID: UUID()) })
            session.messages = []
            session.workdir = folder.path
            if let title { try session.updateTab(name: title) }
            return session
        }
        let home = try session(ChatSession.cantripHomeID)
        let manager = SessionManager(homeSession: home, familiarSession: try session(ChatSession.familiarID),
                                     homeBackgroundSession: try session(ChatSession.cantripHomeBackgroundID))
        let (parent, child, other) = (try session(UUID(), "Parser"), try session(UUID(), "Suite follow-up"), try session(UUID(), "Notes"))
        manager.sessions = [parent, child, other]
        let upcoming = HomeUpcoming()
        upcoming.store = UpcomingStore(url: folder.appendingPathComponent("upcoming.json"))
        upcoming.start(manager: manager)
        var record = ChildTab(id: child.id, parentID: parent.id, queueItemID: UUID(), title: "Suite follow-up", prompt: "x", parentTitle: "Parser",
                              createdAt: Date(), updatedAt: Date())
        record.branch = "child/suite-follow-up"
        ChildTabStore.shared.upsert(record)
        addTeardownBlock { @MainActor in
            upcoming.stop()
            for wait in upcoming.registeredWaits { _ = try? upcoming.cancel("wait:\(wait.id.uuidString)") }
            for session in manager.sessions + [home] { session.cancel() }
            ChildTabStore.shared.remove(child.id)
            (settings.backend, settings.memoryEnabled, settings.voiceMode, settings.attachScreen, settings.childTabsAutoFork) = saved
            try? FileManager.default.removeItem(at: folder)
        }
        return Setup(manager: manager, upcoming: upcoming, home: home, parent: parent, child: child, other: other, backends: backends)
    }

    @MainActor
    private func waitUntil(_ what: String, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(30) // Only ends a hung test: a busy computer took more than 5.
        while !condition(), Date() < deadline { try? await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(condition(), "timed out waiting for \(what)")
    }

    @MainActor
    func testAClosedChildTabsStepGoesToItsParent() async throws {
        let s = try setup()
        _ = try s.upcoming.addStep(ScheduledStep(title: "Read the suite's result", message: "Read the result and finish the push.",
                                                 tabID: s.child.id, runAt: Date().addingTimeInterval(3_600)))
        s.manager.close(s.child.id)
        XCTAssertFalse(s.manager.sessions.contains { $0.id == s.child.id })
        // A restart in between keeps the new owner.
        s.upcoming.stop()
        s.upcoming.start(manager: s.manager)
        s.upcoming.now = { Date().addingTimeInterval(3_700) }
        s.upcoming.tick()
        await waitUntil("the step reaches a tab") { !(s.prompts(s.parent) + s.prompts(s.home)).isEmpty }
        let text = try XCTUnwrap(s.prompts(s.parent).first { $0.contains("finish the push") }, "the step didn't go to the parent tab")
        XCTAssertTrue(text.contains("Suite follow-up"), "it names the tab it comes from")
        XCTAssertTrue(text.contains("child/suite-follow-up"), "and its branch")
        XCTAssertTrue(text.contains(s.child.id.uuidString), "and how to read it")
        XCTAssertFalse(s.prompts(s.home).contains { $0.contains("finish the push") })
    }

    /// The parent isn't left to carry on with work the user threw away.
    @MainActor
    func testADiscardedChildTabsStepSaysTheWorkWasDiscarded() async throws {
        let s = try setup()
        _ = try s.upcoming.addStep(ScheduledStep(title: "Finish", message: "Finish the push.", tabID: s.child.id, runAt: Date().addingTimeInterval(3_600)))
        var record = try XCTUnwrap(ChildTabStore.shared.record(s.child.id))
        record.state = .discarded
        ChildTabStore.shared.upsert(record)
        s.manager.close(s.child.id)
        s.upcoming.now = { Date().addingTimeInterval(3_700) }
        s.upcoming.tick()
        await waitUntil("the step reaches the parent tab") { !s.prompts(s.parent).isEmpty }
        XCTAssertTrue(s.prompts(s.parent).contains { $0.contains("whose work was discarded") })
    }

    @MainActor
    func testAClosedChildTabsWaitWakesItsParentWithoutHoldingItsQueue() async throws {
        let s = try setup()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["600"]
        try process.run()
        var wait = RegisteredWait(title: "Waits for the suite to finish", pid: process.processIdentifier,
                                  processStart: try XCTUnwrap(HomeUpcoming.processStart(process.processIdentifier)))
        wait.tabID = s.child.id
        _ = try s.upcoming.addWait(wait)
        s.manager.close(s.child.id)
        XCTAssertEqual(s.upcoming.registeredWaits.map(\.tabID), [s.parent.id])
        XCTAssertFalse(s.parent.hasQueueHoldingActiveWaits, "a wait it didn't start doesn't hold its queue")
        process.terminate()
        process.waitUntilExit()
        s.upcoming.tick()
        await waitUntil("the wait's end reaches a tab") { !(s.prompts(s.parent) + s.prompts(s.home)).isEmpty }
        let text = try XCTUnwrap(s.prompts(s.parent).first { $0.contains("Waits for the suite to finish") }, "the wait didn't wake the parent tab")
        XCTAssertTrue(text.contains("Suite follow-up"))
    }

    /// No parent, or one that is closed too: Home gets it, now with the tab's name and ID.
    @MainActor
    func testAnyOtherClosedTabsStepGoesToHomeWithItsName() async throws {
        let s = try setup()
        for tab in [s.other, s.child] {
            _ = try s.upcoming.addStep(ScheduledStep(title: "Check", message: "Check \(tab.title).", tabID: tab.id, runAt: Date().addingTimeInterval(3_600)))
        }
        for tab in [s.parent, s.other, s.child] { s.manager.close(tab.id) }
        s.upcoming.now = { Date().addingTimeInterval(3_700) }
        s.upcoming.tick()
        await waitUntil("both steps reach Home") { s.prompts(s.home).count == 2 }
        for tab in [s.other, s.child] {
            XCTAssertTrue(s.prompts(s.home).contains { $0.contains(tab.id.uuidString) }, "Home is told which tab “\(tab.title)” was")
        }
    }
}
