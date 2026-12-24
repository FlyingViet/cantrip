import CryptoKit
import Foundation
#if canImport(CantripCluster)
import CantripCluster

/// A tab as it travels (design section 7.5): its settings, conversation, saved steps, queue and
/// attachments. Its files travel beside it as a Git bundle. Never a sign-in, and no backend's own
/// session: the other device's backend gets the conversation again.
struct TabBundle: Codable {
    struct Event: Codable {
        var seq: UInt64, at: Double, run: UUID, kind: String
        var message: UUID?
        var payload: String
        var sseEvent: String?, sseJSON: String?
    }
    struct Attachment: Codable { var folder: String, path: String, data: Data }

    var version = 1
    var id: UUID
    var fromDevice: String, fromPath: String, fromCache: String
    /// `SessionTabMetadata` as it is saved.
    var settings: Data
    var messages: [ChatMessage]
    var events: [Event]
    var lastSeq: UInt64
    var queuePaused: Bool
    var outcome: Data?
    var deleted: [String]
    /// Nil for a tab in the default folder: it uses the other device's.
    var work: ClusterWorkspace.Work?
    var stayed: [String]
    /// The backend it runs on, and whether that was only the device's default.
    var backend: String
    var backendInherited: Bool
    var attachments: [Attachment]
    var checkedAt: Double

    static let attachmentFolders = ["remote-attachments", "remote-videos"]
    static let largestAttachments = 150_000_000

    private static func settingsKey(_ id: UUID) -> String { "sessionTab-\(id.uuidString)" }

    /// What only the main thread can read.
    struct Head {
        var id: UUID, workdir: String, backend: BackendKind, inherited: Bool, queuePaused: Bool
        @MainActor init(_ s: ChatSession) {
            (id, workdir, backend, inherited, queuePaused) = (s.id, s.workdir, s.effectiveBackendKind, s.tabMetadata.backend == nil, s.queuePaused)
        }
    }

    static func make(_ head: Head, device: String, work: ClusterWorkspace.Work?, stayed: [String], store: StateStore = .shared, now: Date = Date()) throws -> Data {
        var bundle = try collect(head, device: device, store: store, now: now)
        (bundle.work, bundle.stayed) = (work, stayed)
        return try bundle.sealed()
    }

    func sealed() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return SecretRedaction.redact(try encoder.encode(self))
    }

    /// Reads the tab off the main thread; its files are added afterwards. Refuses a tab that read private data, whoever asks.
    static func collect(_ head: Head, device: String, store: StateStore = .shared, now: Date = Date()) throws -> TabBundle {
        if let reason = TabPin.scan(head.id, store: store) { throw ClusterError(code: "pinned", message: reason, status: 409) }
        guard SecretRedaction.isLoaded else { throw ClusterError(code: "secrets", message: "Cantrip hasn't loaded your saved secrets yet, so it can't keep them out of the move. Try again in a moment.", status: 409) }
        let d = UserDefaults.standard, id = head.id
        let settings = d.dictionary(forKey: settingsKey(id)) ?? [:]
        let events = try store.sessionEvents(sessionID: id).map {
            Event(seq: $0.seq, at: $0.timestamp.timeIntervalSince1970, run: $0.runID, kind: $0.kind, message: $0.messageID,
                  payload: String(decoding: $0.payload, as: UTF8.self), sseEvent: $0.sseEvent, sseJSON: $0.sseJSON)
        }
        var attachments: [Attachment] = [], size = 0
        for folder in attachmentFolders {
            let root = CantripPaths.cache(folder).appendingPathComponent(id.uuidString)
            for path in FileManager.default.enumerator(atPath: root.path)?.compactMap({ $0 as? String }).sorted() ?? [] {
                let url = root.appendingPathComponent(path)
                guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
                let data = try Data(contentsOf: url)
                size += data.count
                guard size <= largestAttachments else { throw ClusterError(code: "too-large", message: "This tab's attachments are too large to send.", status: 409) }
                attachments.append(Attachment(folder: folder, path: path, data: data))
            }
        }
        let messages = try store.loadMessages(sessionID: id)
        guard messages.count == store.countMessages(sessionID: id) else { throw ClusterError(code: "pinned", message: TabPin.unreadable, status: 409) }
        return TabBundle(id: id, fromDevice: device, fromPath: head.workdir, fromCache: CantripPaths.cache.path,
                         settings: try PropertyListSerialization.data(fromPropertyList: settings, format: .xml, options: 0),
                         messages: messages, events: events, lastSeq: store.latestSeq(for: id), queuePaused: head.queuePaused,
                         outcome: d.data(forKey: TabDefaults.lastRunOutcome(id)), deleted: d.stringArray(forKey: TabDefaults.deletedMessages(id)) ?? [],
                         work: nil, stayed: [], backend: head.backend.rawValue, backendInherited: head.inherited, attachments: attachments,
                         checkedAt: now.timeIntervalSince1970)
    }

    static func read(_ data: Data, id: UUID, cache: String = CantripPaths.cache.path) throws -> TabBundle {
        let damaged = ClusterError(code: "damaged", message: "The tab didn't arrive whole. Nothing was changed.", status: 409)
        guard let first = try? JSONDecoder().decode(TabBundle.self, from: data), first.id == id, first.version == 1 else { throw damaged }
        guard first.attachments.allSatisfy({ attachmentFolders.contains($0.folder) && ClusterBundles.isSafe($0.path) }), first.work?.isSound != false,
              first.lastSeq <= largestSeq, first.events.allSatisfy({ $0.seq <= largestSeq }) else { throw damaged }
        guard first.fromCache != cache, first.fromCache.hasPrefix("/") else { return first }
        // Messages name their attachments by path; saved steps hold JSON of their own, with `\/`.
        var text = String(decoding: data, as: UTF8.self)
        for folder in attachmentFolders {
            let from = "\(first.fromCache)/\(folder)/\(id.uuidString)", to = "\(cache)/\(folder)/\(id.uuidString)"
            text = text.replacingOccurrences(of: from, with: to)
            text = text.replacingOccurrences(of: from.replacingOccurrences(of: "/", with: #"\\/"#), with: to.replacingOccurrences(of: "/", with: #"\\/"#))
        }
        guard let moved = try? JSONDecoder().decode(TabBundle.self, from: Data(text.utf8)) else { throw damaged }
        return moved
    }

    /// What in it could start work: the run that is open, and the queue.
    func startsByItself() -> (run: String?, queue: [String]) {
        let state = RunJournal.recoveryState(from: events.compactMap { TabPin.decode(Data($0.payload.utf8)) })
        return (state?.activeRun.flatMap { $0.stoppedOnFailure ? nil : $0.prompt }, state?.queued.map(\.text) ?? [])
    }

    /// A client may have seen numbers the lost device gave out after this copy, so the tab goes on well
    /// past them and the client asks for the tab anew.
    static let seqLeap: UInt64 = 100_000
    /// More than a row may say, so a tab that went on past such a number can still travel.
    static let largestSeq = TabPlacements.largestSeq * 2

    /// This copy is all there is of the tab: its device was lost. The open run says so.
    mutating func recovered(seq: UInt64, reason: String, now: Date = Date()) throws {
        lastSeq = max(lastSeq, min(seq, TabPlacements.largestSeq)) + Self.seqLeap // `seq` was saved, maybe by an older build.
        guard let run = events.last(where: { $0.kind == RunJournal.EventKind.turnStarted.rawValue })?.run, startsByItself().run != nil else { return }
        var event = RunJournal.Event(sessionID: id, runID: run, kind: .interruption)
        event.reason = reason
        events.append(Event(seq: lastSeq, at: now.timeIntervalSince1970, run: run, kind: event.kind.rawValue, message: nil,
                            payload: String(decoding: try RunJournal.encoder.encode(event), as: UTF8.self)))
    }

    /// How the coordinator remembers a request it knew of, without keeping its text.
    static func fingerprint(_ text: String) -> String {
        SHA256.hash(data: Data(text.trimmingCharacters(in: .whitespacesAndNewlines).utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Settings that decide what may run on a device without asking: a member's tab keeps those it had here.
    static let ownRules = ["sandboxMode", "postTurnGateEnabled", "postTurnGateAutoFix"]

    /// Replaces this device's saved copy of the tab. Only for a tab that isn't open here.
    func save(folder: String, keepsBackend: Bool, sectionID: UUID?, trusted: Bool, queueMayRun: Bool? = nil, store: StateStore = .shared) throws {
        for file in attachments {
            try PrivateFile.write(file.data, to: CantripPaths.cache(file.folder).appendingPathComponent(id.uuidString).appendingPathComponent(file.path))
        }
        store.unrevokeSession(id)
        try store.clearSessionEvents(sessionID: id)
        try store.saveMessages(sessionID: id, messages: messages, preserveEarlierMessages: false, explicitSeq: lastSeq)
        let last = events.lastIndex { $0.kind == RunJournal.EventKind.turnStarted.rawValue }
        for (index, var e) in events.enumerated() {
            // A run waiting for Continue goes on in the tab's folder here, not in the other device's.
            if index == last, var event = TabPin.decode(Data(e.payload.utf8)), event.workdir != nil {
                event.workdir = folder
                e.payload = String(decoding: try RunJournal.encoder.encode(event), as: UTF8.self)
            }
            _ = try store.appendSessionEvent(sessionID: id, runID: e.run, kind: e.kind, timestamp: Date(timeIntervalSince1970: e.at), messageID: e.message,
                                             payloadData: Data(e.payload.utf8), sseEvent: e.sseEvent, sseJSON: e.sseJSON, explicitSeq: e.seq, flushPendingStream: false)
        }
        var values = (try? PropertyListSerialization.propertyList(from: settings, format: nil)) as? [String: Any] ?? [:]
        values["sectionID"] = sectionID?.uuidString
        if keepsBackend { values["backend"] = backend } else if backendInherited { values["backend"] = nil }
        let d = UserDefaults.standard
        if !trusted {
            let own = d.dictionary(forKey: Self.settingsKey(id)) ?? [:]
            for key in Self.ownRules { values[key] = own[key] }
        }
        TabDefaults.removeAll(for: id, in: d)
        TabPin.forget(id)
        d.set(values, forKey: Self.settingsKey(id))
        d.set(folder, forKey: TabDefaults.workdir(id))
        d.set(queuePaused || !(queueMayRun ?? trusted), forKey: TabDefaults.queuePaused(id))
        d.set(deleted, forKey: TabDefaults.deletedMessages(id))
        if let outcome { d.set(outcome, forKey: TabDefaults.lastRunOutcome(id)) }
        TabPin.setChecked(id, Date(timeIntervalSince1970: checkedAt))
        let metadata = SessionTabMetadata.load(id: id), first = messages.first { $0.role == .user }?.text ?? ""
        try store.upsertSession(.init(id: id, title: String(first.prefix(60)), customTitle: metadata.customTitle, workdir: folder, backend: metadata.backend?.rawValue,
                                      sectionID: sectionID, isLocked: metadata.isLocked, isHomeRun: false, specialistAgentID: nil, metadataJSON: nil,
                                      lastSeq: lastSeq, createdAt: messages.first?.createdAt ?? Date(), updatedAt: messages.last?.createdAt ?? Date()))
        store.advanceSeqFloor(for: id, to: lastSeq)
    }
}
#endif
