import Foundation
import XCTest
@preconcurrency @testable import Cantrip

/// Familiar's island level is computed from each Team room's running message total.
/// Verification gate: `suite-familiar-team-message-total`.
final class FamiliarTeamMessageTotalXCTests: XCTestCase {
    /// The island's level counts every message ever posted, so the running total must outlive the
    /// 120-message history trim and persist across reloads.
    @MainActor
    func testTeamRoomMessageTotalSurvivesTrimAndReload() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("team-total-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let url = tmpDir.appendingPathComponent("familiar-team.json")
        let store = FamiliarTeamStore(fileURL: url)
        let room = try store.createRoom(name: "Busy room", memberAgentIDs: [])
        // A post can add more than one message (the room's wrap-up note), so count what one post adds.
        _ = try await store.postUserMessage(roomID: room.id, text: "first", agents: [])
        let perPost = try XCTUnwrap(store.room(id: room.id)).messages.count
        XCTAssertGreaterThan(perPost, 0)
        let posts = FamiliarTeamStore.maximumMessagesPerRoom
        for i in 1..<posts {
            _ = try await store.postUserMessage(roomID: room.id, text: "note \(i)", agents: [])
        }
        let saved = try XCTUnwrap(store.room(id: room.id))
        XCTAssertEqual(saved.messages.count, FamiliarTeamStore.maximumMessagesPerRoom, "History is trimmed")
        XCTAssertEqual(saved.messageTotal, posts * perPost, "The running total is not")
        let reloaded = FamiliarTeamStore(fileURL: url)
        XCTAssertEqual(reloaded.room(id: room.id)?.messageTotal, posts * perPost)
    }
}
