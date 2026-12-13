import Combine
import Foundation
import SwiftUI

enum FamiliarTab: String, CaseIterable, Identifiable {
    case home
    case team
    case spaces
    case connect

    var id: Self { self }

    var title: String {
        switch self {
        case .home: return "Home"
        case .team: return "Team"
        case .spaces: return "Spaces"
        case .connect: return "Connect"
        }
    }

    var symbol: String {
        switch self {
        case .home: return "sparkles"
        case .team: return "person.2.wave.2"
        case .spaces: return "square.grid.2x2"
        case .connect: return "circle.hexagongrid"
        }
    }

    var atmosphereTab: FamiliarAtmosphereTab {
        switch self {
        case .home: return .home
        case .team: return .team
        case .spaces: return .spaces
        case .connect: return .connect
        }
    }
}

/// Coordinates Familiar's Atmosphere shell, Home concierge, Mascot Team rooms, Live Spaces,
/// Duo 60/40 right pane, and Plug-and-Play Connect hub on top of CantripRemoteModel.
@MainActor
final class FamiliarStore: ObservableObject {
    @Published var selectedTab: FamiliarTab = .home
    @Published var spaces: [CantripSpaceSummary] = []
    @Published var suggestions: [CantripSuggestion] = []
    @Published var snoozedCount: Int = 0
    @Published var suppressedTopics: [CantripSuppressedTopic] = []
    @Published var suggestionConfig: CantripSuggestionConfig = .init()
    @Published var scoutRunning: Bool = false
    @Published var activeSpaceID: String?
    @Published var activeSpaceDetail: CantripSpaceDetail?
    @Published var dismissedSpaceBySwipe: Bool = false
    @Published var activeViewID: String?
    @Published var isLoadingSpace: Bool = false
    @Published var isRefreshing: Bool = false
    @Published var toastMessage: String?
    @Published var errorBanner: String?
    @Published var showingSettings: Bool = false
    @Published var showingNewSpaceSheet: Bool = false
    @Published var showingVoiceMode: Bool = false
    @Published var showingAgentCreator: Bool = false
    @Published var showingRuleLibrary: Bool = false
    @Published var showingPulseSheet: Bool = false
    @Published var editingAgent: CantripSpecialistAgent?
    @Published var mascotPickerAgent: CantripSpecialistAgent?
    /// Active Specialist Agent ID in Familiar Home; nil = Familiar Main Feed.
    @Published var activeAgentID: String?
    /// Active Team room ID on the Team tab.
    @Published var selectedTeamRoomID: String?
    /// Right 40% split pane on unfolded Duo (Space, pinned Inline Canvas, or Shared Context).
    @Published var duoRightPane: FamiliarRightPaneContent?
    /// Sheet inspector for Shared Context chips on folded/compact screens.
    @Published var presentedSharedContext: FamiliarSharedContextModel?
    @Published var pendingChatPrompt: String?
    @Published var chatScrollToLatestRequest: Int = 0

    func requestChatScrollToLatest() {
        chatScrollToLatestRequest += 1
    }

    private var spacesRevision: String?
    private var suggestionsRevision: String?
    private var pollTask: Task<Void, Never>?
    private var spaceRevalidateTask: Task<Void, Never>?
    private var toastTask: Task<Void, Never>?
    private weak var remote: CantripRemoteModel?

    var pinnedSpaces: [CantripSpaceSummary] {
        spaces.filter(\.pinned)
    }

    var activeAmbientDomain: FamiliarAmbientDomain {
        let activeName = activeAgentID.flatMap { id in remote?.agents.first(where: { $0.id == id })?.name }
        return FamiliarAmbientDomain.resolve(tab: selectedTab.atmosphereTab, agentName: activeName)
    }

    func selectAgent(_ id: String?) {
        activeAgentID = id
        selectedTab = .home
        guard let remote else { return }
        Task {
            if let id {
                await remote.selectAgent(id: id)
            } else {
                await remote.selectFamiliar()
            }
        }
    }

    func attach(to remote: CantripRemoteModel) {
        guard self.remote !== remote else { return }
        self.remote = remote
        startPolling()
    }

    func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.refreshAll(silent: true)
                try? await Task.sleep(for: .seconds(8))
            }
        }
    }

    func resetCache() {
        spaceRevalidateTask?.cancel()
        spaceRevalidateTask = nil
        spacesRevision = nil
        suggestionsRevision = nil
        spaces = []
        suggestions = []
        snoozedCount = 0
        suppressedTopics = []
        activeSpaceID = nil
        activeSpaceDetail = nil
        activeViewID = nil
    }

    func refreshAll(silent: Bool = false) async {
        guard let remote, remote.isConfigured else { return }
        if !silent { isRefreshing = true }
        defer { if !silent { isRefreshing = false } }

        async let spacesFetch: Void = refreshSpaces(remote: remote, force: !silent)
        async let suggestionsFetch: Void = refreshSuggestions(remote: remote, force: !silent)
        async let viewsFetch: Void = remote.refreshHomeViews()
        async let goalsFetch: Void = remote.refreshHomeGoals(force: !silent)
        async let decisionsFetch: Void = remote.refreshHomeDecisions(force: !silent)
        async let leasesFetch: Void = remote.refreshHomeLeases(force: !silent)
        async let teamFetch: Void = remote.refreshFamiliarTeam(force: !silent)
        async let connectFetch: Void = remote.refreshFamiliarConnect()
        let needsAgentsRefresh = !silent || remote.agents.isEmpty || remote.agentsRevision == nil
        async let agentsFetch: Void = {
            if needsAgentsRefresh {
                await remote.refreshAgentsAndRules(silent: silent)
            }
        }()
        _ = await (spacesFetch, suggestionsFetch, viewsFetch, goalsFetch, decisionsFetch, leasesFetch, teamFetch, connectFetch, agentsFetch)

        if selectedTeamRoomID == nil {
            selectedTeamRoomID = remote.familiarTeamRooms.first?.id
        }

        let visibleSpaceID: String? = activeSpaceID ?? {
            if case .space(let id) = duoRightPane { return id }
            return nil
        }()
        if let openID = visibleSpaceID,
           let summary = spaces.first(where: { $0.id == openID }),
           let current = activeSpaceDetail,
           current.space.id == openID,
           (summary.bundleRevision != current.bundle.revision
            || summary.stateRevision != current.stateRevision
            || summary.refreshedAt != current.space.refreshedAt) {
            await reloadActiveSpace(id: openID, silent: true)
        }
    }

    private func refreshSpaces(remote: CantripRemoteModel, force: Bool) async {
        do {
            if let snapshot = try await remote.fetchHomeSpaces(ifChangedFrom: force ? nil : spacesRevision) {
                spacesRevision = snapshot.revision
                spaces = snapshot.spaces
            }
            if errorBanner?.contains("Spaces") == true { errorBanner = nil }
        } catch {
            if !force { return }
            errorBanner = "Couldn't load Spaces: \(error.localizedDescription)"
        }
    }

    private func refreshSuggestions(remote: CantripRemoteModel, force: Bool) async {
        do {
            if let snapshot = try await remote.fetchHomeSuggestions(ifChangedFrom: force ? nil : suggestionsRevision) {
                suggestionsRevision = snapshot.revision
                suggestions = snapshot.suggestions
                snoozedCount = snapshot.snoozedCount
                suggestionConfig = snapshot.config
                suppressedTopics = snapshot.suppressedTopics
                scoutRunning = snapshot.scoutRunning
            }
        } catch {
            if !force { return }
            errorBanner = "Couldn't load suggestions: \(error.localizedDescription)"
        }
    }

    // MARK: - Spaces actions

    func openSpace(id: String) {
        dismissedSpaceBySwipe = false
        activeSpaceID = id
        Task { await reloadActiveSpace(id: id, silent: false) }
    }

    func openSpaceBesideChat(id: String) {
        duoRightPane = .space(id: id)
        if activeSpaceDetail?.space.id != id {
            Task { await reloadPaneSpace(id: id) }
        }
    }

    func pinCanvasToDuoPane(_ canvas: CantripInlineCanvas) {
        duoRightPane = .canvas(canvas)
        showToast("Pinned \(canvas.title) to Duo pane")
    }

    func inspectSharedContext(_ context: FamiliarSharedContextModel, preferSplitPane: Bool) {
        if preferSplitPane {
            duoRightPane = .sharedContext(context)
        } else {
            presentedSharedContext = context
        }
    }

    func closeDuoRightPane() {
        duoRightPane = nil
    }

    func saveCanvasAsSpace(_ canvas: CantripInlineCanvas) async {
        guard let remote else { return }
        do {
            let detail = try await remote.saveCanvasAsSpace(canvas)
            replaceSpaceSummary(detail.space)
            spacesRevision = nil
            showToast("Saved “\(detail.space.name)” to Spaces")
        } catch {
            showToast("Couldn't save Space: \(error.localizedDescription)")
        }
    }

    func closeSpace(bySwipe: Bool = false) {
        dismissedSpaceBySwipe = bySwipe
        activeSpaceID = nil
        if case .space = duoRightPane {
            // Keep right pane detail if still pinned beside chat.
        } else {
            spaceRevalidateTask?.cancel()
            spaceRevalidateTask = nil
            activeSpaceDetail = nil
        }
    }

    func reloadPaneSpace(id: String) async {
        guard let remote else { return }
        do {
            let knownBundle = activeSpaceDetail?.space.id == id ? activeSpaceDetail?.bundle : nil
            let detail = try await remote.fetchHomeSpace(id: id, knownBundle: knownBundle, revalidate: true)
            guard activeSpaceID == id || duoRightPane == .space(id: id) else { return }
            activeSpaceDetail = detail
            replaceSpaceSummary(detail.space)
            if detail.needsImmediateRevalidate() {
                scheduleSpaceRevalidate(id: id, bundle: detail.bundle)
            }
        } catch {
            showToast("Couldn't load Space: \(error.localizedDescription)")
        }
    }

    func reloadActiveSpace(id: String, silent: Bool) async {
        guard let remote else { return }
        if !silent { isLoadingSpace = true }
        defer { if !silent { isLoadingSpace = false } }
        do {
            let existing = activeSpaceDetail?.space.id == id ? activeSpaceDetail : nil
            let previousBundleRev = existing?.bundle.revision
            let detail = try await remote.fetchHomeSpace(id: id, knownBundle: existing?.bundle, revalidate: !silent)
            guard activeSpaceID == id || duoRightPane == .space(id: id) else { return }
            activeSpaceDetail = detail
            replaceSpaceSummary(detail.space)
            if let previousBundleRev, previousBundleRev != detail.bundle.revision {
                showToast("Updated \(detail.space.name)")
            }
            if !silent && detail.needsImmediateRevalidate() {
                scheduleSpaceRevalidate(id: id, bundle: detail.bundle)
            }
        } catch {
            if !silent { showToast("Couldn't open Space: \(error.localizedDescription)") }
        }
    }

    private func scheduleSpaceRevalidate(id: String, bundle: CantripSpaceBundle) {
        spaceRevalidateTask?.cancel()
        spaceRevalidateTask = Task { [weak self] in
            guard let self, let remote = self.remote, !Task.isCancelled else { return }
            do {
                let refreshed = try await remote.refreshHomeSpace(id: id, knownBundle: bundle)
                guard !Task.isCancelled else { return }
                if self.activeSpaceID == id || self.duoRightPane == .space(id: id) {
                    self.activeSpaceDetail = refreshed
                }
                self.replaceSpaceSummary(refreshed.space)
            } catch {
                // Silent stale-while-revalidate: cached Space data is already visible.
            }
        }
    }

    func refreshActiveSpaceSources() async -> CantripSpaceDetail? {
        let targetID: String? = activeSpaceID ?? {
            if case .space(let id) = duoRightPane { return id }
            return nil
        }()
        guard let remote, let id = targetID else { return nil }
        do {
            let knownBundle = activeSpaceDetail?.space.id == id ? activeSpaceDetail?.bundle : nil
            let detail = try await remote.refreshHomeSpace(id: id, knownBundle: knownBundle)
            if activeSpaceID == id || duoRightPane == .space(id: id) { activeSpaceDetail = detail }
            replaceSpaceSummary(detail.space)
            return detail
        } catch {
            showToast("Refresh failed: \(error.localizedDescription)")
            return nil
        }
    }

    func saveSpaceState(id: String, patch: [String: CantripAnyJSON]?, replace: [String: CantripAnyJSON]?) async throws -> CantripSpaceStateResponse {
        guard let remote else { throw CantripRemoteError.rejected("Not paired to a Cantrip Mac.") }
        let expected = activeSpaceDetail?.space.id == id ? activeSpaceDetail?.stateRevision : nil
        let response = try await remote.saveHomeSpaceState(id: id, patch: patch, replace: replace, stateRevision: expected)
        if var detail = activeSpaceDetail, detail.space.id == id {
            detail.state = response.state
            detail.stateRevision = response.stateRevision
            detail.space.stateRevision = response.stateRevision
            activeSpaceDetail = detail
            replaceSpaceSummary(detail.space)
        }
        return response
    }

    func togglePinSpace(id: String) async {
        guard let remote, let current = spaces.first(where: { $0.id == id }) else { return }
        do {
            let updated = try await remote.setHomeSpacePinned(id: id, pinned: !current.pinned)
            replaceSpaceSummary(updated)
            if var detail = activeSpaceDetail, detail.space.id == id {
                detail.space = updated
                activeSpaceDetail = detail
            }
            spacesRevision = nil
            await refreshSpaces(remote: remote, force: true)
            showToast(updated.pinned ? "Pinned \(updated.name)" : "Unpinned \(updated.name)")
        } catch {
            showToast(error.localizedDescription)
        }
    }

    func deleteSpace(id: String) async {
        guard let remote else { return }
        do {
            try await remote.deleteHomeSpace(id: id)
            spaces.removeAll { $0.id == id }
            if activeSpaceID == id { closeSpace() }
            if duoRightPane == .space(id: id) { duoRightPane = nil }
            spacesRevision = nil
            showToast("Space deleted")
        } catch {
            showToast(error.localizedDescription)
        }
    }

    func runConfirmedSpaceAction(spaceID: String, actionID: String, input: String?) async throws -> CantripSpaceActionResult {
        guard let remote else { throw CantripRemoteError.rejected("Not paired to a Cantrip Mac.") }
        let result = try await remote.runHomeSpaceAction(spaceID: spaceID, actionID: actionID, input: input)
        if result.result == "sent" {
            closeSpace()
            selectedTab = .home
            requestChatScrollToLatest()
            showToast(result.message ?? "Sent to Familiar")
        } else if result.result == "started" {
            showToast(result.message ?? "Started in background")
        }
        return result
    }

    private func replaceSpaceSummary(_ summary: CantripSpaceSummary) {
        if let index = spaces.firstIndex(where: { $0.id == summary.id }) {
            spaces[index] = summary
        } else {
            spaces.insert(summary, at: 0)
        }
    }

    // MARK: - Suggestions actions

    func acceptSuggestion(_ suggestion: CantripSuggestion) async {
        guard let remote else { return }
        do {
            let result = try await remote.acceptHomeSuggestion(id: suggestion.id)
            suggestions.removeAll { $0.id == suggestion.id }
            suggestionsRevision = nil
            switch result.result {
            case "sent":
                showingPulseSheet = false
                selectedTab = .home
                requestChatScrollToLatest()
                showToast(result.message ?? "Started in Familiar")
                Task {
                    await remote.selectFamiliar()
                    await remote.refreshNow()
                }
            case "openSpace":
                showingPulseSheet = false
                if let spaceID = result.spaceID { openSpace(id: spaceID) }
            case "started":
                showToast(result.message ?? "Running in background")
            case "open":
                if let raw = result.url, let url = URL(string: raw) {
                    #if canImport(UIKit)
                    await UIApplication.shared.open(url)
                    #endif
                }
            default:
                showToast(result.message ?? "Done")
            }
        } catch {
            showToast(error.localizedDescription)
        }
    }

    func dismissSuggestion(_ suggestion: CantripSuggestion, muteTopic: Bool) async {
        guard let remote else { return }
        do {
            let snap = try await remote.dismissHomeSuggestion(id: suggestion.id, muteTopic: muteTopic)
            applySuggestionsSnapshot(snap)
            showToast(muteTopic ? "Muted topic “\(suggestion.topicKey)”" : "Dismissed")
        } catch {
            showToast(error.localizedDescription)
        }
    }

    func snoozeSuggestion(_ suggestion: CantripSuggestion, hours: Double) async {
        guard let remote else { return }
        do {
            let snap = try await remote.snoozeHomeSuggestion(id: suggestion.id, hours: hours)
            applySuggestionsSnapshot(snap)
            showToast(hours < 12 ? "Snoozed for \(Int(hours))h" : "Snoozed until tomorrow")
        } catch {
            showToast(error.localizedDescription)
        }
    }

    func unmuteTopic(_ topicKey: String) async {
        guard let remote else { return }
        do {
            let snap = try await remote.unmuteHomeSuggestionTopic(topicKey)
            applySuggestionsSnapshot(snap)
            showToast("Unmuted “\(topicKey)”")
        } catch {
            showToast(error.localizedDescription)
        }
    }

    func saveSuggestionConfig(_ config: CantripSuggestionConfig) async {
        guard let remote else { return }
        do {
            suggestionConfig = try await remote.updateHomeSuggestionConfig(config)
            showToast("Saved Scout settings")
        } catch {
            showToast(error.localizedDescription)
        }
    }

    func runScoutNow() async {
        guard let remote else { return }
        do {
            _ = try await remote.triggerProactiveScout()
            scoutRunning = true
            showToast("Scanning for suggestions…")
        } catch {
            showToast(error.localizedDescription)
        }
    }

    func askFamiliarInChat(_ prompt: String) {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        activeSpaceID = nil
        showingPulseSheet = false
        selectedTab = .home
        requestChatScrollToLatest()
        pendingChatPrompt = trimmed
    }

    /// Routes a tapped Familiar push notification to Live Pulse (for Scout suggestions) or Home
    /// (for finished replies and Bitwarden/policy approvals), dismissing overlays first.
    func handleNotificationTarget(_ target: CantripNotificationTarget) async {
        showingSettings = false
        showingNewSpaceSheet = false
        showingVoiceMode = false
        closeSpace()
        selectedTab = .home
        if target.kind == "proactiveSuggestion" {
            showingPulseSheet = true
            await refreshAll(silent: false)
        } else {
            showingPulseSheet = false
            requestChatScrollToLatest()
            remote?.setVisibleTab(CantripFamiliarIdentity.sessionID)
        }
    }

    func requestNewSpace(description: String) {
        let trimmed = description.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let prompt = """
        Build me an interactive Space (`cantrip-space`) for Familiar: \(trimmed)
        Make it self-contained, responsive and auto-scaling across iPhone and iPhone Duo (folded outer display, unfolded inner display, and bent book/tabletop poses using `.grid`, `.duo-split`, and `cantrip.viewport`), with no fixed pixel widths that overflow, and persist my interactions with `cantrip.state`.
        """
        askFamiliarInChat(prompt)
    }

    private func applySuggestionsSnapshot(_ snap: CantripSuggestionsSnapshot) {
        suggestionsRevision = snap.revision
        suggestions = snap.suggestions
        snoozedCount = snap.snoozedCount
        suggestionConfig = snap.config
        suppressedTopics = snap.suppressedTopics
        scoutRunning = snap.scoutRunning
    }

    func showToast(_ message: String) {
        toastMessage = message
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.8))
            guard !Task.isCancelled else { return }
            self?.toastMessage = nil
        }
    }
}
