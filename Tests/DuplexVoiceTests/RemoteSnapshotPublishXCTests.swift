import XCTest
@testable import Cantrip

/// The remote snapshot's publishes: the Home task list is encoded only when it changed and never on
/// the main thread, clients get the bytes they always got, `homeRevisions` never names a list that
/// isn't in the snapshot yet, and a burst of changes shares a capped number of publishes.
@MainActor
final class RemoteSnapshotPublishXCTests: XCTestCase {
    private var savedHomeEnabled = false
    private var savedRebuild: (@Sendable (CardDocument.Refresh) async -> CardDocument?)!
    private var created: [UUID] = []
    private var servers: [RemoteControlServer] = []
    private var managers: [SessionManager] = []  // a server holds its own weakly
    private var store: CantripHomeStore { .shared }

    override func setUp() async throws {
        savedHomeEnabled = AppSettings.shared.cantripHomeEnabled
        AppSettings.shared.cantripHomeEnabled = true
        savedRebuild = LiveCards.shared.rebuild
        LiveCards.shared.rebuild = { _ in nil }  // no network
        LiveCards.shared.reset()
    }

    override func tearDown() async throws {
        servers.forEach { $0.detachMVCCObservers() }
        created.forEach { try? store.delete(id: $0) }
        LiveCards.shared.rebuild = savedRebuild
        LiveCards.shared.reset()
        AppSettings.shared.cantripHomeEnabled = savedHomeEnabled
    }

    // MARK: - Fixture

    private func server(_ sessions: [ChatSession] = []) -> RemoteControlServer {
        let manager = SessionManager()
        manager.sessions.append(contentsOf: sessions)
        managers.append(manager)
        let server = RemoteControlServer(manager: manager, sseBroker: RemoteSSEBroker())
        servers.append(server)
        server.attachMVCCObservers()
        return server
    }

    @discardableResult
    private func addTask(_ title: String, records: Int = 0, text: String = "Sample note.") throws -> UUID {
        let days = ["2026-12-20", "2026-12-24", "2099-01-02"]
        let object: [String: Any] = [
            "title": title, "prompt": "Report the sample status.",
            "schedule": ["kind": "weekdays", "summary": "Weekdays at 9 AM", "timeZone": "UTC",
                         "weekdays": [2, 3, 4, 5, 6], "hour": 9, "minute": 0] as [String: Any],
            "workspace": [
                "recordLabel": "Item", "recordLabelPlural": "Items", "icon": "tray",
                "fields": [["key": "name", "label": "Name", "kind": "text", "required": true],
                           ["key": "due", "label": "Due", "kind": "date", "required": false],
                           ["key": "note", "label": "Note", "kind": "longText", "required": false]],
                "list": ["titleField": "name", "subtitleFields": ["due"]] as [String: Any],
                "detailSections": [["title": "Details", "fields": ["name", "due", "note"]] as [String: Any]],
                "cards": [["kind": "list", "title": "Upcoming", "dateField": "due"]],
            ] as [String: Any],
            "initialRecords": (0..<records).map { ["name": "Item \($0)", "due": days[$0 % 3], "note": "\($0) \(text)"] },
        ]
        let proposal = try JSONDecoder().decode(CantripHomeTaskProposal.self,
                                                from: JSONSerialization.data(withJSONObject: object))
        let id = try store.create(proposal).id
        created.append(id)
        return id
    }

    private func finishRun(of task: UUID, cards: [CardDocument] = []) {
        let run = UUID()
        XCTAssertTrue(store.beginTaskRun(taskID: task, runID: run, at: Date()))
        store.complete(runID: run, status: "succeeded", summary: "Checked.", cards: cards)
    }

    private func forecast(_ title: String, updatedAt: Date) -> CardDocument {
        var header = CardDocument.Block(type: "header")
        header.title = title
        return CardDocument(id: "weather-sample", type: "weather", source: .init(kind: "resolver", updatedAt: updatedAt),
                            blocks: [header], refresh: .init(kind: "weather", place: "Sample City", unit: "F"))
    }

    /// Lets the main queue run until `condition` holds.
    private func wait(_ what: String, seconds: TimeInterval = 30, until condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < deadline else { return XCTFail("timed out: \(what)") }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    private func settle(_ server: RemoteControlServer) async throws {
        try await wait("the current list is in the snapshot") {
            !server.mvccPublishScheduled && self.isCurrent(server)
        }
    }

    private func isCurrent(_ server: RemoteControlServer) -> Bool {
        guard let snap = server.mvccHub.currentSnapshot(), snap.homeTasksSeparateJSON != nil else { return false }
        return snap.homeTasksRevision == store.revision.uuidString
            && snap.homeTasksRevisionWithLiveCards == store.revisionWithLiveCards
            && Self.tasksRevision(snap.homeRevisionsJSON) == store.revision.uuidString
    }

    private nonisolated static func tasksRevision(_ json: Data?) -> String? {
        guard let json, let object = try? JSONSerialization.jsonObject(with: json) as? [String: Any] else { return nil }
        return (object["tasksRevision"] as? String)?.replacingOccurrences(of: ".warn", with: "")
    }

    // MARK: - Reuse

    func testRepeatedPublishesWithAnUnchangedListEncodeNothing() async throws {
        let task = try addTask("Reuse", records: 5)
        let server = server([ChatSession()])
        try await settle(server)
        let encoded = server.homeTasksPublisher.encodeCount
        let publishes = server.mvccFullPublishes
        for _ in 0..<50 { server.publishMVCCSnapshot() }
        XCTAssertEqual(server.mvccFullPublishes, publishes + 50)
        XCTAssertTrue(isCurrent(server), "each publish carries the list")
        XCTAssertEqual(server.homeTasksPublisher.encodeCount, encoded, "50 publishes of an unchanged list encoded it again")

        finishRun(of: task)
        try await settle(server)
        XCTAssertGreaterThan(server.homeTasksPublisher.encodeCount, encoded, "a changed list is encoded")
        print("snapshot-publish reuse: 50 publishes, 0 lists encoded; a finished run: \(server.homeTasksPublisher.encodeCount - encoded) lists")
    }

    // MARK: - Identical output

    func testBothVariantsAreByteForByteTheExistingEncodersOutput() async throws {
        let task = try addTask("Identical", records: 9, text: "Emoji 👩‍👧, quotes \"x\", slashes a/b, \u{2028} and é.")
        let stale = Date().addingTimeInterval(-20 * 60)
        finishRun(of: task, cards: [forecast("Older run", updatedAt: stale)])
        finishRun(of: task, cards: [forecast("Stored forecast", updatedAt: stale)])
        LiveCards.shared.rebuild = { [rebuilt = forecast("Rebuilt forecast", updatedAt: Date())] _ in rebuilt }
        let server = server()
        // The publish itself starts the stale forecast's rebuild, which changes the full list only.
        try await wait("the forecast is rebuilt") {
            server.mvccHub.currentSnapshot()?.homeTasksFullJSON.map { String(decoding: $0, as: UTF8.self) }?
                .contains("Rebuilt forecast") == true
        }
        try await settle(server)

        // The tasks as every publish built them until 2026-12-21, on the main actor.
        func asBefore(separateLiveCards: Bool, now: Date = Date()) -> [CantripHomeTask] {
            store.tasks.map { task in
                var task = task
                for index in task.runs.indices {
                    guard let cards = task.runs[index].cards else { continue }
                    if separateLiveCards {
                        task.runs[index].cards = cards.map { card in
                            var shown = card.presented
                            if index == 0, card.refresh != nil { shown.live = true }
                            return shown
                        }
                        continue
                    }
                    let live = index == 0 && now.timeIntervalSince(task.runs[index].finishedAt) < LiveCards.liveWindow
                    task.runs[index].cards = cards.map { LiveCards.shared.presented($0, live: live, now: now) }
                }
                return task
            }
        }

        func check(_ what: String) throws {
            let snap = try XCTUnwrap(server.mvccHub.currentSnapshot())
            let warning = store.storageError ?? Consolidator.healthWarning
            let separate = CantripHomeTasksSnapshot(tasks: store.tasks, revision: store.revision.uuidString,
                                                    error: warning, separateLiveCards: true)
            let full = CantripHomeTasksSnapshot(tasks: store.tasks, revision: store.revisionWithLiveCards,
                                                error: warning, separateLiveCards: false)
            XCTAssertEqual(snap.homeTasksSeparateJSON, try RemoteControlServer.stableEncoder.encode(separate), what)
            XCTAssertEqual(snap.homeTasksFullJSON, try RemoteControlServer.stableEncoder.encode(full), what)
            XCTAssertNotEqual(snap.homeTasksSeparateJSON, snap.homeTasksFullJSON)
            for (built, variant) in [(separate, true), (full, false)] {
                XCTAssertEqual(try RemoteControlServer.stableEncoder.encode(built.tasks),
                               try RemoteControlServer.stableEncoder.encode(asBefore(separateLiveCards: variant)), what)
            }
            XCTAssertEqual(snap.homeTasksRevision, store.revision.uuidString)
            XCTAssertEqual(snap.homeTasksRevisionWithLiveCards, store.revisionWithLiveCards)
        }
        try check("a list just encoded")
        server.publishMVCCSnapshot()
        try check("the same list, reused")
        try addTask("Another", records: 3)
        try await settle(server)
        try check("after a change")
    }

    /// What else the bytes depend on: the day a workspace card counts from, and a run's cards
    /// that stop being live 24 hours after it, with no change of revision.
    func testTheClockAndWarningsMakeANewList() throws {
        let task = try addTask("Clock", records: 3)
        finishRun(of: task, cards: [forecast("Stored", updatedAt: Date())])
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let noon = utc.startOfDay(for: Date()).addingTimeInterval(12 * 3_600)
        func key(_ now: Date, warning: String? = nil) -> RemoteHomeTasksPublisher.Key {
            .init(store: store, storageError: nil, warning: warning, now: now, calendar: utc)
        }
        XCTAssertEqual(key(noon), key(noon.addingTimeInterval(60)))
        XCTAssertNotEqual(key(noon), key(noon.addingTimeInterval(13 * 3_600)), "another day")
        XCTAssertNotEqual(key(noon), key(noon, warning: "Sample warning"))
        let finished = try XCTUnwrap(store.tasks.first { $0.id == task }?.runs.first?.finishedAt)
        let expiry = finished.addingTimeInterval(LiveCards.liveWindow)
        XCTAssertNotEqual(key(expiry.addingTimeInterval(-1)).liveRuns, key(expiry.addingTimeInterval(1)).liveRuns,
                          "the forecast stopped being live")
    }

    // MARK: - Ordering

    /// Every `homeRevisions` tick is checked, as it is sent, against the snapshot a client would
    /// read next, while the encoding is held back and then overtaken by more changes.
    func testAHomeRevisionsTickNeverLeavesBeforeTheListItNames() async throws {
        let task = try addTask("Ordering", records: 2)
        let chat = ChatSession()
        let server = server([chat])
        try await settle(server)

        final class Ticks: @unchecked Sendable {
            private let lock = NSLock()
            private var sent: [(revision: String, inSnapshot: Bool)] = []
            var all: [(revision: String, inSnapshot: Bool)] { lock.withLock { sent } }
            func add(_ revision: String, _ inSnapshot: Bool) { lock.withLock { sent.append((revision, inSnapshot)) } }
        }
        let ticks = Ticks()
        let hub = server.mvccHub
        server.sseBroker.broadcastObserver = { event, payload in
            guard event == "homeRevisions", let revision = Self.tasksRevision(payload) else { return }
            let list = hub.currentSnapshot()?.homeTasksSeparateJSON
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            ticks.add(revision, list?["revision"] as? String == revision)
        }
        let gate = DispatchSemaphore(value: 0)
        let encode = server.homeTasksPublisher.encode
        server.homeTasksPublisher.encode = { snapshot in
            XCTAssertFalse(Thread.isMainThread, "the list was encoded on the main thread")
            gate.wait()
            return encode(snapshot)
        }

        let before = store.revision.uuidString
        finishRun(of: task)
        let changed = store.revision.uuidString
        chat.statusText = "Still published"
        try await wait("the publish after the change") {
            !server.mvccPublishScheduled && hub.currentSnapshot()?.homeTasksRevision == changed
        }
        let held = try XCTUnwrap(hub.currentSnapshot())
        XCTAssertNil(held.homeTasksSeparateJSON, "reads go to the main actor until the new list is encoded")
        XCTAssertEqual(Self.tasksRevision(held.homeRevisionsJSON), before, "a new event stream isn't told of it either")
        XCTAssertEqual(held.sessionsByID[chat.id]?.statusText, "Still published", "tabs don't wait for the list")
        XCTAssertFalse(ticks.all.contains { $0.revision == changed }, "tick sent before its list: \(ticks.all)")

        // More changes while the first list is still being encoded; then let everything through.
        for _ in 0..<5 { finishRun(of: task); server.publishMVCCSnapshot() }
        for _ in 0..<100 { gate.signal() }
        try await settle(server)
        try await wait("the last tick") { ticks.all.last?.revision == self.store.revision.uuidString }
        XCTAssertEqual(ticks.all.filter { !$0.inSnapshot }.map(\.revision), [], "ticks sent before their list")
        print("snapshot-publish order: \(ticks.all.count) ticks, \(ticks.all.filter { !$0.inSnapshot }.count) before their list")
    }

    // MARK: - Cap and final state

    func testABurstIsPublishedWithinTheCapAndEndsWithItsLastState() async throws {
        let task = try addTask("Burst", records: 2)
        let chat = ChatSession()
        let server = server([chat])
        try await settle(server)
        XCTAssertEqual(server.mvccPublishInterval, .milliseconds(100))

        let publishes = server.mvccFullPublishes
        let start = DispatchTime.now()
        func elapsed(since time: DispatchTime = start) -> Double {
            Double(DispatchTime.now().uptimeNanoseconds - time.uptimeNanoseconds) / 1e9
        }
        var calls = 0
        while elapsed() < 1 {
            for _ in 0..<5 { calls += 1; server.scheduleMVCCPublish() }
            try await Task.sleep(for: .milliseconds(1))  // separate main-queue turns
        }
        finishRun(of: task)
        chat.statusText = "Last state"
        let last = DispatchTime.now()
        func statusShown() -> Bool {
            server.mvccHub.currentSnapshot()?.sessionsStatusJSON
                .map { String(decoding: $0, as: UTF8.self).contains("Last state") } == true
        }
        try await wait("the last state") { self.isCurrent(server) && statusShown() }
        let delay = elapsed(since: last)
        try await settle(server)
        let rebuilds = server.mvccFullPublishes - publishes
        let allowed = Int(elapsed() / 0.1) + 2
        XCTAssertGreaterThan(calls, rebuilds)
        XCTAssertLessThanOrEqual(rebuilds, allowed, "\(calls) calls")
        print("snapshot-publish burst: \(calls) calls in 1 s, \(rebuilds) rebuilds (at most \(allowed)), "
            + "last state published \(Int(delay * 1_000)) ms after the last change")
        // Nothing more is published once the burst is over.
        let final = server.mvccFullPublishes
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(server.mvccFullPublishes, final)
    }

    /// While a full publish waits, streamed text still reaches readers when its main-queue turn ends.
    func testStreamedTextIsReadableAfterItsTurnWhileThePublishWaits() async throws {
        let chat = ChatSession()
        chat.messages = [ChatMessage(role: .user, text: "Go"), ChatMessage(role: .assistant, text: "")]
        let server = server([chat])
        RemoteControlServer.activeServer = server
        defer { RemoteControlServer.activeServer = nil; chat.watchdog?.invalidate() }
        try await settle(server)
        server.mvccPublishInterval = .seconds(600)
        server.mvccPublishesSpreadUntil = .now() + .seconds(1_200)
        let publishes = server.mvccFullPublishes
        for step in 0..<20 {
            chat.handle(.textDelta("word\(step) "))
            await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
            XCTAssertEqual(server.mvccHub.currentSnapshot()?.sessionsByID[chat.id]?.messages.last?.text,
                           chat.messages.last?.text)
        }
        XCTAssertEqual(server.mvccFullPublishes, publishes, "the full publish is still waiting")
        XCTAssertTrue(server.mvccPublishScheduled)
        server.detachMVCCObservers()
        XCTAssertNil(server.mvccPublishTimer, "a stopped server publishes nothing later")
        XCTAssertNil(server.mvccHub.currentSnapshot())
    }

    // MARK: - Cost

    /// Prints the main-thread time of one publish with a list as large as a busy Mac's (13 tasks,
    /// 312 records, 1.3 MB). Not a limit: it depends on the machine.
    func testMainThreadCostOfAPublishWithALargeList() async throws {
        let text = String(repeating: "A sentence of sample notes, with \"quotes\" and a path a/b. ", count: 66)
        for index in 0..<13 { try addTask("Large \(index)", records: 24, text: text) }
        let server = server((0..<9).map { _ in ChatSession() })
        try await Task.sleep(for: .seconds(1))
        func median(_ runs: Int, _ prepare: () -> Void = {}) -> Double {
            var times: [Double] = []
            for _ in 0..<runs {
                prepare()
                let start = DispatchTime.now().uptimeNanoseconds
                server.publishMVCCSnapshot()
                times.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
            }
            return times.sorted()[runs / 2]
        }
        let unchanged = median(15)
        let changed = median(15) { self.finishRun(of: self.created[0]) }
        print(String(format: "snapshot-publish cost: list unchanged %.2f ms, list changed %.2f ms on the main thread",
                     unchanged, changed))
    }
}
