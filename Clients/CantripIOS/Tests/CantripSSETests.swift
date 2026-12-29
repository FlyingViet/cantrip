import Foundation
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif
import XCTest
@testable import Hermes

private final class SSEHomeRevisionURLProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (Int, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        do {
            let handler = try XCTUnwrap(Self.handler)
            let (status, data) = try handler(request)
            let response = try XCTUnwrap(HTTPURLResponse(
                url: try XCTUnwrap(request.url),
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            ))
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
}

@MainActor
final class CantripSSETests: XCTestCase {
    override func tearDown() {
        SSEHomeRevisionURLProtocol.handler = nil
        super.tearDown()
    }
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

    func testStreamPaceStartsImmediatelyAndDrainsBurstsAtGraphemeBoundaries() throws {
        var pace = CantripStreamPace()
        var text = "Hello"
        pace.receive(from: "", to: text, at: 0)
        XCTAssertEqual(pace.visible, text.utf16.count)
        XCTAssertFalse(pace.pending)

        for (time, delta) in [(0.085, " 👩🏽‍💻 🇨🇦 e\u{301} 你好 "), (0.10, "more words"), (0.12, " and more")] {
            let prior = text
            text += delta
            pace.receive(from: prior, to: text, at: time)
            let oldEnd = pace.visible
            pace.advance(at: time + 0.012)
            XCTAssertGreaterThan(pace.visible, oldEnd)
            XCTAssertLessThan(pace.visible, text.utf16.count)
            XCTAssertNotNil(Range(NSRange(location: 0, length: pace.visible), in: text))
        }
        pace.advance(at: 0.18)
        XCTAssertEqual(pace.visible, text.utf16.count, "New arrivals must not postpone the first burst's deadline")
        XCTAssertFalse(pace.pending)

        pace.receive(from: text, to: text + "!", at: 1)
        XCTAssertFalse(pace.pending, "A single slow grapheme needs no clock")
        let long = text + "!" + String(repeating: "👨‍👨‍👧‍👦", count: 600)
        pace.receive(from: text + "!", to: long, at: 1.1)
        let prefix = try XCTUnwrap(Range(NSRange(location: 0, length: pace.visible), in: long))
        XCTAssertLessThanOrEqual(long[prefix.upperBound...].count, 96)
        pace.receive(from: long, to: "Corrected", at: 1.11)
        pace.advance(at: 2)
        XCTAssertEqual(pace.visible, "Corrected".utf16.count)
        XCTAssertFalse(pace.pending)
    }

    func testStreamPaceNeverSplitsAnExtendedLastCharacterOrReplaysLongCode() {
        var pace = CantripStreamPace()
        pace.receive(from: "", to: "Cafe", at: 0)
        let composed = "Cafe\u{301} and tea"
        pace.receive(from: "Cafe", to: composed, at: 0.05)
        XCTAssertEqual(pace.visible, composed.utf16.count)
        let longCode = composed + "\n```swift\n" + String(repeating: "let x = 1\n", count: 3_000) + "```"
        pace.receive(from: composed, to: longCode, at: 0.06)
        XCTAssertEqual(pace.visible, longCode.utf16.count)
        XCTAssertFalse(pace.pending)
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
        XCTAssertEqual(model.detailCache[sessionID]?.transcript.last?.text, "Hello SSE!")
        model.stopSSEStream()
        XCTAssertEqual(model.selectedSession?.transcript.last?.text, "Hello SSE!")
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
        XCTAssertNil(model.liveStreamingText.text(for: assistantID))

        // Disconnect after the side channel was published, with no pending coalescer.
        model.apply(initial)
        model.applySSEEvent(.textDelta(id: "8", .init(sessionID: sessionID, messageID: assistantID, delta: "A", offset: 0)), expectedSessionID: sessionID)
        model.lastSSETextPublishTime = 0
        model.applySSEEvent(.textDelta(id: "9", .init(sessionID: sessionID, messageID: assistantID, delta: " 👋🏽", offset: 1)), expectedSessionID: sessionID)
        XCTAssertEqual(model.liveStreamingText.text(for: assistantID), "A 👋🏽")
        model.stopSSEStream()
        XCTAssertEqual(model.selectedSession?.transcript.last?.text, "A 👋🏽")
        XCTAssertNil(model.liveStreamingText.text(for: assistantID))
    }

    /// A host `resync` (the client fell too far behind for a frame replay): live text that
    /// arrives while the batched snapshot loads is held, then merged by offset on top of it.
    func testResyncHoldsLiveTextUntilTheSnapshotThenMergesWithoutDuplicates() throws {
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
        func session(_ text: String, seq: Int) throws -> CantripRemoteSession {
            let json = Data("""
            {"session":{"id":"\(sessionID)","title":"SSE Tab","workdir":"/tmp","isStreaming":true,"canResume":false,"councilMode":false,"queuedCount":0,"supportsPagedHistory":true,"supportsSSE":true,"supportsSeqSync":true,"latestSeq":\(seq),"historyRevision":"r\(seq)","historyStartID":"\(userID)","hasOlderMessages":false,"messages":[{"id":"\(userID)","role":"user","text":"Hi","thinking":"","activities":[]},{"id":"\(assistantID)","role":"assistant","text":"\(text)","thinking":"","activities":[]}]}}
            """.utf8)
            return try JSONDecoder().decode(CantripSessionResponse.self, from: json).session
        }
        let full = "Hello there, this long reply streamed while the tab sat unchecked."
        model.selectedSessionID = sessionID
        model.apply(try session("Hello", seq: 5))

        let event = try XCTUnwrap(CantripSSEEvent.decode(
            event: "resync",
            data: #"{"sessionID":"\#(sessionID)","latestSeq":240,"reason":"gap","isStreaming":true,"streamingMessageID":"\#(assistantID)"}"#,
            eventID: nil
        ))
        XCTAssertNil(event.eventID, "A resync never moves the Last-Event-ID cursor by itself")
        model.applySSEEvent(event, expectedSessionID: sessionID)
        XCTAssertNotNil(model.sseResyncBuffers[sessionID])
        XCTAssertTrue(model.unreconciledSSEMessageIDsBySession[sessionID]?.contains(assistantID) == true)

        // Live frames racing the snapshot fetch: one overlaps what the snapshot will contain.
        let chars = Array(full)
        let snapshotEnd = 40, liveStart = 30
        model.applySSEEvent(.textDelta(id: "241", .init(sessionID: sessionID, messageID: assistantID,
                                                       delta: String(chars[liveStart..<50]), offset: liveStart)), expectedSessionID: sessionID)
        model.applySSEEvent(.textDelta(id: "242", .init(sessionID: sessionID, messageID: assistantID,
                                                       delta: String(chars[50...]), offset: 50)), expectedSessionID: sessionID)
        XCTAssertEqual(model.detailCache[sessionID]?.transcript.last?.text, "Hello", "Held, not applied over a stale transcript")

        model.apply(try session(String(chars[..<snapshotEnd]), seq: 240))
        model.finishSSEResync(for: sessionID)
        XCTAssertNil(model.sseResyncBuffers[sessionID])
        XCTAssertEqual(model.detailCache[sessionID]?.transcript.last?.text, full,
                       "Snapshot plus held live text is the complete reply, nothing repeated or missing")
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

        // Regression (disappearing response after ~1s): even if an older/unpatched host sends
        // `messages: []` WITH `deltaAnchorID == assistantID`, `apply()` must keep `assistantID`
        // instead of slicing `prior.prefix(index(assistantID))`.
        let buggyHostEmptyDeltaJSON = Data("""
        {"session":{"id":"\(sessionID)","title":"Seq Tab","workdir":"/tmp","isStreaming":false,"canResume":false,"councilMode":false,"queuedCount":0,"supportsPagedHistory":true,"supportsSSE":true,"supportsSeqSync":true,"latestSeq":42,"afterSeq":42,"isDelta":true,"deltaAnchorID":"\(assistantID)","previousMessageID":"\(assistantID)","historyRevision":"r2","historyStartID":"\(userID)","hasOlderMessages":false,"messages":[]}}
        """.utf8)
        let buggyDelta = try JSONDecoder().decode(CantripSessionResponse.self, from: buggyHostEmptyDeltaJSON).session
        model.apply(buggyDelta)
        XCTAssertEqual(model.selectedSession?.transcript.map(\.id), [userID, assistantID],
                       "Empty delta carrying deltaAnchorID must NEVER drop the latest assistant response")

        // Regression: an out-of-order stale HTTP snapshot (`latestSeq: 30 < 42`) carrying only `[userID]`
        // must be rejected so a slower earlier poll cannot erase a newer response.
        let staleSnapshotJSON = Data("""
        {"session":{"id":"\(sessionID)","title":"Seq Tab","workdir":"/tmp","isStreaming":false,"canResume":false,"councilMode":false,"queuedCount":0,"supportsPagedHistory":true,"supportsSSE":true,"supportsSeqSync":true,"latestSeq":30,"historyRevision":"r0","historyStartID":"\(userID)","hasOlderMessages":false,"messages":[{"id":"\(userID)","role":"user","text":"Hi","thinking":"","activities":[]}]}}
        """.utf8)
        let staleSnapshot = try JSONDecoder().decode(CantripSessionResponse.self, from: staleSnapshotJSON).session
        model.apply(staleSnapshot)
        XCTAssertEqual(model.selectedSession?.transcript.map(\.id), [userID, assistantID],
                       "Stale lower-seq HTTP response must never overwrite newer messages")
        XCTAssertEqual(model.selectedSession?.latestSeq, 42)

        // Regression: an unstitchable delta (`!stitched`) must preserve BOTH `messages` AND prior
        // `latestSeq` (42, not 55) and force a full resync (nil `deltaAfterSeq`/`deltaAnchorMessageID`) next.
        let missingAnchor = "44444444-4444-4444-4444-444444444445"
        let orphanReply = "55555555-5555-5555-5555-555555555556"
        let unstitchableDeltaJSON = Data("""
        {"session":{"id":"\(sessionID)","title":"Seq Tab","workdir":"/tmp","isStreaming":false,"canResume":false,"councilMode":false,"queuedCount":0,"supportsPagedHistory":true,"supportsSSE":true,"supportsSeqSync":true,"latestSeq":55,"afterSeq":42,"isDelta":true,"deltaAnchorID":"\(orphanReply)","previousMessageID":"\(missingAnchor)","historyRevision":"r3","historyStartID":"\(userID)","hasOlderMessages":false,"messages":[{"id":"\(orphanReply)","role":"assistant","text":"Later","thinking":"","activities":[]}]}}
        """.utf8)
        let unstitchable = try JSONDecoder().decode(CantripSessionResponse.self, from: unstitchableDeltaJSON).session
        model.apply(unstitchable)
        XCTAssertEqual(model.selectedSession?.transcript.map(\.id), [userID, assistantID])
        XCTAssertEqual(model.selectedSession?.latestSeq, 42, "Failed delta stitch must not advance latestSeq")
        XCTAssertNil(model.selectedSession?.historyRevision)
        XCTAssertNil(model.deltaAfterSeq(for: sessionID), "Failed delta stitch must force full resync without afterSeq")
        XCTAssertNil(model.deltaAnchorMessageID(for: sessionID), "Failed delta stitch must force full resync without afterMessageID")

        // Full resync clears the force-full flag cleanly and restores normal delta cursors.
        let fullRecoveryJSON = Data("""
        {"session":{"id":"\(sessionID)","title":"Seq Tab","workdir":"/tmp","isStreaming":false,"canResume":false,"councilMode":false,"queuedCount":0,"supportsPagedHistory":true,"supportsSSE":true,"supportsSeqSync":true,"latestSeq":55,"historyRevision":"r3","historyStartID":"\(userID)","hasOlderMessages":false,"messages":[{"id":"\(userID)","role":"user","text":"Hi","thinking":"","activities":[]},{"id":"\(assistantID)","role":"assistant","text":"Hello","thinking":"","activities":[]},{"id":"\(missingAnchor)","role":"user","text":"Follow up","thinking":"","activities":[]},{"id":"\(orphanReply)","role":"assistant","text":"Later","thinking":"","activities":[]}]}}
        """.utf8)
        let fullRecovery = try JSONDecoder().decode(CantripSessionResponse.self, from: fullRecoveryJSON).session
        model.apply(fullRecovery)
        XCTAssertEqual(model.selectedSession?.transcript.map(\.id), [userID, assistantID, missingAnchor, orphanReply])
        XCTAssertEqual(model.deltaAfterSeq(for: sessionID), 55)
        XCTAssertEqual(model.deltaAnchorMessageID(for: sessionID), orphanReply)
    }

    func testLongLiveProgressReconcilesWithoutTextOrLosingTheActiveRow() throws {
        let suite = "LongProgress.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let servers = ServerProfiles(kind: .cantrip, defaults: defaults, credentials: ServerCredentialStore(
            read: { _ in nil }, write: { _, _ in }, remove: { _ in }))
        let model = CantripRemoteModel(servers: servers)
        let tab = UUID().uuidString, mid = UUID().uuidString, card = UUID().uuidString
        let json = """
        {"id":"\(tab)","title":"Long run","workdir":"/tmp","isStreaming":true,"canResume":false,"councilMode":false,
         "queuedCount":0,"supportsPagedHistory":true,"supportsSSE":true,"supportsSeqSync":true,"latestSeq":800,
         "historyRevision":"r1","historyStartID":"\(mid)","messages":[
         {"id":"\(mid)","role":"assistant","text":"Waiting","createdAt":1,"thinking":"","activities":[],
          "reasoning":[{"title":"Initial plan","number":1,"timestamp":2}],
          "activityTimeline":[{"id":"reasoning:1","kind":"reasoning","title":"Initial plan","state":"completed","timelineAt":2,"sequence":1,"stepNumber":1}]},
         {"id":"\(card)","role":"assistant","text":"","thinking":"","activities":[],
          "childResult":{"id":"\(card)","title":"Child","state":"merged"}}]}
        """
        var initial = try JSONDecoder().decode(CantripRemoteSession.self, from: Data(json.utf8))
        for i in 0..<740 {
            let state = i == 739 ? "running" : "succeeded"
            initial.messages?[0].activities.append(.init(id: "t\(i)", title: "Earlier tool", toolName: "build", state: state))
            initial.messages?[0].activityTimeline?.append(.init(id: "step:t\(i)", kind: "step", title: "Earlier tool",
                state: state, timelineAt: Double(i + 3), sequence: i + 2, activityID: "t\(i)"))
        }
        model.selectedSessionID = tab
        model.apply(initial)
        func step(_ seq: String, _ id: String, _ title: String, state: String = "running", messageID: String? = nil) {
            model.applySSEEvent(.stepDelta(id: seq, .init(sessionID: tab, messageID: messageID ?? mid,
                id: id, title: title, toolName: "build", state: state)), expectedSessionID: tab)
        }
        func view() throws -> CantripTurnActivityModel {
            let message = try XCTUnwrap(model.selectedSession?.transcript.first)
            return .make(message: message, sessionID: tab, foldedConsultations: [], streaming: true, isLocalPrivate: false)
        }
        step("801", "t739", "Build finished", state: "succeeded")
        XCTAssertEqual(try view().timeline.last?.state, "succeeded")
        step("802", "tail", "Checking output")
        XCTAssertEqual(try view().timeline.last?.title, "Checking output")
        XCTAssertTrue(try view().summarySegments(now: Date()).first?.text.contains("Checking output") == true)
        XCTAssertTrue(CantripReasoningTurnModel.turns(in: model.selectedSession).first?.isStreaming == true)
        for (seq, title) in [("803", "Results ready"), ("804", "Review result")] {
            model.applySSEEvent(.thinkingSummary(id: seq, .init(sessionID: tab, messageID: mid, stepNumber: 2,
                title: title, reasoningBytes: 4800)), expectedSessionID: tab)
            XCTAssertEqual(try view().timeline.last?.title, title)
        }
        let revision = model.transcriptRevision
        step("802", "tail", "Older replay")
        XCTAssertEqual(model.transcriptRevision, revision)
        XCTAssertEqual(try view().timeline.count, 743)
        model.apply(initial)
        XCTAssertEqual(try view().timeline.last?.title, "Review result", "A slower HTTP poll must not undo SSE progress")
        var empty = initial
        empty.messages = []
        empty.isDelta = true
        empty.previousMessageID = card
        model.apply(empty)
        step("803", "tail", "Stale after empty delta")
        XCTAssertEqual(try view().timeline.last?.title, "Review result")
        XCTAssertEqual(model.deltaAfterSeq(for: tab), 800, "A summary is not a durable transcript checkpoint")
        model.stopSSEStream()
        model.selectedSessionID = "other"
        step("805", "tail", "Wrong tab")
        model.selectedSessionID = tab
        model.selectedSession = model.detailCache[tab]
        XCTAssertEqual(try view().timeline.last?.title, "Review result")
        let status = try XCTUnwrap(CantripSSEEvent.decode(event: "status", data: """
        {"sessionID":"\(tab)","isStreaming":true,"historyRevision":"r1","latestSeq":810,
         "latestMessageID":"\(card)","latestTextLength":0}
        """, eventID: "804"))
        model.applySSEEvent(status, expectedSessionID: tab)
        XCTAssertEqual(model.deltaAnchorMessageID(for: tab), mid)
        step("810", "tail", "Caught up", state: "succeeded")
        XCTAssertEqual(try view().timeline.last?.title, "Caught up")
        step("820", "missing", "Next step", messageID: UUID().uuidString)
        XCTAssertTrue(model.forceFullResyncSessionIDs.contains(tab))
        XCTAssertEqual(model.selectedSession?.transcript.map(\.id), [mid, card])
        XCTAssertEqual(model.selectedSession?.transcript.first?.text, "Waiting")
    }

    func testHomeSectionRevisionGatingSkipsUnchangedAndOffScreenPolls() async throws {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [SSEHomeRevisionURLProtocol.self]
        let client = URLSession(configuration: cfg)
        defer { client.invalidateAndCancel() }

        let suite = "CantripHomeRevGateTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let profiles = ServerProfiles(
            kind: .cantrip,
            defaults: defaults,
            credentials: ServerCredentialStore(read: { _ in nil }, write: { _, _ in }, remove: { _ in })
        )
        let model = CantripRemoteModel(urlSession: client, servers: profiles)
        let configured = await model.configure(
            url: "https://cantrip.example",
            pairingToken: "rev-gate-token",
            tailscaleOnly: true,
            startPollingImmediately: false
        )
        XCTAssertTrue(configured)
        model.appIsActive = true
        defer {
            model.setAppActive(false)
            model.clearConfiguration()
        }

        let homeID = CantripHomeIdentity.sessionID
        let tabID = "11111111-1111-1111-1111-111111111119"
        var revs = (
            tasks: "t-rev-1",
            artifacts: "a-rev-1",
            views: "v-rev-1",
            spaces: "s-rev-1",
            goals: "g-rev-1",
            decisions: "d-rev-1",
            leases: "l-rev-1",
            liveCards: "lc-rev-1"
        )
        var requestedPaths: [String] = []

        SSEHomeRevisionURLProtocol.handler = { request in
            let path = request.url?.path ?? ""
            requestedPaths.append(path)
            switch path {
            case "/api/v1/sessions":
                let payload: [String: Any] = [
                    "sessions": [[
                        "id": tabID, "title": "Project", "workdir": "/tmp",
                        "isStreaming": false, "canResume": false, "councilMode": false,
                        "queuedCount": 0, "historyRevision": "tab-r1",
                    ]],
                    "home": [
                        "id": homeID, "title": "Cantrip Home", "workdir": "/tmp",
                        "isStreaming": false, "canResume": false, "councilMode": false,
                        "queuedCount": 0, "isCantripHome": true, "supportsSSE": false,
                        "supportsPagedHistory": true, "historyRevision": "home-r1",
                    ],
                    "tasksRevision": revs.tasks,
                    "artifactsRevision": revs.artifacts,
                    "viewsRevision": revs.views,
                    "spacesRevision": revs.spaces,
                    "goalsRevision": revs.goals,
                    "decisionsRevision": revs.decisions,
                    "leasesRevision": revs.leases,
                    "liveCardsRevision": revs.liveCards,
                ]
                return (200, try JSONSerialization.data(withJSONObject: payload))
            case "/api/v1/home":
                let payload: [String: Any] = [
                    "session": [
                        "id": homeID, "title": "Cantrip Home", "workdir": "/tmp",
                        "isStreaming": false, "canResume": false, "councilMode": false,
                        "queuedCount": 0, "isCantripHome": true, "supportsSSE": false,
                        "supportsPagedHistory": true, "historyRevision": "home-r1",
                        "messages": [],
                    ],
                ]
                return (200, try JSONSerialization.data(withJSONObject: payload))
            case "/api/v1/home/tasks":
                return (200, Data(#"{"tasks":[],"revision":"\#(revs.tasks)","supportsReordering":true,"supportsViews":true}"#.utf8))
            case "/api/v1/home/artifacts":
                return (200, Data(#"{"artifacts":[],"revision":"\#(revs.artifacts)","supportsDownloads":true}"#.utf8))
            case "/api/v1/home/views":
                return (200, Data(#"{"views":[],"revision":"\#(revs.views)"}"#.utf8))
            case "/api/v1/home/spaces":
                return (200, Data(#"{"spaces":[],"revision":"\#(revs.spaces)"}"#.utf8))
            case "/api/v1/home/goals":
                return (200, Data(#"{"goals":[],"revision":"\#(revs.goals)"}"#.utf8))
            case "/api/v1/home/decisions":
                return (200, Data(#"{"decisions":[],"pendingCount":0,"revision":"\#(revs.decisions)"}"#.utf8))
            case "/api/v1/home/leases":
                return (200, Data(#"{"leases":[],"definitions":[],"revision":"\#(revs.leases)"}"#.utf8))
            case "/api/v1/home/upcoming":
                return (200, Data(#"{"items":[],"revision":"u-rev-1"}"#.utf8))
            default:
                return (200, Data("{}".utf8))
            }
        }

        // 1. Viewing Home Chat only (no sub-tabs open): 3 steady-state polls fire ZERO Home sub-tab GETs!
        _ = model.showHome()
        await model.refresh()
        requestedPaths.removeAll()

        await model.refresh()
        await model.refresh()
        await model.refresh()
        let subTabCallsWhileChatting = requestedPaths.filter { $0.hasPrefix("/api/v1/home/") }
        XCTAssertTrue(
            subTabCallsWhileChatting.isEmpty,
            "Home Chat polls must skip all off-screen Home sub-tabs (got: \(subTabCallsWhileChatting))"
        )
        XCTAssertEqual(requestedPaths, ["/api/v1/sessions", "/api/v1/sessions", "/api/v1/sessions"])

        // 2. Opening Artifacts lazily fetches ONLY `/api/v1/home/artifacts`; next poll fires 0 sub-tab GETs.
        requestedPaths.removeAll()
        model.homeArtifactsViewers = 1
        await model.refreshHomeData()
        XCTAssertEqual(requestedPaths, ["/api/v1/home/artifacts"])

        requestedPaths.removeAll()
        await model.refreshHomeData()
        XCTAssertTrue(requestedPaths.isEmpty, "Unchanged Artifacts revision must fire 0 GETs")

        // 3. Opening Tasks lazily fetches Tasks/Views/Goals/Decisions/Leases once; unchanged poll fires 0 GETs.
        model.homeArtifactsViewers = 0
        model.homeTasksViewers = 1
        requestedPaths.removeAll()
        await model.refreshHomeData()
        XCTAssertTrue(requestedPaths.contains("/api/v1/home/tasks"))
        XCTAssertTrue(requestedPaths.contains("/api/v1/home/goals"))
        XCTAssertTrue(requestedPaths.contains("/api/v1/home/decisions"))
        XCTAssertTrue(requestedPaths.contains("/api/v1/home/leases"))
        XCTAssertFalse(requestedPaths.contains("/api/v1/home/artifacts"), "Off-screen Artifacts must not be re-fetched")
        XCTAssertFalse(requestedPaths.contains("/api/v1/home/spaces"), "Off-screen Spaces must not be fetched")

        requestedPaths.removeAll()
        await model.refreshHomeData()
        XCTAssertTrue(requestedPaths.isEmpty, "Unchanged Tasks sub-tab poll must fire 0 GETs")

        // 4. Bumping ONLY `goalsRevision` fetches ONLY `/api/v1/home/goals` (no storm across other 7 sections).
        revs.goals = "g-rev-2"
        requestedPaths.removeAll()
        await model.refresh()
        let changedSubTabCalls = requestedPaths.filter { $0.hasPrefix("/api/v1/home/") }
        XCTAssertEqual(changedSubTabCalls, ["/api/v1/home/goals"], "Only the single section whose revision changed should fetch")

        // 5. Pull-to-refresh (`force: true`) still forces a fresh fetch even when revisions match.
        requestedPaths.removeAll()
        await model.refreshHomeData(force: true)
        XCTAssertTrue(requestedPaths.contains("/api/v1/home/tasks"))
        model.homeTasksViewers = 0
    }

    /// CrazyGame tab, 2026-12-19: an agent's question reached the open tab only as `sessionsStatus`
    /// (`pendingInputCount: 1`). With SSE healthy the app polls every 45 s, and nothing fetched the
    /// tab, so the question stayed hidden until the user switched tabs. It must show within seconds,
    /// both live and from the first `sessionsStatus` after a reconnect.
    func testPromptOnOpenTabShowsFromSSEWithoutSwitchingTabs() async throws {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [SSEHomeRevisionURLProtocol.self]
        let client = URLSession(configuration: cfg)
        defer { client.invalidateAndCancel() }
        let suite = "CantripPromptSSETests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let profiles = ServerProfiles(
            kind: .cantrip, defaults: defaults,
            credentials: ServerCredentialStore(read: { _ in nil }, write: { _, _ in }, remove: { _ in })
        )
        let model = CantripRemoteModel(urlSession: client, servers: profiles)
        let configured = await model.configure(url: "https://cantrip.example", pairingToken: "prompt-token",
                                               tailscaleOnly: true, startPollingImmediately: false)
        XCTAssertTrue(configured)
        model.appIsActive = true
        defer { model.setAppActive(false); model.clearConfiguration() }

        let tabID = "e7a2cee3-0000-4000-8000-000000000013"
        let questionID = UUID()
        let lock = NSLock()
        var hostRevision = "r1"
        var hostInputs: [[String: Any]] = []
        var paths: [String] = []
        func session(messages: Bool) -> [String: Any] {
            var s: [String: Any] = [
                "id": tabID, "title": "CrazyGame", "workdir": "/tmp", "isStreaming": true, "canResume": false,
                "councilMode": false, "queuedCount": 0, "supportsSSE": true, "supportsInputRequests": true,
                "supportsChatInputReplies": true, "historyRevision": hostRevision,
                "pendingInputCount": hostInputs.count, "pendingInputs": hostInputs,
            ]
            if messages { s["messages"] = [] }
            return s
        }
        SSEHomeRevisionURLProtocol.handler = { request in
            lock.lock(); defer { lock.unlock() }
            let path = request.url?.path ?? ""
            paths.append(path)
            switch path {
            case "/api/v1/sessions":
                return (200, try JSONSerialization.data(withJSONObject: ["sessions": [session(messages: false)]]))
            case "/api/v1/sessions/\(tabID)":
                return (200, try JSONSerialization.data(withJSONObject: ["session": session(messages: true)]))
            default:
                return (200, Data("{}".utf8))
            }
        }

        // The tab is open and current, with no prompt; SSE is live, so polling is a 45 s heartbeat.
        model.selectedSessionID = tabID
        await model.refresh()
        for _ in 0..<100 where model.selectedSession?.pendingInputs == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(model.selectedSession?.pendingInputs?.count, 0)
        model.sseConnectedSessionID = tabID
        model.connectionState = .connected
        model.isFrontmost = true
        XCTAssertEqual(model.pollDelay, .seconds(45))
        XCTAssertNil(model.chatInputRequest)

        // The agent asks; the Mac broadcasts the tab's new pending count.
        lock.withLock {
            hostRevision = "r2"
            hostInputs = [[
                "id": questionID.uuidString, "kind": "question", "source": "Claude Code",
                "title": "Your answer is needed", "detail": "OK to restart Studio now?",
                "choices": ["Restart now (Recommended)", "Not yet"], "allowsFreeform": true,
                "expiresAt": Date().timeIntervalSince1970 + 30 * 86_400,
            ]]
            paths.removeAll()
        }
        let status = { (count: Int, revision: String) in
            model.applySSEEvent(.sessionsStatus(.init(
                sessions: [.init(id: tabID, isStreaming: true, queuedCount: 0, pendingInputCount: count,
                                 isWaiting: false, activeWaitCount: 0, status: "Waiting for your input",
                                 historyRevision: revision, latestSeq: 20)],
                home: nil, familiar: nil
            )), expectedSessionID: tabID)
        }
        status(1, "r2")
        for _ in 0..<100 where model.chatInputRequest == nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(model.chatInputRequest?.id, questionID,
                       "The question must show on the open tab from SSE, without a tab switch (requests: \(lock.withLock { paths }))")

        // Answered elsewhere while the stream was down; a new question replaced it. The first
        // sessionsStatus after the reconnect carries the same count but must still re-sync the tab.
        model.sseConnectedSessionID = nil
        let second = UUID()
        lock.withLock {
            hostRevision = "r3"
            hostInputs[0]["id"] = second.uuidString
            hostInputs[0]["detail"] = "Restart Studio now?"
            hostInputs.append(hostInputs[0].merging(["id": UUID().uuidString]) { _, new in new })
        }
        model.sseConnectedSessionID = tabID
        status(2, "r3")
        for _ in 0..<100 where model.pendingInputRequests.count != 2 { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(model.pendingInputRequests.map(\.id).first, second,
                       "After a reconnect the open tab must show the prompts still waiting")

        // Once the prompts are shown, further status updates don't refetch the tab.
        await model.refresh()
        lock.withLock { paths.removeAll() }
        status(2, "r3")
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(lock.withLock { paths }.contains("/api/v1/sessions/\(tabID)"))
    }

    func testMultiplexedSSEUpdatesSidebarAndRelaxesPollDelayWithFastFallback() async throws {
        var parser = CantripSSEParser()
        // Parse a per-session event with `id: 9`, followed by a multiplexed broadcast without `id:`.
        XCTAssertNil(parser.feedLine("id: 9"))
        XCTAssertNil(parser.feedLine("event: status"))
        XCTAssertNil(parser.feedLine(#"data: {"sessionID":"s1","isStreaming":true,"queuedCount":0}"#))
        let statusEv = parser.feedLine("")
        XCTAssertEqual(statusEv?.eventID, "9")

        XCTAssertNil(parser.feedLine("event: sessionsStatus"))
        XCTAssertNil(parser.feedLine(#"data: {"sessions":[{"id":"tab-a","isStreaming":true,"queuedCount":2,"pendingInputCount":1,"isWaiting":false,"activeWaitCount":0,"status":"Building","historyRevision":"r9","latestSeq":12}]}"#))
        let broadcastEv = parser.feedLine("")
        XCTAssertNil(broadcastEv?.eventID, "Broadcast events must never carry or inherit an SSE Last-Event-ID")
        guard case .sessionsStatus(let decoded) = broadcastEv else {
            return XCTFail("Expected .sessionsStatus, got \(String(describing: broadcastEv))")
        }
        XCTAssertEqual(decoded.sessions.count, 1)
        XCTAssertEqual(decoded.sessions[0].queuedCount, 2)
        XCTAssertEqual(decoded.sessions[0].pendingInputCount, 1)

        // Verify model applies multiplexed sidebar status in-place and relaxes pollDelay to 45s/60s while healthy.
        let suite = "CantripSSEMultiplexTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let profiles = ServerProfiles(
            kind: .cantrip,
            defaults: defaults,
            credentials: ServerCredentialStore(read: { _ in nil }, write: { _, _ in }, remove: { _ in })
        )
        let model = CantripRemoteModel(servers: profiles)
        let tabA = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa1"
        let tabB = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbb2"
        let sA = try JSONDecoder().decode(CantripSessionResponse.self, from: Data("""
        {"session":{"id":"\(tabA)","title":"Tab A","workdir":"/tmp","isStreaming":true,"canResume":false,"councilMode":false,"queuedCount":0,"supportsSSE":true,"historyRevision":"r1","messages":[]}}
        """.utf8)).session
        let sB = try JSONDecoder().decode(CantripSessionResponse.self, from: Data("""
        {"session":{"id":"\(tabB)","title":"Tab B","workdir":"/tmp","isStreaming":false,"canResume":false,"councilMode":false,"queuedCount":0,"supportsSSE":true,"historyRevision":"r1","messages":[]}}
        """.utf8)).session

        model.sessions = [sA, sB]
        model.selectedSessionID = tabA
        model.selectedSession = sA
        model.connectionState = .connected
        model.isFrontmost = true

        // Without SSE active: fast 1.5s poll while streaming.
        XCTAssertEqual(model.pollDelay, .milliseconds(1500))

        // With SSE active on selected session: relaxes to 45s frontmost / 60s background safety heartbeat.
        model.sseConnectedSessionID = tabA
        XCTAssertEqual(model.pollDelay, .seconds(45))
        model.isFrontmost = false
        XCTAssertEqual(model.pollDelay, .seconds(60))
        model.isFrontmost = true

        // Multiplexed `sessionsStatus` updates Tab B's busy/queued/pending counters immediately without polling.
        model.applySSEEvent(.sessionsStatus(.init(
            sessions: [
                .init(id: tabA, isStreaming: true, queuedCount: 0, pendingInputCount: 0, isWaiting: false, activeWaitCount: 0, status: "Streaming", historyRevision: "r1", latestSeq: 10),
                .init(id: tabB, isStreaming: true, queuedCount: 3, pendingInputCount: 1, isWaiting: false, activeWaitCount: 0, status: "Testing", historyRevision: "r2", latestSeq: 5),
            ],
            home: nil,
            familiar: nil
        )), expectedSessionID: tabA)
        XCTAssertEqual(model.sessions.first(where: { $0.id == tabB })?.isStreaming, true)
        XCTAssertEqual(model.sessions.first(where: { $0.id == tabB })?.queuedCount, 3)
        XCTAssertEqual(model.sessions.first(where: { $0.id == tabB })?.pendingInputCount, 1)
        XCTAssertEqual(model.sessions.first(where: { $0.id == tabB })?.status, "Testing")

        // Multiplexed `homeRevisions` updates hostHomeRevisions cleanly without forcing off-screen fetches.
        model.applySSEEvent(.homeRevisions(.init(tasks: "t-9", artifacts: "a-9", spaces: "s-9")), expectedSessionID: tabA)
        XCTAssertEqual(model.hostHomeRevisions?.tasks, "t-9")
        XCTAssertEqual(model.hostHomeRevisions?.spaces, "s-9")

        // On SSE disconnect: pollDelay snaps back to 1.5s immediately.
        model.sseConnectedSessionID = nil
        XCTAssertEqual(model.pollDelay, .milliseconds(1500))
    }

    func testOffMainThreadMarkdownCacheKeyingAndBoundedLRUEviction() async throws {
        CantripRichText.clearCaches()
        defer { CantripRichText.clearCaches() }

        let style15 = CantripRichText.Style(size: 15, secondary: false)
        let style18 = CantripRichText.Style(size: 18, secondary: false)
        let sample = String(repeating: "**Step:** Verified streaming frame `ok` without UI hitches.\n\n", count: 16)
        XCTAssertGreaterThan(sample.utf8.count, CantripRichText.asyncParseThresholdBytes)

        // Cache miss before async prepare.
        XCTAssertNil(CantripRichText.cachedAttributed(sample, style: style15, isDark: true, messageID: "msg-1"))

        // Prepare off the main thread, then verify O(1) main-thread cache hit returns exact instance.
        let prepared = await CantripRichText.prepareAttributed(sample, style: style15, isDark: true, messageID: "msg-1")
        let hit = try XCTUnwrap(CantripRichText.cachedAttributed(sample, style: style15, isDark: true, messageID: "msg-1"))
        XCTAssertTrue(prepared === hit, "Pre-parsed NSAttributedString must hit O(1) cache by reference")

        // Key discriminates colorScheme, font scale, and message length/content.
        XCTAssertNil(CantripRichText.cachedAttributed(sample, style: style15, isDark: false, messageID: "msg-1"))
        XCTAssertNil(CantripRichText.cachedAttributed(sample, style: style18, isDark: true, messageID: "msg-1"))
        XCTAssertNil(CantripRichText.cachedAttributed(sample + "!", style: style15, isDark: true, messageID: "msg-1"))

        // BoundedLRU enforces both maxEntries and maxBytes with true LRU eviction order.
        let lru = CantripRichText.BoundedLRU<String, Int>(maxEntries: 3, maxBytes: 1_000)
        lru.set(1, forKey: "a", cost: 100)
        lru.set(2, forKey: "b", cost: 100)
        lru.set(3, forKey: "c", cost: 100)
        // Touch "a" so "b" becomes least recently used.
        XCTAssertEqual(lru.get("a"), 1)
        lru.set(4, forKey: "d", cost: 100)
        XCTAssertNil(lru.get("b"), "Least-recently-used entry must be evicted when maxEntries is exceeded")
        XCTAssertEqual(lru.get("a"), 1)
        XCTAssertEqual(lru.count, 3)

        // Byte budget eviction keeps total bytes bounded.
        let byteLRU = CantripRichText.BoundedLRU<String, Int>(maxEntries: 10, maxBytes: 250)
        byteLRU.set(1, forKey: "x", cost: 100)
        byteLRU.set(2, forKey: "y", cost: 100)
        byteLRU.set(3, forKey: "z", cost: 100)
        XCTAssertLessThanOrEqual(byteLRU.bytes, 250)
        XCTAssertNil(byteLRU.get("x"))

        // `prepareMessage` warms segments + prose + tables off the main thread.
        let tableMsg = "Summary:\n\n| Metric | Value |\n|---|---:|\n| Poll reduction | 90% |"
        let segs = await CantripRichText.prepareMessage(tableMsg, messageID: "msg-table", style: style15, isDark: true)
        XCTAssertEqual(segs.count, 2)
        XCTAssertNotNil(CantripRichText.cachedDisplaySegments(tableMsg, messageID: "msg-table"))
        XCTAssertNotNil(CantripRichText.cachedAttributed("Summary:", style: style15, isDark: true, messageID: "msg-table"))
        XCTAssertNotNil(CantripRichText.cachedTable("| Metric | Value |\n|---|---:|\n| Poll reduction | 90% |", style: style15, isDark: true, messageID: "msg-table"))
    }

    func testStreamingProtocolAndCardFencesHiddenMidStreamAndReconciledAcrossQueuedTurn() async throws {
        // 1. Mid-stream & post-stream hidden protocol/card fence stripping preserves user code blocks.
        let rawDelegate = """
        Queuing Option A onto the Cantrip tab.

        ```cantrip-delegate
        {"tabID":"E5884247-F88B-444C-BC96-57D12F989FEA","summary":"Replace ScrollView"}
        """
        XCTAssertTrue(CantripRichText.containsHiddenProtocolFence(rawDelegate))
        XCTAssertEqual(
            CantripRichText.strippingHiddenProtocolFences(rawDelegate, streaming: true),
            "Queuing Option A onto the Cantrip tab."
        )
        let mixed = """
        Done!

        ```json
        {"normal": true}
        ```

        ```card
        {"title":"Order 1234","blocks":[]}
        ```

        ```places
        {"near":"SF","places":[]}
        ```

        ```weather
        {"place":"SF"}
        ```
        """
        XCTAssertEqual(
            CantripRichText.strippingHiddenProtocolFences(mixed, streaming: false),
            "Done!\n\n```json\n{\"normal\": true}\n```"
        )
        XCTAssertEqual(
            CantripRichText.strippingHiddenProtocolFences("Checking…\n\n```json cantrip", streaming: true),
            "Checking…"
        )

        // 2. CantripSSEParser decodes `messageUpdated` cleanly.
        var parser = CantripSSEParser()
        XCTAssertNil(parser.feedLine("id: 55"))
        XCTAssertNil(parser.feedLine("event: messageUpdated"))
        XCTAssertNil(parser.feedLine(#"data: {"sessionID":"s1","messageID":"m1","isStreaming":true,"queuedCount":1}"#))
        let decoded = parser.feedLine("")
        XCTAssertEqual(decoded, .messageUpdated(id: "55", .init(
            sessionID: "s1", messageID: "m1", isStreaming: true, queuedCount: 1, historyRevision: nil
        )))

        // 3. Queued turn M2 starting via SSE must NOT strand M1's raw JSON / missing cards!
        let model = CantripRemoteModel()
        let sid = "7EAE0CE5-8C8B-4652-9FD0-214867A90E5D"
        let u1ID = "11111111-1111-1111-1111-111111111101"
        let m1ID = "11111111-1111-1111-1111-111111111102"
        let m2ID = "11111111-1111-1111-1111-111111111104"

        let initial = try JSONDecoder().decode(CantripSessionResponse.self, from: Data("""
        {"session":{"id":"\(sid)","title":"Home","workdir":"/tmp","isStreaming":true,"canResume":false,"councilMode":false,"queuedCount":1,"isCantripHome":true,"supportsPagedHistory":true,"supportsSeqSync":true,"latestSeq":40,"historyStartID":"\(u1ID)","historyRevision":"r1","messages":[
          {"id":"\(u1ID)","role":"user","text":"Let's do Option A","thinking":"","activities":[]},
          {"id":"\(m1ID)","role":"assistant","text":"Queuing Option A.","thinking":"","activities":[]}
        ]}}
        """.utf8)).session
        model.selectedSessionID = sid
        model.apply(initial, mergeHistory: false)

        // SSE streams raw cantrip-delegate JSON into M1, then queued M2 starts streaming immediately.
        let rawFenceDelta = "\n\n```cantrip-delegate\n{\"tabID\":\"E5884247-F88B-444C-BC96-57D12F989FEA\",\"summary\":\"Option A\"}\n```"
        model.applySSEEvent(.textDelta(id: "41", .init(
            sessionID: sid, messageID: m1ID, delta: rawFenceDelta, offset: "Queuing Option A.".count
        )), expectedSessionID: sid)
        model.applySSEEvent(.turnComplete(id: "42", .init(
            sessionID: sid, messageID: m1ID, outcome: "completed", isStreaming: true, queuedCount: 0, historyRevision: nil
        )), expectedSessionID: sid)
        model.applySSEEvent(.textDelta(id: "43", .init(
            sessionID: sid, messageID: m2ID, delta: "Starting queued turn.", offset: 0
        )), expectedSessionID: sid)

        // Even though transcript.last is now M2, deltaAnchorMessageID MUST stay anchored at M1!
        XCTAssertEqual(model.selectedSession?.transcript.last?.id, m2ID)
        XCTAssertEqual(model.deltaAnchorMessageID(for: sid), m1ID,
                       "Anchor must remain on unreconciled M1 when queued M2 starts via SSE")

        // Finalized HTTP delta arrives with SHORTER stripped text + delegation even with lower latestSeq (39 < 40).
        let finalizedDelta = try JSONDecoder().decode(CantripSessionResponse.self, from: Data("""
        {"session":{"id":"\(sid)","title":"Home","workdir":"/tmp","isStreaming":true,"canResume":false,"councilMode":false,"queuedCount":0,"isCantripHome":true,"supportsPagedHistory":true,"supportsSeqSync":true,"latestSeq":39,"isDelta":true,"deltaAnchorID":"\(m1ID)","previousMessageID":"\(u1ID)","historyStartID":"\(u1ID)","historyRevision":"r2","messages":[
          {"id":"\(m1ID)","role":"assistant","text":"Queuing Option A.","thinking":"","activities":[],"delegations":[{"id":"A0336752","tabID":"E5884247-F88B-444C-BC96-57D12F989FEA","tabTitle":"Cantrip","summary":"Option A","status":"queued"}]},
          {"id":"\(m2ID)","role":"assistant","text":"Starting queued turn.","thinking":"","activities":[]}
        ]}}
        """.utf8)).session
        model.apply(finalizedDelta)

        let reconciledM1 = try XCTUnwrap(model.selectedSession?.transcript.first(where: { $0.id == m1ID }))
        XCTAssertEqual(reconciledM1.text, "Queuing Option A.", "Shorter post-strip finalized text must replace raw SSE JSON")
        XCTAssertFalse(CantripRichText.containsHiddenProtocolFence(reconciledM1.text))
        XCTAssertEqual(reconciledM1.delegations?.count, 1, "Delegation card must attach on reconciled M1")
        // M1 is now reconciled while M2 is still live -> anchor advances cleanly to M2!
        XCTAssertEqual(model.deltaAnchorMessageID(for: sid), m2ID)

        // Meanwhile, a genuinely stale lower-seq snapshot (no new cards/text/stripped fence) is STILL rejected.
        let staleLower = try JSONDecoder().decode(CantripSessionResponse.self, from: Data("""
        {"session":{"id":"\(sid)","title":"Home","workdir":"/tmp","isStreaming":false,"canResume":false,"councilMode":false,"queuedCount":0,"isCantripHome":true,"supportsPagedHistory":true,"supportsSeqSync":true,"latestSeq":20,"historyStartID":"\(u1ID)","historyRevision":"r0","messages":[
          {"id":"\(u1ID)","role":"user","text":"Let's do Option A","thinking":"","activities":[]}
        ]}}
        """.utf8)).session
        model.apply(staleLower)
        XCTAssertEqual(model.selectedSession?.transcript.map(\.id), [u1ID, m1ID, m2ID],
                       "Genuine stale lower-seq HTTP snapshot must still be dropped")

        // 4. Busy-deferred refresh: requestRefresh() while isMutating == true sets pendingRefreshAfterBusy.
        model.baseURL = URL(string: "https://cantrip.example")
        model.token = "sse-test-token"
        model.appIsActive = true
        defer {
            model.appIsActive = false
            model.token = nil
            model.baseURL = nil
        }
        model.isMutating = true
        model.pendingRefreshAfterBusy = false
        model.requestRefresh()
        XCTAssertTrue(model.pendingRefreshAfterBusy, "turnComplete/messageUpdated arriving during mutation must queue follow-up refresh")
        model.isMutating = false
        XCTAssertFalse(model.pendingRefreshAfterBusy, "Clearing isMutating must consume pendingRefreshAfterBusy")
    }

    /// The stream drops mid-reply, and the answer ends while the app is away: the next connection names the
    /// last event it saw, and the finished answer and its card replace the text shown so far, on screen too.
    func testDroppedStreamResumesAfterTheLastEventAndShowsTheFinishedAnswerAndCard() async throws {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [SSEHomeRevisionURLProtocol.self]
        let client = URLSession(configuration: cfg)
        defer { client.invalidateAndCancel() }
        let suite = "CantripReconnectTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let model = CantripRemoteModel(urlSession: client, servers: ServerProfiles(
            kind: .cantrip, defaults: defaults,
            credentials: ServerCredentialStore(read: { _ in nil }, write: { _, _ in }, remove: { _ in })))
        let configured = await model.configure(url: "https://cantrip.example", pairingToken: "reconnect-token",
                                               tailscaleOnly: true, startPollingImmediately: false)
        XCTAssertTrue(configured)
        model.appIsActive = true
        defer { model.setAppActive(false); model.clearConfiguration() }

        let tab = "e7a2cee3-0000-4000-8000-000000000021"
        let prompt = "e7a2cee3-0000-4000-8000-000000000022", reply = "e7a2cee3-0000-4000-8000-000000000023"
        let live = "The checks pass.\n\n```card\n{\"title\":\"Checks\""
        let final = "The checks pass. Nothing else is open."
        let lock = NSLock()
        var ended = false
        var lastEventIDs: [String?] = []
        func session(messages: Bool) -> [String: Any] {
            var answer: [String: Any] = ["id": reply, "role": "assistant", "text": ended ? final : "", "thinking": "",
                                         "activities": [], "createdAt": 2]
            if ended {
                answer["completedAt"] = 3
                let blocks: [[String: Any]] = [["type": "header", "title": "Checks"],
                                               ["type": "keyValue", "rows": [["key": "Status", "value": "Passed"]]]]
                answer["cards"] = [["id": "card-1", "type": "card", "blocks": blocks] as [String: Any]]
            }
            var s: [String: Any] = [
                "id": tab, "title": "Project", "workdir": "/tmp", "isStreaming": !ended, "canResume": false,
                "councilMode": false, "queuedCount": 0, "supportsSSE": true, "supportsPagedHistory": true,
                "supportsSeqSync": true, "latestSeq": ended ? 45 : 40, "historyStartID": prompt,
                "historyRevision": ended ? "r2" : "r1",
            ]
            if messages {
                s["messages"] = [["id": prompt, "role": "user", "text": "Run the checks", "thinking": "",
                                  "activities": [], "createdAt": 1] as [String: Any], answer]
            }
            return s
        }
        SSEHomeRevisionURLProtocol.handler = { request in
            lock.lock(); defer { lock.unlock() }
            func event(_ id: Int, _ name: String, _ payload: [String: Any]) throws -> (Int, Data) {
                let data = String(decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self)
                return (200, Data("id: \(id)\nevent: \(name)\ndata: \(data)\n\n".utf8))
            }
            switch request.url?.path {
            case "/api/v1/sessions":
                return (200, try JSONSerialization.data(withJSONObject: ["sessions": [session(messages: false)]]))
            case "/api/v1/sessions/\(tab)":
                return (200, try JSONSerialization.data(withJSONObject: ["session": session(messages: true)]))
            case "/api/v1/sessions/\(tab)/events":
                lastEventIDs.append(request.value(forHTTPHeaderField: "Last-Event-ID"))
                if lastEventIDs.count == 1 {
                    return try event(41, "textDelta", ["sessionID": tab, "messageID": reply, "delta": live, "offset": 0])
                }
                ended = true
                return try event(45, "status", ["sessionID": tab, "isStreaming": false, "queuedCount": 0, "historyRevision": "r2",
                                                "latestSeq": 45, "latestMessageID": reply, "latestTextLength": final.count])
            default:
                return (200, Data("{}".utf8))
            }
        }

        let env = HermesEnv()
        env.select(.cantrip)
        let vm = ChatViewModel(env: env, remote: model, voice: VoiceController())
        model.selectedSessionID = tab
        await model.refresh()
        for _ in 0..<500 where model.selectedSession?.transcript.last?.text != live {
            try await Task.sleep(for: .milliseconds(20))
        }
        vm.syncRemoteTranscript()
        XCTAssertEqual(vm.turns.last.map { CantripRichText.strippingHiddenProtocolFences($0.text, streaming: true) }, "The checks pass.")
        for _ in 0..<1000 where model.selectedSession?.transcript.last?.text != final {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(lock.withLock { Array(lastEventIDs.prefix(2)) }, ["40", "41"], "A reconnect names the last event it saw")
        let message = try XCTUnwrap(model.selectedSession?.transcript.last)
        XCTAssertEqual(message.text, final)
        XCTAssertEqual(model.selectedSession?.transcript.map(\.id), [prompt, reply])

        vm.syncRemoteTranscript()
        let turn = try XCTUnwrap(vm.turns.last)
        XCTAssertFalse(turn.streaming)
        XCTAssertEqual(turn.cards?.count, 1)
        #if canImport(UIKit)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        func host(_ message: CantripRemoteMessage, _ turn: ChatTurn) -> (UIWindow, UIHostingController<TurnView>) {
            let window = UIWindow(windowScene: scene)
            let controller = UIHostingController(rootView: TurnView(turn: turn, remote: model, cantripSessionID: tab,
                                                                    remoteMessage: message))
            window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
            window.rootViewController = controller
            window.makeKeyAndVisible()
            controller.view.layoutIfNeeded()
            return (window, controller)
        }
        func texts(in view: UIView) -> [String] {
            ((view as? UITextView).map { [$0.text ?? ""] } ?? []) + view.subviews.flatMap(texts)
        }
        var plainMessage = message, plainTurn = turn
        plainMessage.cards = nil
        plainTurn.cards = nil
        let (window, shown) = host(message, turn)
        let (plainWindow, plain) = host(plainMessage, plainTurn)
        defer { window.isHidden = true; plainWindow.isHidden = true }
        for _ in 0..<250 where !texts(in: shown.view).contains(final) { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(texts(in: shown.view), [final])
        let size = CGSize(width: 393, height: CGFloat.greatestFiniteMagnitude)
        XCTAssertGreaterThan(shown.sizeThatFits(in: size).height, plain.sizeThatFits(in: size).height + 40,
                             "The card is drawn under the answer")
        #endif
    }

    /// What a send says while the Mac hasn't started the reply, and that it goes away when the turn ends.
    func testTheStatusLineShowsWhatTheStreamReportsUntilTheTurnEnds() throws {
        let model = CantripRemoteModel()
        let tab = UUID().uuidString, reply = UUID().uuidString
        model.selectedSessionID = tab
        model.apply(try JSONDecoder().decode(CantripRemoteSession.self, from: Data("""
        {"id":"\(tab)","title":"Project","workdir":"/tmp","isStreaming":false,"canResume":false,"councilMode":false,
         "queuedCount":0,"messages":[{"id":"\(reply)","role":"assistant","text":"","thinking":"","activities":[]}]}
        """.utf8)))
        let env = HermesEnv()
        env.select(.cantrip)
        let vm = ChatViewModel(env: env, remote: model, voice: VoiceController())
        vm.syncRemoteTranscript()
        XCTAssertNil(vm.runStatusText)
        model.applySSEEvent(.status(id: "11", .init(sessionID: tab, isStreaming: true, status: "Sending to Cantrip…", queuedCount: 0,
                                                    historyRevision: nil, latestMessageID: nil, latestTextLength: nil)),
                            expectedSessionID: tab)
        vm.syncRemoteTranscript()
        XCTAssertEqual(vm.runStatusText, "Sending to Cantrip…")
        XCTAssertEqual(vm.turns.last?.streaming, true)
        model.applySSEEvent(.turnComplete(id: "12", .init(sessionID: tab, messageID: reply, outcome: "completed", isStreaming: false,
                                                          queuedCount: 0, historyRevision: nil)), expectedSessionID: tab)
        vm.syncRemoteTranscript()
        XCTAssertNil(vm.runStatusText)
    }
}
