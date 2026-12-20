import Combine
import Foundation
import SwiftUI

enum FamiliarTab: String, CaseIterable, Identifiable {
    case island
    case home
    case today
    case team
    case spaces
    case connect

    var id: Self { self }

    var title: String {
        switch self {
        case .island: return "Island"
        case .home: return "Familiar"
        case .today: return "Today"
        case .team: return "Team"
        case .spaces: return "Spaces"
        case .connect: return "Connect"
        }
    }

    var symbol: String {
        switch self {
        case .island: return "leaf"
        case .home: return "bubble.left"
        case .today: return "sun.max"
        case .team: return "person.2.wave.2"
        case .spaces: return "square.grid.2x2"
        case .connect: return "link"
        }
    }
}

/// Coordinates Familiar's Atmosphere shell, Home concierge, Mascot Team rooms, Live Spaces,
/// Duo 60/40 right pane, and Plug-and-Play Connect hub on top of CantripRemoteModel.
@MainActor
final class FamiliarStore: ObservableObject {
    /// The island is Familiar's home screen; `.home` is the conversation with Pip or a bot.
    @Published var selectedTab: FamiliarTab = .island
    /// The conversation was opened by tapping a villager, so Back returns to the island and the
    /// unfolded Duo keeps the island beside the chat.
    @Published var chatOpenedFromIsland = false
    /// A group chat opened by walking into its building: show its room beside (or above) the chat.
    @Published var roomOpenedFromIsland = false
    /// Tapped an empty lot: Team opens its new-room sheet.
    @Published var newRoomRequested = false
    /// Team was reached from the island (building or lot), so its back button returns there.
    @Published var teamOpenedFromIsland = false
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
    @Published var showingBotCreator = false
    @Published var botControls: CantripSpecialistAgent?
    @Published var showingRuleLibrary: Bool = false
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
    private var selectionTask: Task<Void, Never>?
    private var selectionRevision = 0
    private var draftByConversation: [String: String] = [:]

    var draft: String {
        get { draftByConversation[activeAgentID ?? CantripFamiliarIdentity.sessionID] ?? "" }
        set {
            objectWillChange.send()
            draftByConversation[activeAgentID ?? CantripFamiliarIdentity.sessionID] = newValue.isEmpty ? nil : newValue
        }
    }

    private func rememberSelection() {
        guard let server = remote?.selectedServerID else { return }
        UserDefaults.standard.set(activeAgentID, forKey: "familiar.bot.\(server.uuidString)")
    }

    func restoreConversation() async {
        guard let remote, let server = remote.selectedServerID, remote.isConfigured else { return }
        let revision = selectionRevision
        let saved = UserDefaults.standard.string(forKey: "familiar.bot.\(server.uuidString)")
        if saved != nil { await remote.refreshAgentsAndRules(silent: false) }
        guard !Task.isCancelled, server == remote.selectedServerID, revision == selectionRevision else { return }
        if let saved, remote.agents.contains(where: { $0.id == saved && !$0.canAccessCodingProjects }) {
            activeAgentID = saved
            await remote.selectAgent(id: saved)
        } else {
            activeAgentID = nil
            await remote.selectFamiliar()
        }
    }

    func serverChanged() {
        selectionTask?.cancel()
        selectionRevision += 1
        activeAgentID = nil
        draftByConversation = [:]
        pendingChatPrompt = nil
        botControls = nil
        editingAgent = nil
        showingBotCreator = false
        selectedTeamRoomID = nil
        duoRightPane = nil
        presentedSharedContext = nil
        resetCache()
        selectedTab = .island
    }

    var pinnedSpaces: [CantripSpaceSummary] {
        spaces.filter(\.pinned)
    }

    /// Tap a villager: open that bot's existing conversation (nil = Pip / main Familiar), or voice.
    func openFromIsland(agentID: String?, voice: Bool = false) {
        selectAgent(agentID)
        chatOpenedFromIsland = true
        if voice { showingVoiceMode = true }
    }

    /// Walked into a group chat's building: open that room in Team, with its 3D room shown.
    func openRoomFromIsland(_ roomID: String) {
        selectedTeamRoomID = roomID
        selectedTab = .team
        roomOpenedFromIsland = true
        teamOpenedFromIsland = true
    }

    func openNewRoomFromIsland() {
        selectedTab = .team
        roomOpenedFromIsland = false
        teamOpenedFromIsland = true
        newRoomRequested = true
    }

    func returnToIsland() {
        chatOpenedFromIsland = false
        roomOpenedFromIsland = false
        teamOpenedFromIsland = false
        selectedTab = .island
    }

    func selectAgent(_ id: String?) {
        selectionRevision += 1
        selectionTask?.cancel()
        if id != activeAgentID {
            closeDuoRightPane()
            pendingChatPrompt = nil
        }
        activeAgentID = id
        selectedTab = .home
        guard let remote else { return }
        rememberSelection()
        let load = id.flatMap { remote.showAgent($0) }
        selectionTask = Task {
            guard !Task.isCancelled else { return }
            if let load { await remote.loadSession(load) }
            if id == nil { await remote.selectFamiliar() }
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
                selectAgent(nil)
                requestChatScrollToLatest()
                showToast(result.message ?? "Started in Familiar")
            case "openSpace":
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
        selectedTab = .home
        requestChatScrollToLatest()
        pendingChatPrompt = trimmed
    }

    /// Routes a tapped Familiar push notification to Today (for Scout suggestions) or Home
    /// (for finished replies and Bitwarden/policy approvals), dismissing overlays first.
    func handleNotificationTarget(_ target: CantripNotificationTarget) async {
        selectionRevision += 1
        selectionTask?.cancel()
        botControls = nil
        editingAgent = nil
        showingBotCreator = false
        showingSettings = false
        showingNewSpaceSheet = false
        showingVoiceMode = false
        closeSpace()
        if target.kind == "proactiveSuggestion" {
            selectedTab = .today
            await refreshAll(silent: false)
        } else {
            activeAgentID = remote?.selectedAgentID
            rememberSelection()
            closeDuoRightPane()
            selectedTab = .home
            requestChatScrollToLatest()
            remote?.setVisibleTab(activeAgentID ?? CantripFamiliarIdentity.sessionID)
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
