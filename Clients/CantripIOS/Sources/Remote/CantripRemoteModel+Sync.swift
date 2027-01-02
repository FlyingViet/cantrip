import CryptoKit
import Foundation
import UserNotifications
import Network
import Security
import Combine
#if canImport(UIKit)
import UIKit
#endif

@MainActor
extension CantripRemoteModel {
    /// Requests a transcript refresh immediately, or queues exactly one follow-up refresh if
    /// another refresh or queued-message mutation is currently in flight (so SSE `turnComplete`
    /// and `messageUpdated` reconciliation is never silently dropped).
    func requestRefresh() {
        guard appIsActive, isConfigured else { return }
        if isRefreshing || isMutating {
            pendingRefreshAfterBusy = true
            return
        }
        Task { [weak self] in await self?.refresh() }
    }

    func refresh() async {
        guard appIsActive, isConfigured, !isRefreshing, !isMutating else { return }
        isRefreshing = true
        defer {
            isRefreshing = false
            if pendingRefreshAfterBusy && !isMutating && appIsActive && isConfigured {
                pendingRefreshAfterBusy = false
                Task { [weak self] in await self?.refresh() }
            }
        }

        let requestedID = selectedSessionID
        let revision = mutationRevision
        let selection = selectionRevision
        do {
            let generation = configurationGeneration
            let inHand = listingInHand
            let fetched = try await performAuthenticated(allowFallback: true) { api in
                try await api.sessionListing(holding: inHand?.etag)
            }
            guard generation == configurationGeneration else { throw CancellationError() }
            let listing: CantripSessionsResponse
            // The Mac's list is the one decoded last time, and nothing wrote `sessions` since it
            // was brought to that list: the two are still equal, with nothing to compare.
            var listIsCurrent = false
            switch fetched {
            case .unchanged:
                guard let inHand else { throw CantripRemoteError.invalidResponse }
                listing = inHand.listing
                listIsCurrent = inHand.comparedAt == sessionsWrites
            case .listing(var fresh, let etag):
                if fresh.sessions.contains(where: { $0.messages != nil }) {
                    fresh.sessions = fresh.sessions.map(\.listingSummary)
                }
                if fresh.home?.messages != nil {
                    fresh.home = fresh.home?.listingSummary
                }
                if fresh.familiar?.messages != nil {
                    fresh.familiar = fresh.familiar?.listingSummary
                }
                if let agents = fresh.agentSessions, agents.values.contains(where: { $0.messages != nil }) {
                    fresh.agentSessions = agents.mapValues(\.listingSummary)
                }
                listing = fresh
                listingInHand = etag.map { ($0, fresh, nil) }
            }
            let listed = listing.sessions
            guard revision == mutationRevision else { return }
            // A poll that finds nothing new publishes nothing: every change redraws the open
            // conversation, and redrawing it every few seconds makes scrolling stutter.
            if !listIsCurrent {
                listComparisons += 1
                if sessions != listed { sessions = listed }
                listingInHand?.comparedAt = sessionsWrites
            }
            confirmSaved(CantripSavedCopy.Part.sessions)
            if homeSummary != listing.home { homeSummary = listing.home }
            if familiarSummary != listing.familiar { familiarSummary = listing.familiar }
            observeHostHomeRevisions(listing.homeRevisions)
            if let listedAgentSessions = listing.agentSessions {
                if agentSessions != listedAgentSessions { agentSessions = listedAgentSessions }
            }
            if listing.supportsSpecialistAgents == true {
                if !supportsSpecialistAgents { supportsSpecialistAgents = true }
                let revChanged = (listing.agentsRevision != nil && listing.agentsRevision != agentsRevision)
                    || (listing.rulesRevision != nil && listing.rulesRevision != rulesRevision)
                    || (agentsRevision == nil && rulesRevision == nil)
                if revChanged {
                    Task { [weak self] in await self?.refreshAgentsAndRules(silent: true) }
                }
            }
            let sections = listing.sections ?? []
            if tabSections != sections { tabSections = sections }
            if supportsTabSections != (listing.supportsTabSections == true) {
                supportsTabSections = listing.supportsTabSections == true
            }
            if clusterDevices != listing.devices ?? [] { clusterDevices = listing.devices ?? [] }
            clusterFollower?.enrollIfOffered(listing.clusterClients == true)
            if agentWindowCount != listing.agentWindows ?? 0 { agentWindowCount = listing.agentWindows ?? 0 }
            if settingsRevision != listing.settingsRevision { settingsRevision = listing.settingsRevision }
            privateMascot.update(revision: listing.privateMascotRevision, hostError: listing.privateMascotError) { [weak self] revision in
                guard let self else { throw CancellationError() }
                // About 1.3 MB: on a slow link it would share the connection with what the screen
                // is waiting for, so it starts once those reads are done, and never through the
                // polling gate: holding it for the whole download froze the tab list and every tab
                // read queued behind it (a minute or more at 150 kbps).
                try await self.screenReadsSettled()
                return try await self.performHistoryRead { api in
                    try await api.privateMascot(revision: revision)
                }
            }
            hostMascot.observe(profile: listing.mascotProfile, catalogRevision: listing.mascotCatalogRevision)
            if errorMessage != nil { errorMessage = nil }
            syncLiveStatusPairing()
            liveStatus?.refreshIfDue(anyStreaming: listed.contains { $0.isStreaming }
                                    || selectedSession?.isStreaming == true)
            var publicIDs = Set(listed.map(\.id))
            publicIDs.formUnion(agentSessions.keys)
            if let selectedAgentID { publicIDs.insert(selectedAgentID) }
            if (isHomeSelected || isFamiliarSelected), let selectedSessionID { publicIDs.insert(selectedSessionID) }
            // Home and Familiar are never listed, but their last copies show at once when reopened.
            if let homeID = homeSummary?.id { publicIDs.insert(homeID) }
            if let familiarID = familiarSummary?.id { publicIDs.insert(familiarID) }
            if isFamiliarSelected { publicIDs.insert(CantripFamiliarIdentity.sessionID) }
            if !isHomeSelected && !isFamiliarSelected, let unlistedSessionID, unlistedSessionID == selectedSessionID {
                publicIDs.insert(unlistedSessionID)
            }
            detailCache = detailCache.filter { publicIDs.contains($0.key) }
            dropSavedTabs(keeping: publicIDs)
            cacheOrder.removeAll { !publicIDs.contains($0) }
            expandedHistory.formIntersection(publicIDs)
            if olderHistoryFailures.keys.contains(where: { !publicIDs.contains($0) }) {
                olderHistoryFailures = olderHistoryFailures.filter { publicIDs.contains($0.key) }
            }
            guard selection == selectionRevision else { return }
            if isFamiliarSelected,
               requestedID == nil || selectedSession?.isFamiliar != true {
                if selectingSessionID != CantripFamiliarIdentity.sessionID {
                    await selectFamiliar()
                }
                recoverTailscale()
                return
            }
            if isHomeSelected,
               requestedID == nil || selectedSession?.isCantripHome != true {
                if homeLoadsInFlight == 0 {
                    await selectHome()
                }
                recoverTailscale()
                return
            }
            let chosenID = (isHomeSelected || isFamiliarSelected) ? requestedID : requestedID.flatMap { id in
                listed.contains(where: { $0.id == id }) || id == unlistedSessionID ? id : nil
            } ?? listed.first?.id
            if selectedSessionID != chosenID { selectedSessionID = chosenID }
            if !isHomeSelected && !isFamiliarSelected { regularSelectedSessionID = chosenID }
            if selectedSession?.id != chosenID {
                if let chosenID { takeSavedTab(chosenID) }
                selectedSession = chosenID.flatMap { detailCache[$0] }
                transcriptRevision += 1
            }
            if let chosenID,
               selectingSessionID == chosenID
                || (isHomeSelected && homeLoadsInFlight > 0) {
                if isHomeSelected {
                    await refreshHomeData()
                } else if homeInspectorViewers > 0 {
                    await refreshInspectorData()
                }
                recoverTailscale()
                return
            }
            if let chosenID {
                let cachedRevision = selectedSession?.historyRevision
                let listedRevision: String?
                let isHomeChoice = chosenID == homeSummary?.id || chosenID == CantripHomeIdentity.sessionID
                let isFamiliarChoice = chosenID == familiarSummary?.id || chosenID == CantripFamiliarIdentity.sessionID
                if isHomeChoice {
                    listedRevision = listing.home?.historyRevision
                } else if isFamiliarChoice {
                    listedRevision = listing.familiar?.historyRevision
                } else if let agentListed = listing.agentSessions?[chosenID] {
                    listedRevision = agentListed.historyRevision
                } else {
                    listedRevision = listed.first { $0.id == chosenID }?.historyRevision
                }
                let hasUnreconciledSSE = forceFullResyncSessionIDs.contains(chosenID)
                    || !(unreconciledSSEMessageIDsBySession[chosenID]?.isEmpty ?? true)
                if let cachedRevision, cachedRevision == listedRevision, !hasUnreconciledSSE {
                    if detailError != nil { detailError = nil }
                    confirmSaved(Self.savedPart(forSession: chosenID))
                } else {
                    let effectiveRevision = hasUnreconciledSSE ? nil : cachedRevision
                    let anchorID = deltaAnchorMessageID(for: chosenID)
                    let afterSeq = deltaAfterSeq(for: chosenID)
                    let key = "\(generation):\(revision):\(selection):\(chosenID):\(hasUnreconciledSSE ? "sse" : (cachedRevision ?? "nil"))"
                    if detailRefreshKey != key {
                        cancelDetailRefresh()
                        detailRefreshKey = key
                        let requestID = detailRefreshID
                        detailRefreshTask = Task { [weak self] in
                            guard let self else { return }
                            defer {
                                if self.detailRefreshID == requestID {
                                    self.detailRefreshTask = nil
                                    self.detailRefreshKey = nil
                                }
                                self.finishSSEResync(for: chosenID)
                            }
                            do {
                                let detail: CantripRemoteSession?
                                if isHomeChoice {
                                    detail = try await self.performHistoryRead { api in
                                        try await api.homeSessionUpdate(revision: effectiveRevision, afterMessageID: anchorID, afterSeq: afterSeq)
                                    }
                                } else if isFamiliarChoice {
                                    detail = try await self.performHistoryRead { api in
                                        try await api.familiarSessionUpdate(revision: effectiveRevision, afterMessageID: anchorID, afterSeq: afterSeq)
                                    }
                                } else {
                                    detail = try await self.performHistoryRead { api in
                                        try await api.sessionUpdate(id: chosenID, revision: effectiveRevision, afterMessageID: anchorID, afterSeq: afterSeq)
                                    }
                                }
                                guard !Task.isCancelled, generation == self.configurationGeneration,
                                      revision == self.mutationRevision, selection == self.selectionRevision,
                                      self.selectedSessionID == chosenID else { return }
                                if let detail {
                                    // Pre-parse newly finalized large assistant Markdown off the main thread
                                    // before committing to UI so turn-complete card/text reconciliation
                                    // hits CantripRichText's cache with zero main-thread hitch.
                                    if !detail.isStreaming,
                                       detail.isLocalPrivate != true,
                                       !CantripPrivateLocalIdentity.isPrivateLocal(chosenID),
                                       let latestAssistant = detail.transcript.last(where: {
                                           $0.role == "assistant"
                                               && $0.text.utf8.count >= CantripRichText.asyncParseThresholdBytes
                                       }),
                                       CantripRichText.cachedAttributed(
                                           latestAssistant.text,
                                           style: CantripRichText.Style(size: CantripRichText.currentBodyPointSize),
                                           isDark: CantripRichText.currentAppearanceIsDark,
                                           messageID: latestAssistant.id
                                       ) == nil {
                                        await CantripRichText.prepareMessage(
                                            latestAssistant.text,
                                            messageID: latestAssistant.id,
                                            style: CantripRichText.Style(size: CantripRichText.currentBodyPointSize),
                                            tableStyle: CantripRichText.Style(size: CantripRichText.currentTablePointSize),
                                            isDark: CantripRichText.currentAppearanceIsDark
                                        )
                                        guard !Task.isCancelled, generation == self.configurationGeneration,
                                              revision == self.mutationRevision, selection == self.selectionRevision,
                                              self.selectedSessionID == chosenID else { return }
                                    }
                                    self.clearPostAckSyncFailures(forSession: chosenID)
                                    self.apply(detail)
                                }
                                self.confirmSaved(Self.savedPart(forSession: chosenID))
                                if self.detailError != nil { self.detailError = nil }
                            } catch is CancellationError {
                                return
                            } catch {
                                guard self.detailRefreshID == requestID,
                                      generation == self.configurationGeneration,
                                      revision == self.mutationRevision, selection == self.selectionRevision,
                                      self.selectedSessionID == chosenID else { return }
                                self.recordPostAckSyncFailure(forSession: chosenID, error: error)
                                if case CantripRemoteError.http(404, _) = error, chosenID == self.unlistedSessionID {
                                    // A finished background run's session is gone; its report is in Home.
                                    self.unlistedSessionID = nil
                                    self.detailError = "This background run has finished. Its report is in Home's Background list."
                                    return
                                }
                                if self.shouldAbsorbTransientFailure(error, detailOnly: true) { return }
                                self.detailError = "Could not update this conversation. \(error.localizedDescription)"
                                self.handleReadFailure(error, detailOnly: true)
                            }
                        }
                    }
                }
            } else {
                cancelDetailRefresh()
                if detailError != nil { detailError = nil }
            }
            if isHomeSelected {
                await refreshHomeData()
            } else if homeInspectorViewers > 0 {
                await refreshInspectorData()
            }
            recoverTailscale()
        } catch is CancellationError {
            return
        } catch {
            guard revision == mutationRevision, selection == selectionRevision else { return }
            if let chosenID = requestedID ?? selectedSessionID {
                recordPostAckSyncFailure(forSession: chosenID, error: error)
            }
            if shouldAbsorbTransientFailure(error, detailOnly: false) { return }
            errorMessage = error.localizedDescription
            handleReadFailure(error, detailOnly: false)
        }
    }

    func cancelDetailRefresh() {
        detailRefreshTask?.cancel()
        detailRefreshTask = nil
        detailRefreshKey = nil
        detailRefreshID = UUID()
    }

    func performAuthenticated<T>(
        allowFallback: Bool,
        _ operation: @escaping (CantripRemoteAPI) async throws -> T
    ) async throws -> T {
        guard let token else {
            throw missingTokenError
        }
        let generation = configurationGeneration
        let result = try await requestGate.withLock {
            try await self.performRouted(
                generation: generation, token: token,
                allowFallback: allowFallback, operation: operation
            )
        }
        try Task.checkCancellation()
        guard generation == configurationGeneration else { throw CancellationError() }
        activeTransport = router.preferred
        markAuthenticatedSuccess()
        return result
    }

    func performRouted<T>(
        generation: Int,
        token: String,
        allowFallback: Bool,
        operation: (CantripRemoteAPI) async throws -> T
    ) async throws -> T {
        guard generation == configurationGeneration else { throw CancellationError() }
        return try await followingLeader(repeats: allowFallback) {
            let profile = self.networkMonitor.currentProfile
            let access = self.scopedAccessToken
            return try await self.router.perform(readOnly: allowFallback) { transport in
                let api = CantripRemoteAPI(transport: transport, token: token, urlSession: self.urlSession,
                                           savedCopy: self.savedCopyUse, networkProfile: profile,
                                           accessToken: access)
                return try await operation(api)
            }
        }
    }

    /// Ordered failover priority: Home LAN/Bonjour -> Primary Remote (e.g., Tailscale) ->
    /// Direct TLS-PSK address -> Fallback Remote (e.g., Cloudflare Tunnel HTTPS).
    /// After a takeover, the routes to the device that coordinates now.
    func updateRoutes() {
        router.available = clusterFollower?.routes ?? pairedRoutes
    }

    /// The routes to the device this app paired with.
    var pairedRoutes: [CantripTransport] {
        let discovered = tailscaleOnly ? [] : lanEndpoints.filter { $0 != directEndpoint }
        return discovered.map(CantripTransport.lan)
            + (baseURL.map { [.remote($0)] } ?? [])
            + (directEndpoint.map { [.lan($0)] } ?? [])
            + (fallbackBaseURL.map { [.fallbackRemote($0)] } ?? [])
    }

    /// Calm background `/health` probe of higher-priority routes (Home LAN / Primary Remote) while
    /// riding on Fallback Remote or Direct, automatically promoting back after 2 healthy probes.
    func recoverTailscale() {
        guard appIsActive, let token, router.available.count >= 2 else { return }
        let profile = networkMonitor.currentProfile
        let access = scopedAccessToken
        router.recoverHigherPriorityRoute { [urlSession] transport in
            try await CantripRemoteAPI(
                transport: transport, token: token, urlSession: urlSession,
                networkProfile: profile, accessToken: access
            ).probeRouteHealth()
        }
    }

    /// Anchor message UUID for `?afterMessageID=` live delta polls: uses the earliest unreconciled
    /// SSE-mutated message in `detailCache[sessionID]` (so a queued message starting immediately
    /// never strands an earlier turn's raw protocol/card JSON), else the last valid UUID message.
    func deltaAnchorMessageID(for sessionID: String) -> String? {
        guard !showsSavedCopy,
              !forceFullResyncSessionIDs.contains(sessionID),
              let cached = detailCache[sessionID],
              cached.supportsPagedHistory == true else {
            return nil
        }
        if let pending = unreconciledSSEMessageIDsBySession[sessionID], !pending.isEmpty,
           let earliest = cached.transcript.first(where: { pending.contains($0.id) && UUID(uuidString: $0.id) != nil }) {
            return earliest.id
        }
        guard let lastID = cached.transcript.last?.id,
              UUID(uuidString: lastID) != nil else {
            return nil
        }
        return lastID
    }

    /// Unified durable sequence cursor for `?afterSeq=` delta polls when the host advertises
    /// `supportsSeqSync == true` and we hold a live-synced transcript.
    func deltaAfterSeq(for sessionID: String) -> UInt64? {
        guard !showsSavedCopy,
              !forceFullResyncSessionIDs.contains(sessionID),
              let cached = detailCache[sessionID],
              cached.supportsSeqSync == true,
              let seq = cached.latestSeq,
              !cached.transcript.isEmpty else {
            return nil
        }
        return seq
    }

    func apply(_ incoming: CantripRemoteSession, mergeHistory: Bool = true) {
        let incomingWasDelta = incoming.isDelta == true
        var session = incoming
        session.isDelta = nil
        session.deltaAnchorID = nil
        session.afterSeq = nil
        let previous = detailCache[session.id]

        // Out-of-order stale HTTP response guard: if a slower earlier HTTP response finishes after
        // a newer snapshot (strictly lower `latestSeq` on the same transcript history with no new
        // message IDs, no longer tail text, no newly attached cards/delegations/checkpoints, and no
        // stripped protocol/card fences), drop it instead of rolling the chat backward.
        let pendingSSE = unreconciledSSEMessageIDsBySession[session.id] ?? []
        if mergeHistory, let previous, !previous.transcript.isEmpty,
           previous.historyStartID == session.historyStartID,
           previous.deletedMessageIDs == session.deletedMessageIDs,
           let prevSeq = previous.latestSeq, let nextSeq = session.latestSeq,
           prevSeq > 0, nextSeq > 0, nextSeq < prevSeq {
            let prevByID = Dictionary(previous.transcript.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
            let introducesNewerContent = session.transcript.contains { msg in
                guard let old = prevByID[msg.id] else { return true }
                if msg.text.count > old.text.count || msg.activities.count > old.activities.count {
                    return true
                }
                if Self.messageCarriesFinalizedEnrichment(incoming: msg, over: old) {
                    return true
                }
                if pendingSSE.contains(msg.id) && msg.text != old.text {
                    return true
                }
                return false
            }
            if !introducesNewerContent {
                return
            }
        }

        let startChanged = previous != nil && previous?.historyStartID != session.historyStartID
        if startChanged {
            olderHistoryFailures.removeValue(forKey: session.id)
        }
        var stitched = false
        if mergeHistory, let previous, let newStart = session.historyStartID, !previous.transcript.isEmpty {
            var prior = previous.transcript
            var priorHasOlder = previous.hasOlderMessages
            var canMerge = !startChanged
            if startChanged && newStart != "empty" {
                if let trimIdx = prior.firstIndex(where: { $0.id == newStart }) {
                    prior = Array(prior[trimIdx...])
                    priorHasOlder = false
                    canMerge = true
                } else if let prevID = session.previousMessageID,
                          prior.contains(where: { $0.id == prevID }) {
                    canMerge = true
                } else if let anchorID = incoming.deltaAnchorID,
                          prior.contains(where: { $0.id == anchorID }) {
                    canMerge = true
                }
            }
            if canMerge {
                let cut: Int? = {
                    if let first = session.transcript.first?.id,
                       let overlap = prior.firstIndex(where: { $0.id == first }) {
                        return overlap
                    }
                    // Only treat `deltaAnchorID` as the first replaced index when `session.transcript`
                    // actually carries replacement messages; on empty caught-up deltas, `previousMessageID`
                    // (or `deltaAnchorID` from an older host) names the last KEPT message (`anchor + 1`).
                    if !session.transcript.isEmpty,
                       let anchorID = incoming.deltaAnchorID,
                       let anchor = prior.firstIndex(where: { $0.id == anchorID }) {
                        return anchor
                    }
                    if let prevID = session.previousMessageID,
                       let anchor = prior.lastIndex(where: { $0.id == prevID }) {
                        return anchor + 1
                    }
                    if session.transcript.isEmpty,
                       let anchorID = incoming.deltaAnchorID,
                       let anchor = prior.lastIndex(where: { $0.id == anchorID }) {
                        return anchor + 1
                    }
                    return nil
                }()
                if let cut {
                    let incomingIDs = Set(session.transcript.map(\.id))
                    let prefix = prior.prefix(cut).filter { !incomingIDs.contains($0.id) }
                    session.messages = prefix + session.transcript
                    session.hasOlderMessages = priorHasOlder
                    stitched = true
                }
            }
        }
        if incomingWasDelta && !stitched {
            // Defensive safety: if an incremental delta ever arrives without a stitchable cached
            // prefix (e.g. cache evicted concurrently or missed anchor), never replace a full
            // transcript with a partial/empty fragment AND never advance `latestSeq` past unmerged
            // messages — preserve prior messages + `latestSeq` and force a clean full resync next.
            if let previous, !previous.transcript.isEmpty {
                session.messages = previous.messages
                session.hasOlderMessages = previous.hasOlderMessages
                session.latestSeq = previous.latestSeq
            }
            session.historyRevision = nil
            forceFullResyncSessionIDs.insert(session.id)
        } else {
            forceFullResyncSessionIDs.remove(session.id)
            if var pending = unreconciledSSEMessageIDsBySession[session.id], !pending.isEmpty {
                let deliveredIDs = Set(incoming.transcript.map(\.id))
                let liveTailID = session.liveReplyID
                for delivered in deliveredIDs where delivered != liveTailID {
                    pending.remove(delivered)
                }
                // Drop IDs no longer in the transcript (e.g. pruned empty placeholders or reset).
                let currentIDs = Set(session.transcript.map(\.id))
                pending.formIntersection(currentIDs)
                if pending.isEmpty {
                    unreconciledSSEMessageIDsBySession.removeValue(forKey: session.id)
                } else {
                    unreconciledSSEMessageIDsBySession[session.id] = pending
                }
            }
        }
        // Preserve progress even across an empty delta. Accept any new text/cards in the poll.
        if mergeHistory, !startChanged, let previous, previous.isStreaming, session.isStreaming,
           previous.deletedMessageIDs == session.deletedMessageIDs,
           let liveSeq = previous.liveProgressSeq, let seq = session.latestSeq, seq < liveSeq,
           let live = previous.transcript.last(where: \.isAssistantReply),
           let idx = session.transcript.lastIndex(where: { $0.id == live.id && $0.completedAt == nil }) {
            session.messages?[idx].activities = live.activities
            session.messages?[idx].activityTimeline = live.activityTimeline
            session.messages?[idx].reasoning = live.reasoning
            session.messages?[idx].reasoningBytes = live.reasoningBytes
            session.liveProgressSeq = liveSeq
            session.status = previous.status
        }
        if startChanged && !stitched {
            expandedHistory.remove(session.id)
        }
        // A message deleted on any device leaves every page held here, including older ones.
        CantripDeleteMessage.dropDeleted(from: &session)
        // New messages in the open tab don't push its oldest visible ones out of the window:
        // the transcript would shrink above a reader who has scrolled up, moving what they read.
        let keepsShownMessages = stitched
            && session.id == selectedSessionID
            && session.transcript.count <= CantripHistoryWindow.maximumShownMessages
        if stitched, session.id == selectedSessionID, !expandedHistory.contains(session.id),
           session.supportsPagedHistory == true,
           session.transcript.count > CantripHistoryWindow.maximumShownMessages {
            var start = session.transcript.count - CantripHistoryWindow.maximumShownMessages
            if session.transcript[start].role != "user",
               let prompt = session.transcript[..<start].lastIndex(where: { $0.role == "user" }) {
                start = prompt
            }
            if start > 0 {
                session.messages = Array(session.transcript[start...])
                session.hasOlderMessages = true
            }
        } else if !expandedHistory.contains(session.id), !keepsShownMessages, session.supportsPagedHistory == true {
            let bounded = Self.historySuffix(session.transcript, groups: CantripHistoryWindow.recentExchanges)
            if bounded.count < session.transcript.count {
                session.messages = bounded
                session.hasOlderMessages = true
            }
        }
        if !expandedHistory.contains(session.id), !keepsShownMessages, session.supportsPagedHistory == true,
           session.transcript.count > 120, !session.transcript.contains(where: { $0.role == "user" }) {
            session.messages = Array(session.transcript.suffix(120))
            session.hasOlderMessages = true
        }
        session.settleBackgroundAgents()
        confirmSaved(Self.savedPart(forSession: session.id))
        detailCache[session.id] = session
        cacheOrder.removeAll { $0 == session.id }
        cacheOrder.append(session.id)
        while cacheOrder.count > Self.detailCacheLimit {
            let removed = cacheOrder.removeFirst()
            detailCache.removeValue(forKey: removed)
            expandedHistory.remove(removed)
            forceFullResyncSessionIDs.remove(removed)
            sseLastEventIDBySession.removeValue(forKey: removed)
            unreconciledSSEMessageIDsBySession.removeValue(forKey: removed)
            olderHistoryFailures.removeValue(forKey: removed)
        }
        liveStreamingText.clear()
        if selectedSession != session {
            selectedSession = session
            transcriptRevision += 1
            onTranscriptRevisionDidChange?()
        }
        updateListedSession(session)
        clearPostAckSyncFailures(forSession: session.id)
        reconcileOutbox(with: session)
        if session.id == selectedSessionID {
            if session.isLocalPrivate != true, !CantripPrivateLocalIdentity.isPrivateLocal(session.id) {
                let items = session.transcript.compactMap { msg -> (id: String, text: String)? in
                    guard msg.role == "assistant", !msg.text.isEmpty else { return nil }
                    return (id: msg.id, text: msg.text)
                }
                if !items.isEmpty {
                    CantripRichText.prewarmTranscript(
                        items,
                        style: CantripRichText.Style(size: CantripRichText.currentBodyPointSize),
                        tableStyle: CantripRichText.Style(size: CantripRichText.currentTablePointSize),
                        isDark: CantripRichText.currentAppearanceIsDark
                    )
                }
            }
            syncSSEForActiveSession()
        }
    }

    /// Returns `true` when `incoming` carries post-turn finalization data over `old` — newly
    /// attached smart cards, delegations, link previews, checkpoints, or stripped raw protocol/card
    /// JSON fences (whose removal makes finalized text legitimately SHORTER than streamed text).
    static func messageCarriesFinalizedEnrichment(
        incoming msg: CantripRemoteMessage,
        over old: CantripRemoteMessage
    ) -> Bool {
        if !(msg.cards ?? []).isEmpty && msg.cards != old.cards { return true }
        if !(msg.delegations ?? []).isEmpty && msg.delegations != old.delegations { return true }
        if msg.weatherCard != nil && msg.weatherCard != old.weatherCard { return true }
        if msg.placeCard != nil && msg.placeCard != old.placeCard { return true }
        if !(msg.linkPreviews ?? []).isEmpty && msg.linkPreviews != old.linkPreviews { return true }
        if !(msg.inlineCanvases ?? []).isEmpty && msg.inlineCanvases != old.inlineCanvases { return true }
        if msg.checkpoint != nil && msg.checkpoint != old.checkpoint { return true }
        if CantripRichText.containsHiddenProtocolFence(old.text)
            && !CantripRichText.containsHiddenProtocolFence(msg.text) {
            return true
        }
        return false
    }

    static func historySuffix(_ messages: [CantripRemoteMessage], groups: Int) -> [CantripRemoteMessage] {
        guard groups > 0 else { return [] }
        let prompts = messages.indices.filter { messages[$0].role == "user" }
        guard prompts.count > groups else { return messages }
        return Array(messages[prompts[prompts.count - groups]...])
    }

    /// Trims an expanded Cantrip transcript back to a bounded recent window while keeping clean
    /// user-prompt boundaries where possible. Never trims more than necessary and reports whether
    /// any leading messages were dropped so callers can preserve `hasOlderMessages = true`.
    static func trimmedExpandedTranscript(
        _ messages: [CantripRemoteMessage],
        preferRecentExchanges: Bool
    ) -> (messages: [CantripRemoteMessage], trimmed: Bool) {
        var result = messages
        if preferRecentExchanges {
            result = historySuffix(result, groups: CantripHistoryWindow.recentExchanges)
            if result.count > 120, !result.contains(where: { $0.role == "user" }) {
                result = Array(result.suffix(120))
            }
        }
        if result.count > CantripHistoryWindow.maximumShownMessages {
            var start = result.count - CantripHistoryWindow.maximumShownMessages
            if result[start].role != "user",
               let nextPrompt = result[start...].firstIndex(where: { $0.role == "user" }),
               nextPrompt < result.count - 1 {
                start = nextPrompt
            }
            if start > 0 {
                result = Array(result[start...])
            }
        }
        return (result, result.count < messages.count)
    }

    /// Writes a metadata-only copy of `session` (`messages == nil`) into `sessions`, avoiding
    /// duplicate transcript retention and redundant change notifications.
    func updateListedSession(_ session: CantripRemoteSession, appendIfMissing: Bool = false) {
        let summary = session.listingSummary
        if let index = sessions.firstIndex(where: { $0.id == summary.id }) {
            if sessions[index] != summary {
                sessions[index] = summary
            }
        } else if appendIfMissing {
            sessions.append(summary)
        }
    }

    /// Safely collapses `expandedHistory` for the active Cantrip tab once the reader has returned
    /// near the bottom and scrolling is idle. Never runs for Familiar and never trims while the
    /// reader is scrolled up reading older history.
    @discardableResult
    func collapseExpandedHistoryIfAtBottom(sessionID: String? = nil, isAtBottomIdle: Bool) -> Bool {
        guard isAtBottomIdle, !isLoadingHistory, !isMutating else { return false }
        guard let id = sessionID ?? selectedSessionID, id == selectedSessionID else { return false }
        guard expandedHistory.contains(id) else { return false }
        guard id != CantripFamiliarIdentity.sessionID, id != familiarSummary?.id else { return false }
        guard var session = detailCache[id] ?? (selectedSession?.id == id ? selectedSession : nil) else {
            expandedHistory.remove(id)
            return false
        }
        guard session.isFamiliar != true, session.supportsPagedHistory == true else { return false }

        expandedHistory.remove(id)
        let (trimmed, didTrim) = Self.trimmedExpandedTranscript(session.transcript, preferRecentExchanges: false)
        guard didTrim else { return true }

        session.messages = trimmed
        session.hasOlderMessages = true
        detailCache[id] = session
        if selectedSession?.id == id {
            selectedSession = session
            historyPrependAnchor = nil
            transcriptRevision += 1
            onTranscriptRevisionDidChange?()
        }
        return true
    }

    /// Collapses `expandedHistory` for a Cantrip tab the reader just navigated away from, trimming
    /// its cached transcript back to the recent window (`recentExchanges` / `maximumShownMessages`)
    /// and preserving `hasOlderMessages = true`. Never touches Familiar.
    @discardableResult
    func collapseExpandedHistoryOnSwitchAway(from previousID: String) -> Bool {
        guard previousID != selectedSessionID else { return false }
        guard expandedHistory.contains(previousID) else { return false }
        guard previousID != CantripFamiliarIdentity.sessionID, previousID != familiarSummary?.id else {
            return false
        }
        guard var session = detailCache[previousID] ?? (selectedSession?.id == previousID ? selectedSession : nil) else {
            expandedHistory.remove(previousID)
            return false
        }
        guard session.isFamiliar != true, session.supportsPagedHistory == true else { return false }

        expandedHistory.remove(previousID)
        let (trimmed, didTrim) = Self.trimmedExpandedTranscript(session.transcript, preferRecentExchanges: true)
        guard didTrim else { return true }

        session.messages = trimmed
        session.hasOlderMessages = true
        detailCache[previousID] = session
        return true
    }

    func startPolling() {
        guard appIsActive, isConfigured, pollingTask == nil else {
            if !isConfigured { markDisconnected() }
            return
        }
        pollingTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.refresh()
                // Re-reads the delay while waiting, so selecting a busy tab or bringing the Mac
                // app forward shortens a slow wait instead of finishing it.
                let started = ContinuousClock.now
                do {
                    while ContinuousClock.now - started < self.pollDelay {
                        let step: Duration = self.connectionState == .reconnecting ? .milliseconds(100) : .milliseconds(250)
                        try await Task.sleep(for: step)
                    }
                } catch {
                    return
                }
            }
        }
    }

    func startLANDiscovery() {
        let selectedNeedsLAN = token != nil && !tailscaleOnly
        let anySavedNeedsLAN = servers.servers.contains { server in
            !server.tailscaleOnly && !servers.missingCredentialIDs.contains(server.id)
        }
        guard selectedNeedsLAN || anySavedNeedsLAN else {
            lanBrowser.stop()
            lanEndpointsByFingerprint = [:]
            updateLANEndpoints([])
            return
        }
        lanEndpointsByFingerprint = [:]
        updateLANEndpoints([])
        let primaryToken = selectedNeedsLAN ? token : nil
        lanBrowser.onAllEndpointsChanged = { [weak self] discovered in
            guard let self else { return }
            self.updateDiscoveredLANEndpoints(discovered)
        }
        lanBrowser.onEndpointsChanged = { [weak self] endpoints in
            guard let self, (primaryToken == nil || self.token == primaryToken) else { return }
            self.updateLANEndpoints(selectedNeedsLAN ? endpoints : [])
        }
        lanBrowser.start(token: primaryToken)
    }

    func updateLANEndpoints(_ endpoints: [NWEndpoint]) {
        guard endpoints != lanEndpoints else { return }
        lanEndpoints = endpoints
        isLocalNetworkAvailable = !endpoints.isEmpty
        updateRoutes()
        if case .lan(let endpoint) = activeTransport, clusterFollower?.isAway != true,
           endpoint != directEndpoint, !router.available.contains(.lan(endpoint)) {
            activeTransport = nil
            markDisconnected()
        }
        if appIsActive {
            startPolling()
        }
    }

    func stopPolling() {
        pendingRefreshAfterBusy = false
        pollingTask?.cancel()
        pollingTask = nil
        appOpenedTask?.cancel()
        appOpenedTask = nil
        markSeenTask?.cancel()
        markSeenTask = nil
        notificationRegistrationTask?.cancel()
        notificationRegistrationTask = nil
        cancelServerReachabilityProbes()
        cancelDetailRefresh()
        staleTask?.cancel()
        staleTask = nil
        router.cancelProbe()
        markDisconnected()
    }

    func markAuthenticatedSuccess() {
        guard appIsActive, pollingTask != nil else {
            markDisconnected()
            return
        }
        let completedAt = Date()
        lastAuthenticatedAt = completedAt
        reconnectAttempts = 0
        transientPollFailures = 0
        transientDetailFailures = 0
        if isRetryingTransientBlip { isRetryingTransientBlip = false }
        if connectionState != .connected { connectionState = .connected }
        if let selectedServerID { servers.markConnected(selectedServerID, at: completedAt) }
        refreshCompletionNotificationRegistration()
        if hasPendingOutboxItems {
            flushOutbox(immediate: true)
        }
        staleTask?.cancel()
        staleTask = Task { [weak self] in
            while true {
                do {
                    try await Task.sleep(for: .seconds(1))
                } catch {
                    return
                }
                guard let self, self.lastAuthenticatedAt == completedAt else { return }
                // Measured against the current poll interval, so switching the Mac app to the
                // background (15 s polls) never reads as a lost connection between polls.
                let elapsed = Duration.seconds(Date().timeIntervalSince(completedAt))
                if elapsed >= max(Self.staleInterval, self.pollDelay + .seconds(5)) {
                    self.markDisconnected()
                    return
                }
            }
        }
    }

    func markDisconnected() {
        connectionState = .disconnected
    }

    func resetHistory() {
        cancelDetailRefresh()
        detailCache.removeAll()
        pendingSavedTabs.removeAll()
        stepDetailsCache.removeAll()
        reasoningCache.removeAll()
        cacheOrder.removeAll()
        expandedHistory.removeAll()
        sseLastEventIDBySession.removeAll()
        forceFullResyncSessionIDs.removeAll()
        unreconciledSSEMessageIDsBySession.removeAll()
        pendingRefreshAfterBusy = false
        olderHistoryFailures.removeAll()
        unlistedSessionID = nil
        detailError = nil
        selectionRevision += 1
        selectingSessionID = nil
        historyPrependAnchor = nil
        hostHomeRevisions = nil
        openApprovals = []
        openPrompts = []
        closeApprovals()
        syncedHomeRevisions = CantripHomeSectionRevisions()
        savedCopyHomeRevisions = CantripHomeSectionRevisions()
    }

    func handleReadFailure(_ error: Error, detailOnly: Bool) {
        if case CantripRemoteError.authentication = error {
            markDisconnected()
        } else if case CantripRemoteError.accessAuthentication = error {
            markDisconnected()
        } else if !detailOnly, CantripRemoteError.isRouteFailure(error) {
            reconnectAttempts += 1
            connectionState = .reconnecting
        }
    }

    func shouldDisconnect(for error: Error) -> Bool {
        if CantripRemoteError.isRouteFailure(error) { return true }
        switch error {
        case is CancellationError:
            return false
        case CantripRemoteError.http:
            return false
        case CantripRemoteError.imagesUnsupported, CantripRemoteError.videosUnsupported, CantripRemoteError.queueRemovalUnsupported,
             CantripRemoteError.queueSendNowUnsupported, CantripRemoteError.queueManagementUnsupported,
             CantripRemoteError.startFreshUnsupported,
             CantripRemoteError.autoDeliveryUnsupported, CantripRemoteError.tabMetadataUnsupported,
             CantripRemoteError.tabReorderingUnsupported, CantripRemoteError.skillsUnsupported,
             CantripRemoteError.rejected,
             is ImageAttachmentError, is VideoAttachmentError:
            return false
        default:
            return true
        }
    }

    static func normalizedBaseURL(_ rawValue: String) throws -> URL? {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let candidate = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
        guard var components = URLComponents(string: candidate),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(),
              !host.isEmpty
        else {
            throw CantripRemoteError.invalidURL("Enter a valid HTTPS URL.")
        }
        guard components.user == nil, components.password == nil else {
            throw CantripRemoteError.invalidURL("The Remote URL cannot contain a username or password.")
        }
        guard components.query == nil, components.fragment == nil else {
            throw CantripRemoteError.invalidURL("The Remote URL cannot contain a query string or fragment.")
        }
        guard components.path.isEmpty || components.path == "/" else {
            throw CantripRemoteError.invalidURL("Use the Cantrip server origin without an extra path.")
        }

        let loopback = host == "localhost" || host == "127.0.0.1" || host == "::1"
        guard scheme == "https" || (scheme == "http" && loopback) else {
            throw CantripRemoteError.invalidURL(
                "Use HTTPS. HTTP is allowed only for localhost, 127.0.0.1, or ::1 development."
            )
        }

        components.scheme = scheme
        components.host = host
        if components.port == (scheme == "https" ? 443 : 80) { components.port = nil }
        components.path = ""
        components.query = nil
        components.fragment = nil
        guard let url = components.url else {
            throw CantripRemoteError.invalidURL("Enter a valid HTTPS URL.")
        }
        return url
    }

    /// Validates an optional Fallback Remote URL (e.g., Cloudflare Tunnel). Strictly requires HTTPS
    /// with the same host/path/credential restrictions as `normalizedBaseURL`.
    static func normalizedFallbackURL(_ rawValue: String?) throws -> URL? {
        let trimmed = (rawValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let url = try normalizedBaseURL(trimmed)
        guard let url, url.scheme?.lowercased() == "https" else {
            throw CantripRemoteError.invalidURL("Fallback Remote URL must use HTTPS (for example https://cantrip.example.com).")
        }
        return url
    }
}
