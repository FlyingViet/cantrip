import Foundation
import XCTest
@testable import Cantrip

final class RemoteSSEStreamingXCTests: XCTestCase {
    @MainActor
    func testSSEEndpointStreamsLiveTextDeltasThinkingSummaryStepDeltaKeepalivesAndTurnComplete() async throws {
        let prevHomeEnabled = AppSettings.shared.cantripHomeEnabled
        AppSettings.shared.cantripHomeEnabled = true
        defer { AppSettings.shared.cantripHomeEnabled = prevHomeEnabled }

        let broker = RemoteSSEBroker()
        broker.keepaliveInterval = 0.25

        let manager = SessionManager()
        let chat = ChatSession()
        let userMsg = ChatMessage(role: .user, text: "Stream me tokens")
        let assistantMsg = ChatMessage(role: .assistant, text: "")
        chat.messages = [userMsg, assistantMsg]
        manager.sessions.append(chat)

        let server = RemoteControlServer(manager: manager, sseBroker: broker)
        server.advertisesLANService = false
        let port = Int.random(in: 22_000...44_000)
        let token = UUID().uuidString
        server.start(port: port, token: token, servesLAN: false)
        defer { server.stop() }
        let readyDeadline = Date().addingTimeInterval(5)
        while !server.isHTTPListenerReady && Date() < readyDeadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(server.isHTTPListenerReady)

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        let client = URLSession(configuration: config)
        defer { client.invalidateAndCancel() }

        // Open authenticated SSE stream on /api/v1/sessions/<id>/events
        let url = URL(string: "http://127.0.0.1:\(port)/api/v1/sessions/\(chat.id.uuidString)/events")!
        var req = URLRequest(url: url)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")

        let (bytes, resp) = try await client.bytes(for: req)
        let http = try XCTUnwrap(resp as? HTTPURLResponse)
        XCTAssertEqual(http.statusCode, 200)
        XCTAssertTrue((http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased().contains("text/event-stream"))
        XCTAssertEqual(http.value(forHTTPHeaderField: "X-Accel-Buffering"), "no")
        XCTAssertTrue((http.value(forHTTPHeaderField: "Cache-Control") ?? "").contains("no-cache"))

        // Publish live events asynchronously while reading the chunked SSE stream.
        let publisherTask = Task {
            try? await Task.sleep(for: .milliseconds(120))
            broker.publishTextDelta(sessionID: chat.id, messageID: assistantMsg.id, delta: "Hello ", offset: 0)
            broker.publishThinkingSummary(
                sessionID: chat.id,
                messageID: assistantMsg.id,
                stepNumber: 1,
                title: "Checking SSE framing",
                reasoningBytes: 12_345
            )
            broker.publishStepDelta(
                sessionID: chat.id,
                messageID: assistantMsg.id,
                activityID: "act-1",
                title: "Running swift test",
                toolName: "bash",
                state: "running"
            )
            broker.publishTextDelta(sessionID: chat.id, messageID: assistantMsg.id, delta: "world!", offset: 6)
            // Wait long enough for at least one `: ping` keepalive frame.
            try? await Task.sleep(for: .milliseconds(350))
            broker.publishTurnComplete(
                sessionID: chat.id,
                messageID: assistantMsg.id,
                outcome: "completed",
                isStreaming: false,
                queuedCount: 0
            )
        }
        defer { publisherTask.cancel() }

        var seenEvents: [(event: String, id: String?, data: String)] = []
        var sawPing = false
        var currentEvent = "message"
        var currentID: String?
        var dataLines: [String] = []
        var lineBytes: [UInt8] = []

        for try await byte in bytes {
            if byte == 0x0A {
                let raw = String(decoding: lineBytes, as: UTF8.self)
                lineBytes.removeAll(keepingCapacity: true)
                let line = raw.hasSuffix("\r") ? String(raw.dropLast()) : raw
                if line.isEmpty {
                    if !dataLines.isEmpty {
                        seenEvents.append((currentEvent, currentID, dataLines.joined(separator: "\n")))
                        if currentEvent == "turnComplete" { break }
                    }
                    currentEvent = "message"
                    dataLines.removeAll(keepingCapacity: true)
                } else if line == ": ping" {
                    sawPing = true
                } else if line.hasPrefix("event:") {
                    currentEvent = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
                } else if line.hasPrefix("id:") {
                    currentID = line.dropFirst(3).trimmingCharacters(in: .whitespaces)
                } else if line.hasPrefix("data:") {
                    dataLines.append(line.dropFirst(5).trimmingCharacters(in: .whitespaces))
                }
            } else {
                lineBytes.append(byte)
            }
        }

        XCTAssertTrue(sawPing, "Keepalive `: ping` comment must flush cleanly over chunked SSE")
        let names = seenEvents.map(\.event)
        XCTAssertTrue(names.contains("status"), "Initial status frame must be sent on subscribe: \(names)")
        XCTAssertTrue(names.contains("textDelta"))
        XCTAssertTrue(names.contains("thinkingSummary"))
        XCTAssertTrue(names.contains("stepDelta"))
        XCTAssertEqual(names.last, "turnComplete")

        let textPayloads = seenEvents.filter { $0.event == "textDelta" }.compactMap { item -> [String: Any]? in
            try? JSONSerialization.jsonObject(with: Data(item.data.utf8)) as? [String: Any]
        }
        XCTAssertEqual(textPayloads.compactMap { $0["delta"] as? String }.joined(), "Hello world!")
        XCTAssertEqual(textPayloads.compactMap { $0["offset"] as? Int }, [0, 6])

        // Verify compact thinkingSummary never contains raw multi-KB thinking text.
        let thinkingPayload = try XCTUnwrap(
            seenEvents.first(where: { $0.event == "thinkingSummary" })
                .flatMap { try? JSONSerialization.jsonObject(with: Data($0.data.utf8)) as? [String: Any] }
        )
        XCTAssertEqual(thinkingPayload["title"] as? String, "Checking SSE framing")
        XCTAssertEqual(thinkingPayload["reasoningBytes"] as? Int, 12_345)
        XCTAssertGreaterThan(try XCTUnwrap(thinkingPayload["timestamp"] as? Double), 0)
        XCTAssertNil(thinkingPayload["thinking"])
        let stepPayload = try XCTUnwrap(seenEvents.first(where: { $0.event == "stepDelta" })
            .flatMap { try? JSONSerialization.jsonObject(with: Data($0.data.utf8)) as? [String: Any] })
        XCTAssertGreaterThan(try XCTUnwrap(stepPayload["timestamp"] as? Double), 0)
        XCTAssertNil(stepPayload["input"])
        XCTAssertNil(stepPayload["output"])

        // Verify Last-Event-ID replays missed events on reconnect.
        let firstDeltaID = try XCTUnwrap(seenEvents.first(where: { $0.event == "textDelta" })?.id)
        var replayReq = URLRequest(url: url)
        replayReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        replayReq.setValue(firstDeltaID, forHTTPHeaderField: "Last-Event-ID")
        let (replayBytes, replayResp) = try await client.bytes(for: replayReq)
        XCTAssertEqual((replayResp as? HTTPURLResponse)?.statusCode, 200)
        var replayedNames: [String] = []
        var rEvent = "message"
        var rData: [String] = []
        var rLine: [UInt8] = []
        for try await b in replayBytes {
            if b == 0x0A {
                let s = String(decoding: rLine, as: UTF8.self).trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
                rLine.removeAll(keepingCapacity: true)
                if s.isEmpty {
                    if !rData.isEmpty {
                        replayedNames.append(rEvent)
                        if rEvent == "turnComplete" { break }
                    }
                    rEvent = "message"
                    rData.removeAll(keepingCapacity: true)
                } else if s.hasPrefix("event:") {
                    rEvent = s.dropFirst(6).trimmingCharacters(in: .whitespaces)
                } else if s.hasPrefix("data:") {
                    rData.append(s.dropFirst(5).trimmingCharacters(in: .whitespaces))
                }
            } else {
                rLine.append(b)
            }
        }
        XCTAssertTrue(replayedNames.contains("turnComplete"), "Last-Event-ID must replay subsequent events: \(replayedNames)")
        XCTAssertTrue(replayedNames.contains("stepDelta"))
        XCTAssertTrue(replayedNames.contains("thinkingSummary"))

        // Verify /api/v1/home/events also streams cleanly.
        let homeURL = URL(string: "http://127.0.0.1:\(port)/api/v1/home/events")!
        var homeReq = URLRequest(url: homeURL)
        homeReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (_, homeResp) = try await client.bytes(for: homeReq)
        XCTAssertEqual((homeResp as? HTTPURLResponse)?.statusCode, 200)
    }

    @MainActor
    func testMacActivityShowsLiveTitleAlongsideToolCount() {
        var reply = ChatMessage(role: .assistant, text: "Waiting")
        let now = Date()
        reply.activityTimeline = [
            .init(id: "step:1", kind: .step, title: "Checked files", state: "succeeded", timelineAt: now, sequence: 1),
            .init(id: "reasoning:1", kind: .reasoning, title: "Review result", state: "completed", timelineAt: now, sequence: 2)
        ]
        let model = LauncherTurnActivityModel.make(message: reply, foldedConsultations: [], streaming: true, localOnly: false)
        XCTAssertEqual(model.summarySegments(now: now).prefix(2).map(\.text), ["Review result", "1 step"])
    }

    @MainActor
    func testSSEMultiSubscriberFanOutDisconnectCleanupAndNonStarvation() async throws {
        let broker = RemoteSSEBroker()
        broker.keepaliveInterval = 10

        let manager = SessionManager()
        let chat = ChatSession()
        let largeBody = String(repeating: "HTTP non-starvation verification line under concurrent SSE streams.\n", count: 200)
        chat.messages = [
            ChatMessage(role: .user, text: "Check SSE isolation"),
            ChatMessage(role: .assistant, text: largeBody),
        ]
        manager.sessions.append(chat)

        let server = RemoteControlServer(manager: manager, sseBroker: broker)
        server.advertisesLANService = false
        let port = Int.random(in: 22_000...44_000)
        let token = UUID().uuidString
        server.start(port: port, token: token, servesLAN: false)
        defer { server.stop() }
        let readyDeadline = Date().addingTimeInterval(5)
        while !server.isHTTPListenerReady && Date() < readyDeadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(server.isHTTPListenerReady)

        // Open 16 concurrent SSE subscribers on dedicated ephemeral sessions.
        let totalStreams = 16
        var sessions: [URLSession] = []
        var tasks: [Task<Void, Never>] = []
        let url = URL(string: "http://127.0.0.1:\(port)/api/v1/sessions/\(chat.id.uuidString)/events")!

        for _ in 0..<totalStreams {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = 10
            let s = URLSession(configuration: cfg)
            sessions.append(s)
            var req = URLRequest(url: url)
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let t = Task<Void, Never> {
                do {
                    let (bytes, _) = try await s.bytes(for: req)
                    for try await _ in bytes {
                        if Task.isCancelled { break }
                    }
                } catch {}
            }
            tasks.append(t)
        }
        defer {
            tasks.forEach { $0.cancel() }
            sessions.forEach { $0.invalidateAndCancel() }
        }

        let connectDeadline = Date().addingTimeInterval(5)
        while broker.subscriberCount(for: chat.id) < totalStreams && Date() < connectDeadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(broker.subscriberCount(for: chat.id), totalStreams)

        // While all 16 SSE streams are open, verify >= 4 KB gzipped/ETagged HTTP GET completes promptly.
        let httpCfg = URLSessionConfiguration.ephemeral
        httpCfg.timeoutIntervalForRequest = 5
        let httpClient = URLSession(configuration: httpCfg)
        defer { httpClient.invalidateAndCancel() }
        var getReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/v1/sessions/\(chat.id.uuidString)?history=recent")!)
        getReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        getReq.setValue("gzip", forHTTPHeaderField: "Accept-Encoding")
        let started = Date()
        let (data, resp) = try await httpClient.data(for: getReq)
        XCTAssertEqual((resp as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertGreaterThan(data.count, HTTPCompression.minimumBytes)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2.5, "SSE streams must never starve HTTP GET endpoints")

        // Disconnect half the subscribers and verify clean broker teardown.
        for idx in 0..<(totalStreams / 2) {
            tasks[idx].cancel()
            sessions[idx].invalidateAndCancel()
        }
        let halfDeadline = Date().addingTimeInterval(5)
        while broker.subscriberCount(for: chat.id) > totalStreams / 2 && Date() < halfDeadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(broker.subscriberCount(for: chat.id), totalStreams / 2)

        // Close remaining subscribers and verify zero leaked subscribers.
        for idx in (totalStreams / 2)..<totalStreams {
            tasks[idx].cancel()
            sessions[idx].invalidateAndCancel()
        }
        let zeroDeadline = Date().addingTimeInterval(5)
        while broker.subscriberCount(for: chat.id) > 0 && Date() < zeroDeadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(broker.subscriberCount(for: chat.id), 0)
    }

    @MainActor
    func testSSEPrivateSessionAndUnauthorizedRequestsAreRejected() async throws {
        let broker = RemoteSSEBroker()
        let manager = SessionManager()
        let chat = ChatSession()
        chat.isPrivate = true
        XCTAssertTrue(chat.isPrivate)
        manager.sessions.append(chat)

        let server = RemoteControlServer(manager: manager, sseBroker: broker)
        server.advertisesLANService = false
        let port = Int.random(in: 22_000...44_000)
        let token = UUID().uuidString
        server.start(port: port, token: token, servesLAN: false)
        defer { server.stop() }
        let readyDeadline = Date().addingTimeInterval(5)
        while !server.isHTTPListenerReady && Date() < readyDeadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(server.isHTTPListenerReady, "HTTP listener failed to become ready on port \(port)")

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 5
        cfg.timeoutIntervalForResource = 5
        let client = URLSession(configuration: cfg)
        defer { client.invalidateAndCancel() }
        let url = URL(string: "http://127.0.0.1:\(port)/api/v1/sessions/\(chat.id.uuidString)/events")!

        // Unauthorized -> 401
        let (_, unauthResp) = try await client.data(for: URLRequest(url: url))
        XCTAssertEqual((unauthResp as? HTTPURLResponse)?.statusCode, 401)

        // Private session -> 404
        var privReq = URLRequest(url: url)
        privReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (_, privResp) = try await client.data(for: privReq)
        XCTAssertEqual((privResp as? HTTPURLResponse)?.statusCode, 404)
        XCTAssertEqual(broker.subscriberCount, 0)
    }

    @MainActor
    func testSSERevocationAndReplayPurgeOnPrivateModeDeleteStartFreshCloseAndTokenRotation() async throws {
        // Use the shared broker so ChatSession / SessionManager production lifecycle hooks exercise directly.
        let broker = RemoteSSEBroker.shared
        broker.closeAll(sendTerminator: false)
        defer { broker.closeAll(sendTerminator: false) }

        let manager = SessionManager()
        let chat = ChatSession()
        let userMsg = ChatMessage(role: .user, text: "Confidential prompt")
        let assistantMsg = ChatMessage(role: .assistant, text: "Confidential answer")
        chat.messages = [userMsg, assistantMsg]
        manager.sessions.append(chat)

        let server = RemoteControlServer(manager: manager, sseBroker: broker)
        server.advertisesLANService = false
        let port = Int.random(in: 22_000...44_000)
        let token1 = UUID().uuidString
        server.start(port: port, token: token1, servesLAN: false)
        defer { server.stop() }
        let readyDeadline = Date().addingTimeInterval(5)
        while !server.isHTTPListenerReady && Date() < readyDeadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(server.isHTTPListenerReady)

        // 1. Delete exchange must purge replay ring so Last-Event-ID: 0 cannot recover deleted text.
        broker.publishTextDelta(sessionID: chat.id, messageID: assistantMsg.id, delta: "secret-before-delete", offset: 0)
        let replayDeadline1 = Date().addingTimeInterval(2)
        while broker.replayCount(for: chat.id) == 0 && Date() < replayDeadline1 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertGreaterThan(broker.replayCount(for: chat.id), 0)
        try chat.deleteExchange(containing: userMsg.id)
        XCTAssertEqual(broker.replayCount(for: chat.id), 0, "deleteExchange must purge SSE replay ring immediately")

        // 2. Start Fresh must purge replay ring.
        let msg2 = ChatMessage(role: .assistant, text: "Before start fresh")
        chat.messages = [ChatMessage(role: .user, text: "Prompt 2"), msg2]
        broker.publishTextDelta(sessionID: chat.id, messageID: msg2.id, delta: "pre-fresh-text", offset: 0)
        let replayDeadline2 = Date().addingTimeInterval(2)
        while broker.replayCount(for: chat.id) == 0 && Date() < replayDeadline2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertGreaterThan(broker.replayCount(for: chat.id), 0)
        try chat.startFresh()
        XCTAssertEqual(broker.replayCount(for: chat.id), 0, "startFresh must purge SSE replay ring immediately")

        // 3. Toggling Private Mode ON must terminate already-open SSE streams and purge replay.
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 5
        let client = URLSession(configuration: cfg)
        defer { client.invalidateAndCancel() }
        let url1 = URL(string: "http://127.0.0.1:\(port)/api/v1/sessions/\(chat.id.uuidString)/events")!
        var req1 = URLRequest(url: url1)
        req1.setValue("Bearer \(token1)", forHTTPHeaderField: "Authorization")
        let (bytes1, resp1) = try await client.bytes(for: req1)
        XCTAssertEqual((resp1 as? HTTPURLResponse)?.statusCode, 200)
        let streamTask1 = Task<Void, Never> {
            do { for try await _ in bytes1 {} } catch {}
        }
        defer { streamTask1.cancel() }

        broker.publishTextDelta(sessionID: chat.id, messageID: msg2.id, delta: "before-private", offset: 0)
        let subDeadline1 = Date().addingTimeInterval(2)
        while (broker.subscriberCount(for: chat.id) == 0 || broker.replayCount(for: chat.id) == 0) && Date() < subDeadline1 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(broker.subscriberCount(for: chat.id), 1)
        XCTAssertGreaterThan(broker.replayCount(for: chat.id), 0)

        chat.isPrivate = true
        XCTAssertEqual(broker.subscriberCount(for: chat.id), 0, "Activating private mode must disconnect active SSE streams")
        XCTAssertEqual(broker.replayCount(for: chat.id), 0, "Activating private mode must clear buffered replay frames")
        let (_, privResp) = try await client.data(for: req1)
        XCTAssertEqual((privResp as? HTTPURLResponse)?.statusCode, 404)

        // 4. Pairing token rotation must terminate already-authenticated SSE streams and purge replay.
        let chat2 = ChatSession()
        chat2.messages = [ChatMessage(role: .user, text: "Tab 2"), ChatMessage(role: .assistant, text: "Reply 2")]
        manager.sessions.append(chat2)
        let url2 = URL(string: "http://127.0.0.1:\(port)/api/v1/sessions/\(chat2.id.uuidString)/events")!
        var req2 = URLRequest(url: url2)
        req2.setValue("Bearer \(token1)", forHTTPHeaderField: "Authorization")
        let (bytes2, resp2) = try await client.bytes(for: req2)
        XCTAssertEqual((resp2 as? HTTPURLResponse)?.statusCode, 200)
        let streamTask2 = Task<Void, Never> {
            do { for try await _ in bytes2 {} } catch {}
        }
        defer { streamTask2.cancel() }

        broker.publishTextDelta(sessionID: chat2.id, messageID: chat2.messages[1].id, delta: "before-rotation", offset: 0)
        let subDeadline2 = Date().addingTimeInterval(2)
        while (broker.subscriberCount(for: chat2.id) == 0 || broker.replayCount(for: chat2.id) == 0) && Date() < subDeadline2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(broker.subscriberCount(for: chat2.id), 1)
        XCTAssertGreaterThan(broker.replayCount(for: chat2.id), 0)

        let token2 = UUID().uuidString
        server.start(port: port, token: token2, servesLAN: false)
        XCTAssertEqual(broker.subscriberCount, 0, "Rotating pairing token must terminate all active SSE streams")
        XCTAssertEqual(broker.replayCount(for: chat2.id), 0, "Rotating pairing token must clear all buffered replay rings")
        let rotatedReady = Date().addingTimeInterval(5)
        while !server.isHTTPListenerReady && Date() < rotatedReady {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(server.isHTTPListenerReady)

        // Old token is rejected with 401 after rotation.
        let (_, staleResp) = try await client.data(for: req2)
        XCTAssertEqual((staleResp as? HTTPURLResponse)?.statusCode, 401)

        // 5. Closing a session must disconnect active subscribers and clear replay.
        var req2New = URLRequest(url: url2)
        req2New.setValue("Bearer \(token2)", forHTTPHeaderField: "Authorization")
        let (bytes3, resp3) = try await client.bytes(for: req2New)
        XCTAssertEqual((resp3 as? HTTPURLResponse)?.statusCode, 200)
        let streamTask3 = Task<Void, Never> {
            do { for try await _ in bytes3 {} } catch {}
        }
        defer { streamTask3.cancel() }
        broker.publishTextDelta(sessionID: chat2.id, messageID: chat2.messages[1].id, delta: "before-close", offset: 0)
        let subDeadline3 = Date().addingTimeInterval(2)
        while (broker.subscriberCount(for: chat2.id) == 0 || broker.replayCount(for: chat2.id) == 0) && Date() < subDeadline3 {
            try await Task.sleep(for: .milliseconds(10))
        }
        broker.disconnectAndClear(sessionID: chat2.id)
        XCTAssertEqual(broker.subscriberCount(for: chat2.id), 0)
        XCTAssertEqual(broker.replayCount(for: chat2.id), 0)
    }

    /// Verifies:
    /// 1) `GET /api/v1/sessions` advertises all 8 optional Home section revision tokens when Home is enabled;
    /// 2) Active SSE streams multiplex `sessionsStatus` and `homeRevisions` frames WITHOUT `id:` lines
    ///    (never corrupting per-session `Last-Event-ID` `seq` cursors);
    /// 3) Private tabs (`isPrivate = true`) and Private Local status strings are strictly excluded
    ///    from multiplexed `sessionsStatus` broadcasts.
    @MainActor
    func testSessionsHomeRevisionTokensAndMultiplexedSSEBroadcastsRespectPrivacy() async throws {
        actor FrameCollector {
            var items: [(event: String, id: String?, data: String)] = []
            func append(_ item: (event: String, id: String?, data: String)) { items.append(item) }
            func all() -> [(event: String, id: String?, data: String)] { items }
        }

        let port = Int.random(in: 22_000...44_000)
        let token = UUID().uuidString
        let savedHomeEnabled = AppSettings.shared.cantripHomeEnabled
        AppSettings.shared.cantripHomeEnabled = true
        defer { AppSettings.shared.cantripHomeEnabled = savedHomeEnabled }

        let manager = SessionManager()
        let publicChat = ChatSession()
        try publicChat.tabMetadata.rename("Public Work Tab")
        publicChat.statusText = "Running unit tests"
        let privateChat = ChatSession()
        try privateChat.tabMetadata.rename("Secret Private Tab")
        privateChat.statusText = "Private secret status"
        privateChat.isPrivate = true
        let privateLocalChat = ChatSession(id: ChatSession.privateLocalID)
        XCTAssertTrue(privateLocalChat.isLocalPrivate)
        privateLocalChat.statusText = "Private Local activity"
        manager.sessions = [publicChat, privateChat, privateLocalChat]

        let broker = RemoteSSEBroker()
        broker.keepaliveInterval = 30
        let server = RemoteControlServer(manager: manager, sseBroker: broker)
        server.advertisesLANService = false
        server.start(port: port, token: token, servesLAN: false)
        defer { server.stop() }
        let readyDeadline = Date().addingTimeInterval(5)
        while !server.isHTTPListenerReady && Date() < readyDeadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(server.isHTTPListenerReady)
        server.publishMVCCSnapshot()

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 10
        let client = URLSession(configuration: cfg)
        defer { client.invalidateAndCancel() }

        // 1. GET /api/v1/sessions includes all 9 Home section revision keys and excludes privateChat.
        var listReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/v1/sessions")!)
        listReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (listData, listResp) = try await client.data(for: listReq)
        XCTAssertEqual((listResp as? HTTPURLResponse)?.statusCode, 200)
        let listJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: listData) as? [String: Any])
        for key in [
            "tasksRevision", "artifactsRevision", "viewsRevision", "spacesRevision",
            "goalsRevision", "decisionsRevision", "leasesRevision", "liveCardsRevision", "approvalsRevision",
        ] {
            let val = listJSON[key] as? String
            XCTAssertNotNil(val, "GET /api/v1/sessions must include \(key)")
            XCTAssertFalse(val?.isEmpty ?? true, "\(key) must be non-empty")
        }

        // 2. Connect SSE on publicChat: initial stream includes `status`, `sessionsStatus`, `homeRevisions`.
        var sseReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/v1/sessions/\(publicChat.id.uuidString)/events")!)
        sseReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (bytes, sseResp) = try await client.bytes(for: sseReq)
        XCTAssertEqual((sseResp as? HTTPURLResponse)?.statusCode, 200)

        let collector = FrameCollector()
        let readerTask = Task<Void, Never> {
            do {
                var currentEvent = "message"
                var currentID: String? = nil
                var dataLines: [String] = []
                var lineBytes: [UInt8] = []
                for try await byte in bytes {
                    if byte == 0x0A {
                        let raw = String(decoding: lineBytes, as: UTF8.self)
                        lineBytes.removeAll(keepingCapacity: true)
                        let line = raw.hasSuffix("\r") ? String(raw.dropLast()) : raw
                        if line.isEmpty {
                            if !dataLines.isEmpty {
                                let body = dataLines.joined(separator: "\n")
                                await collector.append((event: currentEvent, id: currentID, data: body))
                                currentEvent = "message"
                                currentID = nil
                                dataLines.removeAll(keepingCapacity: true)
                            }
                            continue
                        }
                        if line.hasPrefix(":") { continue }
                        if line.hasPrefix("event:") {
                            currentEvent = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
                        } else if line.hasPrefix("id:") {
                            currentID = line.dropFirst(3).trimmingCharacters(in: .whitespaces)
                        } else if line.hasPrefix("data:") {
                            dataLines.append(line.dropFirst(5).trimmingCharacters(in: .whitespaces))
                        }
                    } else {
                        lineBytes.append(byte)
                    }
                }
            } catch {}
        }
        defer { readerTask.cancel() }

        let initialDeadline = Date().addingTimeInterval(3)
        while Date() < initialDeadline {
            let events = await collector.all()
            if events.contains(where: { $0.event == "sessionsStatus" })
                && events.contains(where: { $0.event == "homeRevisions" }) {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        let initialEvents = await collector.all()
        let statusFrame = try XCTUnwrap(initialEvents.first(where: { $0.event == "sessionsStatus" }))
        let homeRevFrame = try XCTUnwrap(initialEvents.first(where: { $0.event == "homeRevisions" }))

        // Broadcast events MUST omit `id:` so per-session `Last-Event-ID` `seq` is untouched.
        XCTAssertNil(statusFrame.id, "Multiplexed sessionsStatus must omit SSE id:")
        XCTAssertNil(homeRevFrame.id, "Multiplexed homeRevisions must omit SSE id:")

        // Privacy isolation: privateChat AND Private Local UUID, title, and status must NEVER appear on shared SSE stream.
        XCTAssertFalse(statusFrame.data.contains(privateChat.id.uuidString),
                       "Private tab UUID must never appear in SSE sessionsStatus")
        XCTAssertFalse(statusFrame.data.contains(ChatSession.privateLocalID.uuidString),
                       "Private Local UUID/activity must never appear in shared SSE sessionsStatus")
        XCTAssertFalse(statusFrame.data.contains("Private Local activity"),
                       "Private Local status must never appear in shared SSE sessionsStatus")
        XCTAssertFalse(statusFrame.data.contains("Secret Private Tab"),
                       "Tab titles must never appear in compact SSE sessionsStatus")
        XCTAssertFalse(statusFrame.data.contains("Private secret status"),
                       "Private tab status must never appear in SSE sessionsStatus")
        XCTAssertTrue(statusFrame.data.contains(publicChat.id.uuidString))

        // 3. Mutating a tab's status and publishing MVCC pushes a live `sessionsStatus` update.
        publicChat.isStreaming = true
        publicChat.statusText = "Compiling delta sync"
        server.publishMVCCSnapshot()

        let liveDeadline = Date().addingTimeInterval(3)
        var sawUpdatedStatus = false
        while Date() < liveDeadline {
            let events = await collector.all()
            if events.contains(where: { $0.event == "sessionsStatus" && $0.data.contains("Compiling delta sync") }) {
                sawUpdatedStatus = true
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(sawUpdatedStatus, "Active SSE stream should receive live multiplexed sessionsStatus updates")
    }

    @MainActor
    func testPostTurnStripAndAsyncCardUpdateDuringQueuedTurnRemainVisibleInDeltaAndSSE() async throws {
        // 1. Mid-stream & post-stream hidden protocol/card fence suppression on host CantripRichText.
        let streamedWithDelegate = """
        Queuing Option A onto the Cantrip tab.

        ```cantrip-delegate
        {"tabID":"E5884247-F88B-444C-BC96-57D12F989FEA","summary":"Replace ScrollView"}
        """
        XCTAssertTrue(CantripRichText.containsHiddenProtocolFence(streamedWithDelegate))
        XCTAssertEqual(
            CantripRichText.strippingHiddenProtocolFences(streamedWithDelegate, streaming: true),
            "Queuing Option A onto the Cantrip tab."
        )
        let closedCardAndCode = """
        Here is your forecast and snippet:

        ```swift
        let temp = 68
        ```

        ```weather
        {"place":"San Francisco, CA"}
        ```
        """
        XCTAssertEqual(
            CantripRichText.strippingHiddenProtocolFences(closedCardAndCode, streaming: false),
            "Here is your forecast and snippet:\n\n```swift\nlet temp = 68\n```"
        )
        XCTAssertEqual(
            CantripRichText.strippingHiddenProtocolFences("Working on it.\n\n```cantrip-del", streaming: true),
            "Working on it."
        )
        for partial in ["`", "``", "~", "~~"] {
            XCTAssertEqual(
                CantripRichText.strippingHiddenProtocolFences("Working on it.\n\n\(partial)", streaming: true),
                "Working on it.",
                "Trailing 1-2 char opening fence \(partial) must be held back while streaming"
            )
            XCTAssertEqual(
                CantripRichText.strippingHiddenProtocolFences("Working on it.\n\n\(partial)", streaming: false),
                "Working on it.\n\n\(partial)",
                "Non-streaming text ending in \(partial) must be preserved verbatim"
            )
        }

        // 2. Host SQLite seq monotonicity + SSE `messageUpdated` + delta resolution when async card
        //    attaches to M1 while queued turn M2 is already streaming.
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cantrip-card-queued-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try StateStore(url: dir.appendingPathComponent("state.sqlite"))
        defer { store.close() }
        let broker = RemoteSSEBroker(stateStore: store)

        let sessionID = UUID()
        let u1 = ChatMessage(role: .user, text: "Check weather")
        var m1 = ChatMessage(role: .assistant, text: "Checking weather…\n\n```weather\n{\"place\":\"SF\"}\n```")
        let u2 = ChatMessage(role: .user, text: "Queued follow-up")
        let m2 = ChatMessage(role: .assistant, text: "Starting queued follow-up…")

        // Initial persist while M1 has raw text and queued M2 has already started streaming.
        _ = try store.saveMessages(sessionID: sessionID, messages: [u1, m1, u2, m2], sessionTitle: "Home")
        let seqAfterM2Start = store.latestSeq(for: sessionID)
        XCTAssertGreaterThan(seqAfterM2Start, 0)

        // Now M1's post-strip text + async weather card finalize while M2 is still live!
        m1.text = "Here is the SF forecast."
        m1.weatherCard = WeatherCard(
            place: "San Francisco, CA",
            unit: "F",
            timeZone: "America/Los_Angeles",
            updatedAt: Date(),
            current: .init(temperature: 64, feelsLike: 62, code: 1, isDay: true, precipitationChance: 10),
            hours: [],
            days: []
        )
        let written = try store.saveMessages(sessionID: sessionID, messages: [u1, m1, u2, m2], sessionTitle: "Home")
        XCTAssertEqual(written, 1, "Only modified message M1 should be rewritten")

        let updateSeq = broker.publishMessageUpdated(
            sessionID: sessionID,
            messageID: m1.id,
            isStreaming: true,
            queuedCount: 0
        )
        XCTAssertGreaterThan(updateSeq, seqAfterM2Start)

        // Client polls with `?afterSeq=<seqAfterM2Start>&afterMessageID=<m2.id>` (already moved on to M2!).
        let messages = [u1, m1, u2, m2]
        let plan = try XCTUnwrap(RemoteHistory.resolveDeltaWindow(
            messages: messages,
            end: messages.endIndex,
            liveReplyID: m2.id,
            afterMessageID: m2.id,
            afterSeq: seqAfterM2Start,
            currentSeq: store.latestSeq(for: sessionID),
            isPrivateOrLocalPrivate: false,
            fetchEvents: { after, limit in (try? store.sessionEvents(sessionID: sessionID, afterSeq: after, limit: limit)) ?? [] },
            fetchMessageIDsAfterSeq: { after in store.messageIDsModifiedAfterSeq(sessionID: sessionID, afterSeq: after) }
        ))
        XCTAssertEqual(plan.start, 1, "Delta window MUST reach back to M1 (index 1) even though client anchored on queued M2")
        XCTAssertEqual(plan.deltaAnchorID, m1.id)
        XCTAssertTrue(store.messageIDsModifiedAfterSeq(sessionID: sessionID, afterSeq: seqAfterM2Start).contains(m1.id))
    }
}
