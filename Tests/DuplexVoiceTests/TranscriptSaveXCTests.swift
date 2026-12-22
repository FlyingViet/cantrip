import os
import XCTest
@testable import Cantrip

/// Saving a tab's transcript held the engine's main thread for as long as the database took: 3 to
/// 5 s in the samples of 2026-12-21. Saves now run behind it, in order; reads, deletes and exits
/// wait for them.
@MainActor
final class TranscriptSaveXCTests: XCTestCase {
    private let slow: TimeInterval = 1

    /// Another thread holds the write connection for `slow` seconds, as a long transaction does.
    private func slowDown(_ store: StateStore) {
        let holding = DispatchSemaphore(value: 0)
        let seconds = slow
        Thread.detachNewThread {
            store.database.locked {
                holding.signal()
                Thread.sleep(forTimeInterval: seconds)
            }
        }
        holding.wait()
    }

    private func seconds(_ body: () throws -> Void) rethrows -> TimeInterval {
        let start = DispatchTime.now().uptimeNanoseconds
        try body()
        return Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
    }

    private func scratchStore() throws -> (StateStore, URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("transcript-saves-\(UUID().uuidString)")
        let store = try StateStore(url: directory.appendingPathComponent("state.sqlite"),
                                   blobsDirectory: directory.appendingPathComponent("blobs"))
        return (store, directory)
    }

    private func rows(_ store: StateStore, _ session: UUID) throws -> Int64 {
        var count: Int64 = -1
        try store.database.query("SELECT COUNT(*) FROM messages WHERE session_id = ?", [.text(session.uuidString)]) {
            count = StateDatabase.columnInt64($0, 0)
        }
        return count
    }

    func testASlowDatabaseDoesNotHoldUpTheMainThreadWhenATabIsSaved() throws {
        let store = StateStore.shared  // a scratch store under XCTest
        let tab = ChatSession()
        defer { tab.deleteTranscript() }
        tab.messages = [ChatMessage(role: .user, text: "First request")]
        tab.persistTranscript()
        store.waitForTranscriptSaves()

        tab.messages.append(ChatMessage(role: .assistant, text: "First reply"))
        slowDown(store)
        let blocked = seconds { tab.persistTranscript() }
        print(String(format: "transcript save: main thread held %.1f ms while the database was busy for %.0f ms", blocked * 1000, slow * 1000))
        XCTAssertLessThan(blocked, slow / 4, "the save waited for the database on the main thread")
        XCTAssertEqual(try store.loadMessages(sessionID: tab.id).map(\.text), ["First request", "First reply"])
    }

    func testSavesKeepTheirOrderAndAReadRightAfterOneSeesIt() throws {
        let store = StateStore.shared
        let tab = ChatSession()
        defer { tab.deleteTranscript() }
        let word = "zebrafinch\(Int.random(in: 1000...9999))"
        slowDown(store)
        var ids: [UUID] = []
        for index in 1...4 {
            // Each save adds a message and changes the one before it.
            if var last = tab.messages.popLast() { last.text = "\(word) final \(index - 1)"; tab.messages.append(last) }
            let message = ChatMessage(role: .assistant, text: "\(word) draft \(index)")
            tab.messages.append(message)
            ids.append(message.id)
            tab.persistTranscript()
        }
        XCTAssertTrue(store.sessionExists(tab.id), "a tab whose first save is still running exists")
        let expected = ["\(word) final 1", "\(word) final 2", "\(word) final 3", "\(word) draft 4"]
        XCTAssertEqual(try store.loadMessages(sessionID: tab.id).map(\.text), expected, "a read right after the saves sees all of them")
        XCTAssertEqual(store.countMessages(sessionID: tab.id), 4)
        XCTAssertEqual(try store.sessionEvents(sessionID: tab.id).filter { $0.kind == "sse_messages_saved" }.compactMap(\.messageID), ids,
                       "one saved event per save, in order")

        slowDown(store)
        tab.messages[0].text = "\(word) edited"
        tab.persistTranscript()
        let hits = try store.search(query: word, scopes: [.messages], limit: 20)
        XCTAssertEqual(hits.count, 4, "search finds each message once")
        XCTAssertTrue(TabInsight.transcript(try XCTUnwrap(SessionManager.loadArchivedMessages(id: tab.id)), turns: nil, full: true)
            .contains("\(word) edited"), "tab read of a tab just closed")
        let changed = store.messageIDsModifiedAfterSeq(sessionID: tab.id, afterSeq: 0)
        XCTAssertEqual(changed, Set(ids), "a client's delta")
    }

    /// The state a client reads can be taken between a tab's change and the end of its save: it
    /// holds the new messages, with the sequence number from before them.
    func testAFetchDuringAPendingSaveStillReturnsTheNewMessages() throws {
        let store = StateStore.shared
        let tab = ChatSession()
        defer { tab.deleteTranscript() }
        tab.messages = [ChatMessage(role: .user, text: "Earlier prompt"), ChatMessage(role: .assistant, text: "Earlier reply")]
        tab.persistTranscript()
        store.waitForTranscriptSaves()
        let cursor = tab.latestSeq
        func fetch(_ messages: [ChatMessage], at seq: UInt64, after: UInt64) throws -> RemoteHistory.DeltaPlan {
            try XCTUnwrap(RemoteHistory.resolveDeltaWindow(
                messages: messages, end: messages.endIndex, liveReplyID: nil, afterMessageID: nil,
                afterSeq: after, currentSeq: seq, isPrivateOrLocalPrivate: false,
                fetchEvents: { after, limit in
                    ((try? store.sessionEvents(sessionID: tab.id, afterSeq: after, limit: limit)) ?? []).filter { $0.seq <= seq }
                },
                fetchMessageIDsAfterSeq: { store.messageIDsModifiedAfterSeq(sessionID: tab.id, afterSeq: $0) }))
        }
        let idle = try fetch(tab.messages, at: cursor, after: cursor)
        XCTAssertEqual(idle.start, 2, "caught up: nothing to send")
        XCTAssertNil(idle.deltaAnchorID, "an empty delta names no anchor")

        let new = [ChatMessage(role: .user, text: "New prompt"), ChatMessage(role: .assistant, text: "New reply")]
        tab.messages.append(contentsOf: new)
        slowDown(store)
        tab.persistTranscript()
        let during = try fetch(tab.messages, at: cursor, after: cursor)
        XCTAssertEqual(tab.messages[during.start...].map(\.id), new.map(\.id), "the messages being saved")
        XCTAssertEqual(during.deltaAnchorID, new[0].id)
        XCTAssertEqual(during.latestSeq, cursor, "the cursor stays until the state holds the save's number")

        store.waitForTranscriptSaves()
        let saved = tab.latestSeq
        XCTAssertGreaterThan(saved, cursor)
        XCTAssertEqual(try fetch(tab.messages, at: saved, after: during.latestSeq).start, 2, "the next fetch covers the save")
        XCTAssertNil(try fetch(tab.messages, at: saved, after: saved).deltaAnchorID)
    }

    func testManyThreadsCanWaitForTheSameSave() throws {
        let (store, directory) = try scratchStore()
        defer { store.close(); try? FileManager.default.removeItem(at: directory) }
        let session = UUID()
        slowDown(store)
        store.saveTranscriptInBackground(session) { store in
            _ = try? store.saveMessages(sessionID: session, messages: [ChatMessage(role: .user, text: "Once")], sessionTitle: "T")
        }
        let seen = OSAllocatedUnfairLock(initialState: [Int]())
        let waiting = DispatchGroup()
        for _ in 0..<8 {
            waiting.enter()
            Thread.detachNewThread {
                let count = store.countMessages(sessionID: session)
                seen.withLock { $0.append(count) }
                waiting.leave()
            }
        }
        XCTAssertEqual(waiting.wait(timeout: .now() + 20), .success)
        XCTAssertEqual(seen.withLock { $0 }, Array(repeating: 1, count: 8), "each of them saw the save")
    }

    func testQuittingAndClosingTheStoreFinishPendingSaves() throws {
        let tab = ChatSession()
        defer { tab.deleteTranscript() }
        tab.messages = [ChatMessage(role: .user, text: "Said just before the restart")]
        slowDown(.shared)
        tab.persistTranscript()
        _ = RunJournal.drainForTermination()
        XCTAssertEqual(try rows(.shared, tab.id), 1, "the exit drain waited for the save")

        let (store, directory) = try scratchStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = UUID()
        slowDown(store)
        store.saveTranscriptInBackground(session) {
            _ = try? $0.saveMessages(sessionID: session, messages: [ChatMessage(role: .user, text: "Kept")])
        }
        store.close()
        let reopened = try StateStore(url: directory.appendingPathComponent("state.sqlite"),
                                      blobsDirectory: directory.appendingPathComponent("blobs"))
        defer { reopened.close() }
        XCTAssertEqual(try reopened.loadMessages(sessionID: session).map(\.text), ["Kept"])
    }

    func testADeletedOrPrivateTabIsNotWrittenBackByAPendingSave() throws {
        let store = StateStore.shared
        let tab = ChatSession()
        tab.messages = [ChatMessage(role: .user, text: "Delete me")]
        slowDown(store)
        tab.persistTranscript()
        tab.deleteTranscript()
        store.waitForTranscriptSaves()
        XCTAssertEqual(try rows(store, tab.id), 0)
        XCTAssertFalse(store.sessionExists(tab.id))

        let secret = ChatSession()
        secret.messages = [ChatMessage(role: .user, text: "Then private")]
        slowDown(store)
        secret.persistTranscript()
        secret.isPrivate = true
        store.waitForTranscriptSaves()
        XCTAssertEqual(try rows(store, secret.id), 0)
        XCTAssertFalse(store.sessionExists(secret.id))
    }

    func testARenameAfterASaveIsNotUndoneByIt() throws {
        let store = StateStore.shared
        let tab = ChatSession()
        defer { tab.deleteTranscript() }
        tab.messages = [ChatMessage(role: .user, text: "Name me")]
        slowDown(store)
        tab.persistTranscript()
        try tab.updateTab(name: "Renamed")
        store.waitForTranscriptSaves()
        var name: String?
        try store.database.query("SELECT custom_title FROM sessions WHERE id = ?", [.text(tab.id.uuidString)]) {
            name = StateDatabase.columnOptionalText($0, 0)
        }
        XCTAssertEqual(name, "Renamed")
    }

    /// Saves, transactions that allocate a `seq`, first reads of a tab's `seq` and streamed text all
    /// share the write connection: none may wait for another in a circle.
    func testSavesReadsTransactionsAndStreamsDoNotDeadlock() throws {
        let (store, directory) = try scratchStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let sessions = (0..<4).map { _ in UUID() }
        let group = DispatchGroup()
        let rounds = 60
        func loop(_ body: @escaping (Int) -> Void) {
            group.enter()
            Thread.detachNewThread {
                for round in 0..<rounds { body(round) }
                group.leave()
            }
        }
        loop { round in
            let id = sessions[round % 4]
            store.saveTranscriptInBackground(id) {
                _ = try? $0.saveMessages(sessionID: id, messages: [ChatMessage(role: .assistant, text: "Round \(round)")])
            }
            if round % 5 == 0 { _ = try? store.loadMessages(sessionID: id) }
        }
        loop { _ in _ = store.latestSeq(for: UUID()) }
        loop { _ in
            try? store.database.inTransaction {
                _ = store.allocateSeq(for: UUID())
                _ = try store.loadMessages(sessionID: sessions[0])
            }
        }
        loop { round in
            store.bufferStreamedText(sessionID: sessions[1], runID: UUID(), messageID: UUID(), delta: "x", offset: 0, seq: UInt64(round + 1))
            store.flushStreamedText(for: sessions[1])
        }
        loop { round in
            _ = try? store.appendSessionEvent(sessionID: sessions[2], runID: UUID(), kind: "output", payloadData: Data("{}".utf8))
            if round % 20 == 0 { store.flushAllStreamedText() }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 40), .success, "a deadlock")
        store.close()
    }
}
