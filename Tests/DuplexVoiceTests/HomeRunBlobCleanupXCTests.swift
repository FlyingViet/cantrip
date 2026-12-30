import XCTest
@testable import Cantrip

/// Retiring a Home background run deletes its transcript. The blob cleanup that follows scans
/// every row that can reference a blob, which took 2.5 to 7.4 s on a large database and ran on
/// the main thread. It now runs on the store's maintenance queue, and a blob that is being
/// referenced while it runs is kept.
final class HomeRunBlobCleanupXCTests: XCTestCase {
    private func blobFile(_ store: StateStore, _ hash: String) -> URL {
        store.blobsDirectory.appendingPathComponent("\(String(hash.prefix(2)))/\(hash).blob")
    }

    private func blobHash(_ store: StateStore, session: UUID) throws -> String {
        var hash: String?
        try store.database.query("SELECT payload_blob_hash FROM messages WHERE session_id = ?",
                                 [.text(session.uuidString)]) { row in
            hash = StateDatabase.columnOptionalText(row, 0)
        }
        return try XCTUnwrap(hash, "a message over 64 KB is stored as a blob")
    }

    /// The real retire path: `discardCantripHomeRun` -> `deleteTranscript` -> `deleteSession`.
    @MainActor
    func testRetiringAHomeRunLeavesTheBlobScanOffTheMainThread() throws {
        let store = StateStore.shared  // a scratch store under XCTest (CantripPaths.isXCTestHost)
        let runID = UUID()
        try store.saveMessages(sessionID: runID, messages: [
            ChatMessage(role: .assistant, text: String(repeating: "background run output ", count: 4_000)),
        ], sessionTitle: "Background run")
        let file = blobFile(store, try blobHash(store, session: runID))
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))

        // Hold the maintenance queue: if the retire scanned inline, the blob would be gone on return.
        // Cleanups that earlier tests left queued go first, or one of them would remove it. Wait for the
        // hold itself: one queued while an earlier cleanup finishes would still run before it.
        // Loading the secrets starts one too. Many, so that one on another queue would run into the retire.
        for _ in 0..<2_000 { SecretRedaction.update([]) }
        let held = DispatchSemaphore(value: 0), gate = DispatchSemaphore(value: 0)
        store.maintenanceQueue.async { held.signal(); gate.wait() }
        held.wait()
        let run = ChatSession(id: runID, cantripHomeRun: true)
        run.discardCantripHomeRun()
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path),
                      "retiring the run returned without scanning for unreferenced blobs on the main thread")
        var rows: Int64 = -1
        try store.database.query("SELECT COUNT(*) FROM messages WHERE session_id = ?", [.text(runID.uuidString)]) { row in
            rows = StateDatabase.columnInt64(row, 0)
        }
        XCTAssertEqual(rows, 0, "the run's transcript rows are deleted at once")

        gate.signal()
        store.waitForBackgroundMaintenance()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "the cleanup still runs, behind the retire")
    }

    /// A cleanup that starts between a blob being stored and the row that references it being
    /// written must not delete it.
    func testABlobReferencedDuringACleanupSurvivesIt() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("blob-race-\(UUID().uuidString)")
        let store = try StateStore(url: dir.appendingPathComponent("state.sqlite"),
                                   blobsDirectory: dir.appendingPathComponent("blobs"))
        defer { store.close(); try? FileManager.default.removeItem(at: dir) }

        let sessionID = UUID()
        let payload = Data(String(repeating: "x", count: 70_000).utf8)
        let cleanup = DispatchGroup()
        var pruned: Int?
        store.database.blobStoredHookForTesting = { _ in
            // Start a full cleanup from another thread right after the blob is indexed, and give
            // it time to finish if nothing holds it back.
            store.database.blobStoredHookForTesting = nil
            cleanup.enter()
            DispatchQueue.global().async {
                pruned = try? store.database.pruneUnreferencedBlobs()
                cleanup.leave()
            }
            _ = cleanup.wait(timeout: .now() + 1)
        }
        _ = try store.appendSessionEvent(sessionID: sessionID, runID: UUID(), kind: "tool_result",
                                         timestamp: Date(), payloadData: payload)
        XCTAssertEqual(cleanup.wait(timeout: .now() + 10), .success)

        var hash: String?
        try store.database.query("SELECT payload_blob_hash FROM session_events WHERE session_id = ?",
                                 [.text(sessionID.uuidString)]) { row in
            hash = StateDatabase.columnOptionalText(row, 0)
        }
        let referenced = try XCTUnwrap(hash)
        XCTAssertEqual(pruned, 0, "the cleanup found nothing to delete")
        XCTAssertTrue(FileManager.default.fileExists(atPath: blobFile(store, referenced).path),
                      "the referenced blob's file survived the cleanup")
        XCTAssertEqual(try store.database.loadBlob(hash: referenced), payload, "and still loads")
    }
}
