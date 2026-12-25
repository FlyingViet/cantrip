import Foundation

/// Fixed UUID of the Mac host's permanent Private Local tab (`ChatSession.privateLocalID`).
/// Used as defense-in-depth so Private Local prompts never persist to disk or carry device GPS
/// even before the session's snapshot is loaded.
enum CantripPrivateLocalIdentity {
    static let sessionID = "91A48C51-6D58-4B56-972C-F81A93701E73"

    static func isPrivateLocal(_ sessionID: String) -> Bool {
        sessionID.caseInsensitiveCompare(Self.sessionID) == .orderedSame
    }
}

enum CantripOutboxStatus: String, Codable, Equatable, Sendable {
    case sending
    case queued
    case failed
}

struct CantripOutboxReplyPreview: Codable, Equatable, Sendable {
    let author: String
    let excerpt: String
}

/// A locally queued user prompt waiting for weak-signal delivery to a paired Cantrip host.
///
/// Each item carries a stable `id` (UUID) sent as `clientMessageID` on `POST /messages` so
/// automatic retries after dropped cellular responses deduplicate cleanly on the Mac host.
struct CantripOutboxItem: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let pairingKey: String
    let sessionID: String
    let text: String
    let displayText: String?
    let mode: CantripDeliveryMode
    let replyTo: CantripMessageBody.ReplyTo?
    let replyPreview: CantripOutboxReplyPreview?
    let createdAt: Date
    var status: CantripOutboxStatus
    var attemptCount: Int
    var nextRetryAt: Date?
    var lastError: String?
    /// Host-assigned `ChatMessage.id` (or queued prompt ID) returned in the compact ACK.
    /// Once set, the item is removed from disk persistence immediately so it can never replay,
    /// and stays visible inline only until the session's transcript catches up.
    var acceptedMessageID: String?
    /// The cluster's device that may have got it without its answer arriving here. Another device can't tell,
    /// so it isn't sent there without a look at the tab first.
    var mayBeAt: String?
    /// Private Local and image-bearing prompts live strictly in memory and are never persisted to disk.
    var isEphemeral: Bool
    /// Attached images kept strictly in memory (never encoded to the persistent outbox plist).
    var images: [ChatImageAttachment] = []
    /// Consecutive GET transcript sync failures observed after `acceptedMessageID` was set
    /// (in-memory only; never persisted to disk).
    var postAckSyncFailureCount: Int = 0
    /// Concise error + route description from the latest post-ACK GET failure.
    var postAckSyncError: String? = nil
    /// True while a manual one-tap post-ACK sync retry is actively running.
    var isRetryingPostAckSync: Bool = false

    /// Number of consecutive post-ACK GET failures before surfacing the explicit sync-delayed
    /// warning badge (avoids flashing on a single transient cellular handoff).
    static let postAckSyncWarningThreshold = 2

    private enum CodingKeys: String, CodingKey {
        case id, pairingKey, sessionID, text, displayText, mode, replyTo, replyPreview,
             createdAt, status, attemptCount, nextRetryAt, lastError, acceptedMessageID, isEphemeral, mayBeAt
    }

    var visibleText: String {
        let preferred = displayText?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let preferred, !preferred.isEmpty { return preferred }
        return text
    }

    var isAcceptedOnHost: Bool {
        acceptedMessageID != nil
    }

    var hasPostAckSyncDelay: Bool {
        isAcceptedOnHost && postAckSyncFailureCount >= Self.postAckSyncWarningThreshold
    }
}

enum CantripOutboxBackoff {
    static let schedule: [TimeInterval] = [2, 4, 8, 15, 30]

    static func delay(forAttempt attempt: Int) -> TimeInterval {
        guard attempt > 0 else { return schedule[0] }
        let index = min(attempt - 1, schedule.count - 1)
        return schedule[index]
    }
}

/// Per-pairing persistent store for `CantripOutboxItem`s.
///
/// Keeps unaccepted text prompts on disk across weak-signal drops and app relaunches
/// (protected with `.completeFileProtection` on iOS, 0700/0600 permissions), while never
/// writing `isEphemeral` (Private Local) or already-accepted items.
final class CantripOutboxStore: @unchecked Sendable {
    static let shared = CantripOutboxStore(directory: defaultDirectory)
    static let itemTTL: TimeInterval = 24 * 60 * 60
    static let maximumItemsPerPairing = 50

    static var defaultDirectory: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("CantripOutbox", isDirectory: true)
    }

    private let directory: URL?
    private let now: () -> Date
    private let queue = DispatchQueue(label: "com.cantrip.outbox-store", qos: .utility)
    private let lock = NSLock()
    private var activePairing: String?
    private var memoryItems: [String: [CantripOutboxItem]] = [:]

    init(directory: URL? = defaultDirectory, now: @escaping () -> Date = Date.init) {
        self.directory = directory
        self.now = now
    }

    /// Opens the outbox for a pairing, loading any unexpired persisted prompts and resetting
    /// stale `.sending` statuses from an earlier interrupted launch back to `.queued`.
    func open(pairing: String) -> [CantripOutboxItem] {
        guard !pairing.isEmpty else {
            lock.lock()
            activePairing = nil
            lock.unlock()
            return []
        }
        let loaded = queue.sync { readFromDisk(pairing: pairing) }
        let cutoff = now().addingTimeInterval(-Self.itemTTL)
        let normalized: [CantripOutboxItem] = loaded.compactMap { item in
            guard item.pairingKey == pairing,
                  !item.isEphemeral,
                  !CantripPrivateLocalIdentity.isPrivateLocal(item.sessionID),
                  !item.isAcceptedOnHost,
                  item.createdAt >= cutoff else { return nil }
            var copy = item
            if copy.status == .sending {
                copy.status = .queued
                copy.nextRetryAt = nil
            }
            return copy
        }.suffix(Self.maximumItemsPerPairing).map { $0 }

        lock.lock()
        activePairing = pairing
        memoryItems[pairing] = normalized
        lock.unlock()

        if normalized != loaded {
            persist(normalized, pairing: pairing)
        }
        pruneUnused(keeping: pairing)
        return normalized
    }

    func save(_ items: [CantripOutboxItem], pairing: String) {
        guard !pairing.isEmpty else { return }
        let cutoff = now().addingTimeInterval(-Self.itemTTL)
        let persistable = items.filter { item in
            item.pairingKey == pairing
                && !item.isEphemeral
                && !CantripPrivateLocalIdentity.isPrivateLocal(item.sessionID)
                && !item.isAcceptedOnHost
                && item.createdAt >= cutoff
        }
        let capped = Array(persistable.suffix(Self.maximumItemsPerPairing))
        lock.lock()
        if activePairing == pairing {
            memoryItems[pairing] = capped
        }
        lock.unlock()
        persist(capped, pairing: pairing)
    }

    func discard(pairing: String) {
        guard !pairing.isEmpty else { return }
        lock.lock()
        if activePairing == pairing {
            activePairing = nil
        }
        memoryItems.removeValue(forKey: pairing)
        lock.unlock()
        guard let url = fileURL(for: pairing) else { return }
        queue.async {
            try? FileManager.default.removeItem(at: url)
        }
    }

    func flush() {
        queue.sync {}
    }

    private func persist(_ items: [CantripOutboxItem], pairing: String) {
        guard let url = fileURL(for: pairing) else { return }
        queue.async {
            let fm = FileManager.default
            if items.isEmpty {
                try? fm.removeItem(at: url)
                return
            }
            do {
                let folder = url.deletingLastPathComponent()
                try fm.createDirectory(at: folder, withIntermediateDirectories: true,
                                       attributes: [.posixPermissions: 0o700])
                try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
                let encoder = PropertyListEncoder()
                encoder.outputFormat = .binary
                let data = try encoder.encode(items)
                #if os(iOS)
                try data.write(to: url, options: [.atomic, .completeFileProtection])
                #else
                try data.write(to: url, options: [.atomic])
                #endif
                try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            } catch {
                // Outbox persistence is best-effort; in-memory items remain active for this session.
            }
        }
    }

    private func readFromDisk(pairing: String) -> [CantripOutboxItem] {
        guard let url = fileURL(for: pairing) else {
            lock.lock()
            let items = memoryItems[pairing] ?? []
            lock.unlock()
            return items
        }
        guard let data = try? Data(contentsOf: url),
              let decoded = try? PropertyListDecoder().decode([CantripOutboxItem].self, from: data) else {
            return []
        }
        return decoded
    }

    private func pruneUnused(keeping pairing: String) {
        guard let directory, let activeFile = fileURL(for: pairing)?.lastPathComponent else { return }
        let cutoff = now().addingTimeInterval(-Self.itemTTL)
        queue.async {
            let fm = FileManager.default
            guard let files = try? fm.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.contentModificationDateKey]
            ) else { return }
            for file in files where file.lastPathComponent != activeFile {
                let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                if (modified ?? .distantPast) < cutoff {
                    try? fm.removeItem(at: file)
                }
            }
        }
    }

    private func fileURL(for pairing: String) -> URL? {
        guard let directory else { return nil }
        let safe = pairing.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
        guard !safe.isEmpty else { return nil }
        return directory.appendingPathComponent("\(safe).plist")
    }
}
