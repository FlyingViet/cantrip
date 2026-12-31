import CryptoKit
import Foundation

enum RemotePushTopic {
    static let cantripAgent = "com.itzhoang.hermbot"
    static let familiar = "com.itzhoang.cantrip.familiar"
    static let allowed: Set<String> = [cantripAgent, familiar]
}

struct RemoteCompletion: Codable, Equatable {
    let id: UUID
    let sessionID: UUID
    let title: String
    let summary: String
    let completedAt: Date
    var kind: String? = nil
    var expiresAt: Date? = nil
    /// A hidden Cantrip Home background run asked; the app answers it in Home, not as a tab.
    var homeRun: Bool? = nil
    /// Target APNs bundle ID topic; nil decodes legacy queued deliveries as Cantrip Agent.
    var topic: String? = nil
    var effectiveTopic: String { topic ?? RemotePushTopic.cantripAgent }
    var isAttention: Bool { kind == "input" || kind == "macAttention" || kind == "mcpSignIn" || kind == Self.approvalKind }
    /// An action card waits for its owner; `id` is the card's, and the app opens that card.
    static let approvalKind = "approval"
    /// Only updates the app icon's badge: no alert, sound or banner.
    var isBadgeUpdate: Bool { kind == "badge" }

    static func preview(_ text: String) -> String {
        if let summary = summaryPreview(text) { return summary }
        // Use the final answer, not tool output or a second model request.
        var value = text.replacingOccurrences(of: #"(?s)```.*?```"#, with: "", options: .regularExpression)
        value = value.replacingOccurrences(of: #"\[([^\]]+)\]\([^)]+\)"#, with: "$1", options: .regularExpression)
        value = value.replacingOccurrences(of: #"(?m)^\s{0,3}#{1,6}\s*"#, with: "", options: .regularExpression)
        value = value.replacingOccurrences(of: #"[*_`]"#, with: "", options: .regularExpression)
        value = value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if value.isEmpty { return "The response is ready. Open the tab for details." }
        return value.count > 220 ? String(value.prefix(217)) + "..." : value
    }

    /// The first two lines of a reply's closing "Summary:" section, which say more than the
    /// narration a reply opens with. Nil when the reply has no such section.
    static func summaryPreview(_ text: String) -> String? {
        guard let section = CantripHomeDelegations.summarySection(text) else { return nil }
        let lines = section.split(separator: "\n").prefix(2).joined(separator: "\n")
        return CantripHomeDelegations.shortened(lines, limit: 219)
    }
}

struct RemotePushStatus: Codable {
    let configured: Bool
    let message: String
    let lastDeliveryError: String?
    var supportsInputAlerts = true
    var supportsTopics = true
    /// Tabs with an alert nobody has looked at yet (the app icon's badge).
    var badge: Int? = nil
}

struct RemotePushRegistration: Codable, Equatable {
    let installationID: UUID
    let serverID: UUID
    let deviceToken: String
    let environment: String
    var inputNeeded: Bool? = nil
    /// App bundle identifier for APNs `apns-topic`; nil defaults to Cantrip Agent (`com.itzhoang.hermbot`).
    var topic: String? = nil
    /// What the app recognises its alerts by, whichever device of a cluster sends them; nil from older apps, which
    /// expect the fingerprint of this Mac's pairing token.
    var mark: String? = nil

    var effectiveTopic: String { topic ?? RemotePushTopic.cantripAgent }

    var isValid: Bool {
        ["development", "production"].contains(environment)
            && (topic == nil || RemotePushTopic.allowed.contains(topic!))
            && (32...200).contains(deviceToken.utf8.count)
            && deviceToken.utf8.count.isMultiple(of: 2)
            && Self.isHex(deviceToken)
            && (mark == nil || (mark!.utf8.count == 16 && Self.isHex(mark!)))
    }

    private static func isHex(_ text: String) -> Bool { text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } }
}

/// Who hears from this Mac because it coordinates a cluster.
struct RemoteClusterSubscribers {
    var registrations: [String: RemotePushRegistration]
    /// Clients the cluster's list speaks for: one that is here and not on it hears from another device, or not at all.
    var clients: Set<String>
}

struct RemotePushError: LocalizedError {
    let status: Int
    let message: String
    var errorDescription: String? { message }
}

struct RemotePushConfiguration: Equatable {
    static func == (a: Self, b: Self) -> Bool { a.keyID == b.keyID && a.teamID == b.teamID && a.key.rawRepresentation == b.key.rawRepresentation }

    let keyID: String
    let teamID: String
    let key: P256.Signing.PrivateKey

    /// A test process has its own: its throwaway cluster must never be given this Mac's real key.
    static let file = (CantripPaths.xctestHomeDirectory ?? FileManager.default.homeDirectoryForCurrentUser)
        .appendingPathComponent(".config/Cantrip/apns.json")

    private static let clusterLock = NSLock()
    private static var clusterKey: Self?
    /// From the cluster this Mac coordinates, for a Mac without a file of its own.
    static var fromCluster: Self? {
        get { clusterLock.withLock { clusterKey } }
        set { clusterLock.withLock { clusterKey = newValue } }
    }

    static func load() throws -> Self {
        if !FileManager.default.fileExists(atPath: file.path), let shared = fromCluster { return shared }
        return try loadFile()
    }

    static func loadFile() throws -> Self {
        struct Settings: Decodable { let keyID: String; let teamID: String; let privateKeyPath: String }
        guard FileManager.default.fileExists(atPath: file.path) else {
            throw RemotePushError(status: 503, message: "Apple push is not configured on this Mac. Set up ~/.config/Cantrip/apns.json as described in the Cantrip README.")
        }
        do {
            let settings = try JSONDecoder().decode(Settings.self, from: Data(contentsOf: file))
            guard [settings.keyID, settings.teamID].allSatisfy({
                $0.count == 10 && $0.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) }
            }) else { throw RemotePushError(status: 503, message: "Invalid Apple push key ID or team ID.") }
            let path = (settings.privateKeyPath as NSString).expandingTildeInPath
            guard path.hasPrefix("/") else {
                throw RemotePushError(status: 503, message: "The Apple push private key needs an absolute path.")
            }
            return try Self(keyID: settings.keyID, teamID: settings.teamID,
                            key: P256.Signing.PrivateKey(pemRepresentation: String(contentsOfFile: path, encoding: .utf8)))
        } catch let error as RemotePushError {
            throw error
        } catch {
            throw RemotePushError(status: 503, message: "Could not read the Apple push configuration or its P-256 .p8 key. Check the configuration on the Mac.")
        }
    }

    func authorization(now: Date) throws -> String {
        func base64(_ data: Data) -> String {
            data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        }
        let header = try JSONSerialization.data(withJSONObject: ["alg": "ES256", "kid": keyID])
        let claims = try JSONSerialization.data(withJSONObject: ["iss": teamID, "iat": Int(now.timeIntervalSince1970)])
        let message = base64(header) + "." + base64(claims)
        return try message + "." + base64(key.signature(for: Data(message.utf8)).rawRepresentation)
    }
}

/// The Mac talks directly to APNs. Pairing credentials and agent transcripts
/// never pass through a third-party notification relay.
actor RemoteNotifications {
    private struct Subscriber: Codable {
        let registration: RemotePushRegistration
        var fingerprint: String
        let revision: UUID
        let updatedAt: Date
        /// The paired client's own ID, when it has a key of its own.
        var client: String? = nil
        /// When this device last opened the app: its badge counts only alerts after it. Nil (apps
        /// before this, which never report opening) counts every unseen tab.
        var badgeClearedAt: Date? = nil
    }
    /// A tab with an alert nobody has looked at, and when the latest one was sent.
    private struct UnseenTab: Codable, Equatable {
        let sessionID: UUID
        var alertedAt: Date
        var topic: String? = nil
        var effectiveTopic: String { topic ?? RemotePushTopic.cantripAgent }
    }
    private struct Delivery: Codable {
        let id: UUID
        let subscriberRevision: UUID
        let completion: RemoteCompletion
        var attempts = 0
        var nextAttempt = Date()
    }
    private struct State: Codable {
        var subscribers: [Subscriber] = []
        var deliveries: [Delivery] = []
        var completedIDs: [UUID] = []
        /// Tabs from before alert times were kept (read once, then folded into `unseenTabs`).
        var unseenSessions: [UUID]?
        /// Tabs with a finished-run alert nobody has looked at since, oldest first. Optional so
        /// state saved before badges decodes.
        var unseenTabs: [UnseenTab]?
    }

    private let file: URL
    private let configuration: () throws -> RemotePushConfiguration
    private let send: (URLRequest) async throws -> (Data, HTTPURLResponse)
    private let tokens: APNsProviderToken
    private var state: State?
    private var fingerprint: String?
    private var worker: Task<Void, Never>?
    private var sleeper: Task<Void, Error>?
    private var generation = 0
    private var lastDeliveryError: String?
    private var pendingInputs: Set<UUID> = []
    /// Questions and approvals still waiting, by request ID, with their tab and app topic
    /// (Mac-attention notices aren't a tab's, so they don't count toward the badge).
    private var badgeInputs: [UUID: (sessionID: UUID, askedAt: Date, topic: String)] = [:]
    /// Tells the cluster that Apple no longer knows a client's address.
    private var onInvalid: (@Sendable (_ client: String, _ deviceToken: String) -> Void)?
    private var mayAlert: (@Sendable (_ client: String) -> Bool)?

    init(file: URL = CantripPaths.cache("notifications/state.json"),
         configuration: @escaping () throws -> RemotePushConfiguration = RemotePushConfiguration.load,
         send: @escaping (URLRequest) async throws -> (Data, HTTPURLResponse) = APNs.send,
         tokens: APNsProviderToken = .shared) {
        self.file = file
        self.configuration = configuration
        self.send = send
        self.tokens = tokens
    }

    func activate(fingerprint: String?) {
        generation += 1
        worker?.cancel()
        sleeper?.cancel()
        worker = nil
        if let old = self.fingerprint, let fingerprint, old != fingerprint { follow(old, fingerprint) }
        self.fingerprint = fingerprint
        if fingerprint != nil { startWorker() }
    }

    /// A new pairing token ends what was registered with the last one, except for clients with a key of their own.
    private func follow(_ old: String, _ new: String) {
        guard var next = try? load(), next.subscribers.contains(where: { $0.client != nil && $0.fingerprint == old }) else { return }
        for i in next.subscribers.indices where next.subscribers[i].client != nil && next.subscribers[i].fingerprint == old { next.subscribers[i].fingerprint = new }
        do { try save(next) } catch { report(error.localizedDescription) }
    }

    /// A paired client was removed.
    func remove(client: String) {
        guard var next = try? load(), next.subscribers.contains(where: { $0.client == client }) else { return }
        next.subscribers.removeAll { $0.client == client }
        let revisions = Set(next.subscribers.map(\.revision))
        next.deliveries.removeAll { !revisions.contains($0.subscriberRevision) }
        do { try save(next) } catch { report(error.localizedDescription) }
    }

    /// Takes over the cluster's list of who hears from this Mac. `read` is asked here, so that a registration which
    /// arrives meanwhile counts; nil leaves everything as it is.
    /// `mayAlert` is asked again before each alert: another device may coordinate by then, and send its own.
    func adopt(_ read: @Sendable () -> RemoteClusterSubscribers?, mayAlert: @escaping @Sendable (_ client: String) -> Bool = { _ in true },
               onInvalid: @escaping @Sendable (_ client: String, _ deviceToken: String) -> Void) {
        self.onInvalid = onInvalid
        self.mayAlert = mayAlert
        guard let fingerprint, let list = read(), let now = try? load() else { return }
        var next = now
        next.subscribers.removeAll { s in s.client.map { list.clients.contains($0) && s.registration.mark != nil && list.registrations[$0] != s.registration } ?? false }
        for (client, registration) in list.registrations.sorted(by: { $0.key < $1.key }) where registration.isValid {
            if let i = next.subscribers.firstIndex(where: { $0.client == client && $0.registration == registration }) {
                next.subscribers[i].fingerprint = fingerprint
                continue
            }
            let opened = now.subscribers.first { $0.client == client }?.badgeClearedAt
            // One alert for one phone, also when it is paired with this Mac itself.
            next.subscribers.removeAll {
                $0.registration.deviceToken == registration.deviceToken && $0.registration.environment == registration.environment
                    && $0.registration.effectiveTopic == registration.effectiveTopic
            }
            next.subscribers.append(Subscriber(registration: registration, fingerprint: fingerprint, revision: UUID(), updatedAt: Date(),
                                               client: client, badgeClearedAt: opened))
        }
        guard next.subscribers.map(\.revision) != now.subscribers.map(\.revision) || next.subscribers.map(\.fingerprint) != now.subscribers.map(\.fingerprint) else { return }
        let revisions = Set(next.subscribers.map(\.revision))
        next.deliveries.removeAll { !revisions.contains($0.subscriberRevision) }
        do { try save(next) } catch { report(error.localizedDescription) }
    }

    func status(topic: String = RemotePushTopic.cantripAgent) -> RemotePushStatus {
        do {
            _ = try configuration()
            _ = try load()
            var status = RemotePushStatus(configured: true, message: "Apple push is configured on the Mac.",
                                          lastDeliveryError: lastDeliveryError)
            status.badge = badge(topic: topic)
            return status
        } catch {
            return RemotePushStatus(configured: false, message: error.localizedDescription,
                                    lastDeliveryError: lastDeliveryError)
        }
    }

    func register(_ registration: RemotePushRegistration, fingerprint: String, client: String? = nil) throws {
        guard registration.isValid else {
            throw RemotePushError(status: 400, message: "Invalid notification registration.")
        }
        _ = try configuration()
        var next = try load()
        let targetTopic = registration.effectiveTopic
        let existing = next.subscribers.first {
            $0.registration.installationID == registration.installationID
                && $0.registration.serverID == registration.serverID
                && $0.registration.effectiveTopic == targetTopic
                && $0.fingerprint == fingerprint
        }
        let revision = existing?.registration == registration ? existing!.revision : UUID()
        next.subscribers.removeAll {
            ($0.registration.installationID == registration.installationID
                && $0.registration.serverID == registration.serverID
                && $0.registration.effectiveTopic == targetTopic)
                || ($0.registration.deviceToken == registration.deviceToken
                    && $0.registration.environment == registration.environment
                    && $0.registration.effectiveTopic == targetTopic)
        }
        guard next.subscribers.count < 64 else {
            throw RemotePushError(status: 409, message: "This Mac has reached its notification device limit.")
        }
        next.subscribers.append(Subscriber(registration: registration, fingerprint: fingerprint,
                                          revision: revision, updatedAt: Date(), client: client,
                                          badgeClearedAt: existing?.badgeClearedAt))
        let revisions = Set(next.subscribers.map(\.revision))
        next.deliveries.removeAll { !revisions.contains($0.subscriberRevision) }
        try save(next)
        sleeper?.cancel()
        startWorker()
    }

    func unregister(installationID: UUID, serverID: UUID, fingerprint: String, topic: String? = nil) throws {
        var next = try load()
        next.subscribers.removeAll {
            $0.registration.installationID == installationID && $0.registration.serverID == serverID
                && $0.fingerprint == fingerprint
                && (topic == nil || $0.registration.effectiveTopic == topic)
        }
        let revisions = Set(next.subscribers.map(\.revision))
        next.deliveries.removeAll { !revisions.contains($0.subscriberRevision) }
        try save(next)
        sleeper?.cancel()
    }

    /// `seen`: the tab was on screen at the Mac when it finished, so it doesn't count toward the badge.
    func enqueue(_ completion: RemoteCompletion, seen: Bool = false) {
        enqueue(completion, topics: [completion.effectiveTopic], seen: seen)
    }

    /// Enqueues one completion across one or more target APNs topics under a single deduplication ID.
    func enqueue(_ completion: RemoteCompletion, topics: [String], seen: Bool = false) {
        guard let fingerprint else { return }
        let uniqueTopics = Array(NSOrderedSet(array: topics.filter { RemotePushTopic.allowed.contains($0) }))
            .compactMap { $0 as? String }
        guard !uniqueTopics.isEmpty else { return }
        do {
            var next = try load()
            guard !next.completedIDs.contains(completion.id) else { return }
            next.completedIDs = Array((next.completedIDs + [completion.id]).suffix(512))
            next.subscribers.removeAll { $0.updatedAt < Date().addingTimeInterval(-90 * 86400) || $0.fingerprint != fingerprint }
            for targetTopic in uniqueTopics {
                var scopedCompletion = completion
                scopedCompletion.topic = targetTopic
                let matchingSubscribers = next.subscribers.filter { $0.registration.effectiveTopic == targetTopic }
                let topicSeen = targetTopic == RemotePushTopic.familiar ? false : seen
                if !scopedCompletion.isAttention, !topicSeen, !matchingSubscribers.isEmpty {
                    var unseen = next.unseenTabs ?? []
                    unseen.removeAll { $0.sessionID == scopedCompletion.sessionID && $0.effectiveTopic == targetTopic }
                    next.unseenTabs = Array((unseen + [UnseenTab(sessionID: scopedCompletion.sessionID, alertedAt: Date(), topic: targetTopic)]).suffix(99))
                }
                for subscriber in matchingSubscribers {
                    if scopedCompletion.isAttention && subscriber.registration.inputNeeded != true { continue }
                    next.deliveries.append(Delivery(id: UUID(), subscriberRevision: subscriber.revision,
                                                   completion: scopedCompletion))
                }
            }

            // Bound stale work without replaying historical tabs to new subscribers.
            next.deliveries.removeAll { $0.completion.completedAt < Date().addingTimeInterval(-3600) }
            guard next.deliveries.count <= 1024 else {
                throw RemotePushError(status: 503, message: "The notification queue is full. Check Apple push delivery on the Mac.")
            }
            try save(next)
            sleeper?.cancel()
            startWorker()
        } catch { report(error.localizedDescription) }
    }

    func enqueueInput(id: UUID, sessionID: UUID, expiresAt: Date, kind: String = "input",
                      homeRun: Bool = false, topic: String = RemotePushTopic.cantripAgent,
                      title: String = "", summary: String = "") {
        enqueueInput(id: id, sessionID: sessionID, expiresAt: expiresAt, kind: kind,
                     homeRun: homeRun, topics: [topic], title: title, summary: summary)
    }

    func enqueueInput(id: UUID, sessionID: UUID, expiresAt: Date, kind: String = "input",
                      homeRun: Bool = false, topics: [String], title: String = "", summary: String = "") {
        guard expiresAt > Date() else { return }
        let uniqueTopics = Array(NSOrderedSet(array: topics.filter { RemotePushTopic.allowed.contains($0) }))
            .compactMap { $0 as? String }
        guard !uniqueTopics.isEmpty else { return }
        pendingInputs.insert(id)
        if kind == "input" || kind == RemoteCompletion.approvalKind { badgeInputs[id] = (sessionID, Date(), uniqueTopics.first!) }
        enqueue(RemoteCompletion(id: id, sessionID: sessionID, title: title, summary: summary,
                                 completedAt: Date(), kind: kind, expiresAt: expiresAt,
                                 homeRun: homeRun ? true : nil, topic: uniqueTopics.first),
                topics: uniqueTopics)
    }

    /// A one-off alert that isn't about a tab (a backend signed out or back, the disk running low,
    /// or a Familiar proactive suggestion): its own title and text. `kind` tells the app what to open.
    func enqueueNotice(title: String, body: String, kind: String,
                       sessionID: UUID = UUID(uuid: UUID_NULL),
                       topic: String = RemotePushTopic.cantripAgent,
                       seen: Bool = true) {
        enqueue(RemoteCompletion(id: UUID(), sessionID: sessionID, title: String(title.prefix(120)),
                                 summary: String(body.prefix(300)), completedAt: Date(),
                                 kind: kind, topic: topic), seen: seen)
    }

    #if canImport(CantripCluster)
    /// For the member that watches this Mac: the phones that hear its notices, and today's pass for Apple push.
    func headWatchKit(now: Date = Date()) -> HeadWatchKit? {
        guard let fingerprint, let config = try? configuration(), let state = try? load(), let pass = try? tokens.issued(for: config, now: now) else { return nil }
        let to = state.subscribers.filter {
            $0.fingerprint == fingerprint && $0.registration.effectiveTopic == RemotePushTopic.cantripAgent && $0.updatedAt > now.addingTimeInterval(-90 * 86400)
        }.map(\.registration)
        return to.isEmpty ? nil : HeadWatchKit(pass: pass.value, issuedAt: pass.date, fingerprint: fingerprint, registrations: to)
    }
    #endif

    func resolveInput(_ id: UUID) {
        pendingInputs.remove(id)
        let resolvedTopic = badgeInputs[id]?.topic
        let before = resolvedTopic.flatMap { topic in (try? load()).map { badgeCount($0, topic: topic) } }
        badgeInputs[id] = nil
        do {
            var next = try load()
            next.deliveries.removeAll { $0.completion.isAttention && $0.completion.id == id }
            try save(next)
            sleeper?.cancel()
            if let topic = resolvedTopic, let before, badgeCount(next, topic: topic) != before {
                updateBadges(forTopic: topic)
            }
        } catch { report(error.localizedDescription) }
    }

    /// Someone opened the tab (on the Mac or any paired device): its alerts no longer count
    /// toward that app's badge. Returns the badge count afterwards.
    @discardableResult
    func markSeen(_ sessionID: UUID, topic: String? = nil) -> Int {
        do {
            var next = try load()
            let affectedTopics: Set<String>
            if let topic {
                affectedTopics = [topic]
            } else {
                let fromTabs = (next.unseenTabs ?? []).filter { $0.sessionID == sessionID }.map(\.effectiveTopic)
                let fromInputs = badgeInputs.values.filter { $0.sessionID == sessionID }.map(\.topic)
                affectedTopics = Set(fromTabs).union(fromInputs)
            }
            let beforeByTopic = Dictionary(uniqueKeysWithValues: affectedTopics.map { ($0, badgeCount(next, topic: $0)) })
            next.unseenTabs?.removeAll { $0.sessionID == sessionID && (topic == nil || $0.effectiveTopic == topic) }
            badgeInputs = badgeInputs.filter { !($0.value.sessionID == sessionID && (topic == nil || $0.value.topic == topic)) }
            let changedTopics = affectedTopics.filter { badgeCount(next, topic: $0) != beforeByTopic[$0] }
            let returnTopic = topic ?? (affectedTopics.count == 1 ? affectedTopics.first! : RemotePushTopic.cantripAgent)
            let after = badgeCount(next, topic: returnTopic)
            guard !changedTopics.isEmpty else { return after }
            try save(next)
            for changedTopic in changedTopics {
                updateBadges(forTopic: changedTopic)
            }
            return after
        } catch {
            report(error.localizedDescription)
            return 0
        }
    }

    /// The device opened the app, which clears its icon badge: from now on its badge counts only
    /// tabs alerted after this. Other devices keep theirs. Returns the device's badge (0).
    @discardableResult
    func appOpened(installationID: UUID, serverID: UUID, fingerprint: String, topic: String? = nil) throws -> Int {
        var next = try load()
        guard let index = next.subscribers.firstIndex(where: {
            $0.registration.installationID == installationID && $0.registration.serverID == serverID
                && $0.fingerprint == fingerprint
                && (topic == nil || $0.registration.effectiveTopic == topic)
        }) else { return 0 }
        let now = Date()
        next.subscribers[index].badgeClearedAt = now
        // A count still waiting to go out predates the open.
        let revision = next.subscribers[index].revision
        let subscriberTopic = next.subscribers[index].registration.effectiveTopic
        next.deliveries.removeAll { $0.completion.isBadgeUpdate && $0.subscriberRevision == revision }
        try save(next)
        return badgeCount(next, topic: subscriberTopic, since: now)
    }

    /// The app icon's number for one app topic: sessions/alerts nobody has looked at yet.
    func badge(topic: String = RemotePushTopic.cantripAgent) -> Int {
        (try? load()).map { badgeCount($0, topic: topic) } ?? 0
    }

    /// Tabs with an unseen alert for `topic`, or only those alerted after `since` (a device's last open).
    private func badgeCount(_ state: State, topic: String = RemotePushTopic.cantripAgent, since: Date? = nil) -> Int {
        let tabs = (state.unseenTabs ?? [])
            .filter { $0.effectiveTopic == topic && (since == nil || $0.alertedAt > since!) }
            .map(\.sessionID)
        let inputs = badgeInputs.values
            .filter { $0.topic == topic && (since == nil || $0.askedAt > since!) }
            .map(\.sessionID)
        return Set(tabs).union(inputs).count
    }

    /// Sends every device subscribed to `topic` the new count without an alert (one pending update per device).
    private func updateBadges(forTopic topic: String) {
        guard let fingerprint else { return }
        do {
            var next = try load()
            let matching = next.subscribers.filter {
                $0.fingerprint == fingerprint && $0.registration.effectiveTopic == topic
            }
            let revisions = Set(matching.map(\.revision))
            next.deliveries.removeAll { $0.completion.isBadgeUpdate && revisions.contains($0.subscriberRevision) }
            for subscriber in matching {
                next.deliveries.append(Delivery(id: UUID(), subscriberRevision: subscriber.revision, completion: RemoteCompletion(
                    id: UUID(), sessionID: UUID(), title: "", summary: "", completedAt: Date(), kind: "badge", topic: topic)))
            }
            try save(next)
            sleeper?.cancel()
            startWorker()
        } catch { report(error.localizedDescription) }
    }

    private func load() throws -> State {
        if let state { return state }
        do {
            var loaded = try PrivateFile.read(State.self, from: file) ?? State()
            if let legacy = loaded.unseenSessions {
                // Saved before alert times: they predate any device's open.
                loaded.unseenTabs = legacy.map { UnseenTab(sessionID: $0, alertedAt: .distantPast) } + (loaded.unseenTabs ?? [])
                loaded.unseenSessions = nil
            }
            state = loaded
        }
        catch { throw RemotePushError(status: 503, message: "Could not read the Mac's saved notification registrations.") }
        return state!
    }

    private func save(_ next: State) throws {
        do {
            try PrivateFile.write(next, to: file)
            state = next
        } catch { throw RemotePushError(status: 503, message: "Could not save notifications on the Mac. Check disk space and permissions.") }
    }

    private func report(_ message: String) {
        lastDeliveryError = message
        Log.write("remote-notifications: \(message)")
    }

    private func startWorker() {
        guard fingerprint != nil, worker == nil else { return }
        let revision = generation
        worker = Task {
            await drain(generation: revision)
            if generation == revision { worker = nil }
        }
    }

    private func drain(generation revision: Int) async {
        while !Task.isCancelled, generation == revision, let fingerprint {
            do {
                var next = try load()
                let now = Date()
                next.deliveries.removeAll { delivery in
                    delivery.completion.completedAt < now.addingTimeInterval(-3600)
                        || (delivery.completion.isAttention
                            && (!pendingInputs.contains(delivery.completion.id)
                                || (delivery.completion.expiresAt ?? .distantPast) <= now))
                        || !next.subscribers.contains {
                            $0.revision == delivery.subscriberRevision && $0.fingerprint == fingerprint
                        }
                }
                guard let delivery = next.deliveries.min(by: { $0.nextAttempt < $1.nextAttempt }) else {
                    try save(next)
                    return
                }
                if delivery.nextAttempt > now {
                    let delay = Task { try await Task.sleep(for: .seconds(delivery.nextAttempt.timeIntervalSince(now))) }
                    sleeper = delay
                    do { try await delay.value }
                    catch is CancellationError {
                        if Task.isCancelled { return }
                    }
                    sleeper = nil
                    continue
                }
                guard let subscriber = next.subscribers.first(where: { $0.revision == delivery.subscriberRevision }) else { continue }
                var retry = false
                var invalidToken = false
                if subscriber.registration.mark != nil, let client = subscriber.client, mayAlert?(client) == false {
                    // Tried again like an alert Apple didn't take. By then this device leads again, or its list no longer has the client.
                    retry = true
                } else { do {
                    let config = try configuration()
                    let authorization = try tokens.value(for: config, now: now)
                    let request = try Self.request(deliveryID: delivery.id, completion: delivery.completion,
                                                   registration: subscriber.registration, fingerprint: fingerprint,
                                                   authorization: authorization,
                                                   badge: badgeCount(next, topic: subscriber.registration.effectiveTopic,
                                                                     since: subscriber.badgeClearedAt))
                    let (data, response) = try await send(request)
                    if response.statusCode == 200 {
                        lastDeliveryError = nil
                    } else {
                        struct Failure: Decodable { let reason: String }
                        let reason = (try? JSONDecoder().decode(Failure.self, from: data))?.reason ?? "HTTP \(response.statusCode)"
                        invalidToken = response.statusCode == 410 || ["BadDeviceToken", "DeviceTokenNotForTopic"].contains(reason)
                        retry = response.statusCode == 429 || response.statusCode >= 500 || reason == "ExpiredProviderToken"
                        if reason == "ExpiredProviderToken" { tokens.expire(authorization) }
                        report("Apple push rejected an alert (\(response.statusCode), \(String(reason.prefix(100)))).")
                    }
                } catch is CancellationError { return }
                catch {
                    retry = true
                    report("Apple push delivery failed: \(error.localizedDescription)")
                } }
                guard !Task.isCancelled, generation == revision else { return }
                // Registration/opt-out may have changed while the network request ran.
                next = try load()
                if invalidToken {
                    next.subscribers.removeAll { $0.revision == subscriber.revision }
                    next.deliveries.removeAll { $0.subscriberRevision == subscriber.revision }
                    if let client = subscriber.client { onInvalid?(client, subscriber.registration.deviceToken) }
                } else if let index = next.deliveries.firstIndex(where: { $0.id == delivery.id }) {
                    if retry && delivery.attempts < 4 {
                        next.deliveries[index].attempts += 1
                        next.deliveries[index].nextAttempt = Date().addingTimeInterval(pow(2, Double(delivery.attempts)) * 15)
                    } else {
                        next.deliveries.remove(at: index)
                    }
                }
                try save(next)
            } catch is CancellationError { return }
            catch {
                report(error.localizedDescription)
                return
            }
        }
    }

    /// `badge`: the app icon's count when the alert is sent; nil leaves the badge as it is.
    static func request(deliveryID: UUID, completion: RemoteCompletion, registration: RemotePushRegistration,
                        fingerprint: String, authorization: String, badge: Int? = nil) throws -> URLRequest {
        let topic = registration.effectiveTopic
        let isFamiliar = topic == RemotePushTopic.familiar
        let host = registration.environment == "production" ? "api.push.apple.com" : "api.sandbox.push.apple.com"
        var request = URLRequest(url: URL(string: "https://\(host)/3/device/\(registration.deviceToken)")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("bearer \(authorization)", forHTTPHeaderField: "authorization")
        request.setValue(topic, forHTTPHeaderField: "apns-topic")
        request.setValue("alert", forHTTPHeaderField: "apns-push-type")
        request.setValue(deliveryID.uuidString, forHTTPHeaderField: "apns-id")
        if completion.isBadgeUpdate {
            // Badge-only: low priority, and a newer count replaces one still waiting at Apple.
            request.setValue("5", forHTTPHeaderField: "apns-priority")
            request.setValue(isFamiliar ? "familiar-badge" : "cantrip-badge", forHTTPHeaderField: "apns-collapse-id")
            request.setValue(String(Int(completion.completedAt.addingTimeInterval(3600).timeIntervalSince1970)),
                             forHTTPHeaderField: "apns-expiration")
            request.httpBody = try JSONSerialization.data(withJSONObject: ["aps": ["badge": badge ?? 0]])
            return request
        }
        request.setValue("10", forHTTPHeaderField: "apns-priority")
        request.setValue(completion.id.uuidString, forHTTPHeaderField: "apns-collapse-id")
        request.setValue(String(Int((completion.expiresAt ?? completion.completedAt.addingTimeInterval(3600)).timeIntervalSince1970)),
                         forHTTPHeaderField: "apns-expiration")
        let input = completion.isAttention
        // One-off notices carry their own words: a backend signed out or back, the disk running low, a silent device,
        // or a Familiar proactive suggestion (already redacted when private).
        let notice = ["backendStatus", "storageLow", "proactiveSuggestion", "muse", "clusterDevice"].contains(completion.kind ?? "")
        let alert: [String: String]
        if isFamiliar {
            if notice {
                alert = ["title": completion.title.isEmpty ? "Familiar" : completion.title,
                         "body": completion.summary.isEmpty ? "Open Familiar to take a look." : completion.summary]
            } else if input {
                alert = completion.kind == RemoteCompletion.approvalKind
                    ? ["title": "Approval needed", "body": "Open Familiar to review the card. Nothing runs until you approve it."]
                    : ["title": "Familiar needs your input",
                         "body": "Open Familiar to review the request on your Mac."]
            } else {
                alert = ["title": "Familiar", "body": completion.summary]
            }
        } else {
            alert = notice ? ["title": completion.title, "body": completion.summary]
                : completion.kind == "mcpSignIn"
                ? ["title": completion.title.isEmpty ? "An MCP sign-in needs your OK" : completion.title,
                   "body": completion.summary.isEmpty ? "Open Cantrip Agent to approve it in MCP Servers." : completion.summary]
                : completion.kind == RemoteCompletion.approvalKind
                ? ["title": "Approval needed", "body": "Open Cantrip Agent to review the card. Nothing runs until you approve it."]
                : input ? ["title": completion.kind == "macAttention" ? "Cantrip Mac needs attention"
                                    : completion.homeRun == true ? "Cantrip Home needs your input" : "Cantrip needs your input",
                                 "body": completion.homeRun == true
                                    ? "A background run is waiting. Open Cantrip Agent to answer it in Home."
                                    : "Open Cantrip Agent to review the request on your Mac."]
                : ["title": "Cantrip finished", "subtitle": String(completion.title.prefix(80)), "body": completion.summary]
        }
        var aps: [String: Any] = [
            "alert": alert,
            "sound": "default", "thread-id": "\(registration.serverID)/\(completion.sessionID)",
        ]
        if let badge { aps["badge"] = badge }
        var cantripPayload: [String: String] = [
            "eventID": completion.id.uuidString,
            "sessionID": completion.sessionID.uuidString,
            "serverID": registration.serverID.uuidString,
            "fingerprint": registration.mark ?? fingerprint,
            "kind": notice ? (completion.kind ?? "completion") : input ? (completion.kind ?? "input") : "completion",
            "topic": topic,
        ]
        if completion.homeRun == true { cantripPayload["home"] = "run" }
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "aps": aps,
            "cantrip": cantripPayload,
        ])
        guard request.httpBody!.count <= 4096 else {
            throw RemotePushError(status: 400, message: "The completion alert exceeds Apple's payload limit.")
        }
        return request
    }
}
