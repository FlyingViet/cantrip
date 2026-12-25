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
    /// Fetches Home after `showHome`; a later switch makes it a no-op.
    func loadHome(_ load: CantripSelectionLoad) async {
        let selection = load.selection, revision = load.revision
        homeLoadsInFlight += 1
        defer { homeLoadsInFlight -= 1 }
        // Home's lists load alongside its chat instead of one round trip after it.
        async let lists: Void = refreshHomeData()
        do {
            let detail = try await performHistoryRead { api in
                try await api.homeSession()
            }
            guard isHomeSelected, selection == selectionRevision,
                  revision == mutationRevision else { await lists; return }
            cancelDetailRefresh()
            selectedSessionID = detail.id
            apply(detail)
            await lists
            errorMessage = nil
        } catch is CancellationError {
            await lists
            return
        } catch {
            await lists
            guard isHomeSelected, selection == selectionRevision else { return }
            let homeID = selectedSessionID ?? homeSummary?.id ?? CantripHomeIdentity.sessionID
            recordPostAckSyncFailure(forSession: homeID, error: error)
            if shouldAbsorbTransientFailure(error, detailOnly: true) { return }
            detailError = "Cantrip Home is unavailable. \(error.localizedDescription)"
            errorMessage = error.localizedDescription
            handleReadFailure(error, detailOnly: true)
        }
    }

    func selectRegularSession() async {
        isHomeSelected = false
        isFamiliarSelected = false
        if let id = pendingUnlistedSessionID {
            pendingUnlistedSessionID = nil
            await selectSession(id)
            return
        }
        // If `showSession` already selected a tab (e.g. instant drawer switch before lane change),
        // avoid overriding it even when the tab list hasn't loaded yet or the tab is unlisted.
        if let current = selectedSessionID, current == regularSelectedSessionID {
            await selectSession(current)
            return
        }
        let id = regularSelectedSessionID.flatMap { candidate in
            sessions.contains(where: { $0.id == candidate }) ? candidate : nil
        } ?? sessions.first?.id
        guard let id else {
            selectedSessionID = nil
            selectedSession = nil
            transcriptRevision += 1
            return
        }
        await selectSession(id)
    }

    /// Records host-advertised Home section revision tokens (from `GET /api/v1/sessions` or SSE
    /// `homeRevisions`) and confirms any matching cold-launch SavedCopy parts without extra HTTP calls.
    func observeHostHomeRevisions(_ incoming: CantripHomeSectionRevisions?) {
        guard let incoming, !incoming.isEmpty else { return }
        hostHomeRevisions = incoming
        if let approvals = incoming.approvals, approvals != syncedHomeRevisions.approvals {
            Task { [weak self] in await self?.refreshOpenApprovals() }
        }
        if savedCopyParts.contains(CantripSavedCopy.Part.tasks),
           let savedTasksRev = savedCopyHomeRevisions.tasks,
           savedTasksRev == incoming.tasks {
            confirmSaved(CantripSavedCopy.Part.tasks)
            syncedHomeRevisions.tasks = incoming.tasks
            if homeTasksFetched == nil {
                homeTasksFetched = (savedTasksRev, homeTasks)
            }
        }
    }

    /// Revision-gating and off-screen lazy-load policy for Home sub-tab sections.
    /// - Older hosts (`hostRevision == nil`) fall back to existing behavior (always fetch).
    /// - Modern hosts skip unchanged sections (`syncedRevision == hostRevision`) and skip
    ///   off-screen sections (`!isVisible`) until opened or force-refreshed.
    func shouldFetchHomeSection(
        hostRevision: String?,
        syncedRevision: String?,
        isVisible: Bool,
        hasSavedCopy: Bool = false,
        force: Bool = false
    ) -> Bool {
        if force { return true }
        guard let hostRevision else { return true }
        if hasSavedCopy { return true }
        if syncedRevision == hostRevision { return false }
        return isVisible
    }

    /// A Tasks tab appeared or went away: lazily fetches Tasks/Views/Autonomy sections on open.
    func setHomeTasksShown(_ shown: Bool) {
        homeTasksViewers = Swift.max(0, homeTasksViewers + (shown ? 1 : -1))
        if shown, homeTasksViewers == 1 {
            Task { [weak self] in await self?.refreshHomeData() }
        }
    }

    /// An Artifacts tab appeared or went away: lazily fetches Artifacts on open.
    func setHomeArtifactsShown(_ shown: Bool) {
        homeArtifactsViewers = Swift.max(0, homeArtifactsViewers + (shown ? 1 : -1))
        if shown, homeArtifactsViewers == 1 {
            Task { [weak self] in await self?.refreshHomeData() }
        }
    }

    /// A Spaces tab appeared or went away: lazily fetches Spaces on open.
    func setHomeSpacesShown(_ shown: Bool) {
        homeSpacesViewers = Swift.max(0, homeSpacesViewers + (shown ? 1 : -1))
        if shown, homeSpacesViewers == 1 {
            Task { [weak self] in await self?.refreshHomeSpaces() }
        }
    }

    func refreshHomeData(force: Bool = false) async {
        guard isHomeSelected, isConfigured, !homeDataRefreshInFlight else { return }

        let targetRevs = hostHomeRevisions
        let tasksVisible = homeTasksViewers > 0
        let artifactsVisible = homeArtifactsViewers > 0
        let spacesVisible = homeSpacesViewers > 0 || homeInspectorViewers > 0
        let autonomyVisible = homeTasksViewers > 0 || homeInspectorViewers > 0

        let fetchTasks = shouldFetchHomeSection(
            hostRevision: targetRevs?.tasks,
            syncedRevision: syncedHomeRevisions.tasks,
            isVisible: tasksVisible,
            hasSavedCopy: savedCopyParts.contains(CantripSavedCopy.Part.tasks),
            force: force
        )
        let fetchArtifacts = shouldFetchHomeSection(
            hostRevision: targetRevs?.artifacts,
            syncedRevision: syncedHomeRevisions.artifacts,
            isVisible: artifactsVisible,
            hasSavedCopy: savedCopyParts.contains(CantripSavedCopy.Part.artifacts),
            force: force
        )
        let fetchViews = (homeViewsSupported || (targetRevs?.views != nil && tasksVisible))
            && shouldFetchHomeSection(
                hostRevision: targetRevs?.views,
                syncedRevision: syncedHomeRevisions.views,
                isVisible: tasksVisible,
                hasSavedCopy: savedCopyParts.contains(CantripSavedCopy.Part.views),
                force: force
            )
        let fetchSpaces = homeSpacesSupported && shouldFetchHomeSection(
            hostRevision: targetRevs?.spaces,
            syncedRevision: syncedHomeRevisions.spaces,
            isVisible: spacesVisible,
            force: force
        )
        let fetchGoals = (autonomyVisible || force) && shouldFetchHomeSection(
            hostRevision: targetRevs?.goals,
            syncedRevision: syncedHomeRevisions.goals,
            isVisible: autonomyVisible,
            force: force
        )
        let fetchDecisions = (autonomyVisible || force) && shouldFetchHomeSection(
            hostRevision: targetRevs?.decisions,
            syncedRevision: syncedHomeRevisions.decisions,
            isVisible: autonomyVisible,
            force: force
        )
        let fetchLeases = (autonomyVisible || force) && shouldFetchHomeSection(
            hostRevision: targetRevs?.leases,
            syncedRevision: syncedHomeRevisions.leases,
            isVisible: autonomyVisible,
            force: force
        )
        let fetchUpcoming = homeUpcomingViewers > 0
        let fetchLiveCardsNow = CantripHomeLiveCards.needed(homeTasks, live: homeLiveCards)
            && shouldFetchHomeSection(
                hostRevision: targetRevs?.liveCards,
                syncedRevision: syncedHomeRevisions.liveCards,
                isVisible: tasksVisible,
                force: force
            )
        let fetchBackground = homeInspectorViewers > 0
            || (selectedSession?.backgroundInputCount ?? 0) > 0
            || homeBackground?.runs.contains(where: \.needsInput) == true

        // Short-circuit cleanly with zero HTTP requests when nothing visible changed.
        guard fetchTasks || fetchArtifacts || fetchViews || fetchSpaces
            || fetchGoals || fetchDecisions || fetchLeases
            || fetchUpcoming || fetchLiveCardsNow || fetchBackground else {
            return
        }

        homeDataRefreshInFlight = true
        let showsInitialLoading = (fetchTasks && homeTasks.isEmpty) || (fetchArtifacts && homeArtifacts.isEmpty)
        if showsInitialLoading { isLoadingHomeData = true }
        defer {
            homeDataRefreshInFlight = false
            if showsInitialLoading { isLoadingHomeData = false }
        }
        let orderRevision = homeTaskOrderRevision
        let tasksRevision = force ? nil : homeTasksFetched.flatMap { $0.tasks == homeTasks ? $0.revision : nil }
        let artifactsRevision = force ? nil : homeArtifactsFetched.flatMap { $0.artifacts == homeArtifacts ? $0.revision : nil }

        let views = fetchViews ? Task { await self.refreshHomeViews(force: force) } : nil
        let upcoming = fetchUpcoming ? Task { await self.refreshHomeUpcoming() } : nil
        let goalsTask = fetchGoals ? Task { await self.refreshHomeGoals(force: force) } : nil
        let decisionsTask = fetchDecisions ? Task { await self.refreshHomeDecisions(force: force) } : nil
        let leasesTask = fetchLeases ? Task { await self.refreshHomeLeases(force: force) } : nil
        let liveCards = fetchLiveCardsNow ? Task { await self.refreshHomeLiveCards(force: force) } : nil
        defer {
            if let views, Task.isCancelled { views.cancel() }
            if let upcoming, Task.isCancelled { upcoming.cancel() }
            if let goalsTask, Task.isCancelled { goalsTask.cancel() }
            if let decisionsTask, Task.isCancelled { decisionsTask.cancel() }
            if let leasesTask, Task.isCancelled { leasesTask.cancel() }
            if let liveCards, Task.isCancelled { liveCards.cancel() }
        }
        do {
            async let tasksResult: CantripHomeTasksSnapshot? = fetchTasks
                ? performHistoryRead { try await $0.homeTasks(ifChangedFrom: tasksRevision) }
                : nil
            async let artifactsResult: (artifacts: [CantripHomeArtifact], revision: String, supportsDownloads: Bool)? = fetchArtifacts
                ? performHistoryRead { try await $0.homeArtifacts(ifChangedFrom: artifactsRevision) }
                : nil
            let values = try await (tasksResult, artifactsResult)
            guard isHomeSelected else { return }
            if fetchTasks {
                confirmSaved(CantripSavedCopy.Part.tasks)
                if let snapshot = values.0 {
                    // A snapshot fetched across a reorder may still carry the old order.
                    if orderRevision == homeTaskOrderRevision {
                        if homeTasks != snapshot.tasks { homeTasks = snapshot.tasks }
                        homeTasksFetched = (snapshot.revision, snapshot.tasks)
                    }
                    if homeTasksSupportReordering != snapshot.supportsReordering {
                        homeTasksSupportReordering = snapshot.supportsReordering
                    }
                    if homeViewsSupported != snapshot.supportsViews {
                        homeViewsSupported = snapshot.supportsViews
                        if !snapshot.supportsViews {
                            homeViews = []
                            homeViewsFetched = nil
                            homeViewsError = nil
                            confirmSaved(CantripSavedCopy.Part.views)
                        }
                    }
                    if homeDataError != snapshot.error { homeDataError = snapshot.error }
                } else if homeDataError != nil {
                    // Unchanged means the Mac saved its tasks fine; clear a stale fetch error.
                    homeDataError = nil
                }
                if let rev = targetRevs?.tasks { syncedHomeRevisions.tasks = rev }
            }
            if fetchArtifacts {
                confirmSaved(CantripSavedCopy.Part.artifacts)
                if let snapshot = values.1 {
                    if homeArtifacts != snapshot.artifacts { homeArtifacts = snapshot.artifacts }
                    if homeArtifactsSupportDownloads != snapshot.supportsDownloads {
                        homeArtifactsSupportDownloads = snapshot.supportsDownloads
                    }
                    homeArtifactsFetched = (snapshot.revision, snapshot.artifacts)
                }
                if let rev = targetRevs?.artifacts { syncedHomeRevisions.artifacts = rev }
            }
            if let views {
                await views.value
            } else if homeViewsSupported,
                      shouldFetchHomeSection(
                          hostRevision: targetRevs?.views,
                          syncedRevision: syncedHomeRevisions.views,
                          isVisible: tasksVisible,
                          hasSavedCopy: savedCopyParts.contains(CantripSavedCopy.Part.views),
                          force: force
                      ) {
                await refreshHomeViews(force: force)
            }
            if fetchSpaces { await refreshHomeSpaces(force: force) }
            if let upcoming { await upcoming.value } else if homeUpcomingViewers > 0 { await refreshHomeUpcoming() }
            if let liveCards {
                await liveCards.value
            } else if CantripHomeLiveCards.needed(homeTasks, live: homeLiveCards),
                      shouldFetchHomeSection(
                          hostRevision: targetRevs?.liveCards,
                          syncedRevision: syncedHomeRevisions.liveCards,
                          isVisible: tasksVisible,
                          force: force
                      ) {
                await refreshHomeLiveCards(force: force)
            }
            if let goalsTask { await goalsTask.value }
            if let decisionsTask { await decisionsTask.value }
            if let leasesTask { await leasesTask.value }
            if fetchBackground {
                await refreshHomeBackground()
            }
        } catch is CancellationError {
            return
        } catch {
            guard isHomeSelected else { return }
            let message = error.localizedDescription
            if homeDataError != message { homeDataError = message }
        }
    }

    /// The latest runs' live cards, sent with the revision last fetched. Reading them also has the
    /// Mac rebuild stale ones; a failed read leaves them showing as updating.
    func refreshHomeLiveCards(force: Bool = false) async {
        guard isHomeSelected, isConfigured, !homeLiveCardsRefreshInFlight else { return }
        let targetRev = hostHomeRevisions?.liveCards
        if !force, let targetRev, syncedHomeRevisions.liveCards == targetRev { return }
        homeLiveCardsRefreshInFlight = true
        defer { homeLiveCardsRefreshInFlight = false }
        let revision = force ? nil : homeLiveCards?.revision
        do {
            let snapshot = try await performHistoryRead { try await $0.homeLiveCards(ifChangedFrom: revision) }
            guard isHomeSelected else { return }
            if let targetRev { syncedHomeRevisions.liveCards = targetRev }
            guard let snapshot, homeLiveCards != snapshot else { return }
            homeLiveCards = snapshot
        } catch {
            return
        }
    }

    /// Home's views list, sent with its revision while the shown list is still the one fetched.
    func refreshHomeViews(force: Bool = false) async {
        guard (isHomeSelected || isFamiliarSelected), isConfigured, (homeViewsSupported || isFamiliarSelected || homeTasksViewers > 0), !homeViewsRefreshInFlight else { return }
        let targetRev = hostHomeRevisions?.views
        if !force, let targetRev, syncedHomeRevisions.views == targetRev,
           !savedCopyParts.contains(CantripSavedCopy.Part.views) {
            return
        }
        homeViewsRefreshInFlight = true
        defer { homeViewsRefreshInFlight = false }
        let revision = force ? nil : homeViewsFetched.flatMap { $0.views == homeViews ? $0.revision : nil }
        do {
            let snapshot = try await performHistoryRead { try await $0.homeViews(ifChangedFrom: revision) }
            guard isHomeSelected || isFamiliarSelected else { return }
            if !homeViewsSupported { homeViewsSupported = true }
            confirmSaved(CantripSavedCopy.Part.views)
            if homeViewsError != nil { homeViewsError = nil }
            if let targetRev { syncedHomeRevisions.views = targetRev }
            guard let snapshot else { return }
            let ordered = snapshot.views.filter(\.pinned) + snapshot.views.filter { !$0.pinned }
            if homeViews != ordered { homeViews = ordered }
            homeViewsFetched = (snapshot.revision, ordered)
        } catch is CancellationError {
            return
        } catch CantripRemoteError.http(404, _) {
            guard isHomeSelected || isFamiliarSelected else { return }
            homeViewsSupported = false
            homeViews = []
            homeViewsFetched = nil
            homeViewsError = nil
        } catch {
            guard isHomeSelected || isFamiliarSelected else { return }
            let message = error.localizedDescription
            if homeViewsError != message { homeViewsError = message }
        }
    }

    /// Home's interactive Spaces list, sent with its revision while the shown list matches.
    func refreshHomeSpaces(force: Bool = false) async {
        guard (isHomeSelected || isFamiliarSelected || homeInspectorViewers > 0 || homeSpacesViewers > 0), isConfigured, !homeSpacesRefreshInFlight else { return }
        let targetRev = hostHomeRevisions?.spaces
        if !force, let targetRev, syncedHomeRevisions.spaces == targetRev { return }
        homeSpacesRefreshInFlight = true
        let showLoading = homeSpaces.isEmpty && homeSpacesFetched == nil
        if showLoading { isLoadingHomeSpaces = true }
        defer {
            homeSpacesRefreshInFlight = false
            if showLoading { isLoadingHomeSpaces = false }
        }
        let revision = force ? nil : homeSpacesFetched.flatMap { $0.spaces == homeSpaces ? $0.revision : nil }
        do {
            let snapshot = try await performHistoryRead { try await $0.homeSpaces(ifChangedFrom: revision) }
            guard isHomeSelected || isFamiliarSelected || homeInspectorViewers > 0 || homeSpacesViewers > 0 else { return }
            if !homeSpacesSupported { homeSpacesSupported = true }
            if homeSpacesError != nil { homeSpacesError = nil }
            if let targetRev { syncedHomeRevisions.spaces = targetRev }
            guard let snapshot else { return }
            let ordered = snapshot.spaces.filter(\.pinned) + snapshot.spaces.filter { !$0.pinned }
            if homeSpaces != ordered { homeSpaces = ordered }
            homeSpacesFetched = (snapshot.revision, ordered)
            if homeSpacePublisherCount != snapshot.publisherCount { homeSpacePublisherCount = snapshot.publisherCount }
        } catch is CancellationError {
            return
        } catch CantripRemoteError.http(404, _) {
            guard isHomeSelected || isFamiliarSelected || homeInspectorViewers > 0 || homeSpacesViewers > 0 else { return }
            homeSpacesSupported = false
            homeSpaces = []
            homeSpacesFetched = nil
            cachedHomeSpaceBundles = [:]
            homeSpacesError = nil
        } catch {
            guard isHomeSelected || isFamiliarSelected || homeInspectorViewers > 0 || homeSpacesViewers > 0 else { return }
            let message = error.localizedDescription
            if homeSpacesError != message { homeSpacesError = message }
        }
    }

    func replaceCachedHomeSpace(_ summary: CantripSpaceSummary) {
        if let index = homeSpaces.firstIndex(where: { $0.id == summary.id }) {
            homeSpaces[index] = summary
            homeSpaces = homeSpaces.filter(\.pinned) + homeSpaces.filter { !$0.pinned }
        }
    }

    func removeCachedHomeSpace(id: String) {
        homeSpaces.removeAll { $0.id == id }
        cachedHomeSpaceBundles.removeValue(forKey: id)
    }

    /// A Tasks screen appeared or went away. The first one reads Upcoming at once; the poll keeps it
    /// current (with `refreshHomeData`) while any shows.
    func setHomeUpcomingShown(_ shown: Bool) {
        homeUpcomingViewers = Swift.max(0, homeUpcomingViewers + (shown ? 1 : -1))
        if shown, homeUpcomingViewers == 1 { Task { await refreshHomeUpcoming() } }
    }

    /// An Inspector pane appeared or went away: keeps Spaces, Upcoming and Background live even while a project tab is open.
    func setHomeInspectorShown(_ shown: Bool) {
        homeInspectorViewers = Swift.max(0, homeInspectorViewers + (shown ? 1 : -1))
        if shown, homeInspectorViewers == 1 {
            Task { await refreshInspectorData() }
        } else if homeInspectorViewers == 0 {
            closeApprovals()
        }
    }

    func refreshInspectorData(force: Bool = false) async {
        guard isConfigured, homeInspectorViewers > 0 else { return }
        let targetRevs = hostHomeRevisions
        let fetchSpaces = homeSpacesSupported && shouldFetchHomeSection(
            hostRevision: targetRevs?.spaces, syncedRevision: syncedHomeRevisions.spaces, isVisible: true, force: force
        )
        let fetchGoals = shouldFetchHomeSection(
            hostRevision: targetRevs?.goals, syncedRevision: syncedHomeRevisions.goals, isVisible: true, force: force
        )
        let fetchDecisions = shouldFetchHomeSection(
            hostRevision: targetRevs?.decisions, syncedRevision: syncedHomeRevisions.decisions, isVisible: true, force: force
        )
        let fetchLeases = shouldFetchHomeSection(
            hostRevision: targetRevs?.leases, syncedRevision: syncedHomeRevisions.leases, isVisible: true, force: force
        )
        async let spaces: Void = fetchSpaces ? refreshHomeSpaces(force: force) : ()
        async let upcoming: Void = refreshHomeUpcoming()
        async let goals: Void = fetchGoals ? refreshHomeGoals(force: force) : ()
        async let decisions: Void = fetchDecisions ? refreshHomeDecisions(force: force) : ()
        async let leases: Void = fetchLeases ? refreshHomeLeases(force: force) : ()
        async let background: Void = refreshHomeBackground()
        _ = await (spaces, upcoming, goals, decisions, leases, background)
    }

    /// Upcoming, sent with its revision while the shown list is still the one fetched. An older Mac
    /// answers 404: the section stays hidden.
    func refreshHomeUpcoming() async {
        guard (isHomeSelected || homeInspectorViewers > 0), isConfigured, !homeUpcomingRefreshInFlight, homeUpcomingChangingID == nil else { return }
        homeUpcomingRefreshInFlight = true
        defer { homeUpcomingRefreshInFlight = false }
        let revision = homeUpcomingFetched.flatMap { $0.items == homeUpcoming ? $0.revision : nil }
        let changes = homeUpcomingChanges
        do {
            let snapshot = try await performHistoryRead { try await $0.homeUpcoming(ifChangedFrom: revision) }
            guard (isHomeSelected || homeInspectorViewers > 0), changes == homeUpcomingChanges else { return }
            if let snapshot { keepHomeUpcoming(snapshot) }
            if !homeUpcomingSupported { homeUpcomingSupported = true }
            if homeUpcomingError != nil { homeUpcomingError = nil }
        } catch is CancellationError {
            return
        } catch CantripRemoteError.http(404, _) {
            guard isHomeSelected || homeInspectorViewers > 0 else { return }
            resetHomeUpcoming()
        } catch {
            guard (isHomeSelected || homeInspectorViewers > 0), homeUpcomingSupported else { return }
            let message = CantripHomeUpcoming.errorMessage(error)
            if homeUpcomingError != message { homeUpcomingError = message }
        }
    }

    /// Cancels an item the person confirmed (a recurring one is paused). Returns what the Mac did,
    /// or nil when it failed (`homeUpcomingError` says why).
    func cancelHomeUpcoming(id: String) async -> String? {
        await changeHomeUpcoming(.cancel, id: id)
    }

    /// Resumes a paused Home task or Mac job. Returns what the Mac did, or nil when it failed.
    func resumeHomeUpcoming(id: String) async -> String? {
        await changeHomeUpcoming(.resume, id: id)
    }

    /// Sent once on the preferred route; the list in the Mac's answer replaces this one.
    func changeHomeUpcoming(_ action: CantripHomeUpcoming.Action, id: String) async -> String? {
        guard homeUpcomingChangingID == nil else { return nil }
        homeUpcomingChangingID = id
        defer { homeUpcomingChangingID = nil }
        let isTask = homeUpcoming.first { $0.id == id }?.kind == "task"
        do {
            let snapshot = try await performAuthenticated(allowFallback: false) {
                try await $0.changeHomeUpcoming(action, id: id)
            }
            homeUpcomingChanges += 1
            keepHomeUpcoming(snapshot)
            homeUpcomingError = nil
            // A Home task's own row shows it paused or running again.
            if isTask { await refreshHomeData() }
            return snapshot.message ?? (action == .cancel ? "Cancelled." : "Resumed.")
        } catch is CancellationError {
            return nil
        } catch {
            homeUpcomingError = CantripHomeUpcoming.errorMessage(error)
            return nil
        }
    }

    func keepHomeUpcoming(_ snapshot: CantripHomeUpcomingSnapshot) {
        if homeUpcoming != snapshot.items { homeUpcoming = snapshot.items }
        homeUpcomingFetched = snapshot.revision.isEmpty ? nil : (snapshot.revision, snapshot.items)
        if !homeUpcomingSupported { homeUpcomingSupported = true }
    }

    func resetHomeUpcoming() {
        if !homeUpcoming.isEmpty { homeUpcoming = [] }
        if homeUpcomingSupported { homeUpcomingSupported = false }
        if homeUpcomingError != nil { homeUpcomingError = nil }
        homeUpcomingFetched = nil
    }

    /// A view resolved now (its screen fetches it again every `refreshAfter` seconds).
    func homeView(id: String) async throws -> CantripHomeViewDetail {
        let detail = try await performHistoryRead { try await $0.homeView(id: id) }
        replaceHomeViewSummary(detail.view)
        keepThumbnail(detail)
        return detail
    }

    /// Whether a thumbnail needs its view fetched: nothing cached yet, the Mac changed the view
    /// since (its update or data time moved), or its `refreshAfter` has passed.
    static func thumbnailNeedsFetch(_ summary: CantripHomeViewSummary, cached: CantripHomeViewDetail?,
                                    fetchedAt: Date?, now: Date = Date()) -> Bool {
        guard let cached, let fetchedAt else { return true }
        if cached.view.updatedAt != summary.updatedAt || cached.view.refreshedAt != summary.refreshedAt { return true }
        return now.timeIntervalSince(fetchedAt) >= Double(cached.refreshAfter)
    }

    /// Fetches the resolved card of each listed view whose thumbnail is missing or out of date,
    /// two at a time. Only reads (`GET …/views/<id>`); never asks the Mac to refresh a view.
    func refreshHomeViewThumbnails() async {
        guard (isHomeSelected || isFamiliarSelected), isConfigured,
              (homeViewsSupported || isFamiliarSelected), !homeViewThumbnailsInFlight else { return }
        homeViewThumbnailsInFlight = true
        defer { homeViewThumbnailsInFlight = false }
        let listed = Set(homeViews.map(\.id))
        if homeViewThumbnails.keys.contains(where: { !listed.contains($0) }) {
            homeViewThumbnails = homeViewThumbnails.filter { listed.contains($0.key) }
            homeViewThumbnailsFetchedAt = homeViewThumbnailsFetchedAt.filter { listed.contains($0.key) }
        }
        let due = homeViews.filter {
            Self.thumbnailNeedsFetch($0, cached: homeViewThumbnails[$0.id], fetchedAt: homeViewThumbnailsFetchedAt[$0.id])
        }
        for pair in stride(from: 0, to: due.count, by: 2) {
            guard !Task.isCancelled, (isHomeSelected || isFamiliarSelected) else { return }
            let ids = due[pair..<Swift.min(pair + 2, due.count)].map(\.id)
            await withTaskGroup(of: CantripHomeViewDetail?.self) { group in
                for id in ids {
                    group.addTask { [weak self] in try? await self?.performHistoryRead { try await $0.homeView(id: id) } }
                }
                for await detail in group {
                    if let detail { keepThumbnail(detail) }
                }
            }
        }
    }

    func keepThumbnail(_ detail: CantripHomeViewDetail) {
        homeViewThumbnailsFetchedAt[detail.view.id] = Date()
        if homeViewThumbnails[detail.view.id] != detail { homeViewThumbnails[detail.view.id] = detail }
    }

    /// Refresh: the Mac reads the view's tool sources again.
    func refreshHomeView(id: String) async throws -> CantripHomeViewDetail {
        let detail = try await performHomeViewWrite(id: id) { try await $0.refreshHomeView(id: id) }
        replaceHomeViewSummary(detail.view)
        keepThumbnail(detail)
        return detail
    }

    func setHomeViewPinned(id: String, pinned: Bool) async throws -> CantripHomeViewSummary {
        let summary = try await performHomeViewWrite(id: id) { try await $0.pinHomeView(id: id, pinned: pinned) }
        replaceHomeViewSummary(summary)
        // Pinned views list first; the Mac's list has the order.
        await refreshHomeViews()
        return summary
    }

    func deleteHomeView(id: String) async throws {
        try await performHomeViewWrite(id: id) { try await $0.deleteHomeView(id: id) }
        homeViews.removeAll { $0.id == id }
    }

    /// Posts a button the person confirmed on the view's screen.
    func runHomeViewAction(viewID: String, actionID: String) async throws -> CantripHomeViewActionResult {
        let result = try await performHomeViewWrite(id: viewID) {
            try await $0.runHomeViewAction(viewID: viewID, actionID: actionID)
        }
        if let summary = result.view { replaceHomeViewSummary(summary) }
        return result
    }

    func replaceHomeViewSummary(_ summary: CantripHomeViewSummary) {
        guard let index = homeViews.firstIndex(where: { $0.id == summary.id }), homeViews[index] != summary else { return }
        homeViews[index] = summary
    }

    /// A change to a view, sent once: the views list first confirms the route, that the Mac serves
    /// views and that this one is still there; the change then goes on that route only. It doesn't
    /// hold the chat's request gate, so a refresh that waits on the Mac's tools never blocks a send.
    func performHomeViewWrite<T>(id: String, _ operation: @escaping (CantripRemoteAPI) async throws -> T) async throws -> T {
        guard let token else { throw missingTokenError }
        let generation = configurationGeneration
        await clusterFollower?.recover()
        updateRoutes()
        let writer = router.independentReader()
        let session = urlSession
        let access = scopedAccessToken
        let profile = networkMonitor.currentProfile
        let result = try await writer.performMutation(prepare: { transport in
            guard let listed = try await CantripRemoteAPI(transport: transport, token: token, urlSession: session,
                                                          networkProfile: profile, accessToken: access)
                .homeViews(ifChangedFrom: nil) else { throw CantripRemoteError.invalidResponse }
            guard listed.views.contains(where: { $0.id == id }) else {
                throw CantripRemoteError.rejected("This view is no longer on the Mac.")
            }
        }, operation: { transport, _ in
            try await operation(CantripRemoteAPI(transport: transport, token: token, urlSession: session,
                                                 networkProfile: profile, accessToken: access))
        })
        try Task.checkCancellation()
        guard generation == configurationGeneration else { throw CancellationError() }
        return result
    }

    func refreshHomeBuilds() async {
        guard isHomeSelected, isConfigured, !homeBuildsRefreshInFlight else { return }
        homeBuildsRefreshInFlight = true
        defer { homeBuildsRefreshInFlight = false }
        do {
            let snapshot = try await performHistoryRead { try await $0.homeBuilds() }
            guard isHomeSelected else { return }
            if homeBuilds != snapshot { homeBuilds = snapshot }
            if homeBuildsError != nil { homeBuildsError = nil }
        } catch is CancellationError {
            return
        } catch {
            guard isHomeSelected else { return }
            let message = Self.homeBuildsErrorMessage(error)
            if homeBuildsError != message { homeBuildsError = message }
        }
    }

    static func homeBuildsErrorMessage(_ error: Error) -> String {
        switch error {
        case CantripRemoteError.http(404, _):
            return "Update Cantrip on the Mac to list its install builds."
        case let error where CantripRemoteError.isRouteFailure(error):
            return "Can't reach Cantrip on your Mac. Turn on Tailscale (or join the Mac's Wi-Fi) "
                + "and make sure Cantrip is running."
        default:
            return error.localizedDescription
        }
    }

    /// The build's PNG icon from the Mac; nil when it has none.
    func homeBuildIcon(_ build: CantripOTABuild) async throws -> Data? {
        let parts = build.id.split(separator: "/", omittingEmptySubsequences: false)
        guard build.hasIcon, parts.count == 2,
              parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }
        return try await performHistoryRead { try await $0.homeBuildIcon(id: build.id) }
    }

    /// Loads Home's background list, also from a project tab: the tab lists' Background jobs row opens it there.
    func refreshHomeBackground() async {
        guard isConfigured, currentHomeSummary?.supportsBackgroundRuns == true,
              !homeBackgroundRefreshInFlight else { return }
        homeBackgroundRefreshInFlight = true
        defer { homeBackgroundRefreshInFlight = false }
        let generation = configurationGeneration
        do {
            let snapshot = try await performHistoryRead { try await $0.homeBackground() }
            guard generation == configurationGeneration else { return }
            if homeBackground != snapshot { homeBackground = snapshot }
            if homeBackgroundError != nil { homeBackgroundError = nil }
        } catch is CancellationError {
            return
        } catch {
            guard generation == configurationGeneration else { return }
            let message = error.localizedDescription
            if homeBackgroundError != message { homeBackgroundError = message }
        }
    }

    func updateHomeTask(_ task: CantripHomeTask, title: String? = nil,
                        prompt: String? = nil, enabled: Bool? = nil) async -> Bool {
        guard !isMutating else { return false }
        isMutating = true
        defer { isMutating = false }
        do {
            let updated = try await performAuthenticated(allowFallback: false) { api in
                try await api.updateHomeTask(
                    id: task.id, title: title, prompt: prompt, enabled: enabled
                )
            }
            if let index = homeTasks.firstIndex(where: { $0.id == updated.id }) {
                // A single task comes back without its workspace cards; the next refresh rebuilds them.
                var updated = updated
                updated.workspaceCards = homeTasks[index].workspaceCards
                homeTasks[index] = updated
            }
            homeDataError = nil
            return true
        } catch {
            homeDataError = error.localizedDescription
            return false
        }
    }

    /// Applies the move locally first so List drops do not snap back while the Mac saves.
    @discardableResult
    func moveHomeTask(_ id: UUID, relativeTo targetID: UUID, after: Bool) async -> Bool {
        guard id != targetID else { return true }
        guard homeTasksSupportReordering else {
            homeDataError = "Update Cantrip on the Mac to reorder tasks."
            return false
        }
        guard !isMutating else { return false }
        guard let source = homeTasks.firstIndex(where: { $0.id == id }),
              let target = homeTasks.firstIndex(where: { $0.id == targetID }) else {
            homeDataError = "A task changed on the Mac. Refresh Tasks and try again."
            return false
        }
        let previousOrder = homeTasks
        var preview = homeTasks
        let moved = preview.remove(at: source)
        preview.insert(moved, at: target - (source < target ? 1 : 0) + (after ? 1 : 0))
        homeTasks = preview
        homeTaskOrderRevision += 1
        isMutating = true
        defer {
            isMutating = false
            homeTaskOrderRevision += 1
        }
        do {
            let snapshot = try await performAuthenticated(allowFallback: false) {
                try await $0.moveHomeTask(id: id, targetID: targetID, after: after)
            }
            guard isHomeSelected else { return false }
            if homeTasks != snapshot.tasks { homeTasks = snapshot.tasks }
            homeTasksFetched = (snapshot.revision, snapshot.tasks)
            homeTasksSupportReordering = snapshot.supportsReordering
            homeDataError = snapshot.error
            return true
        } catch {
            guard isHomeSelected else { return false }
            if homeTasks == preview { homeTasks = previousOrder }
            homeDataError = error.localizedDescription
            return false
        }
    }

    @discardableResult
    func moveHomeTask(_ id: UUID, offset: Int) async -> Bool {
        guard [-1, 1].contains(offset),
              let index = homeTasks.firstIndex(where: { $0.id == id }),
              homeTasks.indices.contains(index + offset) else { return false }
        return await moveHomeTask(id, relativeTo: homeTasks[index + offset].id, after: offset > 0)
    }

    func deleteHomeTask(_ task: CantripHomeTask) async -> Bool {
        guard !isMutating else { return false }
        isMutating = true
        defer { isMutating = false }
        do {
            try await performAuthenticated(allowFallback: false) {
                try await $0.deleteHomeTask(id: task.id)
            }
            homeTasks.removeAll { $0.id == task.id }
            homeDataError = nil
            return true
        } catch {
            homeDataError = error.localizedDescription
            return false
        }
    }

    func saveHomeTaskRecord(
        taskID: UUID, recordID: UUID?, values: [String: String]
    ) async -> Bool {
        guard !isMutating else { return false }
        isMutating = true
        defer { isMutating = false }
        do {
            let updated = try await performAuthenticated(allowFallback: false) { api in
                if let recordID {
                    return try await api.updateHomeTaskRecord(
                        taskID: taskID, recordID: recordID, values: values
                    )
                }
                return try await api.createHomeTaskRecord(taskID: taskID, values: values)
            }
            if let index = homeTasks.firstIndex(where: { $0.id == updated.id }) {
                // A single task comes back without its workspace cards; the next refresh rebuilds them.
                var updated = updated
                updated.workspaceCards = homeTasks[index].workspaceCards
                homeTasks[index] = updated
            }
            homeDataError = nil
            return true
        } catch {
            homeDataError = error.localizedDescription
            return false
        }
    }

    /// A record's weather and map cards (nil when the Mac can't answer them right now).
    func homeRecordCards(taskID: UUID, recordID: UUID) async -> (cards: [CantripCard], refreshAfter: Int)? {
        try? await performAuthenticated(allowFallback: false) {
            try await $0.homeRecordCards(taskID: taskID, recordID: recordID)
        }
    }

    func deleteHomeTaskRecord(taskID: UUID, recordID: UUID) async -> Bool {
        guard !isMutating else { return false }
        isMutating = true
        defer { isMutating = false }
        do {
            let updated = try await performAuthenticated(allowFallback: false) {
                try await $0.deleteHomeTaskRecord(taskID: taskID, recordID: recordID)
            }
            if let index = homeTasks.firstIndex(where: { $0.id == updated.id }) {
                // A single task comes back without its workspace cards; the next refresh rebuilds them.
                var updated = updated
                updated.workspaceCards = homeTasks[index].workspaceCards
                homeTasks[index] = updated
            }
            homeDataError = nil
            return true
        } catch {
            homeDataError = error.localizedDescription
            return false
        }
    }

    func deleteHomeArtifact(_ artifact: CantripHomeArtifact) async -> Bool {
        guard !isMutating else { return false }
        isMutating = true
        defer { isMutating = false }
        do {
            try await performAuthenticated(allowFallback: false) {
                try await $0.deleteHomeArtifact(id: artifact.id)
            }
            homeArtifacts.removeAll { $0.id == artifact.id }
            homeDataError = nil
            return true
        } catch {
            homeDataError = error.localizedDescription
            return false
        }
    }

    func homeArtifactThumbnail(_ artifact: CantripHomeArtifact) async -> CantripArtifactThumbnail? {
        let generation = configurationGeneration
        return await artifactThumbnails.thumbnail(for: artifact) { [weak self] in
            guard let self, generation == self.configurationGeneration else { throw CancellationError() }
            return try await self.performHistoryRead { try await $0.homeArtifactThumbnail(id: artifact.id) }
        }
    }

    /// The full image for the viewer, decoded off the main actor and kept in the image cache.
    func homeArtifactImage(_ artifact: CantripHomeArtifact) async throws -> UIImage {
        let identity = usageIdentity
        let key = "\(identity)/artifact/\(CantripArtifactThumbnailStore.key(artifact))" as NSString
        if let cached = imageCache.object(forKey: key) { return cached }
        let data = try await performHistoryRead { try await $0.homeArtifactData(id: artifact.id) }
        let image = try await Task.detached(priority: .userInitiated) {
            try ChatImageDecoder.decode(data, maximumDimension: GeneratedImagePreview.maximumDimension,
                                        maximumBytes: 20 * 1024 * 1024)
        }.value
        try Task.checkCancellation()
        guard identity == usageIdentity else { throw CancellationError() }
        imageCache.setObject(image, forKey: key, cost: image.cgImage.map { $0.bytesPerRow * $0.height } ?? data.count)
        return image
    }

    func linkPreviewImage(id: String) async throws -> UIImage {
        let identity = usageIdentity
        let key = "\(identity)/link-preview/\(id)" as NSString
        if let cached = imageCache.object(forKey: key) { return cached }
        let data = try await performHistoryRead { try await $0.linkPreviewImageData(id: id) }
        let image = try await Task.detached(priority: .userInitiated) {
            try ChatImageDecoder.decode(
                data,
                maximumDimension: 1200,
                maximumBytes: GeneratedImagePreview.maximumImageBytes
            )
        }.value
        try Task.checkCancellation()
        guard identity == usageIdentity else { throw CancellationError() }
        imageCache.setObject(image, forKey: key, cost: image.cgImage.map { $0.bytesPerRow * $0.height } ?? data.count)
        return image
    }

    /// An artifact's original file, or with `folder` a zip of its top-level folder, streamed into
    /// a private temporary folder for Save / Share (`CantripArtifactDownloadFolder.discard` after).
    /// A Mac from before downloads sends single files the older, in-memory way.
    func downloadHomeArtifact(_ artifact: CantripHomeArtifact, folder: Bool) async throws -> URL {
        let directory = try CantripArtifactDownloadFolder.make()
        do {
            guard homeArtifactsSupportDownloads else {
                guard !folder else {
                    throw CantripRemoteError.http(404, "Update Cantrip on the Mac to save whole folders.")
                }
                let data = try await performHistoryRead { try await $0.homeArtifactData(id: artifact.id) }
                let url = directory.appendingPathComponent(
                    CantripContentDisposition.sanitized(artifact.fileName) ?? "Artifact"
                )
                try data.write(to: url, options: [.atomic])
                return url
            }
            let fallback = folder ? "\(artifact.folder ?? "Artifacts").zip" : artifact.fileName
            return try await performHistoryRead {
                try await $0.downloadHomeArtifact(
                    id: artifact.id, folder: folder, fallbackName: fallback, into: directory
                )
            }
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    func homeArtifactFile(_ artifact: CantripHomeArtifact) async throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CantripHomeArtifacts", isDirectory: true)
            .appendingPathComponent(artifact.id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true
        )
        let source = URL(fileURLWithPath: artifact.relativePath)
        let ext = source.pathExtension
        let base = artifact.title.replacingOccurrences(
            of: #"[^A-Za-z0-9._ -]"#, with: "_", options: .regularExpression
        )
        let url = directory.appendingPathComponent(
            ext.isEmpty || base.lowercased().hasSuffix(".\(ext.lowercased())")
                ? base : "\(base).\(ext)"
        )
        if homeArtifactsSupportDownloads {
            // Streamed to disk, so a long video or recording never sits whole in memory.
            let incoming = directory.appendingPathComponent("incoming", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: incoming) }
            let downloaded = try await performHistoryRead {
                try await $0.downloadHomeArtifact(
                    id: artifact.id, folder: false, fallbackName: url.lastPathComponent, into: incoming
                )
            }
            try? FileManager.default.removeItem(at: url)
            try FileManager.default.moveItem(at: downloaded, to: url)
            return url
        }
        let data = try await performHistoryRead {
            try await $0.homeArtifactData(id: artifact.id)
        }
        try data.write(to: url, options: [.atomic])
        return url
    }

    /// Starts the next older page unless one is already loading, a failure is awaiting
    /// retry, or the start of history has been reached.
}
