import Foundation
import XCTest
@testable import Hermes

@MainActor
final class CantripSSETests: XCTestCase {
    func testSSEParserHandlesEventsCommentsKeepalivesAndCRLF() {
        var parser = CantripSSEParser()
        XCTAssertNil(parser.feedLine(": connected\r"))
        XCTAssertNil(parser.feedLine("\r"))
        XCTAssertNil(parser.feedLine(": ping"))
        XCTAssertNil(parser.feedLine(""))

        XCTAssertNil(parser.feedLine("id: 42\r"))
        XCTAssertNil(parser.feedLine("event: textDelta\r"))
        XCTAssertNil(parser.feedLine(#"data: {"sessionID":"s1","messageID":"m1","delta":"Hello ","offset":0}"# + "\r"))
        let parsed = parser.feedLine("\r")
        XCTAssertEqual(parsed, .textDelta(
            id: "42",
            CantripSSEEvent.TextDelta(sessionID: "s1", messageID: "m1", delta: "Hello ", offset: 0)
        ))
    }

    func testSSETextMergeDeduplicatesOverlapReplaysAndDetectsGaps() {
        XCTAssertEqual(
            CantripSSETextMerge.apply(existing: "Hello ", delta: "world!", offset: 6),
            .applied("Hello world!")
        )
        // Partial overlap from polling + SSE race appends only the new suffix.
        XCTAssertEqual(
            CantripSSETextMerge.apply(existing: "Hello wor", delta: "world!", offset: 6),
            .applied("Hello world!")
        )
        // Already-received delta is ignored cleanly as duplicate.
        XCTAssertEqual(
            CantripSSETextMerge.apply(existing: "Hello world!", delta: "world!", offset: 6),
            .duplicate
        )
        // Forward gap signals resync via ?afterMessageID=.
        XCTAssertEqual(
            CantripSSETextMerge.apply(existing: "Hel", delta: "world!", offset: 6),
            .gapDetected
        )
    }

    func testRemoteModelAppliesLiveSSEEventsWithoutDuplicates() async throws {
        let suite = "CantripSSETests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let profiles = ServerProfiles(
            kind: .cantrip,
            defaults: defaults,
            credentials: ServerCredentialStore(read: { _ in nil }, write: { _, _ in }, remove: { _ in })
        )
        let model = CantripRemoteModel(servers: profiles)
        let sessionID = "11111111-1111-1111-1111-111111111111"
        let userID = "22222222-2222-2222-2222-222222222222"
        let assistantID = "33333333-3333-3333-3333-333333333333"

        let initialJSON = Data("""
        {"session":{"id":"\(sessionID)","title":"SSE Tab","workdir":"/tmp","isStreaming":true,"canResume":false,"councilMode":false,"queuedCount":0,"supportsPagedHistory":true,"supportsSSE":true,"historyRevision":"r1","historyStartID":"\(userID)","hasOlderMessages":false,"messages":[{"id":"\(userID)","role":"user","text":"Hi","thinking":"","activities":[]},{"id":"\(assistantID)","role":"assistant","text":"","thinking":"","activities":[]}]}}
        """.utf8)
        let initial = try JSONDecoder().decode(CantripSessionResponse.self, from: initialJSON).session
        model.selectedSessionID = sessionID
        model.apply(initial)

        // Apply streamed tokens, replay duplicate, thinking summary, step delta, and completion.
        model.applySSEEvent(.textDelta(id: "1", .init(sessionID: sessionID, messageID: assistantID, delta: "Hel", offset: 0)), expectedSessionID: sessionID)
        model.applySSEEvent(.textDelta(id: "2", .init(sessionID: sessionID, messageID: assistantID, delta: "Hel", offset: 0)), expectedSessionID: sessionID)
        model.applySSEEvent(.textDelta(id: "3", .init(sessionID: sessionID, messageID: assistantID, delta: "lo SSE!", offset: 3)), expectedSessionID: sessionID)
        model.applySSEEvent(.thinkingSummary(id: "4", .init(sessionID: sessionID, messageID: assistantID, stepNumber: 1, title: "Drafting reply", reasoningBytes: 512)), expectedSessionID: sessionID)
        model.applySSEEvent(.stepDelta(id: "5", .init(sessionID: sessionID, messageID: assistantID, id: "step-1", title: "Running check", toolName: "bash", state: "running")), expectedSessionID: sessionID)
        model.applySSEEvent(.stepDelta(id: "6", .init(sessionID: sessionID, messageID: assistantID, id: "step-1", title: "Running check", toolName: "bash", state: "succeeded")), expectedSessionID: sessionID)
        model.applySSEEvent(.turnComplete(id: "7", .init(sessionID: sessionID, messageID: assistantID, outcome: "completed", isStreaming: false, queuedCount: 0, historyRevision: "r2")), expectedSessionID: sessionID)

        let updated = try XCTUnwrap(model.selectedSession)
        let reply = try XCTUnwrap(updated.transcript.last)
        XCTAssertEqual(reply.id, assistantID)
        XCTAssertEqual(reply.text, "Hello SSE!", "Duplicate SSE text deltas must never duplicate tokens")
        XCTAssertEqual(reply.reasoning?.first?.title, "Drafting reply")
        XCTAssertEqual(reply.reasoningBytes, 512)
        XCTAssertEqual(reply.activities.first?.state, "succeeded")
        XCTAssertFalse(updated.isStreaming)
    }

    func testSeqSyncCursorDecodingAndEmptyDeltaStitching() throws {
        let suite = "CantripSeqSyncTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let profiles = ServerProfiles(
            kind: .cantrip,
            defaults: defaults,
            credentials: ServerCredentialStore(read: { _ in nil }, write: { _, _ in }, remove: { _ in })
        )
        let model = CantripRemoteModel(servers: profiles)
        let sessionID = "11111111-1111-1111-1111-111111111112"
        let userID = "22222222-2222-2222-2222-222222222223"
        let assistantID = "33333333-3333-3333-3333-333333333334"

        let initialJSON = Data("""
        {"session":{"id":"\(sessionID)","title":"Seq Tab","workdir":"/tmp","isStreaming":false,"canResume":false,"councilMode":false,"queuedCount":0,"supportsPagedHistory":true,"supportsSSE":true,"supportsSeqSync":true,"latestSeq":42,"historyRevision":"r1","historyStartID":"\(userID)","hasOlderMessages":false,"messages":[{"id":"\(userID)","role":"user","text":"Hi","thinking":"","activities":[]},{"id":"\(assistantID)","role":"assistant","text":"Hello","thinking":"","activities":[]}]}}
        """.utf8)
        let initial = try JSONDecoder().decode(CantripSessionResponse.self, from: initialJSON).session
        model.selectedSessionID = sessionID
        model.apply(initial)
        XCTAssertEqual(model.deltaAfterSeq(for: sessionID), 42)

        // Caught-up ?afterSeq=42 delta returns empty messages + previousMessageID == assistantID and preserves full transcript.
        let emptyDeltaJSON = Data("""
        {"session":{"id":"\(sessionID)","title":"Seq Tab","workdir":"/tmp","isStreaming":false,"canResume":false,"councilMode":false,"queuedCount":0,"supportsPagedHistory":true,"supportsSSE":true,"supportsSeqSync":true,"latestSeq":42,"afterSeq":42,"isDelta":true,"previousMessageID":"\(assistantID)","historyRevision":"r1","historyStartID":"\(userID)","hasOlderMessages":false,"messages":[]}}
        """.utf8)
        let delta = try JSONDecoder().decode(CantripSessionResponse.self, from: emptyDeltaJSON).session
        model.apply(delta)
        let stitched = try XCTUnwrap(model.selectedSession)
        XCTAssertEqual(stitched.transcript.map(\.id), [userID, assistantID])
        XCTAssertEqual(stitched.latestSeq, 42)
        XCTAssertNil(stitched.isDelta)
        XCTAssertNil(stitched.afterSeq)
    }
}
