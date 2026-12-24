import CryptoKit
import Foundation

private actor NotificationRequests {
    var requests: [URLRequest] = []
    var status = 200
    func count() -> Int { requests.count }
    func first() -> URLRequest? { requests.first }
    func respond(_ request: URLRequest) -> (Data, HTTPURLResponse) {
        requests.append(request)
        return (Data(#"{"reason":"Unregistered"}"#.utf8),
                HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
    func setStatus(_ status: Int) { self.status = status }
}

extension SessionTabTests {
    @MainActor
    static func testRemoteNotifications() async throws {
        precondition(RemoteCompletion.preview("## Completed\n\n**Fixed** the [login](https://example.com).") == "Completed Fixed the login.")
        precondition(RemoteCompletion.preview("```swift\nsecret()\n```") == "The response is ready. Open the tab for details.")
        precondition(RemoteCompletion.preview(String(repeating: "a", count: 500)).count == 220)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("push-tests-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("state.json")
        let configuration = RemotePushConfiguration(keyID: "TESTKEY123", teamID: "TESTTEAM12", key: P256.Signing.PrivateKey())
        let jwt = try configuration.authorization(now: Date(timeIntervalSince1970: 1234567890))
        let parts = jwt.split(separator: ".")
        precondition(parts.count == 3)
        func decoded(_ value: Substring) -> Data {
            let value = String(value).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            return Data(base64Encoded: value + String(repeating: "=", count: (4 - value.count % 4) % 4))!
        }
        let claims = try JSONSerialization.jsonObject(with: decoded(parts[1])) as! [String: Any]
        precondition(claims["iat"] as? Int == 1234567890 && claims["iss"] as? String == "TESTTEAM12")
        let signature = try P256.Signing.ECDSASignature(rawRepresentation: decoded(parts[2]))
        precondition(configuration.key.publicKey.isValidSignature(
            signature,
            for: Data("\(parts[0]).\(parts[1])".utf8)))

        let recorder = NotificationRequests()
        let service = RemoteNotifications(file: file, configuration: { configuration }, send: { await recorder.respond($0) })
        let registration = RemotePushRegistration(installationID: UUID(), serverID: UUID(),
                                                 deviceToken: String(repeating: "a", count: 64), environment: "production")
        precondition(registration.isValid)
        precondition(!RemotePushRegistration(installationID: UUID(), serverID: UUID(), deviceToken: "../bad", environment: "production").isValid)
        await service.activate(fingerprint: "paired")
        try await service.register(registration, fingerprint: "paired")
        let event = RemoteCompletion(id: UUID(), sessionID: UUID(), title: "Release", summary: "Published the changes.", completedAt: Date())
        await service.enqueue(event)
        for _ in 0..<100 {
            if await recorder.count() == 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let sent = await recorder.first()!
        precondition(sent.url?.host == "api.push.apple.com")
        precondition(sent.value(forHTTPHeaderField: "apns-topic") == "com.itzhoang.hermbot")
        precondition(sent.value(forHTTPHeaderField: "apns-collapse-id") == event.id.uuidString)
        precondition(sent.value(forHTTPHeaderField: "apns-push-type") == "alert")
        let payload = try JSONSerialization.jsonObject(with: sent.httpBody!) as! [String: Any]
        let aps = payload["aps"] as! [String: Any]
        let alert = aps["alert"] as! [String: String]
        precondition(alert["body"] == event.summary && alert["subtitle"] == event.title)
        let route = payload["cantrip"] as! [String: String]
        precondition(route["sessionID"] == event.sessionID.uuidString && route["serverID"] == registration.serverID.uuidString)
        await service.enqueue(event)
        try await Task.sleep(for: .milliseconds(100))
        let count = await recorder.count()
        precondition(count == 1, "The same completion is not sent twice")
        await service.activate(fingerprint: nil)
        let restored = RemoteNotifications(file: file, configuration: { configuration }, send: { await recorder.respond($0) })
        await restored.activate(fingerprint: "paired")
        await restored.enqueue(event)
        try await Task.sleep(for: .milliseconds(100))
        let restoredCount = await recorder.count()
        precondition(restoredCount == 1, "Dedup survives host restart")
        try await restored.unregister(installationID: registration.installationID, serverID: registration.serverID, fingerprint: "paired")
        await restored.enqueue(RemoteCompletion(id: UUID(), sessionID: UUID(), title: "No subscribers", summary: "Done", completedAt: Date()))
        try await Task.sleep(for: .milliseconds(100))
        let removedCount = await recorder.count()
        precondition(removedCount == 1)
        await restored.activate(fingerprint: nil)

        let missing = RemoteNotifications(file: directory.appendingPathComponent("missing.json"), configuration: {
            throw RemotePushError(status: 503, message: "Configure Apple push first.")
        })
        let unavailable = await missing.status()
        precondition(!unavailable.configured)
        do {
            try await missing.register(registration, fingerprint: "paired")
            preconditionFailure("Missing provider credentials cannot claim registration succeeded")
        } catch let error as RemotePushError { precondition(error.status == 503) }

        let invalidRecorder = NotificationRequests()
        await invalidRecorder.setStatus(410)
        let invalid = RemoteNotifications(file: directory.appendingPathComponent("invalid.json"),
                                          configuration: { configuration }, send: { await invalidRecorder.respond($0) })
        try await invalid.register(registration, fingerprint: "paired")
        await invalid.activate(fingerprint: "paired")
        await invalid.enqueue(RemoteCompletion(id: UUID(), sessionID: UUID(), title: "Invalid token", summary: "Done", completedAt: Date()))
        try await Task.sleep(for: .milliseconds(150))
        await invalid.enqueue(RemoteCompletion(id: UUID(), sessionID: UUID(), title: "Do not retry", summary: "Done", completedAt: Date()))
        try await Task.sleep(for: .milliseconds(150))
        let invalidCount = await invalidRecorder.count()
        precondition(invalidCount == 1, "APNs invalidation removes the token")
        let invalidStatus = await invalid.status()
        precondition(invalidStatus.lastDeliveryError != nil)
        await invalid.activate(fingerprint: nil)

        let retryRecorder = NotificationRequests()
        await retryRecorder.setStatus(500)
        let retry = RemoteNotifications(file: directory.appendingPathComponent("retry/state.json"),
                                        configuration: { configuration }, send: { await retryRecorder.respond($0) })
        try await retry.register(registration, fingerprint: "paired")
        await retry.activate(fingerprint: "paired")
        await retry.enqueue(RemoteCompletion(id: UUID(), sessionID: UUID(), title: "Retry later", summary: "Done", completedAt: Date()))
        try await Task.sleep(for: .milliseconds(150))
        await retryRecorder.setStatus(200)
        await retry.enqueue(RemoteCompletion(id: UUID(), sessionID: UUID(), title: "New work", summary: "Done", completedAt: Date()))
        try await Task.sleep(for: .milliseconds(150))
        let retryCount = await retryRecorder.count()
        precondition(retryCount == 2, "New completions must wake a sleeping retry worker")
        try await retry.unregister(installationID: registration.installationID, serverID: registration.serverID, fingerprint: "paired")
        await retry.activate(fingerprint: nil)

        AppSettings.shared.memoryEnabled = false
        AppSettings.shared.voiceMode = false
        let chat = ChatSession()
        var completed: [RemoteCompletion] = []
        chat.onRunFinished = {
            if let completion = chat.remoteCompletion { completed.append(completion) }
        }
        chat.submitRemote("! /bin/sleep 0.1; /usr/bin/printf first")
        chat.submitRemote("! /usr/bin/printf 'Finished queued work'", mode: .queue)
        try await waitForJournalTest { !chat.isStreaming && chat.queued.isEmpty && !completed.isEmpty }
        precondition(completed.count == 1)
        let results = RunJournal.loadEvents(from: RunJournal.defaultDirectory.appendingPathComponent("\(chat.id).jsonl"))
            .filter { $0.kind == .result }
        precondition(results.count == 2 && completed[0].id == results.last?.runID,
                     "Only the final queued run is announced")
        chat.submitRemote("! /usr/bin/false")
        try await waitForJournalTest { !chat.isStreaming }
        precondition(chat.remoteCompletion == nil && completed.count == 1, "Failure cannot reuse a previous successful reply")
        chat.submitRemote("! /bin/sleep 1")
        chat.cancel()
        precondition(chat.remoteCompletion == nil && completed.count == 1)
        chat.isPrivate = true
        chat.submitRemote("! /usr/bin/printf secret")
        try await waitForJournalTest { !chat.isStreaming }
        precondition(chat.remoteCompletion == nil && completed.count == 1, "Private work never produces a push preview")
        try await testRemoteNotificationEndpoint(directory: directory, configuration: configuration)
        try await testMultiTopicFamiliarIsolationAndLegacyDecode(directory: directory, configuration: configuration)
        print("Remote notifications: final summaries, JWT, APNs payload, durable dedup, opt-out, invalidation, queue, failure, stop, privacy and Familiar multi-topic isolation passed")
    }

    @MainActor
    static func testRemoteNotificationEndpoint(directory: URL, configuration: RemotePushConfiguration) async throws {
        let recorder = NotificationRequests()
        let push = RemoteNotifications(file: directory.appendingPathComponent("endpoint/state.json"),
                                       configuration: { configuration }, send: { await recorder.respond($0) })
        let manager = SessionManager()
        let server = RemoteControlServer(manager: manager, notifications: push)
        let port = Int.random(in: 20_000...45_000), token = UUID().uuidString
        server.start(port: port, token: token)
        defer { server.stop() }
        let client = URLSession(configuration: .ephemeral)
        defer { client.invalidateAndCancel() }
        try await Task.sleep(for: .milliseconds(300))
        func request(_ method: String, auth: Bool = true, body: Data? = nil) async throws -> Int {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/v1/notifications")!)
            request.httpMethod = method
            request.httpBody = body
            if auth { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
            let (_, response) = try await client.data(for: request)
            return (response as! HTTPURLResponse).statusCode
        }
        let unauthorized = try await request("GET", auth: false)
        let unsupported = try await request("PATCH")
        let malformed = try await request("POST", body: Data("{}".utf8))
        let oversized = try await request("POST", body: Data(repeating: 32, count: 4097))
        precondition(unauthorized == 401 && unsupported == 405 && malformed == 400 && oversized == 413)
        let registration = RemotePushRegistration(installationID: UUID(), serverID: UUID(),
                                                  deviceToken: String(repeating: "b", count: 64), environment: "development")
        let registered = try await request("POST", body: JSONEncoder().encode(registration))
        precondition(registered == 200)
        let chat = manager.active
        chat.onRunFinished = { server.notifyCompletion(for: chat) }
        chat.submitRemote("! /usr/bin/printf completed")
        try await waitForJournalTest { !chat.isStreaming }
        for _ in 0..<100 {
            if await recorder.count() == 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let sent = await recorder.first()
        precondition(sent?.url?.host == "api.sandbox.push.apple.com")
        server.notifyCompletion(for: chat)
        try await Task.sleep(for: .milliseconds(50))
        let sentCount = await recorder.count()
        precondition(sentCount == 1)
        let sentBadge = try (JSONSerialization.jsonObject(with: sent!.httpBody!) as! [String: Any])["aps"] as! [String: Any]
        precondition(sentBadge["badge"] as? Int == 1, "The alert carries the unseen-tab count")
        var seen = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/v1/sessions/\(chat.id)/seen")!)
        seen.httpMethod = "POST"
        seen.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (seenBody, seenResponse) = try await client.data(for: seen)
        let seenBadge = try (JSONSerialization.jsonObject(with: seenBody) as? [String: Any])?["badge"] as? Int
        precondition((seenResponse as! HTTPURLResponse).statusCode == 200 && seenBadge == 0,
                     "Opening the tab on a device clears it from the badge")
        for _ in 0..<100 {
            if await recorder.count() == 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let badgeUpdate = await recorder.count()
        precondition(badgeUpdate == 2, "Every device gets the lower count")
        func opened(_ method: String, _ body: Data?) async throws -> (Int, [String: Any]?) {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/v1/notifications/opened")!)
            request.httpMethod = method
            request.httpBody = body
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let (data, response) = try await client.data(for: request)
            return ((response as! HTTPURLResponse).statusCode, try? JSONSerialization.jsonObject(with: data) as? [String: Any])
        }
        let openedBody = try JSONSerialization.data(withJSONObject: [
            "installationID": registration.installationID.uuidString, "serverID": registration.serverID.uuidString])
        let (openedStatus, openedReply) = try await opened("POST", openedBody)
        precondition(openedStatus == 200 && openedReply?["badge"] as? Int == 0, "Opening the app clears this device's badge")
        let (getStatus, _) = try await opened("GET", nil)
        let (badStatus, _) = try await opened("POST", Data("{}".utf8))
        precondition(getStatus == 405 && badStatus == 400)
        let removal = try JSONSerialization.data(withJSONObject: [
            "installationID": registration.installationID.uuidString, "serverID": registration.serverID.uuidString
        ])
        let removed = try await request("DELETE", body: removal)
        precondition(removed == 200)
        chat.submitRemote("! /usr/bin/true")
        try await waitForJournalTest { !chat.isStreaming }
        try await Task.sleep(for: .milliseconds(50))
        let finalCount = await recorder.count()
        precondition(finalCount == 2, "Opt-out stops subsequent completions")
        chat.onRunFinished = nil
    }

    @MainActor
    static func testMultiTopicFamiliarIsolationAndLegacyDecode(directory: URL, configuration: RemotePushConfiguration) async throws {
        // 1. Legacy decode compatibility: subscribers, deliveries, and unseenTabs without `topic`
        // default cleanly to com.itzhoang.hermbot; unknown topics are rejected.
        let legacySubID = UUID(), legacyServerID = UUID(), legacyRev = UUID(), legacySessionID = UUID(), legacyEventID = UUID()
        let legacyRegJSON = Data("""
        {"installationID":"\(legacySubID)","serverID":"\(legacyServerID)","deviceToken":"\(String(repeating: "e", count: 64))","environment":"production","inputNeeded":true}
        """.utf8)
        let decodedLegacy = try JSONDecoder().decode(RemotePushRegistration.self, from: legacyRegJSON)
        precondition(decodedLegacy.topic == nil && decodedLegacy.effectiveTopic == RemotePushTopic.cantripAgent && decodedLegacy.isValid)
        let invalidTopic = RemotePushRegistration(
            installationID: UUID(), serverID: UUID(),
            deviceToken: String(repeating: "f", count: 64), environment: "development",
            inputNeeded: true, topic: "com.example.untrusted"
        )
        precondition(!invalidTopic.isValid)

        let legacyStateURL = directory.appendingPathComponent("legacy-topic/state.json")
        try FileManager.default.createDirectory(at: legacyStateURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let nowRef = Date().timeIntervalSinceReferenceDate
        let legacyState: [String: Any] = [
            "subscribers": [[
                "registration": [
                    "installationID": legacySubID.uuidString,
                    "serverID": legacyServerID.uuidString,
                    "deviceToken": String(repeating: "e", count: 64),
                    "environment": "production",
                    "inputNeeded": true,
                ],
                "fingerprint": "paired",
                "revision": legacyRev.uuidString,
                "updatedAt": nowRef,
            ]],
            "deliveries": [[
                "id": UUID().uuidString,
                "subscriberRevision": legacyRev.uuidString,
                "completion": [
                    "id": legacyEventID.uuidString,
                    "sessionID": legacySessionID.uuidString,
                    "title": "Legacy tab",
                    "summary": "Legacy summary",
                    "completedAt": nowRef,
                ],
                "attempts": 0,
                "nextAttempt": nowRef,
            ]],
            "completedIDs": [legacyEventID.uuidString],
            "unseenTabs": [[
                "sessionID": legacySessionID.uuidString,
                "alertedAt": nowRef,
            ]],
        ]
        try JSONSerialization.data(withJSONObject: legacyState).write(to: legacyStateURL)

        let legacyRecorder = NotificationRequests()
        let legacyService = RemoteNotifications(file: legacyStateURL, configuration: { configuration },
                                                send: { await legacyRecorder.respond($0) })
        let legacyCantripBadge = await legacyService.badge(topic: RemotePushTopic.cantripAgent)
        let legacyFamiliarBadge = await legacyService.badge(topic: RemotePushTopic.familiar)
        precondition(legacyCantripBadge == 1 && legacyFamiliarBadge == 0,
                     "Legacy unseen tabs belong solely to Cantrip Agent")
        await legacyService.activate(fingerprint: "paired")
        for _ in 0..<100 {
            if await legacyRecorder.count() >= 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let legacySent = await legacyRecorder.first()!
        precondition(legacySent.value(forHTTPHeaderField: "apns-topic") == RemotePushTopic.cantripAgent)
        do {
            try await legacyService.register(invalidTopic, fingerprint: "paired")
            preconditionFailure("Untrusted APNs topics must be rejected")
        } catch let error as RemotePushError {
            precondition(error.status == 400)
        }
        await legacyService.activate(fingerprint: nil)

        // 2. End-to-end multi-topic dispatch & strict Cantrip-vs-Familiar isolation over HTTP.
        let savedHomeEnabled = AppSettings.shared.cantripHomeEnabled
        AppSettings.shared.cantripHomeEnabled = true
        defer { AppSettings.shared.cantripHomeEnabled = savedHomeEnabled }
        let recorder = NotificationRequests()
        let push = RemoteNotifications(file: directory.appendingPathComponent("multi-topic/state.json"),
                                       configuration: { configuration }, send: { await recorder.respond($0) })
        let manager = SessionManager()
        let server = RemoteControlServer(manager: manager, notifications: push)
        let port = Int.random(in: 20_000...45_000), token = UUID().uuidString
        server.start(port: port, token: token)
        defer { server.stop() }
        let client = URLSession(configuration: .ephemeral)
        defer { client.invalidateAndCancel() }
        try await Task.sleep(for: .milliseconds(300))

        func api(_ path: String, method: String = "GET", body: Data? = nil) async throws -> (Int, [String: Any]?) {
            var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
            req.httpMethod = method
            req.httpBody = body
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let (data, response) = try await client.data(for: req)
            return ((response as! HTTPURLResponse).statusCode, try? JSONSerialization.jsonObject(with: data) as? [String: Any])
        }
        func waitCount(_ expected: Int) async throws -> [URLRequest] {
            for _ in 0..<200 {
                if await recorder.count() >= expected { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            let reqs = await recorder.requests
            precondition(reqs.count == expected, "Expected \(expected) APNs requests, got \(reqs.count)")
            return reqs
        }
        func jsonBody(_ req: URLRequest) throws -> [String: Any] {
            try JSONSerialization.jsonObject(with: req.httpBody!) as! [String: Any]
        }

        // Verify capability flag & topic query validation.
        let (statusCode, statusJSON) = try await api("/api/v1/notifications?topic=\(RemotePushTopic.familiar)")
        precondition(statusCode == 200 && statusJSON?["supportsTopics"] as? Bool == true && statusJSON?["badge"] as? Int == 0)
        let (badTopicCode, _) = try await api("/api/v1/notifications?topic=com.evil.other")
        precondition(badTopicCode == 400)

        let cantripReg = RemotePushRegistration(
            installationID: UUID(), serverID: UUID(),
            deviceToken: String(repeating: "1", count: 64),
            environment: "production", inputNeeded: true, topic: RemotePushTopic.cantripAgent
        )
        // The ID holds the private amount used below: a payload's IDs are random, not a leak.
        let familiarReg = RemotePushRegistration(
            installationID: UUID(), serverID: UUID(uuidString: "41241241-2412-4412-8412-412412412412")!,
            deviceToken: String(repeating: "2", count: 64),
            environment: "development", inputNeeded: true, topic: RemotePushTopic.familiar
        )
        let cantripRegCode = try await api("/api/v1/notifications", method: "POST", body: JSONEncoder().encode(cantripReg)).0
        let familiarRegCode = try await api("/api/v1/notifications", method: "POST", body: JSONEncoder().encode(familiarReg)).0
        precondition(cantripRegCode == 200 && familiarRegCode == 200)

        // Verify HostServices gating predicates preserve strict Cantrip-vs-Familiar separation
        // and suppress routine Home background job completion alerts unless explicitly opted in.
        precondition(!HostServices.shouldPostCantripNotification(for: manager.familiarSession))
        precondition(HostServices.shouldPostFamiliarNotification(for: manager.familiarSession))
        precondition(HostServices.shouldPostCantripNotification(for: manager.homeSession))
        precondition(!HostServices.shouldPostFamiliarNotification(for: manager.homeSession))
        let bgRun = ChatSession(id: UUID(), cantripHomeRun: true)
        precondition(!HostServices.shouldPostCantripCompletionNotification(for: bgRun, backgroundNotifications: false))
        precondition(!HostServices.shouldPostCantripCompletionNotification(for: manager.homeBackgroundSession, backgroundNotifications: false))
        precondition(HostServices.shouldPostCantripCompletionNotification(for: bgRun, backgroundNotifications: true))
        precondition(HostServices.shouldPostCantripNotification(for: bgRun), "Input-needed prompts from background runs still notify")

        // Background job completion must not push or badge when cantripHomeBackgroundNotifications is off (default).
        let savedBgAlerts = AppSettings.shared.cantripHomeBackgroundNotifications
        AppSettings.shared.cantripHomeBackgroundNotifications = false
        defer { AppSettings.shared.cantripHomeBackgroundNotifications = savedBgAlerts }
        bgRun.remoteCompletion = RemoteCompletion(
            id: UUID(), sessionID: ChatSession.cantripHomeBackgroundID,
            title: "Proactive Scout", summary: "Done", completedAt: Date()
        )
        server.notifyCompletion(for: bgRun)
        try await Task.sleep(for: .milliseconds(80))
        let countAfterBg = await recorder.count()
        let badgeAfterBg = await push.badge(topic: RemotePushTopic.cantripAgent)
        precondition(countAfterBg == 0, "Background job completion must not send APNs push when disabled")
        precondition(badgeAfterBg == 0)

        // Familiar privacy redaction check: local-private or Bitwarden/Firefly tool calls redact preview.
        let familiar = manager.familiarSession
        precondition(familiar.familiarCompletionPreview("All set for dinner at 7.") == "All set for dinner at 7.")
        familiar.messages.append(ChatMessage(role: .user, text: "Check Bitwarden", privacy: PrivacyBadge(
            route: "local", mode: "enforce", applied: true, label: "Local", detail: "private"
        )))
        precondition(familiar.familiarCompletionPreview("Vault password is hunter2") == "Your reply is ready. Open Familiar to read it.")
        familiar.messages.removeAll()
        familiar.messages.append(ChatMessage(
            role: .assistant,
            text: "Checked Firefly",
            activities: [ToolActivity(id: "t1", title: "Firefly", toolName: "homelab-firefly_accounts",
                                      state: .succeeded, input: nil, output: nil, fileChanges: [], terminalCommand: nil)]
        ))
        precondition(familiar.familiarCompletionPreview("Checking balance $12,345") == "Your reply is ready. Open Familiar to read it.")
        familiar.messages.removeAll()

        // Familiar completion goes ONLY to Familiar (sandbox host + Familiar topic + badge 1).
        familiar.onRunFinished = { server.notifyCompletion(for: familiar) }
        defer { familiar.onRunFinished = nil }
        familiar.submitRemote("! /usr/bin/printf 'Familiar reply ready'")
        try await waitForJournalTest { !familiar.isStreaming }
        let afterFamiliarReply = try await waitCount(1)
        let familiarReq = afterFamiliarReply[0]
        precondition(familiarReq.url?.host == "api.sandbox.push.apple.com")
        precondition(familiarReq.value(forHTTPHeaderField: "apns-topic") == RemotePushTopic.familiar)
        let familiarPayload = try jsonBody(familiarReq)
        let familiarAPS = familiarPayload["aps"] as! [String: Any]
        let familiarAlert = familiarAPS["alert"] as! [String: String]
        let familiarRoute = familiarPayload["cantrip"] as! [String: String]
        precondition(familiarAlert["title"] == "Familiar"
                     && familiarAlert["body"] == "Your reply is ready. Open Familiar to read it."
                     && familiarAPS["badge"] as? Int == 1
                     && familiarRoute["topic"] == RemotePushTopic.familiar
                     && familiarRoute["sessionID"] == ChatSession.familiarID.uuidString)
        let cantripBadgeAfterFamiliar = await push.badge(topic: RemotePushTopic.cantripAgent)
        precondition(cantripBadgeAfterFamiliar == 0,
                     "Familiar replies must never increment Cantrip Agent's badge")

        // Familiar Bitwarden/policy approval request goes ONLY to Familiar with generic privacy-safe copy.
        familiar.isStreaming = true
        let approval = BackendInputRequest(
            kind: .approval, source: "bitwarden", title: "Allow Bitwarden vault read?",
            detail: "secret-vault-item-password-xyz"
        ) { _ in }
        familiar.receiveInput(approval)
        server.notifyInput(for: familiar, request: approval.snapshot)
        let afterApproval = try await waitCount(2)
        let approvalReq = afterApproval[1]
        let approvalRaw = String(data: approvalReq.httpBody!, encoding: .utf8)!
        precondition(approvalReq.value(forHTTPHeaderField: "apns-topic") == RemotePushTopic.familiar)
        precondition(approvalRaw.contains("Familiar needs your input")
                     && !approvalRaw.contains("secret-vault-item-password-xyz")
                     && !approvalRaw.contains("bitwarden"))
        let cantripBadgeAfterApproval = await push.badge(topic: RemotePushTopic.cantripAgent)
        precondition(cantripBadgeAfterApproval == 0)

        // Resolving Familiar's approval cancels pending input without sending a badge update to Cantrip Agent.
        approval.cancel()
        familiar.isStreaming = false
        server.resolveInputNotification(approval.snapshot.id)
        try await Task.sleep(for: .milliseconds(80))
        let countAfterResolve = await recorder.count()
        precondition(countAfterResolve == 2)

        // Cantrip regular tab completion goes ONLY to Cantrip Agent (production host + hermbot topic + badge 1).
        let tab = manager.active
        tab.onRunFinished = { server.notifyCompletion(for: tab) }
        defer { tab.onRunFinished = nil }
        tab.submitRemote("! /usr/bin/printf 'Tab done'")
        try await waitForJournalTest { !tab.isStreaming }
        let afterTab = try await waitCount(3)
        let tabReq = afterTab[2]
        precondition(tabReq.url?.host == "api.push.apple.com")
        precondition(tabReq.value(forHTTPHeaderField: "apns-topic") == RemotePushTopic.cantripAgent)
        let tabAPS = (try jsonBody(tabReq))["aps"] as! [String: Any]
        precondition(tabAPS["badge"] as? Int == 1)
        let familiarBadgeAfterTab = await push.badge(topic: RemotePushTopic.familiar)
        precondition(familiarBadgeAfterTab == 1)

        // High-urgency private Familiar Scout suggestion routes ONLY to Familiar, redacted, with isolated badge = 2.
        let suggestionStore = HomeSuggestions.shared
        let savedSuggestions = (suggestionStore.tasks, suggestionStore.spaces)
        suggestionStore.reset(loading: true)
        suggestionStore.tasks = { [] }
        suggestionStore.spaces = { [] }
        defer {
            (suggestionStore.tasks, suggestionStore.spaces) = savedSuggestions
            suggestionStore.reset()
            _ = try? suggestionStore.updateConfig(.init(
                enabled: false, intervalMinutes: nil, quietHoursStart: nil, quietHoursEnd: nil,
                dailyPushLimit: nil, focusGoals: nil, model: nil, clearModel: nil
            ))
        }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let daytime = cal.date(from: DateComponents(year: 2026, month: 12, day: 5, hour: 14, minute: 0))!
        _ = try suggestionStore.updateConfig(.init(
            enabled: true, intervalMinutes: 30, quietHoursStart: 22, quietHoursEnd: 8,
            dailyPushLimit: 3, focusGoals: ["Bills"], model: nil, clearModel: nil
        ))
        let proposal = try CantripHomeProtocol.decode(HomeSuggestionProposal.self, from: """
        {"topicKey":"private-bill-alert","category":"finance","title":"Chase bill $412 due","summary":"Private Firefly balance warning","urgency":"high","private":true,"action":{"kind":"ask","label":"Review","prompt":"Review bill"}}
        """)
        let applied = try suggestionStore.apply(proposal, now: daytime, calendar: cal)
        precondition(applied.suggestion != nil)
        let afterSuggestion = try await waitCount(4)
        let sugReq = afterSuggestion[3]
        let sugRaw = String(data: sugReq.httpBody!, encoding: .utf8)!
        let sugPayload = try jsonBody(sugReq)
        let sugAPS = sugPayload["aps"] as! [String: Any]
        let sugRoute = sugPayload["cantrip"] as! [String: String]
        precondition(sugReq.value(forHTTPHeaderField: "apns-topic") == RemotePushTopic.familiar)
        precondition(sugRoute["kind"] == "proactiveSuggestion" && sugRoute["topic"] == RemotePushTopic.familiar)
        precondition(sugAPS["badge"] as? Int == 2, "Familiar badge counts chat + urgent suggestion independently")
        // Without the IDs: one of them can hold "412" by chance.
        let sugText = sugRaw.replacingOccurrences(of: "[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}", with: "<id>",
                                                  options: .regularExpression)
        precondition(sugRaw.contains(familiarReg.serverID.uuidString) && !sugText.contains(familiarReg.serverID.uuidString))
        precondition(!sugText.contains("Chase") && !sugText.contains("Firefly") && !sugText.contains("412"),
                     "Private Scout suggestions must never leak finance/mail content into APNs")
        let cantripBadgeAfterSug = await push.badge(topic: RemotePushTopic.cantripAgent)
        precondition(cantripBadgeAfterSug == 1,
                     "Familiar Scout suggestions must never affect Cantrip Agent's badge")

        // Marking Familiar chat seen updates ONLY Familiar's badge (2 -> 1), leaving Cantrip Agent untouched (1).
        let (seenCode, seenJSON) = try await api("/api/v1/sessions/\(ChatSession.familiarID.uuidString)/seen", method: "POST")
        precondition(seenCode == 200 && seenJSON?["badge"] as? Int == 1)
        let afterFamiliarSeen = try await waitCount(5)
        precondition(afterFamiliarSeen[4].value(forHTTPHeaderField: "apns-topic") == RemotePushTopic.familiar)
        precondition(afterFamiliarSeen[4].value(forHTTPHeaderField: "apns-collapse-id") == "familiar-badge")
        let cantripBadgeAfterSeen = await push.badge(topic: RemotePushTopic.cantripAgent)
        precondition(cantripBadgeAfterSeen == 1)

        // Opening Familiar resets Familiar's device badge baseline to 0 without affecting Cantrip Agent.
        let openBody = try JSONSerialization.data(withJSONObject: [
            "installationID": familiarReg.installationID.uuidString,
            "serverID": familiarReg.serverID.uuidString,
            "topic": RemotePushTopic.familiar,
        ])
        let (openCode, openJSON) = try await api("/api/v1/notifications/opened", method: "POST", body: openBody)
        precondition(openCode == 200 && openJSON?["badge"] as? Int == 0)
        let cantripBadgeAfterOpen = await push.badge(topic: RemotePushTopic.cantripAgent)
        precondition(cantripBadgeAfterOpen == 1)
    }
}
