import Combine
import Foundation
import os

/// Immutable, versioned MVCC snapshot of one non-private session, safe to read concurrently off
/// `@MainActor` without ever stalling HTTP GET or SSE requests behind UI/MainActor work.
struct RemoteMVCCSessionState: @unchecked Sendable {
    let id: UUID
    let isLocalPrivate: Bool
    let isCantripHome: Bool
    let isFamiliar: Bool
    let isSpecialistAgent: Bool
    let isCantripHomeBackground: Bool
    let isMuseTab: Bool
    let isReservedHome: Bool
    let isStreaming: Bool
    let statusText: String?
    let liveReplyID: UUID?
    let historyRevision: String
    let latestSeq: UInt64
    let messages: [ChatMessage]
    let queued: [QueuedPrompt]
    /// Pre-serialized per-item queue plan JSON bytes so the struct remains purely `Sendable`.
    let queuePlanJSON: [UUID: Data]
    let queuedMeta: [UUID: RemoteControlServer.QueuedItemMetadata]
    let homeReplyView: RemoteControlServer.HomeReplyView?
    /// Pre-serialized `snapshot(session, includeMessages: false)` JSON object.
    let summaryJSON: Data
}

/// Immutable, atomically published versioned snapshot of the entire remote read surface.
struct RemoteMVCCHostSnapshot: Sendable {
    let version: UInt64
    let publishedAt: Date
    let cantripHomeEnabled: Bool
    let memoryEnabled: Bool
    let sessionsByID: [UUID: RemoteMVCCSessionState]
    /// Ordered non-private tab IDs for `/api/v1/sessions` (keeps listing & detail atomically consistent).
    let publicSessionIDs: [UUID]
    /// Non-transcript summary metadata only for Private Local (never cached in `sessionsByID`).
    let privateLocalSummaries: [UUID: Data]
    /// Mapping from specialist agent ID -> session ID for `agentSessions`.
    let agentSessionIDs: [(agentID: UUID, sessionID: UUID)]
    let homeSessionID: UUID
    let familiarSessionID: UUID
    /// Static/low-churn listing envelope (`sections`, `mascotProfile`, revisions, `homeInputs`).
    /// Empty when a structural/settings/home-background change is mid-flight so reads fall back safely.
    let listingMetadataJSON: Data
    let homeTasksSeparateJSON: Data?
    let homeTasksFullJSON: Data?
    let homeTasksRevision: String
    let homeTasksRevisionWithLiveCards: String
    let homeTasksStorageError: String?
    let homeTasksWarning: String?
    /// Compact privacy-safe sidebar status payload for SSE `sessionsStatus` multiplexing.
    let sessionsStatusJSON: Data?
    /// Compact Home section revision stamps for SSE `homeRevisions` multiplexing.
    let homeRevisionsJSON: Data?
}

/// Lock-free (unfair-lock atomic pointer swap) MVCC snapshot store.
///
/// Writers publish new immutable `RemoteMVCCHostSnapshot` values on `@MainActor` when session or
/// Home state mutates; HTTP/SSE readers obtain the latest consistent version in nanoseconds off
/// `@MainActor` (zero `main_wait_ms`, zero blocking even if the main thread is stalled).
final class RemoteMVCCSnapshotHub: @unchecked Sendable {
    private struct State {
        var snapshot: RemoteMVCCHostSnapshot?
        var revokedSessions: Set<UUID> = []
        var nextVersion: UInt64 = 1
    }

    private final class WeakHub {
        weak var value: RemoteMVCCSnapshotHub?
        init(_ value: RemoteMVCCSnapshotHub) { self.value = value }
    }

    private static let activeHubs = OSAllocatedUnfairLock(initialState: [WeakHub]())
    private let state = OSAllocatedUnfairLock(initialState: State())

    init() {
        Self.activeHubs.withLock { list in
            list.removeAll { $0.value == nil }
            list.append(WeakHub(self))
        }
    }

    /// Synchronously evicts `sessionID` from every active MVCC hub (called on `isPrivate = true`
    /// and tab close so revoked sessions can never be served even for a microsecond).
    static func revokeSessionAcrossAllHubs(_ sessionID: UUID) {
        let hubs = activeHubs.withLock { list -> [RemoteMVCCSnapshotHub] in
            list.removeAll { $0.value == nil }
            return list.compactMap(\.value)
        }
        for hub in hubs {
            hub.revokeSession(sessionID)
        }
    }

    func currentSnapshot() -> RemoteMVCCHostSnapshot? {
        state.withLock { $0.snapshot }
    }

    func isRevoked(_ sessionID: UUID) -> Bool {
        state.withLock { $0.revokedSessions.contains(sessionID) }
    }

    func publish(_ build: (UInt64) -> RemoteMVCCHostSnapshot) {
        let version = state.withLock { s -> UInt64 in
            let v = s.nextVersion
            s.nextVersion &+= 1
            return v
        }
        let next = build(version)
        state.withLock { s in
            s.snapshot = next
            // Clear revocations only for sessions that are explicitly public again in `next`.
            for id in next.sessionsByID.keys {
                s.revokedSessions.remove(id)
            }
        }
    }

    func upsertSession(_ sessionState: RemoteMVCCSessionState, unrevoke: Bool = false) {
        guard !sessionState.isLocalPrivate, sessionState.id != ChatSession.privateLocalID else { return }
        state.withLock { s in
            if unrevoke {
                s.revokedSessions.remove(sessionState.id)
            }
            guard !s.revokedSessions.contains(sessionState.id), let snap = s.snapshot else { return }
            let nextV = s.nextVersion
            s.nextVersion &+= 1
            var updated = snap.sessionsByID
            updated[sessionState.id] = sessionState
            s.snapshot = RemoteMVCCHostSnapshot(
                version: nextV,
                publishedAt: Date(),
                cantripHomeEnabled: snap.cantripHomeEnabled,
                memoryEnabled: snap.memoryEnabled,
                sessionsByID: updated,
                publicSessionIDs: snap.publicSessionIDs,
                privateLocalSummaries: snap.privateLocalSummaries,
                agentSessionIDs: snap.agentSessionIDs,
                homeSessionID: snap.homeSessionID,
                familiarSessionID: snap.familiarSessionID,
                listingMetadataJSON: snap.listingMetadataJSON,
                homeTasksSeparateJSON: snap.homeTasksSeparateJSON,
                homeTasksFullJSON: snap.homeTasksFullJSON,
                homeTasksRevision: snap.homeTasksRevision,
                homeTasksRevisionWithLiveCards: snap.homeTasksRevisionWithLiveCards,
                homeTasksStorageError: snap.homeTasksStorageError,
                homeTasksWarning: snap.homeTasksWarning,
                sessionsStatusJSON: snap.sessionsStatusJSON,
                homeRevisionsJSON: snap.homeRevisionsJSON
            )
        }
    }

    func invalidateListing() {
        state.withLock { s in
            guard let snap = s.snapshot else { return }
            s.snapshot = RemoteMVCCHostSnapshot(
                version: snap.version,
                publishedAt: snap.publishedAt,
                cantripHomeEnabled: snap.cantripHomeEnabled,
                memoryEnabled: snap.memoryEnabled,
                sessionsByID: snap.sessionsByID,
                publicSessionIDs: snap.publicSessionIDs,
                privateLocalSummaries: snap.privateLocalSummaries,
                agentSessionIDs: snap.agentSessionIDs,
                homeSessionID: snap.homeSessionID,
                familiarSessionID: snap.familiarSessionID,
                listingMetadataJSON: Data(),
                homeTasksSeparateJSON: snap.homeTasksSeparateJSON,
                homeTasksFullJSON: snap.homeTasksFullJSON,
                homeTasksRevision: snap.homeTasksRevision,
                homeTasksRevisionWithLiveCards: snap.homeTasksRevisionWithLiveCards,
                homeTasksStorageError: snap.homeTasksStorageError,
                homeTasksWarning: snap.homeTasksWarning,
                sessionsStatusJSON: snap.sessionsStatusJSON,
                homeRevisionsJSON: snap.homeRevisionsJSON
            )
        }
    }

    func invalidateHomeTasks() {
        state.withLock { s in
            guard let snap = s.snapshot else { return }
            s.snapshot = RemoteMVCCHostSnapshot(
                version: snap.version,
                publishedAt: snap.publishedAt,
                cantripHomeEnabled: snap.cantripHomeEnabled,
                memoryEnabled: snap.memoryEnabled,
                sessionsByID: snap.sessionsByID,
                publicSessionIDs: snap.publicSessionIDs,
                privateLocalSummaries: snap.privateLocalSummaries,
                agentSessionIDs: snap.agentSessionIDs,
                homeSessionID: snap.homeSessionID,
                familiarSessionID: snap.familiarSessionID,
                listingMetadataJSON: Data(),
                homeTasksSeparateJSON: nil,
                homeTasksFullJSON: nil,
                homeTasksRevision: snap.homeTasksRevision,
                homeTasksRevisionWithLiveCards: snap.homeTasksRevisionWithLiveCards,
                homeTasksStorageError: snap.homeTasksStorageError,
                homeTasksWarning: snap.homeTasksWarning,
                sessionsStatusJSON: snap.sessionsStatusJSON,
                homeRevisionsJSON: snap.homeRevisionsJSON
            )
        }
    }

    func revokeSession(_ sessionID: UUID) {
        state.withLock { s in
            s.revokedSessions.insert(sessionID)
            guard let snap = s.snapshot, snap.sessionsByID[sessionID] != nil else { return }
            let nextV = s.nextVersion
            s.nextVersion &+= 1
            var filtered = snap.sessionsByID
            filtered.removeValue(forKey: sessionID)
            s.snapshot = RemoteMVCCHostSnapshot(
                version: nextV,
                publishedAt: snap.publishedAt,
                cantripHomeEnabled: snap.cantripHomeEnabled,
                memoryEnabled: snap.memoryEnabled,
                sessionsByID: filtered,
                publicSessionIDs: snap.publicSessionIDs.filter { $0 != sessionID },
                privateLocalSummaries: snap.privateLocalSummaries,
                agentSessionIDs: snap.agentSessionIDs.filter { $0.sessionID != sessionID },
                homeSessionID: snap.homeSessionID,
                familiarSessionID: snap.familiarSessionID,
                listingMetadataJSON: snap.listingMetadataJSON,
                homeTasksSeparateJSON: snap.homeTasksSeparateJSON,
                homeTasksFullJSON: snap.homeTasksFullJSON,
                homeTasksRevision: snap.homeTasksRevision,
                homeTasksRevisionWithLiveCards: snap.homeTasksRevisionWithLiveCards,
                homeTasksStorageError: snap.homeTasksStorageError,
                homeTasksWarning: snap.homeTasksWarning,
                sessionsStatusJSON: nil,
                homeRevisionsJSON: snap.homeRevisionsJSON
            )
        }
    }

    func clear() {
        state.withLock { s in
            s.snapshot = nil
            s.revokedSessions.removeAll()
        }
    }
}

extension RemoteControlServer.HomeReplyView: @unchecked Sendable {}

extension RemoteControlServer {
    /// Synchronously updates the single mutated session inside the active server's MVCC hub so
    /// direct mutations (including streaming appends and tests) are immediately visible to reads.
    @MainActor
    static func notifySessionMutated(_ session: ChatSession, unrevoke: Bool = false) {
        guard let server = activeServer else { return }
        if session.isPrivate {
            RemoteMVCCSnapshotHub.revokeSessionAcrossAllHubs(session.id)
            server.scheduleMVCCPublish()
            return
        }
        guard !session.isLocalPrivate, session.id != ChatSession.privateLocalID else { return }
        if let snap = server.mvccHub.currentSnapshot(),
           snap.cantripHomeEnabled != AppSettings.shared.cantripHomeEnabled {
            server.publishMVCCSnapshot()
            return
        }
        if session.isCantripHomeRun {
            server.mvccHub.invalidateListing()
        }
        if let state = server.buildMVCCSessionState(session) {
            server.mvccHub.upsertSession(state, unrevoke: unrevoke)
        }
        server.scheduleMVCCPublish()
    }

    @MainActor
    private func buildMVCCSessionState(_ session: ChatSession) -> RemoteMVCCSessionState? {
        guard !session.isPrivate, !session.isLocalPrivate, session.id != ChatSession.privateLocalID else {
            return nil
        }
        let dummyTrace = RemoteRequestTrace(log: { _ in })
        let summaryDict = snapshotDictionary(session, includeMessages: false, trace: dummyTrace)
        guard let summaryJSON = try? JSONSerialization.data(withJSONObject: summaryDict, options: [.sortedKeys]) else {
            return nil
        }
        let historyRev = summaryDict["historyRevision"] as? String ?? ""
        var planBytes: [UUID: Data] = [:]
        for (pid, plan) in session.queuePlans {
            if let data = try? JSONSerialization.data(withJSONObject: plan.snapshot, options: [.sortedKeys]) {
                planBytes[pid] = data
            }
        }
        return RemoteMVCCSessionState(
            id: session.id,
            isLocalPrivate: session.isLocalPrivate,
            isCantripHome: session.isCantripHome,
            isFamiliar: session.isFamiliar,
            isSpecialistAgent: session.isSpecialistAgent,
            isCantripHomeBackground: session.isCantripHomeBackground,
            isMuseTab: session.isMuseTab,
            isReservedHome: SessionManager.isCantripHomeReserved(session),
            isStreaming: session.isStreaming,
            statusText: session.statusText,
            liveReplyID: session.liveReplyID,
            historyRevision: historyRev,
            latestSeq: session.latestSeq,
            messages: session.messages,
            queued: session.queued,
            queuePlanJSON: planBytes,
            queuedMeta: Self.queuedMetadata(for: session),
            homeReplyView: HomeReplyView(session),
            summaryJSON: summaryJSON
        )
    }

    /// Subscribes to `SessionManager`, `CantripHomeStore`, `SpecialistAgentStore`, `SharedRuleLibrary`,
    /// and `AppSettings` changes so the MVCC snapshot hub publishes a fresh immutable version on every mutation.
    func attachMVCCObservers() {
        let setup: @MainActor () -> Void = { [weak self] in
            guard let self else { return }
            self.mvccCancellables.removeAll()
            self.publishMVCCSnapshot()
            if let manager = self.manager {
                manager.objectWillChange
                    .sink { [weak self] _ in self?.scheduleMVCCPublish() }
                    .store(in: &self.mvccCancellables)
                manager.$sessions
                    .dropFirst()
                    .sink { [weak self] _ in
                        self?.mvccHub.invalidateListing()
                        self?.scheduleMVCCPublish()
                    }
                    .store(in: &self.mvccCancellables)
                manager.$tabSections
                    .dropFirst()
                    .sink { [weak self] _ in
                        self?.mvccHub.invalidateListing()
                        self?.scheduleMVCCPublish()
                    }
                    .store(in: &self.mvccCancellables)
            }
            CantripHomeStore.shared.objectWillChange
                .sink { [weak self] _ in
                    self?.mvccHub.invalidateHomeTasks()
                    self?.scheduleMVCCPublish()
                }
                .store(in: &self.mvccCancellables)
            SpecialistAgentStore.shared.objectWillChange
                .sink { [weak self] _ in
                    self?.mvccHub.invalidateListing()
                    self?.scheduleMVCCPublish()
                }
                .store(in: &self.mvccCancellables)
            SharedRuleLibrary.shared.objectWillChange
                .sink { [weak self] _ in
                    self?.mvccHub.invalidateListing()
                    self?.scheduleMVCCPublish()
                }
                .store(in: &self.mvccCancellables)
            AppSettings.shared.objectWillChange
                .sink { [weak self] _ in
                    self?.mvccHub.invalidateListing()
                    self?.scheduleMVCCPublish()
                }
                .store(in: &self.mvccCancellables)
            NotificationCenter.default.publisher(for: .cantripHomeSectionsDidChange)
                .sink { [weak self] _ in
                    self?.mvccHub.invalidateListing()
                    self?.scheduleMVCCPublish()
                }
                .store(in: &self.mvccCancellables)
        }
        if Thread.isMainThread {
            MainActor.assumeIsolated(setup)
        } else {
            Task { @MainActor in setup() }
        }
    }

    func detachMVCCObservers() {
        mvccHub.clear()
        let teardown: @MainActor () -> Void = { [weak self] in
            self?.mvccCancellables.removeAll()
            self?.mvccPublishScheduled = false
        }
        if Thread.isMainThread {
            MainActor.assumeIsolated(teardown)
        } else {
            Task { @MainActor in teardown() }
        }
    }

    @MainActor
    func scheduleMVCCPublish() {
        guard !mvccPublishScheduled else { return }
        mvccPublishScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.mvccPublishScheduled = false
            self.publishMVCCSnapshot()
        }
    }

    /// Synchronously builds and atomically publishes a consistent immutable MVCC snapshot of all
    /// non-private sessions, tab listings, and Home tasks.
    @MainActor
    func publishMVCCSnapshot() {
        guard let manager else {
            mvccHub.clear()
            return
        }
        let homeEnabled = AppSettings.shared.cantripHomeEnabled
        let memoryEnabled = AppSettings.shared.memoryEnabled
        let dummyTrace = RemoteRequestTrace(log: { _ in })

        func buildSummary(_ session: ChatSession) -> [String: Any] {
            snapshotDictionary(session, includeMessages: false, trace: dummyTrace)
        }

        var sessionsByID: [UUID: RemoteMVCCSessionState] = [:]
        var publicSessionIDs: [UUID] = []
        var privateLocalSummaries: [UUID: Data] = [:]
        var agentSessionIDs: [(agentID: UUID, sessionID: UUID)] = []

        for session in manager.managedSessions where !session.isPrivate {
            // Private Local transcripts never enter the MVCC snapshot cache; only non-transcript
            // tab-list metadata is included in `/api/v1/sessions` (matching `RemoteRouter`).
            if session.isLocalPrivate || session.id == ChatSession.privateLocalID {
                continue
            }
            let summaryDict = buildSummary(session)
            guard let summaryJSON = try? JSONSerialization.data(withJSONObject: summaryDict, options: [.sortedKeys]) else {
                continue
            }
            let historyRev = summaryDict["historyRevision"] as? String ?? ""
            var planBytes: [UUID: Data] = [:]
            for (pid, plan) in session.queuePlans {
                if let data = try? JSONSerialization.data(withJSONObject: plan.snapshot, options: [.sortedKeys]) {
                    planBytes[pid] = data
                }
            }
            let state = RemoteMVCCSessionState(
                id: session.id,
                isLocalPrivate: session.isLocalPrivate,
                isCantripHome: session.isCantripHome,
                isFamiliar: session.isFamiliar,
                isSpecialistAgent: session.isSpecialistAgent,
                isCantripHomeBackground: session.isCantripHomeBackground,
                isMuseTab: session.isMuseTab,
                isReservedHome: SessionManager.isCantripHomeReserved(session),
                isStreaming: session.isStreaming,
                statusText: session.statusText,
                liveReplyID: session.liveReplyID,
                historyRevision: historyRev,
                latestSeq: session.latestSeq,
                messages: session.messages,
                queued: session.queued,
                queuePlanJSON: planBytes,
                queuedMeta: Self.queuedMetadata(for: session),
                homeReplyView: HomeReplyView(session),
                summaryJSON: summaryJSON
            )
            sessionsByID[session.id] = state
        }
        for (agentID, agentSession) in manager.agentSessions where !agentSession.isPrivate {
            if sessionsByID[agentSession.id] != nil {
                agentSessionIDs.append((agentID: agentID, sessionID: agentSession.id))
            }
        }
        for session in manager.sessions where !session.isPrivate {
            if sessionsByID[session.id] != nil {
                publicSessionIDs.append(session.id)
            } else if session.isLocalPrivate || session.id == ChatSession.privateLocalID {
                publicSessionIDs.append(session.id)
                if let data = try? JSONSerialization.data(withJSONObject: buildSummary(session), options: [.sortedKeys]) {
                    privateLocalSummaries[session.id] = data
                }
            }
        }

        let settingsRev = SettingsManifest.revision()
        var listingMeta: [String: Any] = [
            "uiRevision": Self.webAppRevision,
            "sections": manager.tabSections.map(\.json),
            "supportsTabSections": true,
            "supportsUsageFallback": true,
            "supportsModelTiers": true,
            "supportsSettings": true,
            "settingsRevision": settingsRev,
            "supportsSpecialistAgents": true,
            "agentsRevision": SpecialistAgentStore.shared.revision.uuidString,
            "rulesRevision": SharedRuleLibrary.shared.revision.uuidString,
        ]
        let homeRevs = homeEnabled ? homeSectionRevisions() : [:]
        for (key, value) in homeRevs {
            listingMeta[key] = value
        }
        do {
            listingMeta["privateMascotRevision"] = try privateMascot.snapshot()?.revision ?? NSNull()
            privateMascotError = nil
        } catch {
            listingMeta["privateMascotRevision"] = NSNull()
            listingMeta["privateMascotError"] = "The personal mascot could not be loaded. Check its files on the Mac."
        }
        let mascotCatalog = mascotLibrary.catalog()
        listingMeta["mascotProfile"] = mascotCatalog.profile.json
        listingMeta["mascotCatalogRevision"] = mascotCatalog.catalogRevision
        let homeInputs = Self.homeInputs()
        if !homeInputs.isEmpty { listingMeta["homeInputs"] = homeInputs }
        let listingMetadataJSON = (try? JSONSerialization.data(withJSONObject: listingMeta, options: [.sortedKeys])) ?? Data()

        let sessionsStatusObj = buildSessionsStatusPayload(
            manager: manager,
            homeEnabled: homeEnabled,
            sessionsByID: sessionsByID
        )
        let sessionsStatusJSON = try? JSONSerialization.data(withJSONObject: sessionsStatusObj, options: [.sortedKeys])
        let homeRevisionsJSON: Data? = homeEnabled && !homeRevs.isEmpty
            ? (try? JSONSerialization.data(withJSONObject: homeRevs, options: [.sortedKeys]))
            : nil

        // Snapshot Home tasks for lock-free GET /api/v1/home/tasks reads.
        let store = CantripHomeStore.shared
        let storageError = store.storageError
        let warning = storageError ?? Consolidator.healthWarning
        let sepRev = store.revision.uuidString
        let fullRev = store.revisionWithLiveCards
        let sepSnap = CantripHomeTasksSnapshot(tasks: store.tasks, revision: sepRev, error: warning, separateLiveCards: true)
        let fullSnap = CantripHomeTasksSnapshot(tasks: store.tasks, revision: fullRev, error: warning, separateLiveCards: false)
        let sepJSON = try? Self.stableEncoder.encode(sepSnap)
        let fullJSON = try? Self.stableEncoder.encode(fullSnap)

        let homeSessionID = manager.homeSession.id
        let familiarSessionID = manager.familiarSession.id
        let now = Date()
        mvccHub.publish { version in
            RemoteMVCCHostSnapshot(
                version: version,
                publishedAt: now,
                cantripHomeEnabled: homeEnabled,
                memoryEnabled: memoryEnabled,
                sessionsByID: sessionsByID,
                publicSessionIDs: publicSessionIDs,
                privateLocalSummaries: privateLocalSummaries,
                agentSessionIDs: agentSessionIDs,
                homeSessionID: homeSessionID,
                familiarSessionID: familiarSessionID,
                listingMetadataJSON: listingMetadataJSON,
                homeTasksSeparateJSON: sepJSON,
                homeTasksFullJSON: fullJSON,
                homeTasksRevision: sepRev,
                homeTasksRevisionWithLiveCards: fullRev,
                homeTasksStorageError: storageError,
                homeTasksWarning: warning,
                sessionsStatusJSON: sessionsStatusJSON,
                homeRevisionsJSON: homeRevisionsJSON
            )
        }
        if let sessionsStatusJSON {
            sseBroker.publishBroadcast(
                event: "sessionsStatus",
                payloadJSON: sessionsStatusJSON,
                deduplicateKey: "sessionsStatus"
            )
        }
        if let homeRevisionsJSON {
            sseBroker.publishBroadcast(
                event: "homeRevisions",
                payloadJSON: homeRevisionsJSON,
                deduplicateKey: "homeRevisions"
            )
        }
    }

    /// Compact revision tokens for each Cantrip Home section included in `GET /api/v1/sessions`
    /// and multiplexed SSE `homeRevisions` events so clients skip unchanged/off-screen Home polls.
    @MainActor
    func homeSectionRevisions() -> [String: String] {
        guard AppSettings.shared.cantripHomeEnabled else { return [:] }
        let store = CantripHomeStore.shared
        let warning = store.storageError ?? Consolidator.healthWarning
        let tasksRev = warning == nil ? store.revision.uuidString : "\(store.revision.uuidString).warn"
        let artifactsRev = store.storageError == nil ? store.revision.uuidString : "\(store.revision.uuidString).err"
        let views = HomeViews.shared
        let viewsRev = views.storageError == nil ? views.revision.uuidString : "\(views.revision.uuidString).err"
        let spaces = HomeSpaces.shared
        let spacesRev = spaces.storageError == nil ? spaces.revision.uuidString : "\(spaces.revision.uuidString).err"
        return [
            "tasksRevision": tasksRev,
            "artifactsRevision": artifactsRev,
            "viewsRevision": viewsRev,
            "spacesRevision": spacesRev,
            "goalsRevision": goalEngine.goalsRevisionToken,
            "decisionsRevision": goalEngine.decisionsRevisionToken,
            "leasesRevision": resourceLeases.stateRevision.uuidString,
            "liveCardsRevision": store.revisionWithLiveCards,
        ]
    }

    /// Builds a compact, privacy-safe status summary for all non-private tabs + Home/Familiar.
    /// Strictly excludes `isPrivate == true` tabs and omits titles, workdirs, prompts, previews,
    /// and any Private Local status text so private session data never crosses shared SSE streams.
    @MainActor
    func buildSessionsStatusPayload(
        manager: SessionManager,
        homeEnabled: Bool,
        sessionsByID: [UUID: RemoteMVCCSessionState] = [:]
    ) -> [String: Any] {
        func entry(for session: ChatSession) -> [String: Any] {
            let isPrivateLocal = session.isLocalPrivate || session.id == ChatSession.privateLocalID
            let holdingWaits = session.queueHoldingActiveWaits
            let pendingCount = session.pendingInputs.count
            let isWaiting = !session.isStreaming && pendingCount == 0 && !holdingWaits.isEmpty
            let historyRev: String
            if let mvcc = sessionsByID[session.id], !mvcc.historyRevision.isEmpty {
                historyRev = mvcc.historyRevision
            } else {
                historyRev = snapshotFields(
                    session, includeMessages: false,
                    stepSummaries: true, reasoningSummaries: true
                )["historyRevision"] as? String ?? ""
            }
            var item: [String: Any] = [
                "id": session.id.uuidString,
                "isStreaming": session.isStreaming,
                "queuedCount": session.queued.count,
                "pendingInputCount": pendingCount,
                "isWaiting": isWaiting,
                "activeWaitCount": holdingWaits.count,
                "latestSeq": isPrivateLocal ? UInt64(0) : session.latestSeq,
            ]
            if !historyRev.isEmpty {
                item["historyRevision"] = historyRev
            }
            if !isPrivateLocal, let status = session.statusText, !status.isEmpty {
                item["status"] = String(status.prefix(160))
            }
            return item
        }

        let publicTabs = manager.sessions
            .filter { !$0.isPrivate && !$0.isLocalPrivate && $0.id != ChatSession.privateLocalID }
            .map(entry(for:))
        var payload: [String: Any] = ["sessions": publicTabs]
        if homeEnabled {
            if !manager.homeSession.isPrivate {
                payload["home"] = entry(for: manager.homeSession)
            }
            if !manager.familiarSession.isPrivate {
                payload["familiar"] = entry(for: manager.familiarSession)
            }
        }
        return payload
    }

    /// Snapshot builder without requiring an active `RemoteRequestConnection` (used by MVCC publisher).
    @MainActor
    private func snapshotDictionary(
        _ session: ChatSession,
        includeMessages: Bool,
        trace: RemoteRequestTrace
    ) -> [String: Any] {
        // Reuse the authoritative `snapshot(_:includeMessages:on:)` layout via a lightweight proxy.
        // We call `snapshotBody` extracted cleanly or compute directly via existing helper.
        return snapshotFields(session, includeMessages: includeMessages,
                              stepSummaries: trace.usesStepSummaries,
                              reasoningSummaries: trace.usesReasoningSummaries)
    }

    // MARK: - Lock-Free Off-@MainActor HTTP GET & SSE Fast Path

    /// Attempts to serve a read-only GET (or SSE upgrade) completely off `@MainActor` from the
    /// latest immutable MVCC `HostSnapshot` + SQLite WAL `StateStore`.
    /// Returns `true` when handled (zero `main_wait_ms`); returns `false` to fall back to `@MainActor`.
    func tryHandleMVCCRead(_ request: HTTPRequest, on connection: RemoteRequestConnection) -> Bool {
        guard request.method == "GET" else { return false }
        let path = request.path

        // Only intercept data read routes covered by MVCC (`/api/v1/ready` intentionally stays on
        // `@MainActor` + `encodingQueue` as Cantrip's true MainActor/encoder readiness probe).
        let isMVCCRoute = path == "/api/v1/sessions"
            || path == "/api/v1/home"
            || path == "/api/v1/home/events"
            || path == "/api/v1/home/familiar"
            || path == "/api/v1/home/familiar/events"
            || path == "/api/v1/home/tasks"
            || path.hasPrefix("/api/v1/sessions/")
        guard isMVCCRoute else { return false }

        // Authenticate off @MainActor first using thread-safe pairing token.
        guard authorized(request.headers["authorization"]) else {
            sendError(401, "invalid pairing token", on: connection)
            return true
        }

        guard let snap = mvccHub.currentSnapshot() else { return false }

        // Validate `recentExchanges` early, matching `RemoteRouter`.
        let recentExchanges: Int?
        if connection.trace.usesPagedHistory, let raw = request.query("recentExchanges") {
            guard let count = Int(raw), (1...3).contains(count) else {
                sendError(400, "recentExchanges must be between 1 and 3.", on: connection)
                return true
            }
            recentExchanges = count
        } else {
            recentExchanges = nil
        }

        switch path {
        case "/api/v1/sessions":
            guard !snap.listingMetadataJSON.isEmpty else { return false }
            connection.trace.enter(.handler)
            sendEncoded(on: connection, pool: detailWorkPool) {
                var listing = (try JSONSerialization.jsonObject(with: snap.listingMetadataJSON) as? [String: Any]) ?? [:]
                var summaries: [[String: Any]] = []
                summaries.reserveCapacity(snap.publicSessionIDs.count)
                for sid in snap.publicSessionIDs {
                    if let s = snap.sessionsByID[sid],
                       let obj = try JSONSerialization.jsonObject(with: s.summaryJSON) as? [String: Any] {
                        summaries.append(obj)
                    } else if let privData = snap.privateLocalSummaries[sid],
                              let obj = try JSONSerialization.jsonObject(with: privData) as? [String: Any] {
                        summaries.append(obj)
                    }
                }
                listing["sessions"] = summaries
                if !snap.agentSessionIDs.isEmpty {
                    var agentSnapshots: [String: Any] = [:]
                    for pair in snap.agentSessionIDs {
                        if let s = snap.sessionsByID[pair.sessionID],
                           let obj = try JSONSerialization.jsonObject(with: s.summaryJSON) as? [String: Any] {
                            agentSnapshots[pair.agentID.uuidString] = obj
                        }
                    }
                    if !agentSnapshots.isEmpty { listing["agentSessions"] = agentSnapshots }
                }
                if snap.cantripHomeEnabled {
                    if let home = snap.sessionsByID[snap.homeSessionID],
                       let obj = try JSONSerialization.jsonObject(with: home.summaryJSON) as? [String: Any] {
                        listing["home"] = obj
                    }
                    if let fam = snap.sessionsByID[snap.familiarSessionID],
                       let obj = try JSONSerialization.jsonObject(with: fam.summaryJSON) as? [String: Any] {
                        listing["familiar"] = obj
                    }
                }
                return try JSONSerialization.data(withJSONObject: listing, options: [.sortedKeys])
            }
            return true

        case "/api/v1/home":
            guard !snap.listingMetadataJSON.isEmpty else { return false }
            guard snap.cantripHomeEnabled else {
                sendError(409, "Turn on Cantrip Home in the Mac's Cantrip settings first.", on: connection)
                return true
            }
            guard let session = snap.sessionsByID[ChatSession.cantripHomeID] else { return false }
            serveMVCCSession(session, request: request, recentExchanges: recentExchanges, on: connection)
            return true

        case "/api/v1/home/events":
            guard !snap.listingMetadataJSON.isEmpty else { return false }
            guard snap.cantripHomeEnabled else {
                sendError(409, "Turn on Cantrip Home in the Mac's Cantrip settings first.", on: connection)
                return true
            }
            guard let session = snap.sessionsByID[ChatSession.cantripHomeID] else { return false }
            serveMVCCSSE(session, request: request, on: connection)
            return true

        case "/api/v1/home/familiar":
            guard !snap.listingMetadataJSON.isEmpty else { return false }
            guard snap.cantripHomeEnabled else {
                sendError(409, "Turn on Cantrip Home in the Mac's Cantrip settings first.", on: connection)
                return true
            }
            guard let session = snap.sessionsByID[ChatSession.familiarID] else { return false }
            serveMVCCSession(session, request: request, recentExchanges: recentExchanges, on: connection)
            return true

        case "/api/v1/home/familiar/events":
            guard !snap.listingMetadataJSON.isEmpty else { return false }
            guard snap.cantripHomeEnabled else {
                sendError(409, "Turn on Cantrip Home in the Mac's Cantrip settings first.", on: connection)
                return true
            }
            guard let session = snap.sessionsByID[ChatSession.familiarID] else { return false }
            serveMVCCSSE(session, request: request, on: connection)
            return true

        case "/api/v1/home/tasks":
            guard !snap.listingMetadataJSON.isEmpty else { return false }
            guard snap.cantripHomeEnabled else {
                sendError(409, "Turn on Cantrip Home in the Mac's Cantrip settings first.", on: connection)
                return true
            }
            // Check off-main UserDefaults consolidation state so warning transitions are reflected immediately.
            let liveWarning = snap.homeTasksStorageError
                ?? ConsolidationState.load(from: .standard).warning(memoryEnabled: snap.memoryEnabled)
            if liveWarning != snap.homeTasksWarning {
                return false
            }
            let separate = request.query("liveCards") == "separate"
            let revision = separate ? snap.homeTasksRevision : snap.homeTasksRevisionWithLiveCards
            // Trigger live card refresh check asynchronously without ever blocking this read.
            Task { @MainActor in LiveCards.shared.check(CantripHomeStore.shared.liveRunCards()) }
            if liveWarning == nil, request.query("revision") == revision {
                sendJSON(["unchanged": true, "revision": revision], on: connection)
                return true
            }
            guard let body = separate ? snap.homeTasksSeparateJSON : snap.homeTasksFullJSON else { return false }
            connection.trace.enter(.handler)
            send(status: 200, contentType: "application/json; charset=utf-8", body: body, on: connection)
            return true

        default:
            break
        }

        // `/api/v1/sessions/<id>[/events | /messages/<msgID>[/reasoning | /steps/<stepID>]]`
        guard path.hasPrefix("/api/v1/sessions/") else { return false }
        let tail = String(path.dropFirst("/api/v1/sessions/".count))
        let parts = tail.split(separator: "/", omittingEmptySubsequences: true)
        guard let rawID = parts.first, let id = UUID(uuidString: String(rawID)) else { return false }

        // Only intercept the exact read subpaths covered by MVCC.
        let isSessionDetail = parts.count == 1
        let isEvents = parts.count == 2 && parts[1] == "events"
        let isMessage = parts.count == 3 && parts[1] == "messages"
        let isReasoning = parts.count == 4 && parts[1] == "messages" && parts[3] == "reasoning"
        let isStep = parts.count == 5 && parts[1] == "messages" && parts[3] == "steps"
        guard isSessionDetail || isEvents || isMessage || isReasoning || isStep else { return false }

        if mvccHub.isRevoked(id) {
            sendError(404, "session not found", on: connection)
            return true
        }
        // Private Local transcripts are never cached in or served from MVCC snapshots.
        if id == ChatSession.privateLocalID {
            return false
        }
        guard let session = snap.sessionsByID[id] else {
            // Fall back to @MainActor for archived child assets or not-yet-published sessions.
            return false
        }
        guard !session.isLocalPrivate && session.id != ChatSession.privateLocalID else {
            return false
        }
        if session.isReservedHome && !snap.cantripHomeEnabled {
            sendError(404, "session not found", on: connection)
            return true
        }

        if isEvents {
            serveMVCCSSE(session, request: request, on: connection)
            return true
        }
        if isSessionDetail {
            serveMVCCSession(session, request: request, recentExchanges: recentExchanges, on: connection)
            return true
        }
        guard let messageID = UUID(uuidString: String(parts[2])),
              let msgIndex = session.messages.firstIndex(where: { $0.id == messageID }) else {
            sendError(404, "message no longer available", on: connection)
            return true
        }
        let message = session.messages[msgIndex]
        connection.trace.enter(.handler)
        if isReasoning {
            let afterStep = request.query("afterStep").flatMap(Int.init)
            sendEncoded(on: connection, pool: detailWorkPool) {
                try JSONSerialization.data(
                    withJSONObject: RemoteHistory.reasoning(message, afterStep: afterStep),
                    options: [.sortedKeys]
                )
            }
            return true
        }
        if isStep {
            let stepID = String(parts[4])
            guard let activity = message.activities.first(where: { $0.id == stepID }) else {
                sendError(404, "step no longer available", on: connection)
                return true
            }
            sendEncoded(on: connection, pool: detailWorkPool) {
                try JSONSerialization.data(withJSONObject: ["step": RemoteHistory.step(activity)], options: [.sortedKeys])
            }
            return true
        }
        // Full single message
        let sessionID = session.id
        let live = session.liveReplyID
        let home = session.homeReplyView
        let messages = session.messages
        sendEncoded(on: connection, pool: detailWorkPool) {
            let tags = ThreadTags.tags(in: messages, range: msgIndex..<(msgIndex + 1), sessionID: sessionID)
            let obj = self.messageSnapshot(
                message, sessionID: sessionID, liveReplyID: live,
                home: home, thread: tags[messageID]
            )
            return try JSONSerialization.data(withJSONObject: ["message": obj], options: [.sortedKeys])
        }
        return true
    }

    private func serveMVCCSSE(
        _ session: RemoteMVCCSessionState,
        request: HTTPRequest,
        on connection: RemoteRequestConnection
    ) {
        guard !session.isLocalPrivate else {
            sendError(404, "session not found", on: connection)
            return
        }
        connection.trace.enter(.handler)
        let lastEventID = (request.headers["last-event-id"]
            ?? request.query("afterSeq")
            ?? request.query("lastEventID")).flatMap(UInt64.init)
        let currentSeq = max(session.latestSeq, StateStore.shared.latestSeq(for: session.id))
        var initialStatus: [String: Any] = [
            "sessionID": session.id.uuidString,
            "isStreaming": session.isStreaming,
            "queuedCount": session.queued.count,
            "latestSeq": currentSeq,
        ]
        if let status = session.statusText, !status.isEmpty {
            initialStatus["status"] = status
        }
        if !session.historyRevision.isEmpty {
            initialStatus["historyRevision"] = session.historyRevision
        }
        if let lastMsg = session.messages.last {
            initialStatus["latestMessageID"] = lastMsg.id.uuidString
            initialStatus["latestTextLength"] = lastMsg.text.count
        }
        guard let socket = connection.detachForSSE() else { return }
        var initialBroadcasts: [(event: String, payloadJSON: Data)] = []
        if let snap = mvccHub.currentSnapshot() {
            if let statusJSON = snap.sessionsStatusJSON {
                initialBroadcasts.append((event: "sessionsStatus", payloadJSON: statusJSON))
            }
            if snap.cantripHomeEnabled, let homeRevJSON = snap.homeRevisionsJSON {
                initialBroadcasts.append((event: "homeRevisions", payloadJSON: homeRevJSON))
            }
        }
        let admitted = sseBroker.subscribe(
            sessionID: session.id,
            connection: socket,
            requestID: connection.trace.id,
            lastEventID: lastEventID,
            initialStatus: initialStatus,
            initialBroadcasts: initialBroadcasts
        )
        if !admitted {
            let errBody = Data(#"{"error":"Too many active event streams; fall back to polling."}"#.utf8)
            let head = "HTTP/1.1 503 Service Unavailable\r\n"
                + "Content-Type: application/json; charset=utf-8\r\n"
                + "Content-Length: \(errBody.count)\r\n"
                + "Retry-After: 5\r\n"
                + "Connection: close\r\n\r\n"
            var reply = Data(head.utf8)
            reply.append(errBody)
            socket.send(content: reply, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                socket.cancel()
            })
        }
    }

    private func serveMVCCSession(
        _ session: RemoteMVCCSessionState,
        request: HTTPRequest,
        recentExchanges: Int?,
        on connection: RemoteRequestConnection
    ) {
        guard !session.isLocalPrivate && session.id != ChatSession.privateLocalID else {
            sendError(404, "session not found", on: connection)
            return
        }
        connection.trace.enter(.handler)
        if session.isMuseTab {
            Task { @MainActor in MuseTab.shared.viewed() }
        }
        let sessionID = session.id
        let summaries = connection.trace.usesStepSummaries
        let reasoningSummaries = connection.trace.usesReasoningSummaries

        if !connection.trace.usesPagedHistory {
            // Legacy full-history snapshot completely off @MainActor.
            sendEncoded(on: connection, pool: detailWorkPool) {
                var result = (try JSONSerialization.jsonObject(with: session.summaryJSON) as? [String: Any]) ?? [:]
                let plans: [UUID: [String: Any]] = session.queuePlanJSON.compactMapValues {
                    try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
                }
                result["queued"] = session.queued.map {
                    Self.queuedPromptSnapshot($0, sessionID: sessionID, plan: plans[$0.id],
                                              meta: session.queuedMeta[$0.id], includeEmptyImages: false)
                }
                let tags = ThreadTags.tags(in: session.messages, range: session.messages.indices, sessionID: sessionID)
                result["messages"] = session.messages.map {
                    self.messageSnapshot($0, sessionID: sessionID, liveReplyID: session.liveReplyID,
                                         home: session.homeReplyView, thread: tags[$0.id],
                                         stepSummaries: summaries, reasoningSummaries: reasoningSummaries)
                }
                result["threadReplies"] = ThreadTags.replyCountsObject(in: session.messages, sessionID: sessionID)
                return try JSONSerialization.data(withJSONObject: ["session": result], options: [.sortedKeys])
            }
            return
        }

        // Paged / incremental history read completely off @MainActor.
        let beforeParam = request.query("before")
        if beforeParam == nil, request.query("revision") == session.historyRevision {
            sendJSON(["unchanged": true], on: connection)
            return
        }
        var end = session.messages.endIndex
        if let before = beforeParam {
            guard let cursor = UUID(uuidString: before),
                  let index = session.messages.firstIndex(where: { $0.id == cursor }) else {
                sendError(409, "History changed. Refresh the conversation before loading older messages.", on: connection)
                return
            }
            end = index
        }
        let pageEnd = end
        let effectiveRecentExchanges = beforeParam == nil ? recentExchanges : nil
        let afterMessageID = beforeParam == nil ? request.query("afterMessageID").flatMap(UUID.init(uuidString:)) : nil
        let afterSeq = beforeParam == nil ? request.query("afterSeq").flatMap(UInt64.init) : nil

        sendEncoded(on: connection, pool: detailWorkPool) {
            var result = (try JSONSerialization.jsonObject(with: session.summaryJSON) as? [String: Any]) ?? [:]
            let messages = session.messages
            let end = pageEnd
            let live = session.liveReplyID
            let currentSeq = session.isLocalPrivate ? 0 : max(session.latestSeq, StateStore.shared.latestSeq(for: sessionID))
            result["latestSeq"] = currentSeq

            var exchangeStart: Int?
            if var remaining = effectiveRecentExchanges {
                for index in messages[..<end].indices.reversed() where messages[index].role == .user {
                    exchangeStart = index
                    remaining -= 1
                    if remaining == 0 { break }
                }
            }
            var fallbackStart = exchangeStart ?? max(0, end - RemoteHistory.pageSize)
            if fallbackStart < end, messages[fallbackStart].role != .user,
               let prompt = messages[..<fallbackStart].lastIndex(where: { $0.role == .user }) {
                fallbackStart = prompt
            }

            let plans: [UUID: [String: Any]] = session.queuePlanJSON.compactMapValues {
                try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
            }
            let queuedSnapshot = session.queued.map { prompt -> [String: Any] in
                Self.queuedPromptSnapshot(prompt, sessionID: sessionID, plan: plans[prompt.id],
                                          meta: session.queuedMeta[prompt.id], includeEmptyImages: true)
            }
            let historyStartID = messages.first?.id.uuidString ?? "empty"
            let replyCounts = ThreadTags.replyCountsObject(in: messages, sessionID: sessionID)
            result["threadReplies"] = replyCounts

            // 1. Optional `?afterSeq=` delta sync via SQLite WAL reader.
            if let afterSeq, end == messages.endIndex, !session.isLocalPrivate, afterSeq <= currentSeq {
                let maxEvents = 256
                let stored = (try? StateStore.shared.sessionEvents(
                    sessionID: sessionID, afterSeq: afterSeq, limit: maxEvents
                )) ?? []
                let hasReset = stored.contains { $0.kind == "conversation_reset" || $0.kind == "sse_message_deleted" }
                if stored.count < maxEvents && !hasReset {
                    let eventObjects: [[String: Any]] = stored.map { ev in
                        var obj: [String: Any] = [
                            "seq": ev.seq,
                            "kind": ev.kind,
                            "timestamp": ev.timestamp.timeIntervalSince1970,
                        ]
                        if let mid = ev.messageID { obj["messageID"] = mid.uuidString }
                        if let sseEvent = ev.sseEvent { obj["sseEvent"] = sseEvent }
                        return obj
                    }
                    let deltaStart: Int
                    if afterSeq == currentSeq {
                        deltaStart = end
                    } else {
                        var touched = Set(stored.compactMap(\.messageID))
                        if let live { touched.insert(live) }
                        deltaStart = messages[..<end].firstIndex { touched.contains($0.id) } ?? end
                    }
                    if end - deltaStart <= RemoteHistory.pageSize {
                        let tags = ThreadTags.tags(in: messages, range: deltaStart..<end, sessionID: sessionID)
                        let deltaMessages = messages[deltaStart..<end].map {
                            self.messageSnapshot($0, sessionID: sessionID, liveReplyID: live,
                                                 home: session.homeReplyView, thread: tags[$0.id],
                                                 stepSummaries: summaries, reasoningSummaries: reasoningSummaries)
                        }
                        let deltaBytes = try deltaMessages.reduce(0) {
                            try $0 + JSONSerialization.data(withJSONObject: $1).count
                        }
                        if deltaMessages.count <= 1 || deltaBytes <= RemoteHistory.recentPageBytes {
                            result["messages"] = deltaMessages
                            result["isDelta"] = true
                            result["afterSeq"] = afterSeq
                            result["latestSeq"] = currentSeq
                            result["events"] = eventObjects
                            if deltaStart < end {
                                result["deltaAnchorID"] = messages[deltaStart].id.uuidString
                            } else if let last = messages.last {
                                result["deltaAnchorID"] = last.id.uuidString
                            }
                            result["historyStartID"] = historyStartID
                            result["hasOlderMessages"] = deltaStart > 0
                            if deltaStart > 0 {
                                result["previousMessageID"] = messages[deltaStart - 1].id.uuidString
                            }
                            result["queued"] = queuedSnapshot
                            return try JSONSerialization.data(withJSONObject: ["session": result], options: [.sortedKeys])
                        }
                    }
                }
            }

            // 2. Optional `?afterMessageID=` backward-compatible delta anchor.
            if let afterMessageID, end == messages.endIndex,
               let anchorIndex = messages[..<end].lastIndex(where: { $0.id == afterMessageID }) {
                var deltaStart = anchorIndex
                if let live, let liveIdx = messages[..<end].lastIndex(where: { $0.id == live }), liveIdx < deltaStart {
                    deltaStart = liveIdx
                }
                if end - deltaStart <= RemoteHistory.pageSize {
                    let tags = ThreadTags.tags(in: messages, range: deltaStart..<end, sessionID: sessionID)
                    let deltaMessages = messages[deltaStart..<end].map {
                        self.messageSnapshot($0, sessionID: sessionID, liveReplyID: live,
                                             home: session.homeReplyView, thread: tags[$0.id],
                                             stepSummaries: summaries, reasoningSummaries: reasoningSummaries)
                    }
                    let deltaBytes = try deltaMessages.reduce(0) {
                        try $0 + JSONSerialization.data(withJSONObject: $1).count
                    }
                    if deltaMessages.count == 1 || deltaBytes <= RemoteHistory.recentPageBytes {
                        result["messages"] = deltaMessages
                        result["isDelta"] = true
                        result["deltaAnchorID"] = afterMessageID.uuidString
                        result["historyStartID"] = historyStartID
                        result["hasOlderMessages"] = deltaStart > 0
                        if deltaStart > 0 {
                            result["previousMessageID"] = messages[deltaStart - 1].id.uuidString
                        }
                        result["queued"] = queuedSnapshot
                        return try JSONSerialization.data(withJSONObject: ["session": result], options: [.sortedKeys])
                    }
                }
            }

            // 3. Normal recent or `?before=` page.
            let fallbackCandidates = Array(messages[fallbackStart..<end])
            let tags = ThreadTags.tags(in: messages, range: fallbackStart..<end, sessionID: sessionID)
            var encodedMessages: [[String: Any]] = []
            if exchangeStart != nil {
                encodedMessages = fallbackCandidates.map {
                    self.messageSnapshot($0, sessionID: sessionID, liveReplyID: live,
                                         home: session.homeReplyView, thread: tags[$0.id],
                                         stepSummaries: summaries, reasoningSummaries: reasoningSummaries)
                }
                let sizes = try encodedMessages.map { try JSONSerialization.data(withJSONObject: $0).count }
                var total = sizes.reduce(0, +)
                var start = 0
                for prompt in fallbackCandidates.indices.dropFirst() where fallbackCandidates[prompt].role == .user {
                    guard total > RemoteHistory.recentPageBytes else { break }
                    total -= sizes[start..<prompt].reduce(0, +)
                    start = prompt
                }
                encodedMessages.removeFirst(start)
            } else {
                var bytes = 0
                for candidate in fallbackCandidates.suffix(RemoteHistory.pageSize).reversed() {
                    let msg = self.messageSnapshot(candidate, sessionID: sessionID, liveReplyID: live,
                                                   home: session.homeReplyView, thread: tags[candidate.id],
                                                   stepSummaries: summaries, reasoningSummaries: reasoningSummaries)
                    let size = try JSONSerialization.data(withJSONObject: msg).count
                    if !encodedMessages.isEmpty, bytes + size > RemoteHistory.pageBytes { break }
                    encodedMessages.insert(msg, at: 0)
                    bytes += size
                    if bytes >= RemoteHistory.pageBytes { break }
                }
                let start = fallbackCandidates.count - encodedMessages.count
                if start < fallbackCandidates.count, fallbackCandidates[start].role != .user,
                   let prompt = fallbackCandidates[..<start].lastIndex(where: { $0.role == .user }) {
                    encodedMessages = fallbackCandidates[prompt..<start].map {
                        self.messageSnapshot($0, sessionID: sessionID, liveReplyID: live,
                                             home: session.homeReplyView, thread: tags[$0.id],
                                             stepSummaries: summaries, reasoningSummaries: reasoningSummaries)
                    } + encodedMessages
                }
            }
            result["messages"] = encodedMessages
            result["historyStartID"] = historyStartID
            let pageStart = end - encodedMessages.count
            result["hasOlderMessages"] = pageStart > 0
            if pageStart > 0 {
                result["previousMessageID"] = messages[pageStart - 1].id.uuidString
            }
            result["queued"] = queuedSnapshot
            return try JSONSerialization.data(withJSONObject: ["session": result], options: [.sortedKeys])
        }
    }
}
