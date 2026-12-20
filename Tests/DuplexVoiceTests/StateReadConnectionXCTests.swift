import Foundation
import XCTest
@testable import Cantrip

/// The read connection, cached row counts, cached session activity and deferred blob cleanup that
/// keep a Home search from holding up callers of the write connection.
final class StateReadConnectionXCTests: XCTestCase {
    private final class Box<T>: @unchecked Sendable {
        var value: T
        init(_ value: T) { self.value = value }
    }

    private func makeStore(_ name: String) throws -> (dir: URL, store: StateStore) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cantrip-read-conn-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (dir, try StateStore(url: dir.appendingPathComponent("state.sqlite")))
    }

    private func at(_ seconds: Double) -> Date { Date(timeIntervalSince1970: seconds) }

    /// Runs `body` on another thread; true when it returned within `seconds`.
    private func finishes(within seconds: Double, _ body: @escaping @Sendable () -> Void) -> DispatchSemaphore {
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            body()
            done.signal()
        }
        return done
    }

    private func readMeta(_ store: StateStore, _ key: String) -> String? {
        var value: String?
        try? store.database.readQuery("SELECT value FROM meta WHERE key = ?", [.text(key)]) { row in
            value = StateDatabase.columnText(row, 0)
        }
        return value
    }

    // MARK: - Read connection

    func testLongReadOnReadConnectionDoesNotBlockSessionUpdatedAt() throws {
        let (dir, store) = try makeStore("long-read")
        defer { store.close(); try? FileManager.default.removeItem(at: dir) }
        let sessionID = UUID()
        try store.ensureSessionRow(id: sessionID, title: "Tab", now: at(1_000))

        // A read that stays in the middle of its rows until released.
        func holdRead(onWriteConnection: Bool) -> (started: DispatchSemaphore, release: DispatchSemaphore, finished: DispatchSemaphore) {
            let started = DispatchSemaphore(value: 0)
            let release = DispatchSemaphore(value: 0)
            let finished = finishes(within: 0) {
                let onRow: (OpaquePointer) -> Void = { _ in
                    started.signal()
                    release.wait()
                }
                if onWriteConnection {
                    try? store.database.query("SELECT 1", [], onRow)
                } else {
                    try? store.database.readQuery("SELECT 1", [], onRow)
                }
            }
            return (started, release, finished)
        }

        let read = holdRead(onWriteConnection: false)
        XCTAssertEqual(read.started.wait(timeout: .now() + 5), .success)
        let seen = Box<Date?>(nil)
        let lookup = finishes(within: 5) { seen.value = store.sessionUpdatedAt(sessionID) }
        XCTAssertEqual(lookup.wait(timeout: .now() + 5), .success,
                       "sessionUpdatedAt must not wait for a read on the read connection")
        XCTAssertEqual(seen.value, at(1_000))
        let write = finishes(within: 5) { try? store.ensureSessionRow(id: sessionID, now: self.at(2_000)) }
        XCTAssertEqual(write.wait(timeout: .now() + 5), .success, "a write must not wait for that read either")
        read.release.signal()
        XCTAssertEqual(read.finished.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(store.sessionUpdatedAt(sessionID), at(2_000))

        // Control: the same read on the write connection does hold the lookup until it ends.
        let held = holdRead(onWriteConnection: true)
        XCTAssertEqual(held.started.wait(timeout: .now() + 5), .success)
        let blocked = finishes(within: 0) { _ = store.sessionUpdatedAt(sessionID) }
        XCTAssertEqual(blocked.wait(timeout: .now() + 0.3), .timedOut,
                       "control: a long read on the write connection blocks sessionUpdatedAt")
        held.release.signal()
        XCTAssertEqual(blocked.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(held.finished.wait(timeout: .now() + 5), .success)
    }

    func testReadConnectionSeesCommitsAndItsOwnOpenTransaction() throws {
        let (dir, store) = try makeStore("visibility")
        defer { store.close(); try? FileManager.default.removeItem(at: dir) }

        try store.database.setMeta("probe", value: "one")
        XCTAssertEqual(readMeta(store, "probe"), "one", "a committed write is visible to the next read")

        try store.database.inTransaction {
            try store.database.setMeta("probe", value: "two")
            XCTAssertEqual(readMeta(store, "probe"), "two",
                           "a thread inside its own transaction reads its uncommitted rows")
        }
        XCTAssertEqual(readMeta(store, "probe"), "two")

        // Another thread's open transaction: the reader neither waits for it nor sees it.
        let inside = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let writer = finishes(within: 0) {
            try? store.database.inTransaction {
                try store.database.setMeta("probe", value: "three")
                inside.signal()
                release.wait()
            }
        }
        XCTAssertEqual(inside.wait(timeout: .now() + 5), .success)
        let seen = Box<String?>(nil)
        let reader = finishes(within: 5) { seen.value = self.readMeta(store, "probe") }
        XCTAssertEqual(reader.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(seen.value, "two")
        release.signal()
        XCTAssertEqual(writer.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(readMeta(store, "probe"), "three")
    }

    // MARK: - Cached row counts

    func testCachedRowCountFollowsEveryWrite() throws {
        let (dir, store) = try makeStore("counts")
        defer { store.close(); try? FileManager.default.removeItem(at: dir) }
        let database = store.database
        func insert(_ db: StateDatabase, _ path: String) throws {
            try db.run(
                "INSERT INTO memory_fts(body, heading, path, stamp, kind) VALUES (?, ?, ?, 0, 0)",
                [.text("juniper watermark \(path)"), .text("Heading"), .text(path)]
            )
        }
        func direct() -> Int64 {
            var count: Int64 = -1
            try? database.query("SELECT COUNT(*) FROM memory_fts") { count = StateDatabase.columnInt64($0, 0) }
            return count
        }

        XCTAssertEqual(database.cachedRowCount(of: "memory_fts"), 0)
        try insert(database, "a.md")
        try insert(database, "b.md")
        XCTAssertEqual(database.cachedRowCount(of: "memory_fts"), 2)

        // Unchanged table: answered from the cache, even while other tables are written.
        let scans = database.rowCountScans
        try store.ensureSessionRow(id: UUID(), title: "Other table", now: at(10))
        try database.setMeta("unrelated", value: "1")
        XCTAssertEqual(database.cachedRowCount(of: "memory_fts"), 2)
        XCTAssertEqual(database.cachedRowCount(of: "memory_fts"), 2)
        XCTAssertEqual(database.rowCountScans, scans, "no recount while the table is untouched")

        try database.run("DELETE FROM memory_fts WHERE path = ?", [.text("a.md")])
        XCTAssertEqual(database.cachedRowCount(of: "memory_fts"), 1)
        XCTAssertEqual(database.rowCountScans, scans + 1)

        // A count taken inside a transaction that then rolls back must not survive it.
        struct Abort: Error {}
        XCTAssertThrowsError(try database.inTransaction {
            try database.execute("DELETE FROM memory_fts")
            XCTAssertEqual(database.cachedRowCount(of: "memory_fts"), 0)
            throw Abort()
        })
        XCTAssertEqual(database.cachedRowCount(of: "memory_fts"), 1)

        // A count taken by another thread between a write and its COMMIT saw the old rows.
        let inside = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let writer = finishes(within: 0) {
            try? database.inTransaction {
                try insert(database, "c.md")
                inside.signal()
                release.wait()
            }
        }
        XCTAssertEqual(inside.wait(timeout: .now() + 5), .success)
        let midway = Box<Int64>(-1)
        let reader = finishes(within: 5) { midway.value = database.cachedRowCount(of: "memory_fts") }
        // The count's cross-process check asks the write connection, so it returns after COMMIT.
        release.signal()
        XCTAssertEqual(writer.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(reader.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(database.cachedRowCount(of: "memory_fts"), 2)
        XCTAssertEqual(database.cachedRowCount(of: "memory_fts"), direct())

        // A commit from another connection (the CLI in another process) drops the count too.
        let other = try StateDatabase(url: database.url)
        defer { other.close() }
        try insert(other, "d.md")
        XCTAssertEqual(database.cachedRowCount(of: "memory_fts"), 3)
        XCTAssertEqual(database.cachedRowCount(of: "memory_fts"), direct())
    }

    // MARK: - Cached session activity

    func testCachedSessionUpdatedAtMirrorsEveryWrite() throws {
        let (dir, store) = try makeStore("activity")
        defer { store.close(); try? FileManager.default.removeItem(at: dir) }
        let id = UUID()
        func expect(_ expected: Date?, _ id: UUID, line: UInt = #line) {
            XCTAssertEqual(store.cachedSessionUpdatedAt(id), expected, "cached", line: line)
            XCTAssertEqual(store.sessionUpdatedAt(id), expected, "stored", line: line)
        }
        func row(_ id: UUID, updated: Date) -> StateStore.SessionRow {
            StateStore.SessionRow(
                id: id, title: "Tab", customTitle: nil, workdir: nil, backend: nil, sectionID: nil,
                isLocked: false, isHomeRun: false, specialistAgentID: nil, metadataJSON: nil,
                lastSeq: 0, createdAt: updated, updatedAt: updated
            )
        }

        expect(nil, id)
        try store.ensureSessionRow(id: id, title: "Tab", now: at(100))
        expect(at(100), id)
        try store.ensureSessionRow(id: id, now: at(50))
        expect(at(100), id)
        try store.upsertSession(row(id, updated: at(70)))
        expect(at(70), id)
        _ = try store.appendSessionEvent(
            sessionID: id, runID: UUID(), kind: "output", timestamp: at(300), payloadData: Data("{}".utf8)
        )
        expect(at(300), id)
        try store.saveMessages(sessionID: id, messages: [ChatMessage(role: .user, text: "hello")], now: at(400))
        expect(at(400), id)
        try store.saveMessages(sessionID: id, messages: [ChatMessage(role: .user, text: "again")], now: at(350))
        expect(at(400), id)

        // An event for a session that was known to have no row creates it.
        let fresh = UUID()
        expect(nil, fresh)
        _ = try store.appendSessionEvent(
            sessionID: fresh, runID: UUID(), kind: "output", timestamp: at(500), payloadData: Data("{}".utf8)
        )
        expect(at(500), fresh)

        // A rolled-back write leaves the cache with what the table has.
        struct Abort: Error {}
        let undone = UUID()
        expect(nil, undone)
        XCTAssertThrowsError(try store.database.inTransaction {
            try store.ensureSessionRow(id: undone, now: self.at(900))
            try store.upsertSession(row(id, updated: self.at(950)))
            throw Abort()
        })
        expect(nil, undone)
        expect(at(400), id)

        try store.deleteSession(id)
        expect(nil, id)
        try store.ensureSessionRow(id: id, now: at(20))
        expect(at(20), id)

        // A known session is answered without the write connection: hold its lock and ask.
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let holder = finishes(within: 0) {
            try? store.database.query("SELECT 1") { _ in
                started.signal()
                release.wait()
            }
        }
        XCTAssertEqual(started.wait(timeout: .now() + 5), .success)
        let seen = Box<Date?>(nil)
        let cached = finishes(within: 5) { seen.value = store.cachedSessionUpdatedAt(id) }
        XCTAssertEqual(cached.wait(timeout: .now() + 5), .success,
                       "the cached time must not wait for the write connection")
        XCTAssertEqual(seen.value, at(20))
        let uncached = finishes(within: 0) { _ = store.sessionUpdatedAt(id) }
        XCTAssertEqual(uncached.wait(timeout: .now() + 0.3), .timedOut,
                       "control: the uncached lookup waits for the write connection")
        release.signal()
        XCTAssertEqual(uncached.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(holder.wait(timeout: .now() + 5), .success)
    }

    // MARK: - Deferred blob cleanup

    func testRetrievalLeavesBlobCleanupToTheBackground() throws {
        let (dir, store) = try makeStore("prune")
        defer { store.close(); try? FileManager.default.removeItem(at: dir) }
        func orphan(_ byte: UInt8) throws -> URL {
            let hash = try store.database.storeBlob(Data(repeating: byte, count: 70_000))
            return store.blobsDirectory.appendingPathComponent("\(String(hash.prefix(2)))/\(hash).blob")
        }
        let exists = { (url: URL) in FileManager.default.fileExists(atPath: url.path) }

        // Hold the maintenance queue so the cleanup can't run yet: retrieval must still return.
        let gate = DispatchSemaphore(value: 0)
        store.maintenanceQueue.async { gate.wait() }
        let first = try orphan(7)
        let result = HomeFTS5Retrieval.retrieve(
            query: "juniper watermark retention decision", store: store, scopes: [.handoffs]
        )
        XCTAssertTrue(result.snippets.isEmpty)
        XCTAssertTrue(exists(first), "retrieval returned without waiting for the blob cleanup")
        gate.signal()
        store.waitForBackgroundMaintenance()
        XCTAssertFalse(exists(first), "the cleanup still runs, behind the turn")

        // Every other caller keeps the cleanup inline.
        let second = try orphan(9)
        try store.syncHandoffsFTSIfNeeded(requireMaskingReady: true)
        XCTAssertFalse(exists(second))
    }
}
