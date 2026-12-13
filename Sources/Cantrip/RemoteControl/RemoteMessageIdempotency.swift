import Foundation
import CryptoKit

/// Per-session idempotency ledger for `POST /api/v1/sessions/{id}/messages`.
///
/// Deduplicates retries carrying the same `clientMessageID` (UUID) — both concurrent
/// in-flight retries (while attachments or location labels resolve) and post-commit retries
/// after a dropped weak-signal response — without ever storing raw prompt text on disk.
@MainActor
final class RemoteMessageIdempotencyStore {
    static let shared = RemoteMessageIdempotencyStore(
        fileURL: CantripPaths.cache.appendingPathComponent("remote-idempotency.json"),
        stateStore: .shared
    )

    nonisolated static let defaultTTL: TimeInterval = 24 * 60 * 60
    nonisolated static let maximumRecords = 512

    struct Key: Hashable {
        let sessionID: UUID
        let clientMessageID: UUID
    }

    struct Record: Codable, Equatable {
        let sessionID: UUID
        let clientMessageID: UUID
        let requestDigest: String
        let messageID: UUID?
        let queued: Bool
        let acceptedAt: Date
    }

    struct HTTPErrorPayload: Error, Equatable {
        let status: Int
        let message: String
    }

    enum BeginOutcome {
        case reserved(Token)
        case completed(Record)
        case awaiting(InFlightWaiter)
        case conflict
    }

    struct Token: Equatable {
        let key: Key
        let digest: String
        let id: UUID
    }

    @MainActor
    final class InFlightWaiter {
        let token: Token
        private var result: Result<Record, HTTPErrorPayload>?
        private var continuations: [CheckedContinuation<Result<Record, HTTPErrorPayload>, Never>] = []

        init(token: Token) {
            self.token = token
        }

        func wait() async -> Result<Record, HTTPErrorPayload> {
            if let result { return result }
            return await withCheckedContinuation { continuation in
                if let result {
                    continuation.resume(returning: result)
                } else {
                    continuations.append(continuation)
                }
            }
        }

        func resolve(_ result: Result<Record, HTTPErrorPayload>) {
            guard self.result == nil else { return }
            self.result = result
            let pending = continuations
            continuations.removeAll()
            for continuation in pending {
                continuation.resume(returning: result)
            }
        }
    }

    private let fileURL: URL?
    private let stateStore: StateStore?
    private let ttl: TimeInterval
    private let maxRecords: Int
    private let now: () -> Date

    private var completed: [Key: Record] = [:]
    private var persistentKeys: Set<Key> = []
    private var inFlight: [Key: InFlightWaiter] = [:]

    init(
        fileURL: URL? = nil,
        stateStore: StateStore? = nil,
        ttl: TimeInterval = RemoteMessageIdempotencyStore.defaultTTL,
        maxRecords: Int = RemoteMessageIdempotencyStore.maximumRecords,
        now: @escaping () -> Date = Date.init
    ) {
        self.fileURL = fileURL
        self.stateStore = stateStore
        self.ttl = ttl
        self.maxRecords = maxRecords
        self.now = now
        loadPersisted()
    }

    /// SHA-256 fingerprint of a message submission's semantic payload so reusing the same
    /// `clientMessageID` for a different message is rejected with 409 Conflict without
    /// persisting raw prompt text.
    static func requestDigest(
        text: String,
        mode: MessageDeliveryMode,
        inputRequestID: UUID?,
        replyRequest: MessageReplyRequest?,
        images: [RemoteImageUpload],
        videoID: UUID?,
        fileIDs: [UUID],
        sendsMacContext: Bool
    ) -> String {
        var hasher = SHA256()
        func feed(_ label: String, _ value: String) {
            let entry = "\(label):\(value.utf8.count):\(value)\n"
            hasher.update(data: Data(entry.utf8))
        }
        feed("text", text)
        feed("mode", mode.rawValue)
        feed("inputRequestID", inputRequestID?.uuidString ?? "")
        feed("replyMessageID", replyRequest?.messageID.uuidString ?? "")
        feed("replyQuote", replyRequest?.quote ?? "")
        feed("replySourceSessionID", replyRequest?.sourceSessionID?.uuidString ?? "")
        feed("videoID", videoID?.uuidString ?? "")
        feed("fileIDs", fileIDs.map(\.uuidString).joined(separator: ","))
        feed("macContext", sendsMacContext ? "1" : "0")
        feed("imageCount", String(images.count))
        for image in images {
            let imageHash = SHA256.hash(data: image.data).map { String(format: "%02x", $0) }.joined()
            feed("imageHash", imageHash)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    func begin(sessionID: UUID, clientMessageID: UUID, digest: String) -> BeginOutcome {
        pruneExpired()
        let key = Key(sessionID: sessionID, clientMessageID: clientMessageID)
        if let record = completed[key] {
            return record.requestDigest == digest ? .completed(record) : .conflict
        }
        if let pending = inFlight[key] {
            return pending.token.digest == digest ? .awaiting(pending) : .conflict
        }
        let token = Token(key: key, digest: digest, id: UUID())
        inFlight[key] = InFlightWaiter(token: token)
        return .reserved(token)
    }

    @discardableResult
    func complete(_ token: Token, messageID: UUID?, queued: Bool, persist: Bool) -> Record {
        let record = Record(
            sessionID: token.key.sessionID,
            clientMessageID: token.key.clientMessageID,
            requestDigest: token.digest,
            messageID: messageID,
            queued: queued,
            acceptedAt: now()
        )
        completed[token.key] = record
        if persist {
            persistentKeys.insert(token.key)
        } else {
            persistentKeys.remove(token.key)
        }
        if let pending = inFlight[token.key], pending.token.id == token.id {
            inFlight.removeValue(forKey: token.key)
            pending.resolve(.success(record))
        }
        pruneExpired()
        if persist && !StateStore.isExcludedSession(record.sessionID) {
            if let stateStore {
                try? stateStore.upsertIdempotencyRow(StateStore.IdempotencyRow(
                    sessionID: record.sessionID,
                    clientMessageID: record.clientMessageID,
                    requestDigest: record.requestDigest,
                    messageID: record.messageID,
                    queued: record.queued,
                    acceptedAt: record.acceptedAt
                ))
            } else {
                savePersisted()
            }
        }
        return record
    }

    func fail(_ token: Token, status: Int, message: String) {
        if let pending = inFlight[token.key], pending.token.id == token.id {
            inFlight.removeValue(forKey: token.key)
            pending.resolve(.failure(HTTPErrorPayload(status: status, message: message)))
        }
    }

    func record(sessionID: UUID, clientMessageID: UUID) -> Record? {
        pruneExpired()
        return completed[Key(sessionID: sessionID, clientMessageID: clientMessageID)]
    }

    func removeSession(_ sessionID: UUID) {
        let before = persistentKeys.count
        completed = completed.filter { $0.key.sessionID != sessionID }
        persistentKeys = persistentKeys.filter { $0.sessionID != sessionID }
        if let stateStore {
            try? stateStore.deleteIdempotencyRows(for: sessionID)
        } else if persistentKeys.count != before {
            savePersisted()
        }
    }

    private func pruneExpired() {
        let cutoff = now().addingTimeInterval(-ttl)
        var changedPersistent = false
        for (key, record) in completed where record.acceptedAt < cutoff {
            completed.removeValue(forKey: key)
            if persistentKeys.remove(key) != nil {
                changedPersistent = true
            }
        }
        if completed.count > maxRecords {
            let overflow = completed.count - maxRecords
            let oldest = completed.sorted { $0.value.acceptedAt < $1.value.acceptedAt }.prefix(overflow)
            for (key, _) in oldest {
                completed.removeValue(forKey: key)
                if persistentKeys.remove(key) != nil {
                    changedPersistent = true
                }
            }
        }
        if changedPersistent {
            if let stateStore {
                try? stateStore.pruneIdempotencyRows(cutoff: cutoff, maxRecords: maxRecords)
            } else {
                savePersisted()
            }
        }
    }

    private func loadPersisted() {
        let cutoff = now().addingTimeInterval(-ttl)
        if let stateStore {
            do {
                let rows = try stateStore.loadIdempotencyRows(since: cutoff)
                for row in rows {
                    let rec = Record(
                        sessionID: row.sessionID,
                        clientMessageID: row.clientMessageID,
                        requestDigest: row.requestDigest,
                        messageID: row.messageID,
                        queued: row.queued,
                        acceptedAt: row.acceptedAt
                    )
                    let key = Key(sessionID: rec.sessionID, clientMessageID: rec.clientMessageID)
                    completed[key] = rec
                    persistentKeys.insert(key)
                }
                if !rows.isEmpty {
                    pruneExpired()
                    return
                }
            } catch {
                Log.write("remote-control: could not load SQLite idempotency cache: \(error.localizedDescription)")
            }
        }
        guard let fileURL else { return }
        do {
            guard let records = try PrivateFile.read([Record].self, from: fileURL) else { return }
            for record in records where record.acceptedAt >= cutoff && !StateStore.isExcludedSession(record.sessionID) {
                let key = Key(sessionID: record.sessionID, clientMessageID: record.clientMessageID)
                completed[key] = record
                persistentKeys.insert(key)
                if let stateStore {
                    try? stateStore.upsertIdempotencyRow(StateStore.IdempotencyRow(
                        sessionID: record.sessionID,
                        clientMessageID: record.clientMessageID,
                        requestDigest: record.requestDigest,
                        messageID: record.messageID,
                        queued: record.queued,
                        acceptedAt: record.acceptedAt
                    ))
                }
            }
            pruneExpired()
        } catch {
            Log.write("remote-control: could not load idempotency cache: \(error.localizedDescription)")
        }
    }

    private func savePersisted() {
        guard let fileURL else { return }
        let records = persistentKeys.compactMap { completed[$0] }
            .sorted { $0.acceptedAt < $1.acceptedAt }
        do {
            try PrivateFile.write(records, to: fileURL)
        } catch {
            Log.write("remote-control: could not save idempotency cache: \(error.localizedDescription)")
        }
    }
}
