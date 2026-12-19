import Foundation
import XCTest
@testable import Cantrip

/// Reconnect catch-up for the live SSE stream: small contiguous gaps replay frame by frame, large
/// or truncated gaps get one `resync` event and the client fetches a batched snapshot, and
/// catch-up never overflows a subscriber's send queue.
final class RemoteSSEResyncXCTests: XCTestCase {
    struct Event {
        let name: String
        let id: UInt64?
        let json: [String: Any]
    }

    /// Minimal SSE reader over `URLSession.AsyncBytes`.
    final class Reader {
        private var iterator: URLSession.AsyncBytes.AsyncIterator
        init(_ bytes: URLSession.AsyncBytes) { iterator = bytes.makeAsyncIterator() }

        func next() async throws -> Event? {
            var name = "message"
            var id: UInt64?
            var data: [String] = []
            var line: [UInt8] = []
            while let byte = try await iterator.next() {
                guard byte == 0x0A else { line.append(byte); continue }
                var text = String(decoding: line, as: UTF8.self)
                line.removeAll(keepingCapacity: true)
                if text.hasSuffix("\r") { text.removeLast() }
                if text.isEmpty {
                    if !data.isEmpty {
                        let obj = (try? JSONSerialization.jsonObject(with: Data(data.joined(separator: "\n").utf8))) as? [String: Any]
                        return Event(name: name, id: id, json: obj ?? [:])
                    }
                    name = "message"; id = nil; data = []
                } else if text.hasPrefix(":") {
                    continue
                } else if text.hasPrefix("event:") {
                    name = text.dropFirst(6).trimmingCharacters(in: .whitespaces)
                } else if text.hasPrefix("id:") {
                    id = UInt64(text.dropFirst(3).trimmingCharacters(in: .whitespaces))
                } else if text.hasPrefix("data:") {
                    data.append(text.dropFirst(5).trimmingCharacters(in: .whitespaces))
                }
            }
            return nil
        }
    }

    /// What the iOS/Mac Home/web clients do with one reply: offset-merge `textDelta`s; on
    /// `resync` buffer live deltas, fetch one batched snapshot, then apply the buffer.
    struct ClientReply {
        var text = ""
        var gaps = 0
        var duplicates = 0
        var resyncs = 0
        var snapshots = 0

        enum Merge { case applied, duplicate, gap }

        mutating func merge(_ delta: String, offset: Int) -> Merge {
            let count = text.count
            if offset == count { text += delta; return .applied }
            if offset < count {
                let overlap = count - offset
                if overlap >= delta.count { duplicates += 1; return .duplicate }
                text += delta.dropFirst(overlap)
                return .applied
            }
            gaps += 1
            return .gap
        }
    }

    @MainActor
    final class Fixture {
        let broker: RemoteSSEBroker
        let manager = SessionManager()
        let chat = ChatSession()
        let user = ChatMessage(role: .user, text: "Write a long answer")
        let reply = ChatMessage(role: .assistant, text: "")
        let runID = UUID()
        let server: RemoteControlServer
        let port = Int.random(in: 22_000...44_000)
        let token = UUID().uuidString
        let client: URLSession
        var published = ""

        init(broker: RemoteSSEBroker = RemoteSSEBroker()) async throws {
            self.broker = broker
            broker.keepaliveInterval = 30
            chat.messages = [user, reply]
            manager.sessions.append(chat)
            server = RemoteControlServer(manager: manager, sseBroker: broker)
            server.advertisesLANService = false
            server.start(port: port, token: token, servesLAN: false)
            let deadline = Date().addingTimeInterval(5)
            while !server.isHTTPListenerReady && Date() < deadline {
                try await Task.sleep(for: .milliseconds(25))
            }
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 5
            client = URLSession(configuration: config)
        }

        func stop() {
            client.invalidateAndCancel()
            server.stop()
        }

        /// Streams one delta the way `ChatSession.handle(.textDelta)` does: transcript first,
        /// then the SSE frame (with the coalesced SQLite checkpoint the run journal writes).
        @discardableResult
        func stream(_ delta: String) -> UInt64 {
            let offset = published.count
            published += delta
            if let idx = chat.messages.lastIndex(where: { $0.id == reply.id }) {
                chat.messages[idx].text = published
            }
            return broker.publishTextDelta(
                sessionID: chat.id, messageID: reply.id, delta: delta, offset: offset,
                persistCoalescedRunID: runID
            )
        }

        /// Streams `count` deltas, checkpointing SQLite every 10 (the ~300 ms coalescing window).
        func streamMany(_ count: Int, label: String) -> UInt64 {
            var last: UInt64 = 0
            for i in 0..<count {
                last = stream("\(label)\(i) ")
                if i % 10 == 9 { StateStore.shared.flushStreamedText(for: chat.id) }
            }
            return last
        }

        /// Publishing is asynchronous on the broker's queue; a synchronous read waits it out.
        func waitForRing(_ seq: UInt64) async throws {
            broker.flushDurablePersistence()
            _ = broker.replayCount(for: chat.id)
        }

        func connect(lastEventID: UInt64?) async throws -> Reader {
            var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/v1/sessions/\(chat.id.uuidString)/events")!)
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
            if let lastEventID { req.setValue(String(lastEventID), forHTTPHeaderField: "Last-Event-ID") }
            let (bytes, resp) = try await client.bytes(for: req)
            XCTAssertEqual((resp as? HTTPURLResponse)?.statusCode, 200)
            return Reader(bytes)
        }

        /// The batched snapshot clients fetch on `resync` (the existing delta endpoint).
        func snapshotText() async throws -> String {
            var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/v1/sessions/\(chat.id.uuidString)?afterMessageID=\(user.id.uuidString)")!)
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let (data, _) = try await client.data(for: req)
            let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let session = try XCTUnwrap(obj["session"] as? [String: Any])
            let messages = session["messages"] as? [[String: Any]] ?? []
            return messages.last(where: { $0["id"] as? String == reply.id.uuidString })?["text"] as? String ?? ""
        }

        /// Reads until `turnComplete`, applying events like a client. `duringResync` runs after the
        /// `resync` event arrives and before the snapshot is read (live deltas racing the fetch).
        func catchUp(
            _ reader: Reader,
            into state: inout ClientReply,
            duringResync: () async throws -> Void = {}
        ) async throws -> [String] {
            var names: [String] = []
            var buffered: [(String, Int)] = []
            var resyncPending = false
            while let event = try await reader.next() {
                names.append(event.name)
                switch event.name {
                case "resync":
                    state.resyncs += 1
                    resyncPending = true
                    try await duringResync()
                    // The fetch completes after more frames arrived; they wait in the buffer.
                case "textDelta":
                    let delta = event.json["delta"] as? String ?? ""
                    let offset = event.json["offset"] as? Int ?? 0
                    if resyncPending {
                        buffered.append((delta, offset))
                        if buffered.count == 3 {
                            state.text = try await snapshotText()
                            state.snapshots += 1
                            resyncPending = false
                            for (d, o) in buffered { _ = state.merge(d, offset: o) }
                            buffered.removeAll()
                        }
                    } else {
                        _ = state.merge(delta, offset: offset)
                    }
                case "turnComplete":
                    if resyncPending {
                        state.text = try await snapshotText()
                        state.snapshots += 1
                        for (d, o) in buffered { _ = state.merge(d, offset: o) }
                    }
                    return names
                default:
                    break
                }
            }
            return names
        }
    }

    // MARK: - 1. A long gap mid-reply catches up completely through one resync

    @MainActor
    func testReconnectAfterMissingMoreThan200DeltasShowsFullReplyViaResync() async throws {
        let fx = try await Fixture()
        defer { fx.stop() }

        // The client saw the first 5 deltas live, then the tab sat unchecked.
        var client = ClientReply()
        var lastSeen: UInt64 = 0
        for i in 0..<5 {
            lastSeen = fx.stream("seen\(i) ")
        }
        client.text = fx.published
        let lastMissed = fx.streamMany(220, label: "missed")
        try await fx.waitForRing(lastMissed)
        XCTAssertGreaterThan(lastMissed - lastSeen, 200)

        let reader = try await fx.connect(lastEventID: lastSeen)
        let stream = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(150))
            for i in 0..<6 { fx.stream("live\(i) ") }
            fx.broker.publishTurnComplete(sessionID: fx.chat.id, messageID: fx.reply.id, outcome: "completed",
                                          isStreaming: false, queuedCount: 0)
        }
        let names = try await fx.catchUp(reader, into: &client)
        _ = await stream.value

        print("Resync >200: names=\(names.prefix(4))… total=\(names.count) resyncs=\(client.resyncs) snapshots=\(client.snapshots) gaps=\(client.gaps) duplicates=\(client.duplicates) text=\(client.text.count)/\(fx.published.count) chars")
        XCTAssertEqual(client.text, fx.published, "The client must end with the complete reply, no text missing or repeated")
        XCTAssertEqual(client.resyncs, 1, "A >200-frame gap must be one resync, not a frame replay")
        XCTAssertEqual(client.gaps, 0)
    }

    // MARK: - 2. Small gaps replay as before; a resync mid-stream ends with the full final text

    @MainActor
    func testSmallGapStillReplaysFrameByFrame() async throws {
        let fx = try await Fixture()
        defer { fx.stop() }
        var client = ClientReply()
        var lastSeen: UInt64 = 0
        for i in 0..<5 { lastSeen = fx.stream("seen\(i) ") }
        client.text = fx.published
        let lastMissed = fx.streamMany(12, label: "missed")
        try await fx.waitForRing(lastMissed)

        let reader = try await fx.connect(lastEventID: lastSeen)
        let finish = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(150))
            fx.stream("done.")
            fx.broker.publishTurnComplete(sessionID: fx.chat.id, messageID: fx.reply.id, outcome: "completed",
                                          isStreaming: false, queuedCount: 0)
        }
        let names = try await fx.catchUp(reader, into: &client)
        _ = await finish.value
        let replayed = names.filter { $0 == "textDelta" }.count
        print("Small gap: names=\(names) resyncs=\(client.resyncs) replayed deltas=\(replayed) text=\(client.text.count)/\(fx.published.count)")
        XCTAssertEqual(client.resyncs, 0, "A small contiguous gap replays as before")
        XCTAssertEqual(replayed, 13, "All 12 missed deltas replay, then the live one")
        XCTAssertEqual(client.text, fx.published)
        XCTAssertEqual(client.gaps, 0)
        XCTAssertEqual(client.duplicates, 0)
    }

    @MainActor
    func testResyncWhileReplyIsStillStreamingEndsWithFullFinalText() async throws {
        let fx = try await Fixture()
        defer { fx.stop() }
        var client = ClientReply()
        var lastSeen: UInt64 = 0
        for i in 0..<3 { lastSeen = fx.stream("seen\(i) ") }
        client.text = fx.published
        let lastMissed = fx.streamMany(300, label: "missed")
        try await fx.waitForRing(lastMissed)

        let reader = try await fx.connect(lastEventID: lastSeen)
        var snapshotAtResync = ""
        let names = try await fx.catchUp(reader, into: &client, duringResync: {
            // The reply keeps streaming while the client fetches its snapshot: these deltas reach
            // the client before the snapshot does (it buffers them), and some are already in it.
            for i in 0..<8 { fx.stream("racing\(i) ") }
            snapshotAtResync = try await fx.snapshotText()
            for i in 0..<20 { fx.stream("after\(i) ") }
            fx.broker.publishTurnComplete(sessionID: fx.chat.id, messageID: fx.reply.id, outcome: "completed",
                                          isStreaming: false, queuedCount: 0)
        })
        print("Resync mid-stream: resyncs=\(client.resyncs) snapshots=\(client.snapshots) partial snapshot=\(snapshotAtResync.count) chars, final=\(client.text.count)/\(fx.published.count) duplicates skipped=\(client.duplicates) gaps=\(client.gaps) events=\(names.count)")
        XCTAssertEqual(client.resyncs, 1)
        XCTAssertTrue(snapshotAtResync.contains("missed299 "), "The snapshot carries the partial text of the reply still being written")
        XCTAssertEqual(client.text, fx.published, "Final text is complete, with no duplicated or dropped text")
        XCTAssertEqual(client.gaps, 0)
    }

    @MainActor
    func testResyncEventNamesTheStreamingMessageAndLatestSeq() async throws {
        let fx = try await Fixture()
        defer { fx.stop() }
        fx.chat.isStreaming = true
        let first = fx.stream("a ")
        let last = fx.streamMany(200, label: "x")
        try await fx.waitForRing(last)
        let reader = try await fx.connect(lastEventID: first)
        var resync: Event?
        while let event = try await reader.next() {
            if event.name == "resync" { resync = event; break }
            XCTAssertNotEqual(event.name, "textDelta", "No frames replay before a resync")
        }
        let payload = try XCTUnwrap(resync)
        XCTAssertNil(payload.id, "resync carries no id, so the cursor moves only once the snapshot is applied")
        XCTAssertGreaterThanOrEqual((payload.json["latestSeq"] as? NSNumber)?.uint64Value ?? 0, last)
        XCTAssertEqual(payload.json["reason"] as? String, "gap")
        XCTAssertEqual(payload.json["streamingMessageID"] as? String, fx.reply.id.uuidString)
        fx.chat.isStreaming = false
    }

    // MARK: - 3. Catch-up on a slow subscriber never overflows its queue

    @MainActor
    func testCatchUpNeverOverflowsASlowSubscribersQueue() async throws {
        let broker = RemoteSSEBroker()
        broker.maxBufferedFramesPerSubscriber = 40
        let fx = try await Fixture(broker: broker)
        defer { fx.stop() }
        let first = fx.stream("start ")
        // 100 durable tool steps while the client was away: more than the subscriber queue holds.
        var lastStep: UInt64 = 0
        for i in 0..<100 {
            lastStep = broker.publishStepDelta(sessionID: fx.chat.id, messageID: fx.reply.id, activityID: "s\(i)",
                                               title: "Step \(i)", toolName: "bash", state: "succeeded")
        }
        broker.flushDurablePersistence()
        try await fx.waitForRing(lastStep)

        let reader = try await fx.connect(lastEventID: first)
        let live = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(200))
            fx.stream("still connected")
        }
        var names: [String] = []
        while let event = try await reader.next() {
            names.append(event.name)
            if event.name == "textDelta" { break }
        }
        _ = await live.value
        print("Slow subscriber: queue=40 frames, missed=\(lastStep - first) seqs, received=\(names.prefix(5)) subscribers=\(broker.subscriberCount(for: fx.chat.id))")
        XCTAssertTrue(names.contains("resync"), "Catch-up larger than half the queue becomes a resync: \(names)")
        XCTAssertEqual(names.last, "textDelta", "The stream stays open and keeps delivering live frames")
        XCTAssertEqual(broker.subscriberCount(for: fx.chat.id), 1, "The subscriber was not dropped for overflowing")
    }
}
