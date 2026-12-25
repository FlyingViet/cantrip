import Foundation

/// Parsed event emitted by Cantrip Mac host's `GET /api/v1/sessions/<id>/events` or `/api/v1/home/events`.
enum CantripSSEEvent: Equatable, Sendable {
    struct TextDelta: Equatable, Sendable {
        let sessionID: String
        let messageID: String
        let delta: String
        let offset: Int
    }

    struct ThinkingSummary: Equatable, Sendable {
        let sessionID: String
        let messageID: String
        let stepNumber: Int
        let title: String
        let reasoningBytes: Int
        var timestamp: TimeInterval? = nil
    }

    struct StepDelta: Equatable, Sendable {
        let sessionID: String
        let messageID: String
        let id: String
        let title: String
        let toolName: String
        let state: String
        var timestamp: TimeInterval? = nil
    }

    struct StatusUpdate: Equatable, Sendable {
        let sessionID: String
        let isStreaming: Bool
        let status: String?
        let queuedCount: Int
        let historyRevision: String?
        let latestMessageID: String?
        let latestTextLength: Int?
        var latestSeq: UInt64? = nil
    }

    struct TurnComplete: Equatable, Sendable {
        let sessionID: String
        let messageID: String?
        let outcome: String
        let isStreaming: Bool
        let queuedCount: Int
        let historyRevision: String?
    }

    struct MessageUpdated: Equatable, Sendable {
        let sessionID: String
        let messageID: String
        let isStreaming: Bool
        let queuedCount: Int
        let historyRevision: String?
    }

    /// The host could not replay what this client missed (too far behind, or the missed frames
    /// are no longer all available): fetch one batched snapshot, then keep streaming.
    struct Resync: Equatable, Sendable {
        let sessionID: String
        let latestSeq: UInt64
        let reason: String
        let isStreaming: Bool
        let streamingMessageID: String?
    }

    struct SessionStatusEntry: Equatable, Sendable {
        let id: String
        let isStreaming: Bool
        let queuedCount: Int
        let pendingInputCount: Int
        let isWaiting: Bool
        let activeWaitCount: Int
        let status: String?
        let historyRevision: String?
        let latestSeq: UInt64?
        /// Checks running for the tab (`CantripRemoteSession.checksRunning`); false from older Macs.
        var checksRunning = false
        var checksDetail: String? = nil
    }

    struct SessionsStatusUpdate: Equatable, Sendable {
        let sessions: [SessionStatusEntry]
        let home: SessionStatusEntry?
        let familiar: SessionStatusEntry?
    }

    case textDelta(id: String?, TextDelta)
    case thinkingSummary(id: String?, ThinkingSummary)
    case stepDelta(id: String?, StepDelta)
    case status(id: String?, StatusUpdate)
    case turnComplete(id: String?, TurnComplete)
    case messageUpdated(id: String?, MessageUpdated)
    case resync(Resync)
    case sessionsStatus(SessionsStatusUpdate)
    case homeRevisions(CantripHomeSectionRevisions)

    var eventID: String? {
        switch self {
        case .textDelta(let id, _),
             .thinkingSummary(let id, _),
             .stepDelta(let id, _),
             .status(let id, _),
             .turnComplete(let id, _),
             .messageUpdated(let id, _):
            return id
        case .sessionsStatus, .homeRevisions, .resync:
            // Ephemeral multiplexed broadcasts never advance a session's durable `Last-Event-ID`;
            // a resync moves it only once the snapshot it asks for is applied.
            return nil
        }
    }

    private static func decodeSessionStatusEntry(_ obj: [String: Any]) -> SessionStatusEntry? {
        guard let id = obj["id"] as? String else { return nil }
        return SessionStatusEntry(
            id: id,
            isStreaming: obj["isStreaming"] as? Bool ?? false,
            queuedCount: max(0, (obj["queuedCount"] as? NSNumber)?.intValue ?? 0),
            pendingInputCount: max(0, (obj["pendingInputCount"] as? NSNumber)?.intValue ?? 0),
            isWaiting: obj["isWaiting"] as? Bool ?? false,
            activeWaitCount: max(0, (obj["activeWaitCount"] as? NSNumber)?.intValue ?? 0),
            status: obj["status"] as? String,
            historyRevision: obj["historyRevision"] as? String,
            latestSeq: (obj["latestSeq"] as? NSNumber)?.uint64Value,
            checksRunning: obj["checksRunning"] as? Bool ?? false,
            checksDetail: obj["checksDetail"] as? String
        )
    }

    static func decode(event: String, data: String, eventID: String?) -> CantripSSEEvent? {
        guard let raw = data.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any] else {
            return nil
        }
        if event == "sessionsStatus" {
            let entries = (obj["sessions"] as? [[String: Any]] ?? []).compactMap(decodeSessionStatusEntry)
            let home = (obj["home"] as? [String: Any]).flatMap(decodeSessionStatusEntry)
            let familiar = (obj["familiar"] as? [String: Any]).flatMap(decodeSessionStatusEntry)
            return .sessionsStatus(SessionsStatusUpdate(sessions: entries, home: home, familiar: familiar))
        }
        if event == "homeRevisions" {
            let revs = CantripHomeSectionRevisions(
                tasks: obj["tasksRevision"] as? String,
                artifacts: obj["artifactsRevision"] as? String,
                views: obj["viewsRevision"] as? String,
                spaces: obj["spacesRevision"] as? String,
                goals: obj["goalsRevision"] as? String,
                decisions: obj["decisionsRevision"] as? String,
                leases: obj["leasesRevision"] as? String,
                liveCards: obj["liveCardsRevision"] as? String,
                approvals: obj["approvalsRevision"] as? String
            )
            return revs.isEmpty ? nil : .homeRevisions(revs)
        }
        guard let sessionID = obj["sessionID"] as? String else {
            return nil
        }
        switch event {
        case "textDelta":
            guard let messageID = obj["messageID"] as? String,
                  let delta = obj["delta"] as? String else { return nil }
            let offset = (obj["offset"] as? NSNumber)?.intValue ?? 0
            return .textDelta(id: eventID, TextDelta(
                sessionID: sessionID,
                messageID: messageID,
                delta: delta,
                offset: max(0, offset)
            ))
        case "thinkingSummary":
            guard let messageID = obj["messageID"] as? String else { return nil }
            return .thinkingSummary(id: eventID, ThinkingSummary(
                sessionID: sessionID,
                messageID: messageID,
                stepNumber: max(1, (obj["stepNumber"] as? NSNumber)?.intValue ?? 1),
                title: obj["title"] as? String ?? "Thinking…",
                reasoningBytes: max(0, (obj["reasoningBytes"] as? NSNumber)?.intValue ?? 0),
                timestamp: (obj["timestamp"] as? NSNumber)?.doubleValue
            ))
        case "stepDelta":
            guard let messageID = obj["messageID"] as? String,
                  let id = obj["id"] as? String else { return nil }
            return .stepDelta(id: eventID, StepDelta(
                sessionID: sessionID,
                messageID: messageID,
                id: id,
                title: obj["title"] as? String ?? "",
                toolName: obj["toolName"] as? String ?? "",
                state: obj["state"] as? String ?? "running",
                timestamp: (obj["timestamp"] as? NSNumber)?.doubleValue
            ))
        case "status":
            return .status(id: eventID, StatusUpdate(
                sessionID: sessionID,
                isStreaming: obj["isStreaming"] as? Bool ?? false,
                status: obj["status"] as? String,
                queuedCount: max(0, (obj["queuedCount"] as? NSNumber)?.intValue ?? 0),
                historyRevision: obj["historyRevision"] as? String,
                latestMessageID: obj["latestMessageID"] as? String,
                latestTextLength: (obj["latestTextLength"] as? NSNumber)?.intValue,
                latestSeq: (obj["latestSeq"] as? NSNumber)?.uint64Value
            ))
        case "turnComplete":
            return .turnComplete(id: eventID, TurnComplete(
                sessionID: sessionID,
                messageID: obj["messageID"] as? String,
                outcome: obj["outcome"] as? String ?? "completed",
                isStreaming: obj["isStreaming"] as? Bool ?? false,
                queuedCount: max(0, (obj["queuedCount"] as? NSNumber)?.intValue ?? 0),
                historyRevision: obj["historyRevision"] as? String
            ))
        case "messageUpdated":
            guard let messageID = obj["messageID"] as? String else { return nil }
            return .messageUpdated(id: eventID, MessageUpdated(
                sessionID: sessionID,
                messageID: messageID,
                isStreaming: obj["isStreaming"] as? Bool ?? false,
                queuedCount: max(0, (obj["queuedCount"] as? NSNumber)?.intValue ?? 0),
                historyRevision: obj["historyRevision"] as? String
            ))
        case "resync":
            return .resync(Resync(
                sessionID: sessionID,
                latestSeq: (obj["latestSeq"] as? NSNumber)?.uint64Value ?? 0,
                reason: obj["reason"] as? String ?? "gap",
                isStreaming: obj["isStreaming"] as? Bool ?? false,
                streamingMessageID: obj["streamingMessageID"] as? String
            ))
        default:
            return nil
        }
    }
}

/// Incremental RFC 8895 Server-Sent Events line parser (handles `id:`, `event:`, multi-line `data:`,
/// `: ping` comments, and both `\n` and `\r\n`).
struct CantripSSEParser: Sendable {
    private var currentEvent: String = "message"
    private var currentID: String? = nil
    private var dataLines: [String] = []

    mutating func feedLine(_ rawLine: String) -> CantripSSEEvent? {
        let line = rawLine.hasSuffix("\r") ? String(rawLine.dropLast()) : rawLine
        if line.isEmpty {
            return flushEvent()
        }
        if line.hasPrefix(":") {
            // Comment / keepalive (`: ping`, `: connected`)
            return nil
        }
        let field: String
        let value: String
        if let colon = line.firstIndex(of: ":") {
            field = String(line[..<colon])
            var rest = line[line.index(after: colon)...]
            if rest.first == " " { rest = rest.dropFirst() }
            value = String(rest)
        } else {
            field = line
            value = ""
        }
        switch field {
        case "event":
            currentEvent = value
        case "id":
            if !value.contains("\0") { currentID = value }
        case "data":
            dataLines.append(value)
        default:
            break
        }
        return nil
    }

    private mutating func flushEvent() -> CantripSSEEvent? {
        defer {
            currentEvent = "message"
            currentID = nil
            dataLines.removeAll(keepingCapacity: true)
        }
        guard !dataLines.isEmpty else { return nil }
        let payload = dataLines.joined(separator: "\n")
        return CantripSSEEvent.decode(event: currentEvent, data: payload, eventID: currentID)
    }
}

/// Pure offset-checked delta merge ensuring SSE `textDelta` frames never duplicate or corrupt
/// message text when racing with `?afterMessageID=` delta polls or `Last-Event-ID` replays.
enum CantripSSETextMerge {
    enum Outcome: Equatable, Sendable {
        case applied(String)
        case duplicate
        case gapDetected
    }

    static func apply(existing: String, delta: String, offset: Int) -> Outcome {
        guard !delta.isEmpty else { return .duplicate }
        let currentCount = existing.count
        if offset == currentCount {
            return .applied(existing + delta)
        }
        if offset < currentCount {
            let overlap = currentCount - offset
            if overlap >= delta.count {
                return .duplicate
            }
            let suffix = delta.dropFirst(overlap)
            return .applied(existing + suffix)
        }
        return .gapDetected
    }
}

enum CantripSSEStreamError: Error, Equatable {
    case unsupported
    case unauthorized
    case httpStatus(Int)
    case invalidURL
}

enum CantripSSEClient {
    /// Dedicated streaming `URLSession` with 45s per-read stall timeout (aligned with host's 15s
    /// `: ping` keepalives so idle streams survive Tailscale/Cloudflare indefinitely while silent
    /// drops fail fast).
    private static let sharedSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 45
        config.timeoutIntervalForResource = 60 * 60 * 12
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

    static func makeRequest(
        baseURL: URL,
        path: String,
        token: String,
        lastEventID: String? = nil,
        afterMessageID: String? = nil,
        accessToken: CantripScopedAccessToken? = nil,
        proof: CantripClusterProof? = nil
    ) throws -> URLRequest {
        var components = URLComponents()
        components.path = path
        if let afterMessageID, UUID(uuidString: afterMessageID) != nil {
            components.queryItems = [URLQueryItem(name: "afterMessageID", value: afterMessageID)]
        }
        guard let rel = components.string,
              let url = URL(string: rel, relativeTo: baseURL)?.absoluteURL else {
            throw CantripSSEStreamError.invalidURL
        }
        var request = URLRequest(
            url: url,
            cachePolicy: .reloadIgnoringLocalCacheData,
            // Pings come every 15 s. A paired app of a cluster has less time to find who took over.
            timeoutInterval: proof == nil ? 45 : 25
        )
        request.httpMethod = "GET"
        request.setValue("Bearer \(proof?.bearer ?? token)", forHTTPHeaderField: "Authorization")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        if let lastEventID, !lastEventID.isEmpty {
            request.setValue(lastEventID, forHTTPHeaderField: "Last-Event-ID")
        }
        if let accessToken, accessToken.matches(url) {
            request.setValue(accessToken.token.clientID, forHTTPHeaderField: "CF-Access-Client-Id")
            request.setValue(accessToken.token.clientSecret, forHTTPHeaderField: "CF-Access-Client-Secret")
        }
        return request
    }

    static func stream(
        request: URLRequest,
        urlSession: URLSession? = nil,
        onConnected: (@Sendable () -> Void)? = nil
    ) -> AsyncThrowingStream<CantripSSEEvent, Error> {
        let session = urlSession ?? sharedSession
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let (bytes, response) = try await session.bytes(for: request)
                    guard let http = response as? HTTPURLResponse else {
                        continuation.finish(throwing: CantripSSEStreamError.httpStatus(0))
                        return
                    }
                    switch http.statusCode {
                    case 200:
                        break
                    case 401, 403:
                        continuation.finish(throwing: CantripSSEStreamError.unauthorized)
                        return
                    case 404, 405:
                        continuation.finish(throwing: CantripSSEStreamError.unsupported)
                        return
                    default:
                        continuation.finish(throwing: CantripSSEStreamError.httpStatus(http.statusCode))
                        return
                    }
                    onConnected?()
                    var parser = CantripSSEParser()
                    var lineBytes: [UInt8] = []
                    lineBytes.reserveCapacity(1024)
                    for try await byte in bytes {
                        if Task.isCancelled { break }
                        if byte == 0x0A {
                            let line = String(decoding: lineBytes, as: UTF8.self)
                            lineBytes.removeAll(keepingCapacity: true)
                            if let event = parser.feedLine(line) {
                                continuation.yield(event)
                            }
                        } else {
                            lineBytes.append(byte)
                            if lineBytes.count > 2 * 1024 * 1024 {
                                // Guard against unbounded malformed lines.
                                lineBytes.removeAll(keepingCapacity: false)
                            }
                        }
                    }
                    if !lineBytes.isEmpty {
                        let tail = String(decoding: lineBytes, as: UTF8.self)
                        if let event = parser.feedLine(tail) {
                            continuation.yield(event)
                        }
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }
}
