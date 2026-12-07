import Foundation
import ImageIO
import UniformTypeIdentifiers

private final class ReplyFixtureBackend: Backend {
    var prompts: [String] = []
    var sink: ((BackendEvent) -> Void)?

    func send(_ request: BackendRequest, workdir: String, onEvent: @escaping (BackendEvent) -> Void) {
        prompts.append(request.prompt)
        sink = onEvent
    }
    func cancel() {}
    func reset() {}

    func finish(_ text: String) {
        sink?(.textDelta(text))
        sink?(.done)
    }
}

private func writeTinyPNG(to url: URL) throws {
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let context = CGContext(
        data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 16,
        space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    context.setFillColor(red: 0.2, green: 0.5, blue: 0.9, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
    let image = context.makeImage()!
    let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, image, nil)
    precondition(CGImageDestinationFinalize(destination), "failed to write test PNG")
}

extension SessionTabTests {
    /// Merged child tab inline full conversation + generated images without restoring the tab,
    /// and quote-replying to specific responses (in-tab, with a selected passage, inside a merged
    /// child tab, queued, and scrubbed on delete).
    @MainActor
    static func testChildConversationAndMessageReplies() async throws {
        let settings = AppSettings.shared
        let saved = (settings.backend, settings.memoryEnabled, settings.voiceMode, settings.childTabsAutoFork)
        let files = FileManager.default
        let scratch = files.temporaryDirectory.appendingPathComponent("cantrip-reply-\(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer {
            (settings.backend, settings.memoryEnabled, settings.voiceMode, settings.childTabsAutoFork) = saved
            try? files.removeItem(at: scratch)
        }
        settings.backend = .copilot
        settings.memoryEnabled = false
        settings.voiceMode = false
        settings.childTabsAutoFork = false

        let repo = scratch.appendingPathComponent("repo").path
        try files.createDirectory(atPath: repo, withIntermediateDirectories: true)
        for args in [["init", "-q", "-b", "main"], ["config", "user.name", "Test"], ["config", "user.email", "t@example.com"],
                     ["commit", "-q", "--allow-empty", "-m", "Init"]] {
            precondition(ChildTabGit.run(repo, args)?.succeeded == true)
        }

        // Write a real generated PNG outside reserved folders so RemoteGeneratedImages serves it.
        let imageURL = scratch.appendingPathComponent("chart.png")
        try writeTinyPNG(to: imageURL)

        let manager = SessionManager()
        let coordinator: ChildTabCoordinator = manager.childTabs
        var childBackends: [UUID: ReplyFixtureBackend] = [:]
        coordinator.makeSession = { id in
            let backend = ReplyFixtureBackend()
            childBackends[id] = backend
            return ChatSession(id: id, copilotBackend: backend)
        }
        coordinator.worktreesRoot = scratch.appendingPathComponent("worktrees", isDirectory: true)
        let parentBackend = ReplyFixtureBackend()
        let parent = ChatSession(copilotBackend: parentBackend)
        parent.workdir = repo
        try parent.updateTab(name: "Main Workspace")
        manager.sessions.append(parent)
        let unrelated = ChatSession(copilotBackend: ReplyFixtureBackend())
        try unrelated.updateTab(name: "Other Tab")
        manager.sessions.append(unrelated)
        defer { for session in manager.sessions { session.cancel() } }

        let server = RemoteControlServer(manager: manager)
        let port = Int.random(in: 20_000...45_000)
        let token = UUID().uuidString
        server.start(port: port, token: token)
        defer { server.stop() }
        try await Task.sleep(for: .milliseconds(250))

        let client = URLSession(configuration: .ephemeral)
        defer { client.invalidateAndCancel() }
        func call(_ path: String, method: String = "GET", body: [String: Any]? = nil) async throws -> (Int, [String: Any]) {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
            request.httpMethod = method
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            if let body {
                request.httpBody = try JSONSerialization.data(withJSONObject: body)
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
            let (data, response) = try await client.data(for: request)
            return ((response as! HTTPURLResponse).statusCode,
                    ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any]) ?? [:])
        }

        // 1. Run a turn in parent so we have an assistant response to reply to later, and keep parent
        //    busy while forking a child tab.
        parent.submitRemote("Explain caching tiers", mode: .queue)
        try await waitForJournalTest { parentBackend.prompts.count == 1 }
        parent.submitRemote("Generate latency chart and notes", mode: .queue)
        let queuedItem = parent.queued.first!
        let child = try await coordinator.fork(parentID: parent.id, itemID: queuedItem.id)
        let childID = child.id
        let childBackend = childBackends[childID]!
        try await waitForJournalTest { childBackend.prompts.count == 1 }

        // Child writes a file, commits, and responds with full context + a generated PNG image.
        let childWorktree = manager.childTabs.store.record(childID)!.worktree!
        try "latency=42ms\n".write(toFile: childWorktree + "/metrics.txt", atomically: true, encoding: .utf8)
        precondition(ChildTabGit.run(childWorktree, ["add", "metrics.txt"])?.succeeded == true)
        precondition(ChildTabGit.run(childWorktree, ["commit", "-q", "-m", "Add metrics"])?.succeeded == true)
        let fullChildReply = """
        Here is the complete breakdown of P50/P99 latency across all three regions.

        ```
        us-west: 18ms
        eu-central: 42ms
        ```

        ![Latency Chart](\(imageURL.path))

        Summary: Generated the latency chart and metrics file.
        """
        childBackend.finish(fullChildReply)
        // Wait for child to merge and archive (closing its tab!).
        try await waitForJournalTest {
            manager.childTabs.store.record(childID)?.state == .merged
                && !manager.sessions.contains(where: { $0.id == childID })
        }
        parentBackend.finish("Caching uses L1 in-memory LRU, L2 local disk SQLite, and L3 remote CDN edge.")
        try await waitForJournalTest { !parent.isStreaming }

        // Confirm parent advertises both capabilities and child is NOT open in sessions.
        let (parentStatus, parentPayload) = try await call("/api/v1/sessions/\(parent.id.uuidString)")
        precondition(parentStatus == 200)
        let parentSnap = parentPayload["session"] as? [String: Any] ?? [:]
        precondition(parentSnap["supportsChildConversation"] as? Bool == true)
        precondition(parentSnap["supportsMessageReplies"] as? Bool == true)
        precondition(!manager.sessions.contains(where: { $0.id == childID }), "merged child tab must stay closed")

        // 2. Fetch full child conversation inline WITHOUT restoring the child tab.
        let (convStatus, convPayload) = try await call("/api/v1/sessions/\(parent.id.uuidString)/children/\(childID.uuidString)/conversation")
        precondition(convStatus == 200, "expected 200 for child conversation, got \(convStatus): \(convPayload)")
        let conv = convPayload["conversation"] as? [String: Any] ?? [:]
        precondition(conv["isOpen"] as? Bool == false)
        let convMessages = conv["messages"] as? [[String: Any]] ?? []
        precondition(convMessages.count >= 2, "expected user + assistant messages, got \(convMessages.count)")
        let childAssistant = convMessages.last(where: { ($0["role"] as? String) == "assistant" })!
        let childAssistantID = childAssistant["id"] as! String
        let childDisplayText = (childAssistant["displayText"] as? String) ?? (childAssistant["text"] as? String) ?? ""
        precondition(childDisplayText.contains("P50/P99 latency") && childDisplayText.contains("cantrip-preview://image/"),
                     "full conversation must include unclipped text and preview image link: \(childDisplayText)")
        let childImages = childAssistant["images"] as? [[String: Any]] ?? []
        precondition(childImages.count == 1, "expected 1 generated image, got \(childImages)")
        let previewID = childImages[0]["id"] as! String
        precondition(!manager.sessions.contains(where: { $0.id == childID }), "reading conversation must NOT restore the tab")

        // 3. Fetch the archived child's generated image thumbnail & full preview WITHOUT restoring the tab!
        let (thumbStatus, thumbPayload) = try await call("/api/v1/sessions/\(childID.uuidString)/\(previewID)/thumbnail")
        precondition(thumbStatus == 200, "archived child preview thumbnail failed: \(thumbStatus) \(thumbPayload)")
        let thumbB64 = thumbPayload["data"] as? String ?? ""
        precondition(Data(base64Encoded: thumbB64)?.isEmpty == false, "thumbnail must return valid JPEG data")
        let (fullImgStatus, fullImgPayload) = try await call("/api/v1/sessions/\(childID.uuidString)/\(previewID)")
        precondition(fullImgStatus == 200 && Data(base64Encoded: (fullImgPayload["data"] as? String) ?? "")?.isEmpty == false)
        precondition(!manager.sessions.contains(where: { $0.id == childID }), "loading images must NOT restore the tab")

        // Wrong parent must not read another tab's child conversation.
        let (wrongParentStatus, _) = try await call("/api/v1/sessions/\(unrelated.id.uuidString)/children/\(childID.uuidString)/conversation")
        precondition(wrongParentStatus == 404, "wrong parent must get 404, got \(wrongParentStatus)")

        // 4. Reply to a specific response in the parent tab with a highlighted quote.
        let parentAssistant = parent.messages.first(where: { $0.role == .assistant && $0.text.contains("L2 local disk SQLite") })!
        let (replyStatus, replyPayload) = try await call(
            "/api/v1/sessions/\(parent.id.uuidString)/messages",
            method: "POST",
            body: [
                "text": "What eviction policy does L2 use?",
                "mode": "auto",
                "replyTo": [
                    "messageID": parentAssistant.id.uuidString,
                    "quote": "L2 local disk SQLite",
                ],
            ]
        )
        precondition(replyStatus == 202, "expected 202 for reply send, got \(replyStatus): \(replyPayload)")
        try await waitForJournalTest { parentBackend.prompts.count == 2 }
        let backendPromptWithQuote = parentBackend.prompts[1]
        precondition(backendPromptWithQuote.contains("L2 local disk SQLite")
                     && backendPromptWithQuote.contains("What eviction policy does L2 use?"),
                     "backend must receive quoted passage context: \(backendPromptWithQuote)")
        let savedReplyMsg = parent.messages.last(where: { $0.role == .user })!
        precondition(savedReplyMsg.replyTo?.messageID == parentAssistant.id
                     && savedReplyMsg.replyTo?.quote == "L2 local disk SQLite"
                     && savedReplyMsg.replyTo?.excerpt == "L2 local disk SQLite")

        // Verify replyTo is exposed in the API snapshot.
        let (_, updatedSnapPayload) = try await call("/api/v1/sessions/\(parent.id.uuidString)")
        let updatedMessages = (updatedSnapPayload["session"] as? [String: Any])?["messages"] as? [[String: Any]] ?? []
        let apiReplyMsg = updatedMessages.first(where: { ($0["id"] as? String) == savedReplyMsg.id.uuidString })
        let apiReplyTo = apiReplyMsg?["replyTo"] as? [String: Any]
        precondition(apiReplyTo?["messageID"] as? String == parentAssistant.id.uuidString
                     && apiReplyTo?["quote"] as? String == "L2 local disk SQLite",
                     "API snapshot must expose replyTo: \(String(describing: apiReplyTo))")

        // 5. While parent is busy, queue a reply to a message INSIDE the merged child tab!
        let (childReplyStatus, _) = try await call(
            "/api/v1/sessions/\(parent.id.uuidString)/messages",
            method: "POST",
            body: [
                "text": "Why was eu-central 42ms?",
                "mode": "queue",
                "replyTo": [
                    "messageID": childAssistantID,
                    "sourceSessionID": childID.uuidString,
                ],
            ]
        )
        precondition(childReplyStatus == 202, "expected 202 for queued child reply, got \(childReplyStatus)")
        parentBackend.finish("L2 uses LRU capped at 512MB.")
        try await waitForJournalTest { parentBackend.prompts.count == 3 }
        let childReplyPrompt = parentBackend.prompts[2]
        precondition(childReplyPrompt.contains("eu-central: 42ms") && childReplyPrompt.contains("Why was eu-central 42ms?"),
                     "queued reply to archived child message must deliver full child context: \(childReplyPrompt)")
        let savedChildReply = parent.messages.last(where: { $0.role == .user })!
        precondition(savedChildReply.replyTo?.sourceSessionID == childID
                     && savedChildReply.replyTo?.author?.contains("Child tab") == true)
        parentBackend.finish("eu-central crossed the Atlantic hop.")
        try await waitForJournalTest { !parent.isStreaming }
        precondition(!manager.sessions.contains(where: { $0.id == childID }), "replying to child message must NOT restore tab")

        // 6. Unknown replyTo.messageID returns 409; deleting a referenced message scrubs its replyTo excerpt.
        let (missingStatus, _) = try await call(
            "/api/v1/sessions/\(parent.id.uuidString)/messages",
            method: "POST",
            body: ["text": "Clarify?", "mode": "auto", "replyTo": ["messageID": UUID().uuidString]]
        )
        precondition(missingStatus == 409, "missing target must return 409, got \(missingStatus)")

        try parent.deleteExchange(containing: parentAssistant.id)
        let scrubbed = parent.messages.first(where: { $0.id == savedReplyMsg.id })!
        precondition(scrubbed.replyTo?.excerpt == MessageReplyFormatting.deletedPlaceholder
                     && scrubbed.replyTo?.quote == nil,
                     "deleting referenced message must scrub quote-reply preview")

        print("Child conversation inline replay (with generated images, no restore) and message reply tests passed")
    }
}
