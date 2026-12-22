import XCTest
@testable import Cantrip

/// `cantrip handoffs`, `tab` and `queue` looked saved tabs up in the database on the main thread:
/// one report held it for 4.97 s on 2026-12-21 while another thread had the connection.
@MainActor
final class SavedTabCommandsXCTests: XCTestCase {
    private var manager: SessionManager!
    private var directory: URL!
    private var closed: [UUID] = []

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("saved-tabs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        manager = SessionManager()
        closed = [UUID(), UUID()]
        for (index, id) in closed.enumerated() {
            try StateStore.shared.saveMessages(sessionID: id, messages: [
                ChatMessage(role: .user, text: "Closed tab \(index) request"), ChatMessage(role: .assistant, text: "Closed tab \(index) reply"),
            ], sessionTitle: "Closed \(index)", isHomeRun: index == 1)
        }
    }

    override func tearDown() async throws {
        TabInsight.savedTabs = nil
        for id in closed { try? StateStore.shared.deleteSession(id) }
        try? FileManager.default.removeItem(at: directory)
    }

    /// Other threads keep both of the store's connections busy.
    private func slowDown(_ seconds: TimeInterval) {
        let holding = DispatchSemaphore(value: 0)
        let database = StateStore.shared.database
        Thread.detachNewThread { database.locked { holding.signal(); Thread.sleep(forTimeInterval: seconds) } }
        Thread.detachNewThread {
            try? database.readQuery("SELECT 1") { _ in holding.signal(); Thread.sleep(forTimeInterval: seconds) }
        }
        holding.wait()
        holding.wait()
    }

    /// The longest the main thread went without taking work while `request` was answered.
    private func answer(_ request: [String: Any]) -> (reply: [String: Any], held: TimeInterval) {
        let control = HostControl(manager: manager)
        let done = expectation(description: "answered")
        var reply: [String: Any] = [:]
        var last = DispatchTime.now().uptimeNanoseconds
        var held: TimeInterval = 0
        func tick() {
            let now = DispatchTime.now().uptimeNanoseconds
            held = max(held, Double(now - last) / 1e9)
            last = now
        }
        let timer = Timer(timeInterval: 0.01, repeats: true) { _ in MainActor.assumeIsolated { tick() } }
        RunLoop.main.add(timer, forMode: .common)
        control.prepare(request) {
            reply = control.handle(request)
            done.fulfill()
        }
        wait(for: [done], timeout: 30)
        tick()
        timer.invalidate()
        return (reply, held)
    }

    private func handoff(to id: UUID, _ title: String) -> ChatMessage {
        var delegation = CantripHomeDelegation(tabID: id, tabTitle: title, summary: "Work for \(title)", prompt: "Goal: \(title)",
                                               createdAt: Date().addingTimeInterval(-600))
        delegation.status = .completed
        var reply = ChatMessage(role: .assistant, text: "Handing this off.")
        reply.delegations = [delegation]
        return reply
    }

    func testASlowDatabaseDoesNotHoldUpTheMainThreadDuringTheHandoffsReport() throws {
        manager.homeSession.messages = [handoff(to: closed[0], "Closed 0")]
        let request: [String: Any] = ["command": "handoffs", "days": 2, "notes": true]
        slowDown(1)
        let (reply, held) = answer(request)
        print(String(format: "handoffs report: main thread held %.1f ms while the database was busy for 1000 ms", held * 1000))
        XCTAssertLessThan(held, 0.4)
        XCTAssertTrue((reply["handoffs"] as? [[String: Any]] ?? []).contains { ($0["target"] as? [String: Any])?["id"] as? String == closed[0].uuidString })
        XCTAssertNil(TabInsight.savedTabs, "used for one answer only")
    }

    func testOtherTabCommandsDoNotWaitForTheDatabaseOnTheMainThread() throws {
        let reference = String(closed[0].uuidString.prefix(12))
        for request: [String: Any] in [
            ["command": "tab", "action": "list"],
            ["command": "tab", "action": "read", "id": reference],
            ["command": "queue", "action": "list", "tab": reference, "_verifiedCaller": "terminal"],
        ] {
            slowDown(0.8)
            let (reply, held) = answer(request)
            XCTAssertLessThan(held, 0.35, "\(request)")
            if request["action"] as? String == "read" {
                XCTAssertTrue((reply["text"] as? String ?? "").contains("Closed tab 0 reply"), "\(reply)")
            }
        }
    }

    func testThePreparedReportIsByteForByteTheDirectOne() throws {
        let gone = UUID()
        manager.homeSession.messages = [handoff(to: closed[0], "Closed 0"), handoff(to: closed[1], "Home run"), handoff(to: gone, "Deleted")]
        let now = Date()
        let children = ChildTabStore(url: directory.appendingPathComponent("child-tabs.json"))
        let log = HandoffLog(url: directory.appendingPathComponent("handoff-log.json"))
        func report() throws -> Data {
            try JSONSerialization.data(withJSONObject: HandoffReport.snapshot(
                manager: manager, days: 2, now: now, runs: [], childStore: children, log: log, notes: true), options: [.sortedKeys])
        }
        let direct = try report()
        let read = try TabInsight.read(closed[0].uuidString, turns: 5, full: true, manager: manager, store: children)
        TabInsight.savedTabs = .read(.tab(closed[0].uuidString.lowercased()), open: Set(manager.sessions.map(\.id)))
        XCTAssertEqual(try report(), direct)
        XCTAssertEqual(try TabInsight.read(closed[0].uuidString, turns: 5, full: true, manager: manager, store: children), read)
        XCTAssertNotNil(TabInsight.savedTabs?.messages[closed[0]])
        let handoffs = try XCTUnwrap((JSONSerialization.jsonObject(with: direct) as? [String: Any])?["handoffs"] as? [[String: Any]])
        XCTAssertEqual(handoffs.count, 2, "the deleted tab isn't named, the other two are")
        XCTAssertThrowsError(try TabInsight.read(gone.uuidString, turns: 5, full: true, manager: manager, store: children))
    }

    func testOnlyRequestsAboutSavedTabsReadTheDatabaseFirst() {
        typealias Saved = TabInsight.SavedTabs
        XCTAssertEqual(Saved.need(for: ["command": "handoffs", "days": 2]), .names)
        XCTAssertEqual(Saved.need(for: ["command": "tab", "action": "read", "id": "ABCDEF12"]), .tab("ABCDEF12"))
        XCTAssertEqual(Saved.need(for: ["command": "queue", "tab": "ABCDEF12"]), .tab("ABCDEF12"))
        XCTAssertNil(Saved.need(for: ["command": "handoffs", "action": "fork-status"]))
        XCTAssertNil(Saved.need(for: ["command": "tab", "action": "reply", "askID": "x"]))
        XCTAssertNil(Saved.need(for: ["command": "status"]))
    }
}
