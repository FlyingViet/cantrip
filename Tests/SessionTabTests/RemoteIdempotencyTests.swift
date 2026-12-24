import Foundation

private final class IdempotencyFixtureBackend: Backend {
    var prompts: [String] = []
    var sink: ((BackendEvent) -> Void)?

    func send(_ request: BackendRequest, workdir: String, onEvent: @escaping (BackendEvent) -> Void) {
        prompts.append(request.prompt)
        sink = onEvent
    }
    func cancel() {}
    func reset() {}

    func finish(_ text: String = "Done") {
        sink?(.textDelta(text))
        sink?(.done)
    }
}

extension SessionTabTests {
    @MainActor
    static func testRemoteMessageIdempotency() async throws {
        let settings = AppSettings.shared
        let saved = (settings.backend, settings.memoryEnabled, settings.voiceMode, settings.childTabsAutoFork)
        let files = FileManager.default
        let scratch = files.temporaryDirectory.appendingPathComponent("cantrip-idempotency-\(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer {
            (settings.backend, settings.memoryEnabled, settings.voiceMode, settings.childTabsAutoFork) = saved
            try? files.removeItem(at: scratch)
        }
        settings.backend = .copilot
        settings.memoryEnabled = false
        settings.voiceMode = false
        settings.childTabsAutoFork = false

        let storeFile = scratch.appendingPathComponent("remote-idempotency.json")

        // 1. Unit-test RemoteMessageIdempotencyStore in-flight waiter & failure release directly.
        let unitStore = RemoteMessageIdempotencyStore(fileURL: nil)
        let sessionA = UUID()
        let keyA = UUID()
        let digestA = "digest-a"
        guard case .reserved(let tokA) = unitStore.begin(sessionID: sessionA, clientMessageID: keyA, digest: digestA) else {
            preconditionFailure("First begin must reserve in-flight slot")
        }
        guard case .awaiting(let waiterA) = unitStore.begin(sessionID: sessionA, clientMessageID: keyA, digest: digestA) else {
            preconditionFailure("Concurrent retry with same digest must await in-flight request")
        }
        if case .conflict = unitStore.begin(sessionID: sessionA, clientMessageID: keyA, digest: "other-digest") {
            // expected
        } else {
            preconditionFailure("Concurrent retry with mismatched digest must conflict")
        }
        let expectedMsgID = UUID()
        let waiterTask = Task { await waiterA.wait() }
        unitStore.complete(tokA, messageID: expectedMsgID, queued: false, persist: false)
        switch await waiterTask.value {
        case .success(let rec):
            precondition(rec.messageID == expectedMsgID && !rec.queued)
        case .failure:
            preconditionFailure("Waiter must receive completed record")
        }

        // Failure releases reservation so a later retry can reserve cleanly.
        let keyFail = UUID()
        guard case .reserved(let tokFail) = unitStore.begin(sessionID: sessionA, clientMessageID: keyFail, digest: "d") else {
            preconditionFailure("Expected reservation")
        }
        guard case .awaiting(let failWaiter) = unitStore.begin(sessionID: sessionA, clientMessageID: keyFail, digest: "d") else {
            preconditionFailure("Expected waiter")
        }
        let failTask = Task { await failWaiter.wait() }
        unitStore.fail(tokFail, status: 500, message: "boom")
        switch await failTask.value {
        case .failure(let err):
            precondition(err.status == 500 && err.message == "boom")
        case .success:
            preconditionFailure("Waiter must observe failure")
        }
        guard case .reserved = unitStore.begin(sessionID: sessionA, clientMessageID: keyFail, digest: "d") else {
            preconditionFailure("Failed reservation must be cleared for future retry")
        }

        // 2. End-to-end HTTP tests against RemoteControlServer.
        let manager = SessionManager()
        let backend = IdempotencyFixtureBackend()
        let session = ChatSession(copilotBackend: backend)
        // Seed prior messages so compact ACK payload size advantage is obvious.
        session.messages = (0..<20).map {
            ChatMessage(role: $0.isMultiple(of: 2) ? .user : .assistant,
                        text: "Historical message \($0) " + String(repeating: "payload ", count: 20))
        }
        manager.sessions.append(session)
        let privateSession: ChatSession
        if let existing = manager.sessions.first(where: { $0.id == ChatSession.privateLocalID }) {
            privateSession = existing
        } else {
            privateSession = ChatSession(id: ChatSession.privateLocalID)
            manager.sessions.append(privateSession)
        }
        let savedPrivateStreaming = privateSession.isStreaming
        privateSession.isStreaming = true
        defer {
            session.cancel()
            privateSession.isStreaming = savedPrivateStreaming
            privateSession.queued.removeAll { $0.text == "Private local prompt" }
        }

        let store1 = RemoteMessageIdempotencyStore(fileURL: storeFile)
        let server = RemoteControlServer(manager: manager, messageIdempotency: store1)
        let port = Int.random(in: 22_000...46_000)
        let token = UUID().uuidString
        server.start(port: port, token: token, servesLAN: false)
        defer { server.stop() }

        let base = URL(string: "http://127.0.0.1:\(port)")!
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 5
        let client = URLSession(configuration: config)
        defer { client.invalidateAndCancel() }
        try await Task.sleep(nanoseconds: 250_000_000)

        func sendJSONRequest(
            path: String,
            method: String = "POST",
            body: [String: Any]? = nil,
            extraHeaders: [String: String] = [:]
        ) async throws -> (Int, [String: Any], Data) {
            var req = URLRequest(url: URL(string: path, relativeTo: base)!)
            req.httpMethod = method
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            if let body {
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = try JSONSerialization.data(withJSONObject: body)
            }
            for (k, v) in extraHeaders {
                req.setValue(v, forHTTPHeaderField: k)
            }
            let (data, resp) = try await client.data(for: req)
            let status = (resp as! HTTPURLResponse).statusCode
            let obj = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
            return (status, obj, data)
        }

        // Verify capability flag is advertised on session snapshot.
        let (getStatus, getObj, _) = try await sendJSONRequest(
            path: "/api/v1/sessions/\(session.id.uuidString)", method: "GET"
        )
        precondition(getStatus == 200)
        let snap = getObj["session"] as? [String: Any]
        precondition(snap?["supportsIdempotentSend"] as? Bool == true,
                     "Session snapshot must advertise supportsIdempotentSend=true")

        // Compact ACK send + deduplicated retry.
        let secretPrompt = "Check weak signal cellular resend marker 9f2c"
        let msgKey1 = UUID().uuidString
        let (s1, obj1, data1) = try await sendJSONRequest(
            path: "/api/v1/sessions/\(session.id.uuidString)/messages?ack=compact",
            body: ["text": secretPrompt, "mode": "auto", "clientMessageID": msgKey1],
            extraHeaders: ["X-Cantrip-Ack": "compact", "Idempotency-Key": msgKey1]
        )
        precondition(s1 == 202, "Expected 202, got \(s1)")
        precondition(obj1["ok"] as? Bool == true && obj1["accepted"] as? Bool == true)
        precondition(obj1["deduplicated"] as? Bool == false)
        precondition(obj1["clientMessageID"] as? String == msgKey1)
        precondition(obj1["queued"] as? Bool == false)
        precondition(obj1["messages"] == nil && obj1["session"] == nil, "Compact ACK must omit full session history")
        precondition(data1.count < 1024, "Compact ACK must stay small (< 1 KB), got \(data1.count) bytes")
        let acceptedID = obj1["messageID"] as? String
        precondition(acceptedID != nil && UUID(uuidString: acceptedID!) != nil)
        // The 202 comes before the backend gets the prompt, so the counts below start from its arrival.
        try await waitForJournalTest { backend.prompts.count == 1 }

        // Exact retry returns deduplicated=true with same messageID and does NOT re-submit.
        let (s2, obj2, _) = try await sendJSONRequest(
            path: "/api/v1/sessions/\(session.id.uuidString)/messages?ack=compact",
            body: ["text": secretPrompt, "mode": "auto", "clientMessageID": msgKey1]
        )
        precondition(s2 == 202)
        precondition(obj2["deduplicated"] as? Bool == true)
        precondition(obj2["messageID"] as? String == acceptedID)
        precondition(backend.prompts.count == 1, "Duplicate clientMessageID must never double-submit")

        // Reusing the same clientMessageID for a DIFFERENT prompt returns 409 Conflict.
        let (sConflict, _, _) = try await sendJSONRequest(
            path: "/api/v1/sessions/\(session.id.uuidString)/messages?ack=compact",
            body: ["text": "Completely different prompt", "mode": "auto", "clientMessageID": msgKey1]
        )
        precondition(sConflict == 409, "Mismatched payload reuse must return 409, got \(sConflict)")
        precondition(backend.prompts.count == 1)

        // Invalid clientMessageID or body/header mismatch returns 400.
        let (sBadUUID, _, _) = try await sendJSONRequest(
            path: "/api/v1/sessions/\(session.id.uuidString)/messages?ack=compact",
            body: ["text": "Hello", "mode": "auto", "clientMessageID": "not-a-uuid"]
        )
        precondition(sBadUUID == 400)
        let (sMismatch, _, _) = try await sendJSONRequest(
            path: "/api/v1/sessions/\(session.id.uuidString)/messages?ack=compact",
            body: ["text": "Hello", "mode": "auto", "clientMessageID": UUID().uuidString],
            extraHeaders: ["Idempotency-Key": UUID().uuidString]
        )
        precondition(sMismatch == 400)

        // Queued message while streaming returns queued=true and deduplicates cleanly on retry.
        precondition(session.isStreaming, "First prompt should leave session streaming")
        let queueKey = UUID().uuidString
        let (sq1, oq1, _) = try await sendJSONRequest(
            path: "/api/v1/sessions/\(session.id.uuidString)/messages?ack=compact",
            body: ["text": "Follow-up queued while busy", "mode": "queue", "clientMessageID": queueKey]
        )
        precondition(sq1 == 202 && oq1["queued"] as? Bool == true && oq1["deduplicated"] as? Bool == false)
        precondition(session.queued.count == 1)
        let (sq2, oq2, _) = try await sendJSONRequest(
            path: "/api/v1/sessions/\(session.id.uuidString)/messages?ack=compact",
            body: ["text": "Follow-up queued while busy", "mode": "queue", "clientMessageID": queueKey]
        )
        precondition(sq2 == 202 && oq2["queued"] as? Bool == true && oq2["deduplicated"] as? Bool == true)
        precondition(oq2["messageID"] as? String == oq1["messageID"] as? String)
        precondition(session.queued.count == 1, "Duplicate queued send must not double-queue")

        // Persisted file on disk must never contain raw prompt text!
        let persistedRaw = try String(contentsOf: storeFile, encoding: .utf8)
        precondition(!persistedRaw.contains(secretPrompt), "Idempotency disk cache must never store raw prompt text")
        precondition(!persistedRaw.contains("Follow-up queued"), "Idempotency disk cache must never store raw prompt text")

        // Private Local session deduplicates in memory without writing to disk.
        let beforePrivateQueued = privateSession.queued.count
        let privateKey = UUID().uuidString
        let (sp1, op1, _) = try await sendJSONRequest(
            path: "/api/v1/sessions/\(privateSession.id.uuidString)/messages?ack=compact",
            body: ["text": "Private local prompt", "mode": "auto", "clientMessageID": privateKey]
        )
        precondition(sp1 == 202 && op1["deduplicated"] as? Bool == false)
        let (sp2, op2, _) = try await sendJSONRequest(
            path: "/api/v1/sessions/\(privateSession.id.uuidString)/messages?ack=compact",
            body: ["text": "Private local prompt", "mode": "auto", "clientMessageID": privateKey]
        )
        precondition(sp2 == 202 && op2["deduplicated"] as? Bool == true)
        precondition(privateSession.queued.count == beforePrivateQueued + 1,
                     "Private Local retry must not double-queue (got \(privateSession.queued.count) vs expected \(beforePrivateQueued + 1))")
        let persistedAfterPrivate = try String(contentsOf: storeFile, encoding: .utf8)
        precondition(!persistedAfterPrivate.contains(privateKey), "Private Local idempotency records must remain memory-only")

        // Backward compatibility: omitting ?ack=compact returns full {"session": {...}} and still deduplicates.
        // The queued follow-up starts when the first turn ends; let it arrive before counting.
        backend.finish()
        try await waitForJournalTest { backend.prompts.count == 2 && session.queued.isEmpty && session.isStreaming }
        let fullKey = UUID().uuidString
        let (sf1, of1, _) = try await sendJSONRequest(
            path: "/api/v1/sessions/\(session.id.uuidString)/messages",
            body: ["text": "Legacy full response send", "mode": "auto", "clientMessageID": fullKey]
        )
        precondition(sf1 == 202 && of1["session"] is [String: Any])
        // Sent while the follow-up runs, so it waits in the queue: a double send would be a second entry.
        func copies() -> Int {
            session.queued.filter { $0.text == "Legacy full response send" }.count
                + backend.prompts.filter { $0.contains("Legacy full response send") }.count
        }
        precondition(copies() == 1, "The first full-response send is accepted once, got \(copies())")
        let (sf2, of2, _) = try await sendJSONRequest(
            path: "/api/v1/sessions/\(session.id.uuidString)/messages",
            body: ["text": "Legacy full response send", "mode": "auto", "clientMessageID": fullKey]
        )
        precondition(sf2 == 202 && of2["session"] is [String: Any])
        precondition(copies() == 1, "Full-response send must still deduplicate by clientMessageID")

        // Restart persistence: a newly instantiated store reading the same file deduplicates msgKey1!
        let reloadedStore = RemoteMessageIdempotencyStore(fileURL: storeFile)
        let reloadedRecord = reloadedStore.record(sessionID: session.id, clientMessageID: UUID(uuidString: msgKey1)!)
        precondition(reloadedRecord?.messageID?.uuidString == acceptedID,
                     "Reloaded idempotency store must preserve accepted record across host restart")
        precondition(reloadedStore.record(sessionID: privateSession.id, clientMessageID: UUID(uuidString: privateKey)!) == nil,
                     "Reloaded store must not have Private Local entries")
    }
}
