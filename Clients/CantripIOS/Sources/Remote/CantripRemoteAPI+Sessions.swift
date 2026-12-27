import CryptoKit
import Foundation
import Network
import Security
#if canImport(UIKit)
import UIKit
#endif

extension CantripRemoteAPI {
    func createSession() async throws -> CantripRemoteSession {
        let response: CantripSessionResponse = try await request(
            path: "/api/v1/sessions",
            method: "POST", includeRecentExchanges: true
        )
        return response.session
    }

    func sessionUpdate(id: String, revision: String?, afterMessageID: String? = nil, afterSeq: UInt64? = nil) async throws -> CantripRemoteSession? {
        var path = "/api/v1/sessions/\(id)"
        let anchor = afterMessageID.flatMap { UUID(uuidString: $0) != nil ? $0 : nil }
        var items: [URLQueryItem] = []
        if let revision { items.append(URLQueryItem(name: "revision", value: revision)) }
        if let afterSeq { items.append(URLQueryItem(name: "afterSeq", value: String(afterSeq))) }
        if let anchor { items.append(URLQueryItem(name: "afterMessageID", value: anchor)) }
        if !items.isEmpty {
            var components = URLComponents()
            components.path = path
            components.queryItems = items
            guard let target = components.string else { throw CantripRemoteError.invalidResponse }
            path = target
        }
        let response: CantripSessionUpdate = try await request(
            path: path,
            includeRecentExchanges: true,
            revalidating: (revision == nil && anchor == nil && afterSeq == nil) ? CantripSavedCopy.Part.tab(id) : nil,
            keepAs: { ($0.session?.isDelta == true) ? nil : Self.savedPart(for: $0.session) }
        )
        if let session = response.session { return session }
        guard response.unchanged == true, revision != nil else {
            throw CantripRemoteError.invalidResponse
        }
        return nil
    }

    func olderMessages(id: String, before: String) async throws -> CantripRemoteSession {
        guard UUID(uuidString: before) != nil else { throw CantripRemoteError.invalidResponse }
        let response: CantripSessionResponse = try await request(
            path: "/api/v1/sessions/\(id)?before=\(before)"
        )
        return response.session
    }

    /// A thread: its prompt and the messages in it, only those before `messageID` when given.
    func thread(sessionID: String, threadID: String, before messageID: String? = nil) async throws -> CantripRemoteThread {
        guard UUID(uuidString: sessionID) != nil, UUID(uuidString: threadID) != nil,
              messageID.map({ UUID(uuidString: $0) != nil }) ?? true else {
            throw CantripRemoteError.invalidResponse
        }
        struct Response: Decodable { let thread: CantripRemoteThread }
        let response: Response = try await request(
            path: "/api/v1/sessions/\(sessionID)/threads/\(threadID)" + (messageID.map { "?before=\($0)" } ?? "")
        )
        return response.thread
    }

    /// A child tab's full conversation (messages + generated image references) read without
    /// restoring a closed/merged child tab.
    func childConversation(parentID: String, childID: String) async throws -> CantripRemoteChildConversation {
        guard UUID(uuidString: parentID) != nil, UUID(uuidString: childID) != nil else {
            throw CantripRemoteError.invalidResponse
        }
        struct Response: Decodable { let conversation: CantripRemoteChildConversation }
        let response: Response = try await request(
            path: "/api/v1/sessions/\(parentID)/children/\(childID)/conversation"
        )
        return response.conversation
    }

    /// One step's title, input and output in full.
    func step(_ ref: CantripRemoteStepRef) async throws -> CantripRemoteActivity {
        guard UUID(uuidString: ref.sessionID) != nil, UUID(uuidString: ref.messageID) != nil else {
            throw CantripRemoteError.invalidResponse
        }
        struct Response: Decodable { let step: CantripRemoteActivity }
        let response: Response = try await request(
            path: "/api/v1/sessions/\(ref.sessionID)/messages/\(ref.messageID)/steps/\(try Self.pathComponent(ref.stepID))"
        )
        guard response.step.id == ref.stepID else { throw CantripRemoteError.invalidResponse }
        return response.step
    }

    func fullMessage(sessionID: String, messageID: String) async throws -> CantripRemoteMessage {
        guard UUID(uuidString: sessionID) != nil, UUID(uuidString: messageID) != nil else {
            throw CantripRemoteError.invalidResponse
        }
        struct Response: Decodable { let message: CantripRemoteMessage }
        let response: Response = try await request(path: "/api/v1/sessions/\(sessionID)/messages/\(messageID)")
        return response.message
    }

    /// Response from `GET /api/v1/sessions/<id>/messages/<msgId>/reasoning` (supports optional
    /// `?afterStep=N` incremental deltas while staying backward-compatible with older hosts).
    struct CantripReasoningResponse: Decodable {
        let reasoning: [CantripRemoteReasoningStep]
        let reasoningBytes: Int?
        let totalSteps: Int?
        let afterStep: Int?
        let incremental: Bool?
    }

    /// A reply's reasoning steps in full (or incremental delta after `afterStep`), for a message
    /// that came with titles only.
    func reasoning(sessionID: String, messageID: String, afterStep: Int? = nil) async throws -> CantripReasoningResponse {
        guard UUID(uuidString: sessionID) != nil, UUID(uuidString: messageID) != nil else {
            throw CantripRemoteError.invalidResponse
        }
        var path = "/api/v1/sessions/\(sessionID)/messages/\(messageID)/reasoning"
        if let afterStep, afterStep > 0 {
            path += "?afterStep=\(afterStep)"
        }
        return try await request(path: path)
    }

    func mcpAppPath(sessionID: String, appID: String) throws -> String {
        "/api/v1/sessions/\(try Self.pathComponent(sessionID))/apps/\(try Self.pathComponent(appID))"
    }

    func subagentPath(sessionID: String, agentID: String) throws -> String {
        "/api/v1/sessions/\(try Self.pathComponent(sessionID))/subagents/\(try Self.pathComponent(agentID))"
    }

    func mcpAppPayload(sessionID: String, appID: String) async throws -> MCPAppPayload {
        try await request(path: try mcpAppPath(sessionID: sessionID, appID: appID))
    }

    func mcpAppServerRequest(sessionID: String, appID: String, method: String,
                             params: [String: Any]) async throws -> [String: Any] {
        guard ["tools/call", "tools/list", "resources/read"].contains(method),
              JSONSerialization.isValidJSONObject(params) else {
            throw MCPAppRequestError.invalidRequest
        }
        let body = try JSONSerialization.data(withJSONObject: ["method": method, "params": params])
        do {
            let response: CantripMCPAppServerResponse = try await request(
                path: try mcpAppPath(sessionID: sessionID, appID: appID) + "/request",
                method: "POST",
                body: body
            )
            return response.result.mapValues { $0.any }
        } catch CantripRemoteError.http(_, let message) {
            throw MCPAppRequestError.server(message)
        }
    }

    func sendMCPAppMessage(sessionID: String, appID: String, text: String) async throws -> String {
        let body = try JSONSerialization.data(withJSONObject: ["text": text])
        let response: CantripMCPAppMessageResponse = try await request(
            path: try mcpAppPath(sessionID: sessionID, appID: appID) + "/message",
            method: "POST",
            body: body
        )
        guard response.accepted else { throw CantripRemoteError.invalidResponse }
        return response.text
    }

    func updateMCPAppContext(sessionID: String, appID: String, text: String?) async throws {
        let contextText: Any = text ?? NSNull()
        let body = try JSONSerialization.data(withJSONObject: ["text": contextText])
        let response: CantripMCPAppAcceptedResponse = try await request(
            path: try mcpAppPath(sessionID: sessionID, appID: appID) + "/context",
            method: "POST",
            body: body
        )
        guard response.accepted else { throw CantripRemoteError.invalidResponse }
    }

    func cancelSubagent(sessionID: String, agentID: String) async throws -> Bool {
        let response: CantripSubagentCancelResponse = try await request(
            path: try subagentPath(sessionID: sessionID, agentID: agentID) + "/cancel",
            method: "POST"
        )
        return response.cancelled
    }

    func send(
        _ text: String,
        mode: CantripDeliveryMode,
        sessionID: String,
        images: [ChatImageAttachment] = [],
        replyTo: CantripMessageBody.ReplyTo? = nil
    ) async throws
        -> CantripRemoteSession {
        let body = try await prepareMessage(text, mode: mode, sessionID: sessionID, images: images, replyTo: replyTo)
        return try await sendMessage(body, sessionID: sessionID)
    }

    func prepareMessage(
        _ text: String, mode: CantripDeliveryMode, sessionID: String,
        images: [ChatImageAttachment], videoID: String? = nil, fileIDs: [String] = [],
        inputRequestID: UUID? = nil, location: CantripClientLocation? = nil,
        macContext: CantripMacContext? = nil, replyTo: CantripMessageBody.ReplyTo? = nil,
        clientMessageID: UUID? = nil
    ) async throws -> Data {
        guard images.count <= ImageAttachmentProcessor.maximumCount else {
            throw ImageAttachmentError.tooMany
        }
        // Confirm reachability and capabilities on the route that will receive the write.
        let host = try await session(id: sessionID)
        return try encodeMessageBody(
            text, mode: mode, host: host, images: images, videoID: videoID, fileIDs: fileIDs,
            inputRequestID: inputRequestID, location: location, macContext: macContext,
            replyTo: replyTo, clientMessageID: clientMessageID
        )
    }

    /// Validates capabilities against a known session snapshot and encodes the `POST /messages` body.
    /// Outbox idempotent sends and 1-RTT cached-capability sends use this directly, avoiding an extra
    /// full-history `GET` round trip over weak cellular or airplane Wi-Fi links.
    func encodeMessageBody(
        _ text: String, mode: CantripDeliveryMode, host: CantripRemoteSession?,
        images: [ChatImageAttachment] = [], videoID: String? = nil, fileIDs: [String] = [],
        inputRequestID: UUID? = nil, location: CantripClientLocation? = nil,
        macContext: CantripMacContext? = nil, replyTo: CantripMessageBody.ReplyTo? = nil,
        clientMessageID: UUID? = nil
    ) throws -> Data {
        try Self.encodeMessageBody(
            text, mode: mode, host: host, isOwnMac: isOwnMac,
            images: images, videoID: videoID, fileIDs: fileIDs,
            inputRequestID: inputRequestID, location: location, macContext: macContext,
            replyTo: replyTo, clientMessageID: clientMessageID
        )
    }

    static func encodeMessageBody(
        _ text: String, mode: CantripDeliveryMode, host: CantripRemoteSession?,
        isOwnMac: Bool = false,
        images: [ChatImageAttachment] = [], videoID: String? = nil, fileIDs: [String] = [],
        inputRequestID: UUID? = nil, location: CantripClientLocation? = nil,
        macContext: CantripMacContext? = nil, replyTo: CantripMessageBody.ReplyTo? = nil,
        clientMessageID: UUID? = nil
    ) throws -> Data {
        guard images.count <= ImageAttachmentProcessor.maximumCount else {
            throw ImageAttachmentError.tooMany
        }
        if let host {
            if let inputRequestID {
                guard mode == .auto, host.supportsChatInputReplies == true else {
                    throw ServerConfigurationError(message: "Update and reopen Cantrip on the Mac to send chat replies with attachments.")
                }
                guard host.pendingInputs?.contains(where: {
                    $0.id == inputRequestID && $0.kind == "question" && $0.expiresAt > Date().timeIntervalSince1970
                }) == true else {
                    throw CantripRemoteError.http(409, "This question was already answered, cancelled or expired. Your reply was not queued.")
                }
            }
            if replyTo != nil, host.supportsMessageReplies != true {
                throw ServerConfigurationError(message: "Update and reopen Cantrip on the Mac to reply to specific responses.")
            }
            guard images.isEmpty || host.supportsImageAttachments == true else {
                throw CantripRemoteError.imagesUnsupported
            }
            guard videoID == nil || host.supportsVideoAttachments == true else {
                throw CantripRemoteError.videosUnsupported
            }
            guard fileIDs.isEmpty || host.supportsFileAttachments == true else {
                throw FileAttachmentError.unsupportedHost
            }
            guard videoID == nil || images.isEmpty || host.supportsMixedAttachments == true else {
                throw VideoAttachmentError.mixedAttachments
            }
            guard mode != .auto || host.supportsAutoDelivery == true else {
                throw CantripRemoteError.autoDeliveryUnsupported
            }
        }
        guard fileIDs.count <= FileAttachmentProcessor.maximumCount else { throw FileAttachmentError.tooMany }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (videoID == nil && fileIDs.isEmpty) || (!trimmed.hasPrefix("/") && !trimmed.hasPrefix("!")) else {
            throw VideoAttachmentError.command
        }
        let (wireText, context) = Self.macContextRoute(text, context: macContext, isOwnMac: isOwnMac,
                                                       supported: host?.supportsMacContext == true)
        return try JSONEncoder().encode(CantripMessageBody(text: wireText, mode: mode, images: images,
                                                         videoID: videoID, fileIDs: fileIDs,
                                                         inputRequestID: inputRequestID, location: location,
                                                         macContext: context, replyTo: replyTo,
                                                         clientMessageID: clientMessageID))
    }

    /// This client is Cantrip's own app on the Mac it talks to (loopback with the local key).
    var isOwnMac: Bool {
        guard case .remote(let baseURL) = transport else { return false }
        return CantripLocalClientKey.key(for: baseURL) != nil
    }

    /// The panel's context goes as `macContext` only to its own Mac when that Mac takes it;
    /// otherwise its selection goes as text and the screenshots (paths on this Mac) stay behind.
    static func macContextRoute(_ text: String, context: CantripMacContext?, isOwnMac: Bool,
                                supported: Bool) -> (text: String, context: CantripMacContext?) {
        guard let context else { return (text, nil) }
        if isOwnMac, supported { return (text, context) }
        guard let selection = context.selection else { return (text, nil) }
        return (CantripMacContext.inline(selection, after: text), nil)
    }

    func videoStatus(sessionID: String, uploadID: UUID) async throws -> CantripVideoUploadStatus? {
        struct Response: Decodable { let upload: CantripVideoUploadStatus }
        do {
            let response: Response = try await request(path: "/api/v1/sessions/\(sessionID)/videos/\(uploadID)")
            return response.upload
        } catch CantripRemoteError.http(404, _) { return nil }
    }

    func uploadVideoChunk(_ data: Data, video: ChatVideoAttachment, sessionID: String,
                          offset: Int) async throws -> CantripVideoUploadStatus {
        var target = URLComponents()
        target.path = "/api/v1/sessions/\(sessionID)/videos/\(video.id)"
        target.queryItems = [
            URLQueryItem(name: "offset", value: String(offset)),
            URLQueryItem(name: "totalBytes", value: String(video.bytes)),
            URLQueryItem(name: "format", value: video.format),
            URLQueryItem(name: "name", value: video.name),
            URLQueryItem(name: "sha256", value: video.sha256),
        ]
        guard let path = target.string else { throw CantripRemoteError.invalidResponse }
        struct Response: Decodable { let upload: CantripVideoUploadStatus }
        let response: Response = try await request(path: path, method: "PUT", body: data)
        return response.upload
    }

    func fileStatus(sessionID: String, uploadID: UUID) async throws -> CantripVideoUploadStatus? {
        struct Response: Decodable { let upload: CantripVideoUploadStatus }
        do {
            let response: Response = try await request(path: "/api/v1/sessions/\(sessionID)/files/\(uploadID)")
            return response.upload
        } catch CantripRemoteError.http(404, _) { return nil }
    }

    func uploadFileChunk(_ data: Data, file: ChatFileAttachment, sessionID: String,
                         offset: Int) async throws -> CantripVideoUploadStatus {
        var target = URLComponents()
        target.path = "/api/v1/sessions/\(sessionID)/files/\(file.id)"
        // Any file name round-trips: everything but ASCII unreserved characters is escaped.
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        target.percentEncodedQueryItems = [
            ("offset", String(offset)), ("totalBytes", String(file.bytes)),
            ("name", file.name), ("sha256", file.sha256),
        ].map { URLQueryItem(name: $0.0, value: $0.1.addingPercentEncoding(withAllowedCharacters: unreserved)) }
        guard let path = target.string else { throw CantripRemoteError.invalidResponse }
        struct Response: Decodable { let upload: CantripVideoUploadStatus }
        let response: Response = try await request(path: path, method: "PUT", body: data)
        return response.upload
    }

    func prepareVideo(sessionID: String, uploadID: UUID) async throws {
        struct Response: Decodable { let ready: Bool }
        let response: Response = try await request(path: "/api/v1/sessions/\(sessionID)/videos/\(uploadID)/prepare",
                                                   method: "POST")
        guard response.ready else { throw CantripRemoteError.invalidResponse }
    }

    func sendMessage(_ body: Data, sessionID: String, clientMessageID: UUID? = nil) async throws -> CantripRemoteSession {
        var extraHeaders: [String: String] = [:]
        if let clientMessageID {
            extraHeaders["Idempotency-Key"] = clientMessageID.uuidString
        }
        let response: CantripSessionResponse = try await request(
            path: "/api/v1/sessions/\(sessionID)/messages",
            method: "POST",
            body: body,
            includeRecentExchanges: true,
            extraHeaders: extraHeaders
        )
        return response.session
    }

    /// Sends a message requesting the lightweight compact ACK (`?ack=compact`, `X-Cantrip-Ack: compact`)
    /// so sends over weak cellular links do not transfer full tab history in the write reply.
    /// Falls back cleanly to decoding a full `CantripSessionResponse` if an older Mac ignores `?ack=compact`.
    func sendMessageCompact(
        _ body: Data,
        sessionID: String,
        clientMessageID: UUID? = nil
    ) async throws -> CantripMessageAckResponse {
        var extraHeaders = ["X-Cantrip-Ack": "compact"]
        if let clientMessageID {
            extraHeaders["Idempotency-Key"] = clientMessageID.uuidString
        }
        let (data, _) = try await requestData(
            path: "/api/v1/sessions/\(sessionID)/messages?ack=compact",
            method: "POST",
            body: body,
            includeRecentExchanges: false,
            revalidating: nil,
            extraHeaders: extraHeaders
        )
        if let ack = try? JSONDecoder().decode(CantripMessageAckResponse.self, from: data), ack.ok {
            return ack
        }
        if let full = try? JSONDecoder().decode(CantripSessionResponse.self, from: data) {
            let latestUserID = full.session.messages?.last(where: { $0.role == "user" })?.id
            return CantripMessageAckResponse(
                ok: true,
                accepted: true,
                deduplicated: false,
                sessionID: full.session.id,
                clientMessageID: clientMessageID?.uuidString,
                messageID: latestUserID,
                queued: full.session.queuedCount > 0 && latestUserID == nil,
                isStreaming: full.session.isStreaming,
                queuedCount: full.session.queuedCount,
                historyRevision: full.session.historyRevision,
                fallbackSession: full.session
            )
        }
        throw CantripRemoteError.decoding
    }

    func action(_ action: String, sessionID: String, body: [String: String]? = nil) async throws -> CantripRemoteSession {
        let encoded = try body.map { try JSONEncoder().encode($0) }
        let response: CantripSessionResponse = try await request(
            path: "/api/v1/sessions/\(sessionID)/\(action)",
            method: "POST", body: encoded, includeRecentExchanges: true
        )
        return response.session
    }

    func closeSession(id: String) async throws -> CantripRemoteSession {
        try await action("close", sessionID: id)
    }

    func modelSettings(id: String, refreshModels: Bool = false) async throws -> CantripModelSettings {
        do {
            return try await request(path: "/api/v1/sessions/\(id)/model-settings"
                                     + (refreshModels ? "?refresh=true" : ""))
        } catch CantripRemoteError.http(let status, _) where status == 404 || status == 405 {
            let host = try await session(id: id)
            guard host.supportsModelSettings == true else { throw CantripRemoteError.modelSettingsUnsupported }
            throw CantripRemoteError.http(status, "This tab's model settings are no longer available.")
        }
    }

    func privateLocalSettings(id: String) async throws -> CantripPrivateLocalSettings {
        do {
            return try await request(path: "/api/v1/sessions/\(id)/private-settings")
        } catch CantripRemoteError.http(let status, _) where status == 404 || status == 405 {
            throw CantripRemoteError.privateLocalUnsupported
        }
    }

    func tabSandbox(id: String) async throws -> CantripTabSandboxSnapshot {
        try await request(path: "/api/v1/sessions/\(try Self.pathComponent(id))/sandbox")
    }

    func updateTabSandbox(id: String, mode: String?) async throws -> CantripTabSandboxSnapshot {
        let body: [String: Any] = ["mode": mode ?? NSNull()]
        let data = try JSONSerialization.data(withJSONObject: body)
        return try await request(path: "/api/v1/sessions/\(try Self.pathComponent(id))/sandbox", method: "POST", body: data)
    }

    func sandboxHostStatus() async throws -> CantripHostSandboxStatus {
        try await request(path: "/api/v1/sandbox/status")
    }

    func runSandboxSelfTest(mode: String = "workspace-write-offline") async throws -> CantripSandboxSelfTestReport {
        let data = try JSONSerialization.data(withJSONObject: ["mode": mode])
        return try await request(path: "/api/v1/sandbox/test", method: "POST", body: data)
    }

    func telemetrySummary(days: Int = 7, by: String = "model") async throws -> CantripTelemetrySummary {
        try await request(path: "/api/v1/telemetry/summary?days=\(days)&by=\(try Self.pathComponent(by))")
    }

    func latestEvalReport() async throws -> CantripEvalLatestPayload {
        try await request(path: "/api/v1/eval/latest")
    }

    func runDeterministicEval(suite: String = "all") async throws -> CantripEvalReport {
        let data = try JSONSerialization.data(withJSONObject: ["suite": suite])
        return try await request(path: "/api/v1/eval/run", method: "POST", body: data)
    }

    /// The tab's backend slash commands, custom commands and skills. Call only for sessions with
    /// `supportsBackendCommands`; `refresh` makes the Mac rediscover them (explicit refresh only).
    func backendCommands(sessionID: String, refresh: Bool = false) async throws -> BackendCommandsResponse {
        try await request(path: "/api/v1/sessions/\(try Self.pathComponent(sessionID))/commands"
                          + (refresh ? "?refresh=true" : ""))
    }

    func inputRequests(sessionID: String) async throws -> [CantripInputRequest] {
        struct Response: Decodable { let requests: [CantripInputRequest] }
        let response: Response = try await request(path: "/api/v1/sessions/\(sessionID)/input")
        return response.requests
    }

    func macAccess() async throws -> CantripMacAccess {
        do { return try await request(path: "/api/v1/mac-access") }
        catch CantripRemoteError.http(let status, _) where status == 404 || status == 405 {
            throw ServerConfigurationError(message: "Update and reopen Cantrip on the Mac to enable Mac Permissions & View Mac.")
        }
    }

    func openMacSettings(_ permission: String) async throws {
        struct Response: Decodable { let opened: Bool }
        let response: Response = try await request(path: "/api/v1/mac-access", method: "POST",
            body: JSONSerialization.data(withJSONObject: ["permission": permission]))
        guard response.opened else { throw CantripRemoteError.invalidResponse }
    }

    func startDesktop(control: Bool) async throws -> CantripDesktopLease {
        try await request(path: "/api/v1/desktop/start", method: "POST",
                          body: JSONSerialization.data(withJSONObject: ["control": control]))
    }

    func desktopFrame(lease: CantripDesktopLease, displayID: UInt32) async throws -> CantripDesktopFrame {
        try await request(path: "/api/v1/desktop/frame", method: "POST",
            body: JSONSerialization.data(withJSONObject: ["id": lease.id.uuidString, "token": lease.token, "displayID": displayID]))
    }

    func desktopInput(lease: CantripDesktopLease, sequence: Int, encrypted: String) async throws {
        struct Response: Decodable { let accepted: Bool }
        let response: Response = try await request(path: "/api/v1/desktop/input", method: "POST",
            body: JSONSerialization.data(withJSONObject: ["id": lease.id.uuidString, "token": lease.token,
                                                         "sequence": sequence, "encrypted": encrypted]))
        guard response.accepted else { throw CantripRemoteError.invalidResponse }
    }

    func stopDesktop(lease: CantripDesktopLease) async throws {
        struct Response: Decodable { let stopped: Bool }
        let response: Response = try await request(path: "/api/v1/desktop/stop", method: "POST",
            body: JSONSerialization.data(withJSONObject: ["id": lease.id.uuidString, "token": lease.token]))
        guard response.stopped else { throw CantripRemoteError.invalidResponse }
    }

    func prepareInput(sessionID: String, id: UUID, answer: CantripInputAnswer,
                                  questionOnly: Bool = false) async throws -> Data {
        let current = try await inputRequests(sessionID: sessionID)
        guard current.contains(where: {
            $0.id == id && $0.expiresAt > Date().timeIntervalSince1970 && (!questionOnly || $0.kind == "question")
        }) else {
            throw CantripRemoteError.http(409, "This request was already answered, cancelled or expired.")
        }
        return try JSONEncoder().encode(answer)
    }

    func respondToInput(sessionID: String, id: UUID, body: Data) async throws -> Bool {
        struct Response: Decodable { let accepted: Bool }
        let response: Response = try await request(path: "/api/v1/sessions/\(sessionID)/input/\(id)",
                                                   method: "POST", body: body)
        return response.accepted
    }

    /// `api` is nil for a Mac that predates the API choice; it then uses its saved one.
    func privateLocalModels(id: String, baseURL: String, api: CantripPrivateLocalAPI? = nil) async throws -> [String] {
        var query = URLComponents()
        query.queryItems = [URLQueryItem(name: "baseURL", value: baseURL)]
            + (api.map { [URLQueryItem(name: "api", value: $0.rawValue)] } ?? [])
        struct Response: Decodable { let models: [String] }
        let response: Response = try await request(path: "/api/v1/sessions/\(id)/private-models?\(query.percentEncodedQuery ?? "")")
        return response.models
    }

    /// The servers Private Local may use and each one's read-only tools (Macs with Private Local tools).
    func privateLocalTools(id: String, refresh: Bool = false) async throws -> [CantripPrivateLocalToolServer] {
        struct Response: Decodable { let servers: [CantripPrivateLocalToolServer] }
        let response: Response = try await request(path: "/api/v1/sessions/\(id)/private-tools" + (refresh ? "?refresh=1" : ""))
        return response.servers
    }

    func preparePrivateLocalSettings(id: String, change: CantripPrivateLocalChange) async throws -> Data {
        let current = try await privateLocalSettings(id: id)
        guard current.revision == change.revision else {
            throw CantripRemoteError.http(409, "Private Local settings changed on another device. Reload before saving.")
        }
        if let reason = current.unavailableReason { throw CantripRemoteError.http(409, reason) }
        return try JSONEncoder().encode(change)
    }

    func updatePrivateLocalSettings(id: String, body: Data) async throws -> CantripPrivateLocalSettings {
        try await request(path: "/api/v1/sessions/\(id)/private-settings", method: "POST", body: body)
    }

    func prepareModelSettings(id: String, change: CantripModelSettingsChange) async throws -> Data {
        let current = try await modelSettings(id: id)
        guard current.revision == change.revision else {
            throw CantripRemoteError.http(409, "Model settings changed on another device. Reload before saving.")
        }
        // The Mac checks a backend change against the new backend's models (the current one may
        // have none), so only the busy reason stops it here.
        if change.backend != nil {
            guard current.offersBackends else {
                throw CantripRemoteError.http(409, current.backends == nil
                    ? "Update Cantrip on the Mac to choose this tab's backend."
                    : "This tab runs on the Mac's backend.")
            }
            if let reason = current.backendUnavailableReason { throw CantripRemoteError.http(409, reason) }
        } else if let reason = current.unavailableReason {
            throw CantripRemoteError.http(409, reason)
        }
        return try JSONEncoder().encode(change)
    }

    func updateModelSettings(id: String, body: Data) async throws -> CantripModelSettings {
        try await request(path: "/api/v1/sessions/\(id)/model-settings", method: "POST", body: body)
    }

    func updateTab(id: String, name: String? = nil, isLocked: Bool? = nil) async throws -> CantripRemoteSession {
        let body = try await prepareTabUpdate(id: id, name: name, isLocked: isLocked)
        return try await updateTab(id: id, body: body)
    }

    func prepareTabUpdate(id: String, name: String?, isLocked: Bool?) async throws -> Data {
        struct Body: Encodable {
            var customTitle: String?
            var isLocked: Bool?
        }
        var validatedName: String?
        if let name {
            var metadata = ChatTabMetadata()
            try metadata.rename(name)
            validatedName = metadata.customTitle ?? ""
        }
        let host = try await session(id: id)
        guard host.supportsTabMetadata == true else {
            throw CantripRemoteError.tabMetadataUnsupported
        }
        return try JSONEncoder().encode(Body(customTitle: validatedName, isLocked: isLocked))
    }

    func updateTab(id: String, body: Data) async throws -> CantripRemoteSession {
        let response: CantripSessionResponse = try await request(
            path: "/api/v1/sessions/\(id)/metadata",
            method: "POST",
            body: body, includeRecentExchanges: true
        )
        return response.session
    }

    func prepareTabMove(id: String, targetID: String, after: Bool) async throws -> Data {
        let host = try await session(id: id)
        guard host.supportsTabReordering == true else {
            throw CantripRemoteError.tabReorderingUnsupported
        }
        struct Body: Encodable {
            let targetID: String
            let placement: String
        }
        return try JSONEncoder().encode(Body(targetID: targetID, placement: after ? "after" : "before"))
    }

    func requireTabSections() async throws {
        guard try await sessionListing().supportsTabSections == true else {
            throw CantripRemoteError.tabSectionsUnsupported
        }
    }

    func createSection(name: String) async throws -> CantripTabSectionsResponse {
        try await request(path: "/api/v1/sections", method: "POST",
                          body: try JSONSerialization.data(withJSONObject: ["name": name]))
    }

    /// Renames and/or reorders a section (`position` among the sections).
    func updateSection(id: String, name: String? = nil, position: Int? = nil) async throws
        -> CantripTabSectionsResponse {
        var body: [String: Any] = [:]
        if let name { body["name"] = name }
        if let position { body["position"] = position }
        return try await request(path: "/api/v1/sections/\(id)", method: "PATCH",
                                 body: try JSONSerialization.data(withJSONObject: body))
    }

    func deleteSection(id: String) async throws -> CantripTabSectionsResponse {
        try await request(path: "/api/v1/sections/\(id)", method: "DELETE")
    }

    /// Files a tab under a section; nil returns it to Tabs.
    func fileTab(id: String, sectionID: String?) async throws -> CantripRemoteSession {
        let body = try JSONSerialization.data(withJSONObject: ["sectionID": sectionID as Any? ?? NSNull()])
        return try await updateTab(id: id, body: body)
    }

    func createSession(sectionID: String) async throws -> CantripRemoteSession {
        let response: CantripSessionResponse = try await request(
            path: "/api/v1/sessions", method: "POST",
            body: try JSONSerialization.data(withJSONObject: ["sectionID": sectionID]), includeRecentExchanges: true
        )
        return response.session
    }

    /// The Muse request card's Send, Edit or Cancel (`action`).
    func museRequestAction(id: String, action: String, body: Data) async throws -> CantripRemoteMuseRequest {
        let response: CantripMuseRequestResponse = try await request(
            path: "/api/v1/muse/requests/\(try Self.pathComponent(id))/\(try Self.pathComponent(action))",
            method: "POST", body: body
        )
        return response.card
    }

    struct ActionAck: Decodable { let ok: Bool? }

    func actionBrokerCard<T: Decodable>(id: String) async throws -> T {
        try await request(path: "/api/v1/actions/\(try Self.pathComponent(id))")
    }

    func actionCard(id: String) async throws -> CantripRemoteActionCard {
        struct Reply: Decodable { let action: CantripRemoteActionCard }
        let reply: Reply = try await actionBrokerCard(id: id)
        return reply.action
    }

    struct OpenActionCards: Decodable {
        let actions: [CantripRemoteActionCard]
        let revision: String
        /// Nil from an older Mac.
        let prompts: CantripWaitingPrompt.List?
    }

    /// Every action card still waiting for its owner, newest first, and what else waits for the user.
    func openActionCards() async throws -> OpenActionCards {
        try await request(path: "/api/v1/actions/open")
    }

    /// Action Broker card challenge / approve / edit / cancel (`POST /api/v1/actions/{id}/{action}`).
    func actionBrokerAction<T: Decodable>(id: String, action: String, body: Data) async throws -> T {
        try await request(
            path: "/api/v1/actions/\(try Self.pathComponent(id))/\(try Self.pathComponent(action))",
            method: "POST", body: body
        )
    }

    func moveTab(id: String, body: Data) async throws -> [CantripRemoteSession] {
        let response: CantripSessionsResponse = try await request(
            path: "/api/v1/sessions/\(id)/move", method: "POST", body: body
        )
        return response.sessions
    }

    func removeQueuedPrompt(id: String, sessionID: String) async throws -> CantripRemoteSession {
        try await prepareQueueRemoval(sessionID: sessionID)
        return try await deleteQueuedPrompt(id: id, sessionID: sessionID)
    }

    func prepareQueueRemoval(sessionID: String) async throws {
        let host = try await session(id: sessionID)
        guard host.supportsQueueRemoval == true else {
            throw CantripRemoteError.queueRemovalUnsupported
        }
    }

    func deleteQueuedPrompt(id: String, sessionID: String) async throws -> CantripRemoteSession {
        let response: CantripSessionResponse = try await request(
            path: "/api/v1/sessions/\(sessionID)/queue/\(id)",
            method: "DELETE", includeRecentExchanges: true
        )
        return response.session
    }

    /// Delivers a queued message now instead of waiting for its turn.
    func sendQueuedPromptNow(id: String, sessionID: String) async throws -> CantripRemoteSession {
        try await prepareQueueSendNow(sessionID: sessionID)
        return try await postQueuedPromptNow(id: id, sessionID: sessionID)
    }

    func prepareQueueSendNow(sessionID: String) async throws {
        let host = try await session(id: sessionID)
        guard host.supportsQueueSendNow == true else {
            throw CantripRemoteError.queueSendNowUnsupported
        }
    }

    func postQueuedPromptNow(id: String, sessionID: String) async throws -> CantripRemoteSession {
        let response: CantripSessionResponse = try await request(
            path: "/api/v1/sessions/\(try Self.pathComponent(sessionID))/queue/\(try Self.pathComponent(id))/send",
            method: "POST", body: Data("{}".utf8), includeRecentExchanges: true
        )
        return response.session
    }

    func prepareQueueEdit(sessionID: String) async throws {
        let host = try await session(id: sessionID)
        guard host.supportsQueueEdit == true else { throw CantripRemoteError.queueManagementUnsupported }
    }

    func patchQueuedPrompt(id: String, text: String, summary: String? = nil, sessionID: String) async throws -> CantripRemoteSession {
        var payload: [String: Any] = ["text": text]
        if let summary { payload["summary"] = summary }
        let body = try JSONSerialization.data(withJSONObject: payload)
        let response: CantripSessionResponse = try await request(
            path: "/api/v1/sessions/\(try Self.pathComponent(sessionID))/queue/\(try Self.pathComponent(id))",
            method: "PATCH", body: body, includeRecentExchanges: true
        )
        return response.session
    }

    func prepareQueueMerge(sessionID: String) async throws {
        let host = try await session(id: sessionID)
        guard host.supportsQueueMerge == true else { throw CantripRemoteError.queueManagementUnsupported }
    }

    func postQueueMerge(ids: [String], text: String? = nil, summary: String? = nil, sessionID: String) async throws -> CantripRemoteSession {
        var payload: [String: Any] = ["ids": ids]
        if let text { payload["text"] = text }
        if let summary { payload["summary"] = summary }
        let body = try JSONSerialization.data(withJSONObject: payload)
        let response: CantripSessionResponse = try await request(
            path: "/api/v1/sessions/\(try Self.pathComponent(sessionID))/queue/merge",
            method: "POST", body: body, includeRecentExchanges: true
        )
        return response.session
    }

    func prepareQueueReorder(sessionID: String) async throws {
        let host = try await session(id: sessionID)
        guard host.supportsQueueReorder == true else { throw CantripRemoteError.queueManagementUnsupported }
    }

    func postQueueReorder(ids: [String], sessionID: String) async throws -> CantripRemoteSession {
        let body = try JSONSerialization.data(withJSONObject: ["ids": ids])
        let response: CantripSessionResponse = try await request(
            path: "/api/v1/sessions/\(try Self.pathComponent(sessionID))/queue/reorder",
            method: "POST", body: body, includeRecentExchanges: true
        )
        return response.session
    }

    func prepareChildTabs(sessionID: String) async throws {
        let host = try await session(id: sessionID)
        guard host.supportsChildTabs == true else {
            throw CantripRemoteError.childTabsUnsupported
        }
    }

    /// Moves a queued message into a new child tab; returns the parent and the child's ID.
    func forkQueuedPrompt(id: String, sessionID: String) async throws -> (session: CantripRemoteSession, childID: String) {
        let response: CantripChildForkResponse = try await request(
            path: "/api/v1/sessions/\(try Self.pathComponent(sessionID))/queue/\(try Self.pathComponent(id))/fork",
            method: "POST", body: Data("{}".utf8), includeRecentExchanges: true
        )
        return (response.session, response.childID)
    }

    /// Runs one of a child tab card's `actions` in its parent; returns the parent.
    func childAction(_ action: String, childID: String, parentID: String) async throws -> CantripRemoteSession {
        let response: CantripSessionResponse = try await request(
            path: "/api/v1/sessions/\(try Self.pathComponent(parentID))/children/\(try Self.pathComponent(childID))/\(try Self.pathComponent(action))",
            method: "POST", body: Data("{}".utf8), includeRecentExchanges: true
        )
        return response.session
    }

    /// Starts the tab's next prompt in a new model session; its title, settings and history stay.
    func startFresh(sessionID: String) async throws -> CantripRemoteSession {
        try await prepareStartFresh(sessionID: sessionID)
        return try await postStartFresh(sessionID: sessionID)
    }

    func prepareStartFresh(sessionID: String) async throws {
        let host = try await session(id: sessionID)
        switch host.supportsStartFresh {
        case true?: return
        case false?: throw CantripRemoteError.http(409, "This conversation can't start fresh.")
        case nil: throw CantripRemoteError.startFreshUnsupported
        }
    }

    func postStartFresh(sessionID: String) async throws -> CantripRemoteSession {
        try await action("start-fresh", sessionID: try Self.pathComponent(sessionID))
    }

    /// Picks a failed run up from its error message: the same run when it's the tab's latest,
    /// otherwise a new run with the original request.
    func continueFailedRun(messageID: String, sessionID: String) async throws -> CantripRemoteSession {
        try await prepareContinue(messageID: messageID, sessionID: sessionID)
        return try await postContinue(messageID: messageID, sessionID: sessionID)
    }

    func prepareContinue(messageID: String, sessionID: String) async throws {
        let host = try await session(id: sessionID)
        guard host.supportsContinueFromMessage == true else {
            throw CantripRemoteError.http(409, CantripContinue.unsupported)
        }
        guard host.continuableMessageIDs?.contains(messageID) == true else {
            throw CantripRemoteError.http(409, host.isStreaming ? CantripContinue.busy : CantripContinue.gone)
        }
    }

    func postContinue(messageID: String, sessionID: String) async throws -> CantripRemoteSession {
        let response: CantripSessionResponse = try await request(
            path: "/api/v1/sessions/\(try Self.pathComponent(sessionID))/resume",
            method: "POST", body: try JSONSerialization.data(withJSONObject: ["messageID": messageID]),
            includeRecentExchanges: true
        )
        return response.session
    }

    /// Deletes a message and the rest of its exchange (the prompt and its replies) from the tab.
    func deleteMessage(messageID: String, sessionID: String) async throws -> CantripRemoteSession {
        try await prepareDeleteMessage(sessionID: sessionID)
        return try await postDeleteMessage(messageID: messageID, sessionID: sessionID)
    }

    func prepareDeleteMessage(sessionID: String) async throws {
        let host = try await session(id: sessionID)
        guard host.supportsDeleteMessage == true else {
            throw CantripRemoteError.http(409, CantripDeleteMessage.unsupported)
        }
        guard !host.isStreaming else {
            throw CantripRemoteError.http(409, CantripDeleteMessage.busy)
        }
    }

    func postDeleteMessage(messageID: String, sessionID: String) async throws -> CantripRemoteSession {
        let response: CantripSessionResponse = try await request(
            path: "/api/v1/sessions/\(try Self.pathComponent(sessionID))/delete-message",
            method: "POST", body: try JSONSerialization.data(withJSONObject: ["messageID": messageID]),
            includeRecentExchanges: true
        )
        return response.session
    }

    /// The tab's terminal output after `from` in `epoch` (all of it, `reset`, when unknown).
    func terminal(sessionID: String, from: Int?, epoch: String?) async throws -> CantripTerminalSnapshot {
        try await request(path: try Self.terminalPath(sessionID: sessionID, action: nil, from: from, epoch: epoch))
    }

    /// Runs a command line (`action` nil) or `interrupt`, `clear` or `restart` in the tab's shell.
    func terminal(_ action: String?, command: String? = nil, sessionID: String,
                  from: Int?, epoch: String?) async throws -> CantripTerminalSnapshot {
        let body = try JSONSerialization.data(withJSONObject: command.map { ["command": $0] } ?? [String: String]())
        return try await request(path: try Self.terminalPath(sessionID: sessionID, action: action, from: from, epoch: epoch),
                                 method: "POST", body: body)
    }

    static func terminalPath(sessionID: String, action: String?, from: Int?, epoch: String?) throws -> String {
        var path = "/api/v1/sessions/\(try pathComponent(sessionID))/terminal"
        if let action { path += "/\(try pathComponent(action))" }
        var components = URLComponents()
        components.queryItems = [from.map { URLQueryItem(name: "from", value: String($0)) },
                                 epoch.map { URLQueryItem(name: "epoch", value: $0) }].compactMap { $0 }
        if let query = components.percentEncodedQuery, !query.isEmpty { path += "?" + query }
        return path
    }

    /// The tab list, or `.unchanged` when the Mac answers that the list the caller already decoded
    /// (`holding` its entity tag) is still the current one: nothing is decoded or compared again.
    func sessionListing(holding heldTag: String?) async throws -> CantripSessionListingFetch {
        let fetched = try await fetchBody(path: "/api/v1/sessions", method: "GET", body: nil,
                                          includeRecentExchanges: false,
                                          revalidating: CantripSavedCopy.Part.sessions)
        let data: Data
        let etag: String?
        switch fetched {
        case .notModified(let held):
            // The tag is a hash of the answer, so the same tag is the same list.
            if let heldTag, held.etag == heldTag { return .unchanged }
            (data, etag) = (held.body, held.etag)
        case .full(let body, let tag):
            (data, etag) = (body, tag)
        }
        let listing: CantripSessionsResponse
        do {
            listing = try JSONDecoder().decode(CantripSessionsResponse.self, from: data)
        } catch {
            throw CantripRemoteError.decoding
        }
        if let savedCopy {
            savedCopy.store.keep(CantripSavedCopy.Part.sessions, body: data, etag: etag, pairing: savedCopy.pairing)
        }
        return .listing(listing, etag: etag)
    }

    /// `revalidating` names the saved part whose entity tag goes out as If-None-Match (a 304 answers
    /// with that part's body); `keepAs` names the part a full answer is kept as, if any.
    func request<Response: Decodable>(
        path: String,
        method: String = "GET",
        body: Data? = nil,
        includeRecentExchanges: Bool = false,
        revalidating revalidatedPart: String? = nil,
        keepAs keptPart: ((Response) -> String?)? = nil,
        extraHeaders: [String: String] = [:]
    ) async throws -> Response {
        let (data, etag) = try await requestData(path: path, method: method, body: body,
                                                 includeRecentExchanges: includeRecentExchanges,
                                                 revalidating: method == "GET" ? revalidatedPart : nil,
                                                 extraHeaders: extraHeaders)
        let response: Response
        do {
            response = try JSONDecoder().decode(Response.self, from: data)
        } catch {
            throw CantripRemoteError.decoding
        }
        if let savedCopy, let part = keptPart?(response) {
            savedCopy.store.keep(part, body: data, etag: etag, pairing: savedCopy.pairing)
        }
        return response
    }

    private var effectiveReadRetryLimit: Int {
        if let readRetryLimit { return max(0, readRetryLimit) }
        if urlSession != nil {
            return networkProfile.usesWeakSignalTuning ? 2 : 0
        }
        return networkProfile.usesWeakSignalTuning ? 2 : 1
    }

    private static func isFastTransientURLError(_ code: URLError.Code) -> Bool {
        switch code {
        case .networkConnectionLost, .cannotConnectToHost, .cannotFindHost,
             .dnsLookupFailed, .secureConnectionFailed, .notConnectedToInternet,
             .internationalRoamingOff, .dataNotAllowed:
            return true
        default:
            return false
        }
    }

    func requestData(
        path: String,
        method: String,
        body: Data?,
        includeRecentExchanges: Bool,
        revalidating revalidatedPart: String?,
        extraHeaders: [String: String] = [:]
    ) async throws -> (Data, String?) {
        switch try await fetchBody(path: path, method: method, body: body, includeRecentExchanges: includeRecentExchanges,
                                   revalidating: revalidatedPart, extraHeaders: extraHeaders) {
        case .full(let data, let etag): return (data, etag)
        case .notModified(let held): return (held.body, held.etag)
        }
    }

    /// One read or write on the route in use. A GET that names a saved part sends that part's
    /// entity tag (If-None-Match) on every route, the local network included: the tab list alone
    /// is 84 to 100 KB, and polled every few seconds it rarely changed.
    func fetchBody(
        path: String,
        method: String,
        body: Data?,
        includeRecentExchanges: Bool,
        revalidating revalidatedPart: String?,
        extraHeaders: [String: String] = [:]
    ) async throws -> CantripFetchedBody {
        try await proven {
            try await $0.fetchBodyOnce(path: path, method: method, body: body, includeRecentExchanges: includeRecentExchanges,
                                       revalidating: revalidatedPart, extraHeaders: extraHeaders)
        }
    }

    private func fetchBodyOnce(
        path: String,
        method: String,
        body: Data?,
        includeRecentExchanges: Bool,
        revalidating revalidatedPart: String?,
        extraHeaders: [String: String]
    ) async throws -> CantripFetchedBody {
        try Task.checkCancellation()
        guard var target = URLComponents(string: path), target.host == nil else {
            throw CantripRemoteError.invalidResponse
        }
        // Large tool steps and long reasoning come as summaries; their text loads when it's opened
        // (`step`, `reasoning`), so a busy tab's newest page stays small.
        target.queryItems = (target.queryItems ?? []) + [URLQueryItem(name: "history", value: "recent"),
                                                         URLQueryItem(name: "steps", value: "summary"),
                                                         URLQueryItem(name: "reasoning", value: "summary")]
        if includeRecentExchanges {
            target.queryItems?.append(URLQueryItem(name: "recentExchanges",
                                                  value: String(CantripHistoryWindow.recentExchanges)))
        }
        guard let path = target.string else { throw CantripRemoteError.invalidResponse }
        if case .lan(let endpoint) = transport {
            let held = revalidatedPart.flatMap { savedCopy?.store.entry($0) }
            var headers = extraHeaders
            if let tag = held?.etag { headers["If-None-Match"] = tag }
            let maxAttempts = method == "GET" ? 1 + (networkProfile.usesWeakSignalTuning ? effectiveReadRetryLimit : 0) : 1
            var attempt = 0
            while true {
                attempt += 1
                do {
                    let response = try await requestLANResponse(
                        endpoint: endpoint,
                        path: path,
                        method: method,
                        body: body,
                        extraHeaders: headers,
                        allowsNotModified: held?.etag != nil
                    )
                    if response.statusCode == 304, let held { return .notModified(held) }
                    return .full(response.body, etag: response.etag)
                } catch {
                    if attempt < maxAttempts, method == "GET", CantripRemoteError.isRouteFailure(error) {
                        // check:allow-timer: bounded silent GET retry backoff on direct LAN/cellular route
                        try await Task.sleep(nanoseconds: 300_000_000)
                        continue
                    }
                    throw error
                }
            }
        }
        let baseURL: URL
        switch transport {
        case .remote(let url), .fallbackRemote(let url):
            baseURL = url
        case .lan:
            throw CantripRemoteError.invalidResponse
        }
        let url = try endpoint(path: path, baseURL: baseURL)
        let isImageUpload = (body?.count ?? 0) > 256 * 1024 || (method != "GET" && Self.isUploadRoute(path))
        let isContentRead = Self.isContentRead(method: method, path: path)
        let isSlowWrite = Self.isSlowWrite(method: method, path: path)
        let limits = networkProfile.limits
        let requestTimeout = method == "GET"
            ? (isContentRead ? limits.contentStall : limits.readStall)
            : (isImageUpload || isSlowWrite ? 95 : limits.writeStall)
        var request = URLRequest(
            url: url,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: requestTimeout
        )
        request.httpMethod = method
        request.httpBody = body
        request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let localKey = CantripLocalClientKey.key(for: url) {
            request.setValue(localKey, forHTTPHeaderField: "X-Cantrip-Local-Key")
        }
        if let accessToken {
            for (header, value) in accessToken.headers(for: url) {
                request.setValue(value, forHTTPHeaderField: header)
            }
        }
        if body != nil {
            request.setValue(method == "PUT" && Self.isUploadRoute(path) ? "application/octet-stream" : "application/json",
                             forHTTPHeaderField: "Content-Type")
        }
        for (name, value) in extraHeaders {
            request.setValue(value, forHTTPHeaderField: name)
        }
        let isFallbackOrAccessScoped = transport.isFallbackRemote || accessToken?.matches(url) == true
        let held = revalidatedPart.flatMap { savedCopy?.store.entry($0) }
        if let tag = held?.etag {
            request.setValue(tag, forHTTPHeaderField: "If-None-Match")
        }

        let maxAttempts = method == "GET" ? 1 + effectiveReadRetryLimit : 1
        let startedAt = Date()
        let totalBudget = isContentRead ? limits.contentTotal : limits.readTotal
        var attempt = 0
        while true {
            attempt += 1
            let data: Data
            let response: URLResponse
            do {
                let pool: URLSession
                if let urlSession {
                    pool = urlSession
                } else if method == "GET" {
                    if networkProfile.usesWeakSignalTuning {
                        pool = isContentRead ? Self.cellularContentSession : Self.cellularReadSession
                    } else {
                        pool = isContentRead ? Self.contentSession : Self.readSession
                    }
                } else if isImageUpload || isSlowWrite {
                    pool = Self.imageSession
                } else {
                    pool = networkProfile.usesWeakSignalTuning ? Self.cellularWriteSession : Self.session
                }
                (data, response) = try await pool.data(for: request)
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as URLError where error.code == .cancelled {
                throw CancellationError()
            } catch let error as URLError {
                let canRetryTimeout = error.code == .timedOut
                    && (networkProfile.usesWeakSignalTuning || readRetryLimit != nil)
                    && Date().timeIntervalSince(startedAt) + requestTimeout <= totalBudget
                if attempt < maxAttempts, method == "GET",
                   Self.isFastTransientURLError(error.code) || canRetryTimeout {
                    if error.code == .networkConnectionLost, urlSession == nil {
                        Self.flushIdleConnections()
                    }
                    let delayNs: UInt64 = urlSession != nil ? 25_000_000 : (attempt == 1 ? 300_000_000 : 800_000_000)
                    // check:allow-timer: bounded silent GET retry backoff after transient socket failure
                    try await Task.sleep(nanoseconds: delayNs)
                    continue
                }
                throw CantripRemoteError.from(error)
            }

            guard let http = response as? HTTPURLResponse else {
                throw CantripRemoteError.invalidResponse
            }
            await heard(http.value(forHTTPHeaderField: "X-Cantrip-Coordinator"))
            if let accessError = CantripCloudflareAccessDetector.accessError(
                http: http, data: data, isFallbackOrAccessScoped: isFallbackOrAccessScoped
            ) {
                throw accessError
            }
            if http.statusCode == 401 {
                throw CantripRemoteError.authentication
            }
            if http.statusCode == 304, let held, held.etag != nil {
                return .notModified(held)
            }
            if attempt < maxAttempts, method == "GET", [502, 503, 504].contains(http.statusCode) {
                let delayNs: UInt64 = urlSession != nil ? 25_000_000 : (attempt == 1 ? 300_000_000 : 800_000_000)
                // check:allow-timer: bounded silent GET retry backoff after transient gateway error
                try await Task.sleep(nanoseconds: delayNs)
                continue
            }
            guard (200..<300).contains(http.statusCode) else {
                if http.statusCode == 409,
                   let conflict = try? JSONDecoder().decode(CantripRevertConflictPayload.self, from: data),
                   conflict.conflict == true {
                    throw CantripRevertConflictError(
                        conflictingFiles: conflict.conflictingFiles,
                        message: conflict.error
                    )
                }
                let serverMessage = (try? JSONDecoder().decode(CantripErrorResponse.self, from: data))?.error
                    ?? HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
                throw CantripRemoteError.http(http.statusCode, serverMessage)
            }
            return .full(data, etag: http.value(forHTTPHeaderField: "ETag"))
        }
    }

    func requestLAN(
        endpoint: NWEndpoint,
        path: String,
        method: String,
        body: Data?,
        extraHeaders: [String: String] = [:]
    ) async throws -> Data {
        try await requestLANResponse(endpoint: endpoint, path: path, method: method, body: body,
                                     extraHeaders: extraHeaders, allowsNotModified: false).body
    }

    /// `allowsNotModified`: the request carried If-None-Match, so 304 is an answer, not an error.
    func requestLANResponse(
        endpoint: NWEndpoint,
        path: String,
        method: String,
        body: Data?,
        extraHeaders: [String: String],
        allowsNotModified: Bool
    ) async throws -> CantripLANResponse {
        let response = try await CantripLANRequest(
            endpoint: endpoint,
            token: token,
            method: method,
            path: path,
            body: body,
            extraHeaders: extraHeaders,
            networkProfile: networkProfile,
            proof: proof
        ).run()
        await heard(response.coordinator)
        if response.statusCode == 401 {
            throw CantripRemoteError.authentication
        }
        if response.statusCode == 304, allowsNotModified { return response }
        guard (200..<300).contains(response.statusCode) else {
            if response.statusCode == 409,
               let conflict = try? JSONDecoder().decode(CantripRevertConflictPayload.self, from: response.body),
               conflict.conflict == true {
                throw CantripRevertConflictError(
                    conflictingFiles: conflict.conflictingFiles,
                    message: conflict.error
                )
            }
            let serverMessage = (
                try? JSONDecoder().decode(CantripErrorResponse.self, from: response.body)
            )?.error ?? HTTPURLResponse.localizedString(forStatusCode: response.statusCode)
            throw CantripRemoteError.http(response.statusCode, serverMessage)
        }
        return response
    }

    func endpoint(path: String, baseURL: URL) throws -> URL {
        guard path.hasPrefix("/"),
              var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false),
              let target = URLComponents(string: path), target.host == nil
        else { throw CantripRemoteError.invalidResponse }
        components.percentEncodedPath = target.percentEncodedPath
        components.percentEncodedQuery = target.percentEncodedQuery
        components.fragment = nil
        guard let url = components.url,
              url.scheme?.lowercased() == baseURL.scheme?.lowercased(),
              url.host?.lowercased() == baseURL.host?.lowercased(),
              url.port == baseURL.port
        else { throw CantripRemoteError.invalidResponse }
        return url
    }
}

/// What a read that sent a saved part's entity tag brought back.
enum CantripFetchedBody {
    /// The Mac's answer and its tag.
    case full(Data, etag: String?)
    /// 304: the Mac's answer is the copy kept under the tag that was sent.
    case notModified(CantripSavedCopy.Entry)
}

enum CantripSessionListingFetch {
    case listing(CantripSessionsResponse, etag: String?)
    /// The list the caller holds is current.
    case unchanged
}
