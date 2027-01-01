import Combine
import Foundation
import SwiftUI

/// Familiar's three parts. On iPhone each opens from the home screen (back at top-left); on the
/// unfolded Duo, Suggestions and Dashboard share the left pane and Companion fills the right.
enum FamiliarSection: String, CaseIterable, Identifiable {
    case suggestions
    case dashboard
    case companion

    var id: Self { self }

    var title: String {
        switch self {
        case .suggestions: return "Suggestions"
        case .dashboard: return "Dashboard"
        case .companion: return "Companion"
        }
    }

    var symbol: String {
        switch self {
        case .suggestions: return "sparkles"
        case .dashboard: return "square.grid.2x2"
        case .companion: return "bubble.left.and.bubble.right"
        }
    }
}

/// Familiar's state on top of CantripRemoteModel: the Mac's suggestions and what the user
/// approved, the dashboard's Home task records, and the companion chat (the Familiar session).
@MainActor
final class FamiliarStore: ObservableObject {
    /// The open section on iPhone and the folded Duo; nil is the home screen.
    @Published var section: FamiliarSection?
    /// Set by the root view: the companion chat is on screen (iPhone section or Duo right pane).
    @Published var isCompanionVisible = false

    @Published var suggestions: [CantripSuggestion] = []
    @Published var snoozedCount: Int = 0
    @Published var suppressedTopics: [CantripSuppressedTopic] = []
    @Published var suggestionConfig: CantripSuggestionConfig = .init()
    @Published var scoutRunning: Bool = false
    @Published var supportsEditedApproval = false
    /// Suggestions approved on this device, newest first, with their outcome.
    @Published private(set) var approvals: [FamiliarApproval] = []
    /// Suggestion IDs with an action in flight (buttons show progress, no double taps).
    @Published private(set) var busySuggestionIDs: Set<String> = []
    @Published var editingSuggestion: CantripSuggestion?

    /// nil until the Mac answered once.
    @Published private(set) var dashboardTasks: [CantripHomeTask]?
    @Published private(set) var dashboardError: String?
    @Published var openedTile: FamiliarDashboardTile.Kind?
    /// Home's Upcoming list as the Mac sent it; nil until read, or on a Mac without it.
    /// The Mac calendar's events for the week; nil until read. `calendarNote` says why there are none.
    @Published private(set) var calendarEvents: [FamiliarCalendarEvent]?
    @Published private(set) var calendarNote: String?
    private var calendarRevision: String?
    @Published private(set) var upcoming: [CantripHomeUpcomingItem]?
    @Published private(set) var upcomingError: String?
    /// The Upcoming item a cancel is being sent for.
    @Published private(set) var upcomingChangingID: String?

    @Published var isRefreshing: Bool = false
    @Published var toastMessage: String?
    @Published var errorBanner: String?
    @Published var showingSettings: Bool = false
    @Published var showingVoiceMode: Bool = false
    /// Familiar's companion is the Familiar session only; specialist bots aren't part of it.
    let activeAgentID: String? = nil
    @Published var editingAgent: CantripSpecialistAgent?
    @Published var presentedCanvas: CantripInlineCanvas?
    @Published var pendingChatPrompt: String?
    @Published var chatScrollToLatestRequest: Int = 0

    func requestChatScrollToLatest() {
        chatScrollToLatestRequest += 1
    }

    private var suggestionsRevision: String?
    private var tasksRevision: String?
    private var upcomingRevision: String?
    private var pollTask: Task<Void, Never>?
    private var toastTask: Task<Void, Never>?
    private weak var remote: CantripRemoteModel?
    private var draftText: String = ""
    private var approvalsServer: UUID?
    private var transcriptObserver: AnyCancellable?

    var draft: String {
        get { draftText }
        set {
            objectWillChange.send()
            draftText = newValue
        }
    }

    func restoreConversation() async {
        guard let remote, remote.isConfigured else { return }
        await remote.selectFamiliar()
    }

    func serverChanged() {
        draftText = ""
        pendingChatPrompt = nil
        editingSuggestion = nil
        openedTile = nil
        resetCache()
        section = nil
        loadApprovals()
    }

    var isPolling: Bool {
        pollTask != nil && !(pollTask?.isCancelled ?? true)
    }

    func attach(to remote: CantripRemoteModel, startPolling shouldPoll: Bool = true) {
        if self.remote === remote {
            if shouldPoll && !isPolling {
                startPolling()
            }
            return
        }
        self.remote = remote
        loadApprovals()
        // Each transcript change may finish an approved suggestion's reply.
        transcriptObserver = remote.$selectedSession
            .receive(on: RunLoop.main)
            .sink { [weak self] session in self?.resolveApprovals(session: session) }
        if shouldPoll {
            startPolling()
        }
    }

    #if DEBUG
    func setDashboardTasksForTesting(_ tasks: [CantripHomeTask]?) {
        dashboardTasks = tasks
    }
    #endif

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
        suggestionsRevision = nil
        tasksRevision = nil
        suggestions = []
        snoozedCount = 0
        suppressedTopics = []
        supportsEditedApproval = false
        dashboardTasks = nil
        dashboardError = nil
        upcoming = nil
        upcomingError = nil
        upcomingRevision = nil
        calendarEvents = nil
        calendarNote = nil
        calendarRevision = nil
    }

    func refreshAll(silent: Bool = false) async {
        guard let remote, remote.isConfigured else { return }
        if !silent { isRefreshing = true }
        defer { if !silent { isRefreshing = false } }

        async let suggestionsFetch: Void = refreshSuggestions(remote: remote, force: !silent)
        async let tasksFetch: Void = refreshDashboard(remote: remote, force: !silent)
        async let connectFetch: Void = remote.refreshFamiliarConnect()
        async let upcomingFetch: Void = refreshUpcoming(remote: remote, force: !silent)
        async let calendarFetch: Void = refreshCalendar(remote: remote, force: !silent)
        _ = await (suggestionsFetch, tasksFetch, connectFetch, upcomingFetch, calendarFetch)
        resolveApprovals(session: remote.selectedSession)
    }

    private func refreshSuggestions(remote: CantripRemoteModel, force: Bool) async {
        do {
            if let snapshot = try await remote.fetchHomeSuggestions(ifChangedFrom: force ? nil : suggestionsRevision) {
                applySuggestionsSnapshot(snapshot)
                if let capabilities = try? await remote.familiarSuggestionCapabilities() {
                    supportsEditedApproval = capabilities.supportsEditedApproval == true
                }
            }
            if errorBanner?.contains("suggestions") == true { errorBanner = nil }
        } catch {
            if !force { return }
            errorBanner = "Couldn't load suggestions: \(error.localizedDescription)"
        }
    }

    private func refreshDashboard(remote: CantripRemoteModel, force: Bool) async {
        do {
            if let snapshot = try await remote.familiarDashboardTasks(ifChangedFrom: force ? nil : tasksRevision) {
                tasksRevision = snapshot.revision
                dashboardTasks = snapshot.tasks
            }
            dashboardError = nil
        } catch CantripRemoteError.http(409, _) {
            dashboardError = "Turn on Cantrip Home on your Mac to see your trackers."
        } catch is CancellationError {
            return
        } catch {
            if dashboardTasks == nil { dashboardError = "Couldn't read your Mac: \(error.localizedDescription)" }
        }
    }

    private func refreshUpcoming(remote: CantripRemoteModel, force: Bool) async {
        guard upcomingChangingID == nil else { return }
        do {
            if let snapshot = try await remote.familiarUpcoming(ifChangedFrom: force ? nil : upcomingRevision) {
                upcomingRevision = snapshot.revision.isEmpty ? nil : snapshot.revision
                if upcoming != snapshot.items { upcoming = snapshot.items }
            }
            upcomingError = nil
        } catch CantripRemoteError.http(404, _) {
            // An older Mac without Upcoming: Coming up stays hidden.
            upcoming = nil
            upcomingError = nil
        } catch is CancellationError {
            return
        } catch {
            if force { upcomingError = CantripHomeUpcoming.errorMessage(error) }
        }
    }

    private func refreshCalendar(remote: CantripRemoteModel, force: Bool) async {
        do {
            let answer = try await remote.familiarCalendar(ifChangedFrom: force ? nil : calendarRevision)
            if answer.unchanged != true {
                calendarRevision = answer.revision
                if calendarEvents != answer.items { calendarEvents = answer.items }
                setCalendarNote(answer.note)
            } else if calendarNote == FamiliarCalendarResponse.unreadNote {
                setCalendarNote(nil)
            }
        } catch CantripRemoteError.http(404, _) {
            calendarEvents = nil
            calendarRevision = nil
            setCalendarNote(FamiliarCalendarResponse.olderMacNote)
        } catch is CancellationError {
            return
        } catch {
            // Events already shown stay; an empty week must not look like a free one.
            if calendarEvents == nil { setCalendarNote(FamiliarCalendarResponse.unreadNote) }
        }
    }

    private func setCalendarNote(_ note: String?) {
        if calendarNote != note { calendarNote = note }
    }

    /// One-off things set up for you (a reminder Familiar created, a Home task that runs once), from
    /// Upcoming: a Home task whose schedule is `once`, not paused. The Mac's own repeating jobs,
    /// trackers and coding-tab steps stay out.
    var comingUp: [CantripHomeUpcomingItem] { Self.comingUp(upcoming: upcoming, tasks: dashboardTasks) }

    nonisolated static func comingUp(upcoming: [CantripHomeUpcomingItem]?, tasks: [CantripHomeTask]?) -> [CantripHomeUpcomingItem] {
        guard let upcoming, let tasks else { return [] }
        let once = Set(tasks.filter { $0.schedule.kind == .once }.map { "task:\($0.id.uuidString)" })
        return upcoming.filter { $0.kind == "task" && $0.group != .paused && once.contains($0.id) }
    }

    /// Cancels (or pauses, in the Mac's words) an item after the row asked. The Mac's answer
    /// replaces the list; what it did, or why it failed, shows as a toast.
    func changeUpcoming(_ item: CantripHomeUpcomingItem, _ action: CantripHomeUpcoming.Action) async {
        guard let remote, upcomingChangingID == nil else { return }
        upcomingChangingID = item.id
        let message = action == .cancel ? await remote.cancelHomeUpcoming(id: item.id) : await remote.resumeHomeUpcoming(id: item.id)
        upcomingChangingID = nil
        if let message {
            upcoming = remote.homeUpcoming
            upcomingRevision = nil
            showToast(message)
            await refreshDashboard(remote: remote, force: true)
        } else if let problem = remote.homeUpcomingError {
            showToast(problem)
        }
    }

    /// The week ahead: calendar events, dated tracker records and Coming up, soonest first.
    var weekItems: [FamiliarWeekItem] {
        FamiliarWeekItem.build(dashboardTiles, reminders: comingUp, events: calendarEvents ?? [])
    }

    /// The next thing in the week that hasn't passed (all-day items count for their whole day).
    var nextWeekItem: FamiliarWeekItem? {
        let now = Date()
        return weekItems.first { !$0.hasTime || $0.date >= now }
    }

    var dashboardTiles: [FamiliarDashboardTile] {
        FamiliarDashboard.tiles(tasks: dashboardTasks, error: dashboardError)
    }

    func task(_ id: UUID) -> CantripHomeTask? {
        dashboardTasks?.first { $0.id == id }
    }

    // MARK: - Suggestions

    /// Approve starts the work on the Mac; nothing runs before this. `editedPrompt` replaces an
    /// `ask` suggestion's prompt (only offered when the Mac supports it).
    func approveSuggestion(_ suggestion: CantripSuggestion, editedPrompt: String? = nil) async {
        guard let remote, !busySuggestionIDs.contains(suggestion.id) else { return }
        busySuggestionIDs.insert(suggestion.id)
        defer { busySuggestionIDs.remove(suggestion.id) }
        let edited = editedPrompt.map(FamiliarApprovalOutcome.normalized).flatMap { $0.isEmpty ? nil : $0 }
        do {
            let result = try await remote.approveFamiliarSuggestion(id: suggestion.id, editedPrompt: edited)
            suggestions.removeAll { $0.id == suggestion.id }
            suggestionsRevision = nil
            var approval = FamiliarApproval(
                id: suggestion.id, title: FamiliarRedaction.redact(suggestion.title), summary: FamiliarRedaction.redact(suggestion.summary), category: suggestion.category,
                kind: suggestion.action.kind, prompt: edited ?? suggestion.action.prompt, taskID: suggestion.action.taskID,
                approvedAt: Date(), edited: edited != nil, state: .queued, outcome: nil, finishedAt: nil
            )
            switch result.result {
            case "sent":
                approval.state = .queued
            case "started":
                approval.state = .working
                approval.outcome = result.message
            case "open":
                approval.state = .opened
                approval.outcome = result.url.flatMap { URL(string: $0)?.host() }.map { "Opened \($0)." } ?? "Opened the link."
                approval.finishedAt = Date()
                if let raw = result.url, let url = URL(string: raw), ["https", "http"].contains(url.scheme?.lowercased() ?? "") {
                    #if canImport(UIKit)
                    await UIApplication.shared.open(url)
                    #endif
                }
            case "openSpace":
                approval.state = .opened
                approval.outcome = "This opens a Space, which lives in Cantrip Agent now."
                approval.finishedAt = Date()
            default:
                approval.state = .done
                approval.outcome = result.message
                approval.finishedAt = Date()
            }
            approvals = FamiliarApprovalOutcome.inserting(approval, into: approvals)
            saveApprovals()
            showToast(result.message ?? "Approved")
            resolveApprovals(session: remote.selectedSession)
        } catch {
            showToast(error.localizedDescription)
        }
    }

    func dismissSuggestion(_ suggestion: CantripSuggestion, muteTopic: Bool) async {
        guard let remote, !busySuggestionIDs.contains(suggestion.id) else { return }
        busySuggestionIDs.insert(suggestion.id)
        defer { busySuggestionIDs.remove(suggestion.id) }
        do {
            let snap = try await remote.dismissHomeSuggestion(id: suggestion.id, muteTopic: muteTopic)
            applySuggestionsSnapshot(snap)
            showToast(muteTopic ? "Won't suggest this again" : "Dismissed. Similar ones stay hidden for a week.")
        } catch {
            showToast(error.localizedDescription)
        }
    }

    func snoozeSuggestion(_ suggestion: CantripSuggestion, hours: Double) async {
        guard let remote, !busySuggestionIDs.contains(suggestion.id) else { return }
        busySuggestionIDs.insert(suggestion.id)
        defer { busySuggestionIDs.remove(suggestion.id) }
        do {
            let snap = try await remote.snoozeHomeSuggestion(id: suggestion.id, hours: hours)
            applySuggestionsSnapshot(snap)
            showToast(hours < 12 ? "Later: back in \(Int(hours)) hours" : "Later: back tomorrow")
        } catch {
            showToast(error.localizedDescription)
        }
    }

    func clearApproval(_ id: String) {
        approvals.removeAll { $0.id == id }
        saveApprovals()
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
            showToast("Looking for suggestions…")
        } catch {
            showToast(error.localizedDescription)
        }
    }

    private func applySuggestionsSnapshot(_ snap: CantripSuggestionsSnapshot) {
        suggestionsRevision = snap.revision
        suggestions = snap.suggestions
        snoozedCount = snap.snoozedCount
        suggestionConfig = snap.config
        suppressedTopics = snap.suppressedTopics
        scoutRunning = snap.scoutRunning
    }

    // MARK: - Approvals

    private func loadApprovals() {
        approvalsServer = remote?.selectedServerID
        if let remote, !remote.servers.servers.isEmpty {
            FamiliarApprovalStore.prune(keeping: Set(remote.servers.servers.map(\.id)))
        }
        approvals = FamiliarApprovalStore.load(server: approvalsServer)
    }

    private func saveApprovals() {
        FamiliarApprovalStore.save(approvals, server: approvalsServer)
    }

    /// Fills in outcomes from the Familiar transcript (chat approvals) and Home's task runs.
    func resolveApprovals(session: CantripRemoteSession?) {
        guard approvals.contains(where: { $0.state == .queued || $0.state == .working }) else { return }
        let turns: [FamiliarApprovalOutcome.Turn]? = session.flatMap { session in
            session.isFamiliar == true || session.id == CantripFamiliarIdentity.sessionID
                ? session.transcript.map { .init(role: $0.role, text: $0.text) } : nil
        }
        let updated = approvals.map { approval -> FamiliarApproval in
            if approval.kind == "runTask" {
                guard dashboardTasks != nil, let id = approval.taskID.flatMap(UUID.init(uuidString:)) else { return approval }
                return FamiliarApprovalOutcome.resolve(approval, task: task(id))
            }
            guard let turns, let session else { return approval }
            return FamiliarApprovalOutcome.resolve(approval, turns: turns, streaming: session.isStreaming,
                                                   queuedCount: session.queuedCount)
        }
        if updated != approvals {
            approvals = updated
            saveApprovals()
        }
    }

    // MARK: - Companion

    /// Opens the companion with a question about a card or tile, ready to send.
    func askFamiliarInChat(_ prompt: String) {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        section = .companion
        requestChatScrollToLatest()
        pendingChatPrompt = trimmed
    }

    /// Opens the companion at the approved suggestion's conversation.
    func openCompanion() {
        section = .companion
        requestChatScrollToLatest()
    }

    // Spaces moved out of Familiar: a Space a reply mentions opens in Cantrip Agent.
    var spaces: [CantripSpaceSummary] { [] }
    func openSpace(id: String) { showToast("Spaces open in Cantrip Agent.") }
    func openSpaceBesideChat(id: String) { openSpace(id: id) }
    func pinCanvasToDuoPane(_ canvas: CantripInlineCanvas) { presentedCanvas = canvas }
    func saveCanvasAsSpace(_ canvas: CantripInlineCanvas) async {
        guard let remote else { return }
        do {
            let detail = try await remote.saveCanvasAsSpace(canvas)
            showToast("Saved “\(detail.space.name)” to Spaces in Cantrip Agent")
        } catch {
            showToast("Couldn't save Space: \(error.localizedDescription)")
        }
    }
    func selectAgent(_ id: String?) {
        Task { await remote?.selectFamiliar() }
    }

    /// Routes a tapped Familiar notification: suggestions open Suggestions, replies the companion.
    func handleNotificationTarget(_ target: CantripNotificationTarget) async {
        showingSettings = false
        showingVoiceMode = false
        editingSuggestion = nil
        openedTile = nil
        if target.kind == "proactiveSuggestion" {
            section = .suggestions
            await refreshAll(silent: false)
        } else {
            section = .companion
            requestChatScrollToLatest()
            remote?.setVisibleTab(CantripFamiliarIdentity.sessionID)
        }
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
