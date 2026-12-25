import Foundation
import Network
#if os(iOS)
import UIKit
#endif

#if os(iOS)
private final class CantripOutboxBackgroundTaskBox: @unchecked Sendable {
    var identifier: UIBackgroundTaskIdentifier = .invalid
}
#endif

enum CantripOutboxSendOutcome: Equatable {
    case sentImmediately
    case enqueued(UUID)
    case failed
}

@MainActor
extension CantripRemoteModel {
    // MARK: - Network Path Monitoring & Transient Blip Absorption

    func startNetworkMonitoring() {
        guard networkObserverID == nil else { return }
        networkObserverID = networkMonitor.addObserver { [weak self] old, new in
            self?.handleNetworkTransition(from: old, to: new)
        }
    }

    func handleNetworkTransition(from old: CantripNetworkProfile, to new: CantripNetworkProfile) {
        guard appIsActive, isConfigured else { return }
        let recoveredConnectivity = !old.isSatisfied && new.isSatisfied
        let interfaceChanged = old.interfaceGeneration != new.interfaceGeneration
        guard recoveredConnectivity || (new.isSatisfied && interfaceChanged) else { return }

        onFlushIdleConnections()
        router.clearCooldowns()
        reconnectAttempts = 0
        if connectionState == .disconnected {
            connectionState = .reconnecting
        }
        recoverTailscale()
        if hasPendingOutboxItems {
            flushOutbox(immediate: true)
        }
        if !isRefreshing, !isMutating {
            Task { [weak self] in
                await self?.refresh()
            }
        }
    }

    var hasCachedContentVisible: Bool {
        selectedSession != nil || !sessions.isEmpty || showsSavedCopy
    }

    /// Absorbs 1–2 consecutive transient cellular/route poll blips quietly while cached content
    /// or Saved copy is on screen so the UI stays calm in `.reconnecting` instead of flashing
    /// "Can't reach Cantrip" banners on brief handoffs. Never absorbs auth or 4xx/host errors.
    func shouldAbsorbTransientFailure(_ error: Error, detailOnly: Bool) -> Bool {
        guard CantripRemoteError.isRouteFailure(error), hasCachedContentVisible else { return false }
        let tolerance = networkMonitor.currentProfile.pollBlipTolerance(showsSavedCopy: showsSavedCopy)
        guard tolerance > 0 else { return false }
        if detailOnly {
            if transientDetailFailures < tolerance {
                transientDetailFailures += 1
                isRetryingTransientBlip = true
                reconnectAttempts += 1
                connectionState = .reconnecting
                return true
            }
            transientDetailFailures += 1
            isRetryingTransientBlip = false
            return false
        }
        if transientPollFailures < tolerance {
            transientPollFailures += 1
            isRetryingTransientBlip = true
            reconnectAttempts += 1
            connectionState = .reconnecting
            return true
        }
        transientPollFailures += 1
        isRetryingTransientBlip = false
        return false
    }

    // MARK: - Persistent Local Outbox

    var hasPendingOutboxItems: Bool {
        outboxItems.contains { !$0.isAcceptedOnHost && $0.status != .failed }
    }

    func outboxItems(forSession sessionID: String) -> [CantripOutboxItem] {
        let transcriptIDs = Set(detailCache[sessionID]?.transcript.map(\.id) ?? [])
        let queuedIDs = Set(detailCache[sessionID]?.queued?.map(\.id) ?? [])
        return outboxItems.filter { item in
            guard item.sessionID == sessionID else { return false }
            if let acceptedID = item.acceptedMessageID,
               transcriptIDs.contains(acceptedID) || queuedIDs.contains(acceptedID) {
                return false
            }
            return true
        }
    }

    func openOutbox(forPairing key: String) {
        cancelOutboxTasks()
        let loaded = outboxStore.open(pairing: key)
        outboxItems = loaded
        if appIsActive, hasPendingOutboxItems {
            flushOutbox(immediate: true)
        }
    }

    func cancelOutboxTasks() {
        outboxFlushID = nil
        outboxFlushTask?.cancel()
        outboxFlushTask = nil
        outboxRetryTask?.cancel()
        outboxRetryTask = nil
        let endTask = endActiveOutboxBackgroundTask
        endActiveOutboxBackgroundTask = nil
        endTask?()
    }

    func saveOutbox() {
        guard let pairing = savedCopyPairing else { return }
        outboxStore.save(outboxItems, pairing: pairing)
    }

    func cachedSession(for id: String) -> CantripRemoteSession? {
        if selectedSession?.id == id { return selectedSession }
        if let detail = detailCache[id] { return detail }
        if let listed = sessions.first(where: { $0.id == id }) { return listed }
        if id == CantripHomeIdentity.sessionID || id == homeSummary?.id { return homeSummary }
        if id == CantripFamiliarIdentity.sessionID || id == familiarSummary?.id { return familiarSummary }
        return nil
    }

    /// True while this session's cached snapshot (or the session listing it came from) is still
    /// an unconfirmed cold-launch SavedCopy rather than a live host response.
    func isSavedCopy(forSession sessionID: String) -> Bool {
        savedCopyParts.contains(CantripSavedCopy.Part.sessions)
            || savedCopyParts.contains(Self.savedPart(forSession: sessionID))
    }

    /// Returns a live cached session snapshot only when it already confirms every capability
    /// needed for this send (allowing 1-RTT writes without a redundant `prepareMessage` GET).
    func confirmedCachedSessionForSend(
        sessionID: String,
        mode: CantripDeliveryMode,
        images: [ChatImageAttachment] = [],
        video: ChatVideoAttachment? = nil,
        files: [ChatFileAttachment] = [],
        inputRequestID: UUID? = nil,
        macContext: CantripMacContext? = nil,
        replyTo: CantripMessageBody.ReplyTo? = nil
    ) -> CantripRemoteSession? {
        // Chat input replies must always verify pending question freshness on the host.
        guard inputRequestID == nil,
              !isSavedCopy(forSession: sessionID),
              let cached = cachedSession(for: sessionID) else { return nil }
        if mode == .auto, cached.supportsAutoDelivery != true { return nil }
        if !images.isEmpty, cached.supportsImageAttachments != true { return nil }
        if video != nil, cached.supportsVideoAttachments != true { return nil }
        if !files.isEmpty, cached.supportsFileAttachments != true { return nil }
        if video != nil, !images.isEmpty, cached.supportsMixedAttachments != true { return nil }
        if replyTo != nil, cached.supportsMessageReplies != true { return nil }
        if macContext != nil, cached.supportsMacContext != true { return nil }
        return cached
    }

    /// True when this session can safely queue prompts in the local Outbox with idempotent
    /// `clientMessageID` auto-retry. Confirmed older Macs (live snapshot without
    /// `supportsIdempotentSend: true`) fall back to the direct send path.
    func supportsOutbox(forSession sessionID: String) -> Bool {
        guard let cached = cachedSession(for: sessionID) else {
            return true
        }
        if cached.supportsIdempotentSend == true { return true }
        if isSavedCopy(forSession: sessionID) || !isConnected { return true }
        return false
    }

    /// True when image-bearing prompts can safely route through the in-memory Outbox for
    /// 1-RTT compact-ACK delivery, independent write-lane FIFO, and hedged idempotent failover.
    func supportsImageOutbox(
        forSession sessionID: String,
        mode: CantripDeliveryMode,
        replyTo: CantripMessageBody.ReplyTo? = nil
    ) -> Bool {
        guard !isSavedCopy(forSession: sessionID),
              let cached = cachedSession(for: sessionID),
              cached.supportsIdempotentSend == true,
              cached.supportsImageAttachments == true else { return false }
        if mode == .auto, cached.supportsAutoDelivery != true { return false }
        if replyTo != nil, cached.supportsMessageReplies != true { return false }
        return true
    }

    /// Sends a prompt through the local Outbox (idempotent `clientMessageID` + compact ACK +
    /// independent write lane + hedged route failover + automatic backoff/path-recovery retry)
    /// for text prompts and confirmed-capable image sends, or falls back cleanly to direct
    /// `send(...)` for video/file uploads, input replies, Mac screen context, or older hosts.
    @discardableResult
    func sendWithOutbox(
        _ text: String,
        displayText: String? = nil,
        mode: CantripDeliveryMode,
        images: [ChatImageAttachment] = [],
        video: ChatVideoAttachment? = nil,
        files: [ChatFileAttachment] = [],
        sessionID: String? = nil,
        macContext: CantripMacContext? = nil,
        replyTo: CantripMessageBody.ReplyTo? = nil,
        replyPreview: CantripOutboxReplyPreview? = nil
    ) async -> CantripOutboxSendOutcome {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !images.isEmpty || video != nil || !files.isEmpty,
              let sessionID = sessionID ?? selectedSessionID else { return .failed }

        let question = mode == .auto && sessionID == selectedSessionID ? chatInputRequest : nil
        let canQueueImages = !images.isEmpty
            && images.count <= ImageAttachmentProcessor.maximumCount
            && supportsImageOutbox(forSession: sessionID, mode: mode, replyTo: replyTo)
        let mustSendDirectly = question != nil
            || video != nil || !files.isEmpty
            || macContext != nil
            || (!images.isEmpty && !canQueueImages)
            || (images.isEmpty && !supportsOutbox(forSession: sessionID))

        if mustSendDirectly {
            let ok = await send(
                trimmed, mode: mode, images: images, video: video, files: files,
                sessionID: sessionID, macContext: macContext, replyTo: replyTo
            )
            return ok ? .sentImmediately : .failed
        }

        let target = cachedSession(for: sessionID)
        // Fail closed: keep Private Local (by metadata or fixed UUID), unverified cold-launch
        // sessions, and image-bearing items strictly in memory so private prompts and raw photos
        // never land in Caches plists.
        let isEphemeral = target == nil
            || target?.isLocalPrivate == true
            || agents.contains(where: { $0.id == sessionID && $0.isFamiliarBot == true })
            || CantripPrivateLocalIdentity.isPrivateLocal(sessionID)
            || !images.isEmpty
        let item = CantripOutboxItem(
            id: UUID(),
            pairingKey: savedCopyPairing ?? "",
            sessionID: sessionID,
            text: trimmed,
            displayText: displayText,
            mode: mode,
            replyTo: replyTo,
            replyPreview: replyPreview,
            createdAt: now(),
            status: .queued,
            attemptCount: 0,
            nextRetryAt: nil,
            lastError: nil,
            acceptedMessageID: nil,
            isEphemeral: isEphemeral,
            images: images
        )
        outboxItems.append(item)
        saveOutbox()
        flushOutbox(immediate: true)
        return .enqueued(item.id)
    }

    func retryOutboxItem(id: UUID) {
        guard let index = outboxItems.firstIndex(where: { $0.id == id && !$0.isAcceptedOnHost }) else { return }
        outboxItems[index].status = .queued
        outboxItems[index].nextRetryAt = nil
        outboxItems[index].lastError = nil
        outboxItems[index].mayBeAt = nil
        saveOutbox()
        flushOutbox(immediate: true)
    }

    func discardOutboxItem(id: UUID) {
        let before = outboxItems.count
        outboxItems.removeAll { $0.id == id }
        if outboxItems.count != before {
            saveOutbox()
        }
    }

    /// Removes outbox items whose host-assigned `acceptedMessageID` has landed in the session's
    /// live transcript or queue, preventing duplicate user bubbles during the compact-ACK handoff.
    func reconcileOutbox(with session: CantripRemoteSession) {
        guard !outboxItems.isEmpty else { return }
        let transcriptIDs = Set(session.transcript.map(\.id))
        let queuedIDs = Set(session.queued?.map(\.id) ?? [])
        let before = outboxItems.count
        outboxItems.removeAll { item in
            guard item.sessionID == session.id, let acceptedID = item.acceptedMessageID else { return false }
            if transcriptIDs.contains(acceptedID) || queuedIDs.contains(acceptedID) {
                return true
            }
            // Fallback cleanup if the host accepted a slash/shell command that didn't emit a
            // standard user ChatMessage UUID and a fresh full transcript arrived afterward.
            if acceptedID == item.id.uuidString, session.messages != nil {
                return true
            }
            return false
        }
        if outboxItems.count != before {
            saveOutbox()
        }
    }

    static func defaultBeginOutboxBackgroundTask(
        name: String,
        onExpire: @escaping @MainActor () -> Void
    ) -> (@MainActor () -> Void) {
        #if os(iOS)
        let box = CantripOutboxBackgroundTaskBox()
        let endOnce: @MainActor () -> Void = {
            guard box.identifier != .invalid else { return }
            let id = box.identifier
            box.identifier = .invalid
            UIApplication.shared.endBackgroundTask(id)
        }
        box.identifier = UIApplication.shared.beginBackgroundTask(withName: name) {
            Task { @MainActor in
                onExpire()
                endOnce()
            }
        }
        return endOnce
        #else
        return {}
        #endif
    }

    private func handleOutboxBackgroundTaskExpired(flushID: UUID) {
        guard outboxFlushID == flushID else { return }
        outboxFlushID = nil
        outboxFlushTask?.cancel()
        outboxFlushTask = nil
        let endTask = endActiveOutboxBackgroundTask
        endActiveOutboxBackgroundTask = nil
        endTask?()
        var resetAny = false
        for idx in outboxItems.indices where !outboxItems[idx].isAcceptedOnHost && outboxItems[idx].status == .sending {
            outboxItems[idx].status = .queued
            resetAny = true
        }
        if resetAny {
            saveOutbox()
        }
        outboxStore.flush()
    }

    func flushOutbox(immediate: Bool = false) {
        guard isConfigured, hasPendingOutboxItems else { return }
        if immediate {
            outboxRetryTask?.cancel()
            outboxRetryTask = nil
        }
        guard outboxFlushTask == nil else { return }
        let generation = configurationGeneration
        let flushID = UUID()
        outboxFlushID = flushID
        let endBackgroundTask = beginOutboxBackgroundTask("CantripOutboxDelivery") { [weak self] in
            self?.handleOutboxBackgroundTaskExpired(flushID: flushID)
        }
        endActiveOutboxBackgroundTask = endBackgroundTask
        outboxFlushTask = Task { [weak self] in
            guard let self else {
                endBackgroundTask()
                return
            }
            defer {
                endBackgroundTask()
                if self.outboxFlushID == flushID {
                    self.outboxFlushID = nil
                    self.outboxFlushTask = nil
                    self.endActiveOutboxBackgroundTask = nil
                    if !self.appIsActive {
                        self.outboxStore.flush()
                    }
                    self.scheduleNextOutboxRetry()
                }
            }
            await self.drainOutbox(generation: generation, ignoreBackoff: immediate)
        }
    }

    private func drainOutbox(generation: Int, ignoreBackoff: Bool) async {
        while !Task.isCancelled, generation == configurationGeneration {
            let currentTime = now()
            guard let index = outboxItems.firstIndex(where: { item in
                guard !item.isAcceptedOnHost, item.status != .failed else { return false }
                if ignoreBackoff { return true }
                // Items paused on a Cloudflare Access auth error wait until the token is updated,
                // the user taps Retry, or failback/NWPathMonitor triggers an immediate flush.
                if item.lastError != nil && item.nextRetryAt == nil { return false }
                return item.nextRetryAt.map { $0 <= currentTime } ?? true
            }) else {
                break
            }

            // When NWPathMonitor explicitly reports no connectivity, park cleanly in `.queued`
            // without burning attempts or transmitting bytes until connectivity recovers.
            if !networkMonitor.currentProfile.isSatisfied && (urlSession == nil || !ignoreBackoff) {
                if outboxItems[index].status != .queued {
                    outboxItems[index].status = .queued
                    saveOutbox()
                }
                break
            }

            let itemID = outboxItems[index].id
            await clusterFollower?.recover()
            guard generation == configurationGeneration, let slot = outboxItems.firstIndex(where: { $0.id == itemID && !$0.isAcceptedOnHost }) else { continue }
            let device = clusterFollower?.saved?.at
            if let earlier = outboxItems[slot].mayBeAt, let device, earlier != device {
                let name = clusterFollower?.saved?.members.first { $0.id == earlier }?.name ?? "The device before"
                outboxItems[slot].status = .failed
                outboxItems[slot].nextRetryAt = nil
                outboxItems[slot].lastError = "\(name) may have received this before another device took over. Check the tab before sending it again."
                saveOutbox()
                continue
            }
            outboxItems[slot].status = .sending
            outboxItems[slot].lastError = nil
            let mayAlreadyBeAt = outboxItems[slot].mayBeAt
            if let device, mayAlreadyBeAt != device {
                outboxItems[slot].mayBeAt = device
                saveOutbox()
            }
            let item = outboxItems[slot]

            do {
                let ack = try await deliverOutboxItem(item, generation: generation)
                guard generation == configurationGeneration else { return }
                handleOutboxAccepted(itemID: itemID, sessionID: item.sessionID, ack: ack)
            } catch is CancellationError {
                if let idx = outboxItems.firstIndex(where: { $0.id == itemID && !$0.isAcceptedOnHost }) {
                    outboxItems[idx].status = .queued
                    saveOutbox()
                }
                return
            } catch {
                guard generation == configurationGeneration else { return }
                guard let idx = outboxItems.firstIndex(where: { $0.id == itemID && !$0.isAcceptedOnHost }) else {
                    continue
                }
                if case CantripRemoteError.accessAuthentication(let message) = error {
                    // Cloudflare Access rejected the tunnel token: keep the prompt queued and
                    // paused with the exact same clientMessageID so updating the token or failing
                    // back to LAN/Primary retries cleanly without burning idempotency keys.
                    outboxItems[idx].status = .queued
                    outboxItems[idx].lastError = message
                    outboxItems[idx].nextRetryAt = nil
                    saveOutbox()
                    errorMessage = message
                    markDisconnected()
                    break
                }
                if case CantripRemoteError.unreached = error { outboxItems[idx].mayBeAt = mayAlreadyBeAt }
                let targetSupportsIdempotency = !isSavedCopy(forSession: item.sessionID)
                    && cachedSession(for: item.sessionID)?.supportsIdempotentSend == true
                if Self.isRetryableOutboxError(error, hostSupportsIdempotency: targetSupportsIdempotency) {
                    let nextAttempt = outboxItems[idx].attemptCount + 1
                    let delay = CantripOutboxBackoff.delay(forAttempt: nextAttempt)
                    outboxItems[idx].attemptCount = nextAttempt
                    outboxItems[idx].status = .queued
                    outboxItems[idx].lastError = nil
                    outboxItems[idx].nextRetryAt = now().addingTimeInterval(delay)
                    saveOutbox()
                    // Stop draining further items for the same unreachable host until backoff/path recovery.
                    break
                } else {
                    outboxItems[idx].status = .failed
                    outboxItems[idx].nextRetryAt = nil
                    outboxItems[idx].lastError = targetSupportsIdempotency
                        ? error.localizedDescription
                        : "\(error.localizedDescription) Check the session before retrying."
                    saveOutbox()
                }
            }
        }
    }

    private func deliverOutboxItem(
        _ item: CantripOutboxItem,
        generation: Int
    ) async throws -> CantripMessageAckResponse {
        guard let token else { throw missingTokenError }
        let cached = cachedSession(for: item.sessionID)
        let isLiveConfirmed = !isSavedCopy(forSession: item.sessionID) && cached != nil
        let isPrivateLocal = !isLiveConfirmed
            || cached?.isLocalPrivate == true
            || CantripPrivateLocalIdentity.isPrivateLocal(item.sessionID)
        let location = isPrivateLocal ? nil : await CantripLocationSharing.provider()
        guard generation == configurationGeneration else { throw CancellationError() }
        // Require a live-confirmed host capability snapshot (never a stale SavedCopy) before
        // hedging across routes so a rolled-back or legacy host can never receive a replayed POST.
        let canFailoverAcrossRoutes = isLiveConfirmed && cached?.supportsIdempotentSend == true
        let profile = networkMonitor.currentProfile
        let access = scopedAccessToken
        let session = urlSession
        // Encode once before routing so every hedged attempt carries the exact same JSON body
        // and Idempotency-Key / clientMessageID (zero duplicate payload work or digest mismatch).
        let body = try CantripRemoteAPI.encodeMessageBody(
            item.text,
            mode: item.mode,
            host: cached,
            images: item.images,
            location: location,
            replyTo: item.replyTo,
            clientMessageID: item.id
        )

        // Independent FIFO write lane off `requestGate` so stalled GET polls never block sends.
        return try await outboxWriteGate.withLock {
            guard generation == self.configurationGeneration else { throw CancellationError() }
            self.updateRoutes()
            if canFailoverAcrossRoutes {
                return try await self.router.performHedged { transport in
                    let api = CantripRemoteAPI(
                        transport: transport,
                        token: token,
                        urlSession: session,
                        savedCopy: nil,
                        networkProfile: profile,
                        accessToken: access
                    )
                    return try await api.sendMessageCompact(body, sessionID: item.sessionID, clientMessageID: item.id)
                }
            } else {
                return try await self.router.perform(readOnly: false) { transport in
                    let api = CantripRemoteAPI(
                        transport: transport,
                        token: token,
                        urlSession: session,
                        savedCopy: nil,
                        networkProfile: profile,
                        accessToken: access
                    )
                    return try await api.sendMessageCompact(body, sessionID: item.sessionID, clientMessageID: item.id)
                }
            }
        }
    }

    private func handleOutboxAccepted(itemID: UUID, sessionID: String, ack: CantripMessageAckResponse) {
        activeTransport = router.preferred
        if appIsActive, pollingTask != nil {
            markAuthenticatedSuccess()
        }
        if let fallback = ack.fallbackSession {
            outboxItems.removeAll { $0.id == itemID }
            saveOutbox()
            if selectedSessionID == sessionID {
                apply(fallback)
            }
            return
        }

        if ack.messageID == nil {
            outboxItems.removeAll { $0.id == itemID }
            saveOutbox()
        } else if let idx = outboxItems.firstIndex(where: { $0.id == itemID }) {
            outboxItems[idx].acceptedMessageID = ack.messageID
            outboxItems[idx].status = .sending
            outboxItems[idx].lastError = nil
            outboxItems[idx].nextRetryAt = nil
            outboxItems[idx].postAckSyncFailureCount = 0
            outboxItems[idx].postAckSyncError = nil
            outboxItems[idx].isRetryingPostAckSync = false
            // Removes accepted item from disk immediately so it can never replay on relaunch,
            // while keeping the bubble calmly in "Sent · Syncing…" until the transcript/queue arrives.
            saveOutbox()
        }
        refreshSessionAfterOutboxAck(sessionID: sessionID)
    }

    /// Formats a concise user-facing sync failure reason with current route context (never raw URLs/tokens).
    private func formattedPostAckSyncError(_ error: Error) -> String {
        let raw = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        let concise = raw.isEmpty ? "Couldn't refresh conversation." : String(raw.prefix(120))
        let route = routeLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !route.isEmpty, !concise.localizedCaseInsensitiveContains(route) else {
            return concise
        }
        return "\(concise) (\(route))"
    }

    func recordPostAckSyncFailure(forSession sessionID: String, error: Error) {
        guard !(error is CancellationError) else { return }
        let detail = formattedPostAckSyncError(error)
        var changed = false
        for idx in outboxItems.indices where outboxItems[idx].sessionID == sessionID && outboxItems[idx].isAcceptedOnHost {
            outboxItems[idx].postAckSyncFailureCount += 1
            outboxItems[idx].postAckSyncError = detail
            outboxItems[idx].isRetryingPostAckSync = false
            changed = true
        }
        if changed {
            // Re-assign triggers @Published update cleanly even when count mutated in place.
            outboxItems = outboxItems
        }
    }

    func clearPostAckSyncFailures(forSession sessionID: String) {
        var changed = false
        for idx in outboxItems.indices where outboxItems[idx].sessionID == sessionID && outboxItems[idx].isAcceptedOnHost {
            if outboxItems[idx].postAckSyncFailureCount > 0 || outboxItems[idx].postAckSyncError != nil || outboxItems[idx].isRetryingPostAckSync {
                outboxItems[idx].postAckSyncFailureCount = 0
                outboxItems[idx].postAckSyncError = nil
                outboxItems[idx].isRetryingPostAckSync = false
                changed = true
            }
        }
        if changed {
            outboxItems = outboxItems
        }
    }

    /// Manual one-tap retry when a compact POST ACK succeeded but subsequent GET transcript syncs failed.
    func retryPostAckSync(forSession sessionID: String) {
        guard isConfigured else { return }
        var hasAccepted = false
        for idx in outboxItems.indices where outboxItems[idx].sessionID == sessionID && outboxItems[idx].isAcceptedOnHost {
            outboxItems[idx].isRetryingPostAckSync = true
            hasAccepted = true
        }
        guard hasAccepted else { return }
        onFlushIdleConnections()
        router.clearCooldowns()
        refreshSessionAfterOutboxAck(sessionID: sessionID, forceFull: true)
    }

    private func refreshSessionAfterOutboxAck(sessionID: String, forceFull: Bool = false) {
        let generation = configurationGeneration
        let anchorID = forceFull ? nil : deltaAnchorMessageID(for: sessionID)
        Task { [weak self] in
            guard let self else { return }
            do {
                let detail: CantripRemoteSession?
                if sessionID == CantripHomeIdentity.sessionID || sessionID == self.homeSummary?.id {
                    detail = try await self.performHistoryRead { try await $0.homeSession(afterMessageID: anchorID) }
                } else if sessionID == CantripFamiliarIdentity.sessionID || sessionID == self.familiarSummary?.id {
                    detail = try await self.performHistoryRead { try await $0.familiarSession(afterMessageID: anchorID) }
                } else {
                    detail = try await self.performHistoryRead { try await $0.session(id: sessionID, afterMessageID: anchorID) }
                }
                guard generation == self.configurationGeneration, let detail else { return }
                self.clearPostAckSyncFailures(forSession: sessionID)
                if self.selectedSessionID == sessionID {
                    self.apply(detail)
                } else {
                    self.mergeCachedBackgroundSession(detail)
                }
            } catch is CancellationError {
                return
            } catch {
                guard generation == self.configurationGeneration else { return }
                self.recordPostAckSyncFailure(forSession: sessionID, error: error)
            }
        }
    }

    /// Merges a refreshed (full or delta) session snapshot for a non-selected tab into `detailCache`
    /// and reconciles any waiting outbox items without clobbering `selectedSession`.
    private func mergeCachedBackgroundSession(_ incoming: CantripRemoteSession) {
        var session = incoming
        let wasDelta = incoming.isDelta == true
        session.isDelta = nil
        session.deltaAnchorID = nil
        session.afterSeq = nil
        let previous = detailCache[session.id]
        var stitched = false
        if wasDelta, let previous, !previous.transcript.isEmpty {
            let prior = previous.transcript
            let cut: Int? = {
                if let first = session.transcript.first?.id,
                   let overlap = prior.firstIndex(where: { $0.id == first }) {
                    return overlap
                }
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
                session.hasOlderMessages = previous.hasOlderMessages
                stitched = true
            }
        }
        if wasDelta && !stitched {
            if let previous, !previous.transcript.isEmpty {
                session.messages = previous.messages
                session.hasOlderMessages = previous.hasOlderMessages
                session.latestSeq = previous.latestSeq
            }
            session.historyRevision = nil
            forceFullResyncSessionIDs.insert(session.id)
        } else {
            forceFullResyncSessionIDs.remove(session.id)
        }
        CantripDeleteMessage.dropDeleted(from: &session)
        detailCache[session.id] = session
        if let index = sessions.firstIndex(where: { $0.id == session.id }) {
            sessions[index] = session
        }
        reconcileOutbox(with: session)
    }

    private func scheduleNextOutboxRetry() {
        outboxRetryTask?.cancel()
        outboxRetryTask = nil
        guard appIsActive, isConfigured else { return }
        let earliest = outboxItems
            .filter { !$0.isAcceptedOnHost && $0.status == .queued }
            .compactMap(\.nextRetryAt)
            .min()
        guard let earliest else { return }
        let delay = max(0.05, earliest.timeIntervalSince(now()))
        let generation = configurationGeneration
        outboxRetryTask = Task { [weak self] in
            do {
                // check:allow-timer: bounded exponential backoff timer for queued Outbox retries
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            } catch {
                return
            }
            guard let self, !Task.isCancelled, generation == self.configurationGeneration else { return }
            self.outboxRetryTask = nil
            self.flushOutbox(immediate: false)
        }
    }

    private static func isRetryableOutboxError(_ error: Error, hostSupportsIdempotency: Bool) -> Bool {
        if case CantripRemoteError.notSent = error { return true }
        guard hostSupportsIdempotency else { return false }
        return CantripRemoteError.isRouteFailure(error)
    }
}
