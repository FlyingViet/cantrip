import Foundation
import Combine
import os

/// Multiple independent chat sessions: each has its own backends and
/// message list, so long-running work continues in one while you use
/// another. Persisted per-session; restored on launch.
@MainActor
final class SessionManager: ObservableObject {
    @Published var sessions: [ChatSession] = [] {
        // Auto-fork follows every tab, however it joined the list.
        didSet {
            for session in sessions where session.onQueuePlansChanged == nil { wireAutoFork(session) }
            syncProjectWorkdirsToRegistry()
        }
    }
    let homeSession: ChatSession
    /// Dedicated personal companion conversation for Familiar, separate from Cantrip Home.
    let familiarSession: ChatSession
    /// Dedicated isolated sessions for host-backed Specialist Agents, keyed by agent UUID.
    /// Excluded from `sessions` so git worktrees, ChildTabCoordinator, and FolderInstructions never touch Agents.
    @Published private(set) var agentSessions: [UUID: ChatSession] = [:]
    private var agentSessionSubscriptions: [UUID: [AnyCancellable]] = [:]
    /// Runs Home's scheduled tasks and incidents out of sight of the Home chat.
    let homeBackgroundSession: ChatSession
    /// Live hidden sessions, one per running Home background job; never tabs.
    @Published private(set) var homeRuns: [ChatSession] = []
    private var homeRunSubscriptions: [UUID: [AnyCancellable]] = [:]
    @Published var activeIndex = 0
    @Published var showingRemote = false
    @Published private(set) var anyStreaming = false
    @Published var tabActionError: String?
    /// Named groups for the tab lists, in display order (`TabSections.swift`).
    @Published var tabSections: [TabSection] = TabSectionStore.load()
    /// Child tabs: forks queued messages into their own tabs and merges them back.
    private(set) var childTabs: ChildTabCoordinator!
    /// `cantrip tab ask`: questions between tabs and their replies (TabInsight.swift).
    private(set) var tabAsks: TabAskCoordinator!
    /// The `HomeUpcoming` instance tracking scheduled steps and tab-owned waits for this manager.
    weak var upcoming: HomeUpcoming?
    /// Fires when any session's run completes (for notifications).
    var onAnyRunFinished: ((ChatSession) -> Void)?
    var onAnyInputNeeded: ((ChatSession, InputRequestSnapshot) -> Void)?
    var onAnyInputResolved: ((UUID) -> Void)?
    private var cancellables: Set<AnyCancellable> = []

    var managedSessions: [ChatSession] {
        sessions + [homeSession, familiarSession, homeBackgroundSession] + homeRuns + Array(agentSessions.values)
    }

    /// The chat an agent-style handoff runs in: a Specialist Agent's, or Cantrip Home's for a
    /// handoff Familiar gave to Cantrip.
    func agentHandoffSession(_ id: UUID) -> ChatSession? {
        agentSessions[id] ?? (id == homeSession.id ? homeSession : nil)
    }

    func managedSession(id: UUID) -> ChatSession? {
        if id == homeSession.id { return homeSession }
        if id == familiarSession.id { return familiarSession }
        if id == homeBackgroundSession.id { return homeBackgroundSession }
        if let agent = agentSessions[id] { return agent }
        if let run = homeRuns.first(where: { $0.id == id }) { return run }
        return sessions.first(where: { $0.id == id })
    }

    /// Live hidden-run IDs, readable off the main actor (history encoding runs on a queue).
    private nonisolated static let liveHomeRunIDs = OSAllocatedUnfairLock(initialState: Set<UUID>())
    /// Specialist Agent session IDs, readable off the main actor so agents never enter `sessions`.
    private nonisolated static let liveAgentSessionIDs = OSAllocatedUnfairLock(initialState: Set<UUID>())

    /// Home's conversations, Familiar's personal chat, Specialist Agent sessions, and Home's live
    /// background runs are never regular tabs.
    nonisolated static func isCantripHomeReserved(_ id: UUID) -> Bool {
        id == ChatSession.cantripHomeID || id == ChatSession.familiarID
            || id == ChatSession.cantripHomeBackgroundID
            || liveHomeRunIDs.withLock { $0.contains(id) }
            || liveAgentSessionIDs.withLock { $0.contains(id) }
            || SpecialistAgentRuntimeRegistry.isSpecialistAgentSession(id)
    }

    static func isCantripHomeReserved(_ session: ChatSession) -> Bool {
        isCantripHomeReserved(session.id) || session.isCantripHomeRun || session.isSpecialistAgent
    }

    /// Ensures a dedicated isolated `ChatSession` exists in `agentSessions` for `agent`.
    /// Never added to `sessions`.
    @discardableResult
    func ensureAgentSession(
        for agent: SpecialistAgent,
        makeSession: ((UUID) -> ChatSession)? = nil
    ) -> ChatSession {
        Self.liveAgentSessionIDs.withLock { _ = $0.insert(agent.id) }
        if let existing = agentSessions[agent.id] {
            existing.specialistAgentNameOverride = agent.name
            return existing
        }
        let session = makeSession?(agent.id) ?? ChatSession(id: agent.id, specialistAgentID: agent.id)
        session.specialistAgentNameOverride = agent.name
        session.workdir = agent.isFamiliarBot == true
            ? FamiliarBotNotebook.workspace(agent.id).path : CantripHomeStore.rootDirectory.path
        agentSessionSubscriptions[agent.id] = configure(session)
        agentSessions[agent.id] = session
        anyStreaming = managedSessions.contains { $0.isStreaming }
        return session
    }

    /// Removes an agent's dedicated session when the agent is deleted.
    func removeAgentSession(id: UUID) {
        if let session = agentSessions.removeValue(forKey: id) {
            session.cancel(keepQueue: false)
        }
        agentSessionSubscriptions[id] = nil
        Self.liveAgentSessionIDs.withLock { _ = $0.remove(id) }
        SpecialistAgentRuntimeRegistry.unregisterAgentSession(id)
        anyStreaming = managedSessions.contains { $0.isStreaming }
    }

    /// Reconciles `agentSessions` with the current list of persisted `SpecialistAgent` records.
    func syncAgentSessions(with agents: [SpecialistAgent], makeSession: ((UUID) -> ChatSession)? = nil) {
        let activeIDs = Set(agents.map(\.id))
        for existingID in Array(agentSessions.keys) where !activeIDs.contains(existingID) {
            removeAgentSession(id: existingID)
        }
        for agent in agents {
            _ = ensureAgentSession(for: agent, makeSession: makeSession)
        }
    }

    /// Keeps open coding project workdirs mirrored into `SpecialistAgentRuntimeRegistry` for the firewall.
    func syncProjectWorkdirsToRegistry() {
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        let paths = sessions.compactMap { session -> String? in
            guard !session.isPrivate, !session.isLocalPrivate, !session.isMuseTab else { return nil }
            let path = URL(fileURLWithPath: session.workdir).standardizedFileURL.path
            guard !path.isEmpty, path != "/", path != home else { return nil }
            return path
        }
        SpecialistAgentRuntimeRegistry.setProjectWorkdirs(paths)
        SpecialistAgentStore.shared.refreshRuntimeRegistry()
    }

    /// Starts tracking a hidden background run so pushes, input replies and Stop reach it.
    func adoptCantripHomeRun(_ session: ChatSession) {
        guard session.isCantripHomeRun, !homeRuns.contains(where: { $0 === session }) else { return }
        homeRunSubscriptions[session.id] = configure(session)
        homeRuns.append(session)
        Self.liveHomeRunIDs.withLock { _ = $0.insert(session.id) }
    }

    func releaseCantripHomeRun(_ session: ChatSession) {
        homeRunSubscriptions[session.id] = nil
        homeRuns.removeAll { $0 === session }
        Self.liveHomeRunIDs.withLock { _ = $0.remove(session.id) }
        anyStreaming = managedSessions.contains { $0.isStreaming }
    }

    var active: ChatSession {
        sessions[min(max(activeIndex, 0), sessions.count - 1)]
    }

    /// Which tabs are open (and which is active) survives restarts.
    /// Restoring from the transcript files alone reopened sessions the
    /// user had already closed — closing only archives, so the closed
    /// transcript was still among the newest files at next launch.
    private static let openIDsKey = "openSessionIDs"
    private static let activeIDKey = "activeSessionID"

    init(homeSession: ChatSession? = nil, familiarSession: ChatSession? = nil, homeBackgroundSession: ChatSession? = nil) {
        // Run zero-friction automatic JSON/JSONL -> state.sqlite migration once before restoring tabs.
        do {
            let report = try StateMigration.migrateIfNeeded()
            if !report.alreadyMigrated && report.totalItems > 0 {
                Log.write(
                    "state-store: migrated \(report.sessionsMigrated) sessions, \(report.messagesMigrated) messages, "
                    + "\(report.eventsMigrated) events, \(report.tasksMigrated) tasks (\(report.workspaceRecordsMigrated) records) "
                    + "to state.sqlite (backup: \(report.backupDirectory?.lastPathComponent ?? "none"))"
                )
            }
        } catch {
            Log.write("state-store: automatic migration failed: \(error.localizedDescription)")
        }
        self.homeSession = homeSession ?? ChatSession(id: ChatSession.cantripHomeID)
        self.familiarSession = familiarSession ?? ChatSession(id: ChatSession.familiarID)
        self.homeBackgroundSession = homeBackgroundSession
            ?? ChatSession(id: ChatSession.cantripHomeBackgroundID)
        // Register persisted specialist agent IDs BEFORE scanning chatsDir so agent transcripts
        // are never restored into `sessions`.
        let persistedAgents = SpecialistAgentStore.shared.agents
        Self.liveAgentSessionIDs.withLock { set in
            for agent in persistedAgents { set.insert(agent.id) }
        }
        SpecialistAgentStore.shared.refreshRuntimeRegistry()
        ClusterRunner.loadPlacements()
        let files = ((try? FileManager.default.contentsOfDirectory(
            at: Self.chatsDir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
            .filter { $0.pathExtension == "json" }
            .sorted { a, b in
                let ma = (try? a.resourceValues(forKeys: [.contentModificationDateKey])
                    .contentModificationDate) ?? .distantPast
                let mb = (try? b.resourceValues(forKeys: [.contentModificationDateKey])
                    .contentModificationDate) ?? .distantPast
                return ma < mb
            }
        let sqliteSessionIDs = StateStore.shared.listSessionIDs(includeHomeRuns: false)
        if let saved = CantripPaths.defaults.stringArray(forKey: Self.openIDsKey) {
            // Restore exactly the tabs that were open, in tab order —
            // skipping any whose transcript has since been deleted.
            var known = Set(files.map {
                $0.deletingPathExtension().lastPathComponent.uppercased()
            })
            for id in sqliteSessionIDs { known.insert(id.uuidString.uppercased()) }
            for idString in saved {
                guard let id = UUID(uuidString: idString),
                      !Self.isCantripHomeReserved(id), TabPlacements.hasLeft(id) == nil,
                      known.contains(id.uuidString.uppercased()) else { continue }
                adopt(ChatSession(id: id))
            }
        } else {
            // First launch with no saved tab list yet: restore newest non-reserved sessions.
            var orderedIDs = sqliteSessionIDs.filter { !Self.isCantripHomeReserved($0) }
            let seen = Set(orderedIDs)
            for file in files {
                if let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent),
                   !Self.isCantripHomeReserved(id), !seen.contains(id) {
                    orderedIDs.append(id)
                }
            }
            for id in orderedIDs.filter({ TabPlacements.hasLeft($0) == nil }).suffix(6) {
                adopt(ChatSession(id: id))
            }
        }
        if sessions.isEmpty { adopt(ChatSession()) }
        if let activeID = CantripPaths.defaults.string(forKey: Self.activeIDKey),
           let index = sessions.firstIndex(where: {
               $0.id.uuidString.caseInsensitiveCompare(activeID) == .orderedSame
           }) {
            activeIndex = index
        } else {
            activeIndex = sessions.count - 1
        }
        if !sessions.contains(where: \.isLocalPrivate) {
            adopt(ChatSession(id: ChatSession.privateLocalID))
        }
        configure(self.homeSession)
        configure(self.familiarSession)
        configure(self.homeBackgroundSession)
        syncAgentSessions(with: persistedAgents)
        syncProjectWorkdirsToRegistry()
        SpecialistAgentStore.shared.onAgentsChanged = { [weak self] updated in
            self?.syncAgentSessions(with: updated)
        }
        self.homeSession.moveAutomatedCantripHomeTurns(to: self.homeBackgroundSession)
        sessions = Self.keepingChildrenWithParents(sessions)
        persistOpenSessions()
        childTabs = ChildTabCoordinator(manager: self)
        childTabs.attach()
        tabAsks = TabAskCoordinator(manager: self)
        tabAsks.attach()
        ChatSession.tabContextProvider = { [weak self] session, prompt in self?.tabContextNotes(for: session, prompt: prompt) }
        ChatSession.queuedItemClaimedElsewhere = { [weak self] id in self?.childTabs.isForking(id) ?? false }
        ChatSession.openSessionMessagesProvider = { [weak self] id in
            guard let session = self?.managedSession(id: id), !session.isPrivate else { return nil }
            return session.messages
        }
        ChatSession.activePrivateSessionIDsProvider = { [weak self] in
            guard let self else { return [ChatSession.privateLocalID] }
            var ids = Set(self.managedSessions.filter { $0.isPrivate || $0.isLocalPrivate || $0.isFamiliarBot }.map(\.id))
            ids.insert(ChatSession.privateLocalID)
            return ids
        }
    }

    /// Loads an archived (closed) non-private tab's saved transcript without restoring
    /// the tab into the open tab list.
    nonisolated static func loadArchivedMessages(id: UUID) -> [ChatMessage]? {
        if !StateStore.isExcludedSession(id),
           let messages = try? StateStore.shared.loadMessages(sessionID: id),
           !messages.isEmpty {
            return messages
        }
        let url = chatsDir.appendingPathComponent("\(id.uuidString).json")
        guard let data = try? Data(contentsOf: url),
              let messages = try? JSONDecoder().decode([ChatMessage].self, from: data) else { return nil }
        return messages
    }

    /// Reads a child tab's full conversation (live when open, or from its archived transcript on
    /// disk when settled/closed) without restoring the child tab. Returns nil if the child isn't a
    /// non-private child of `parentID`.
    func readableChildConversation(childID: UUID, parentID: UUID,
                                   store: ChildTabStore = .shared) -> (record: ChildTab, messages: [ChatMessage], liveReplyID: UUID?, isOpen: Bool)? {
        guard let record = store.record(childID), record.parentID == parentID else { return nil }
        if let parent = managedSession(id: parentID), parent.isPrivate { return nil }
        if let open = sessions.first(where: { $0.id == childID }) {
            guard !open.isPrivate else { return nil }
            return (record, open.messages, open.liveReplyID, true)
        }
        let archived = Self.loadArchivedMessages(id: childID) ?? []
        return (record, archived, nil, false)
    }

    /// What `session`'s model hears about other tabs with its next message `prompt`: its child
    /// tabs' status, replies to its `tab ask` questions and the tabs the message @mentions.
    /// Short lines; it reads more on demand.
    func tabContextNotes(for session: ChatSession, prompt: String = "") -> String? {
        if session.isFamiliarBot { return nil }
        let watchNote: String? = session.isWatchVoice
            ? "(This is the dedicated Watch Voice tab — separate from Cantrip Home's main history. You have full access to all MCP tools, Cantrip CLI commands, and open project tabs: list open tabs with `\(TabInsight.command) tab list`, inspect one read-only with `\(TabInsight.command) tab read <ID>`, or ask a tab with `\(TabInsight.command) tab ask <ID> \"question\"`. Keep replies concise and spoken-friendly when answering Watch voice requests.)"
            : nil
        let parts = [
            watchNote,
            (session.isCantripHome || session.isFamiliar || session.isSpecialistAgent) ? nil : childTabs.contextNotes(for: session),
            tabAsks.notes(for: session.id),
            ClusterRunner.contextNote(for: session.id),
            session.isCantripHome ? MuseRequests.shared.notes() : nil,
            TabMentions.notes(for: session, prompt: prompt, manager: self),
        ].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: "\n\n")
    }

    // MARK: - Child tabs

    private func wireAutoFork(_ session: ChatSession) {
        session.onQueuePlansChanged = { [weak self] session in self?.childTabs?.considerAutoFork(session) }
    }

    /// The parent of an open child tab that is still running or waiting on its merge.
    func parentID(ofChild id: UUID) -> UUID? {
        ChildTabStore.shared.isActiveChild(id) ? ChildTabStore.shared.record(id)?.parentID : nil
    }

    /// Opens a new child tab right after its parent and its other children, in the parent's
    /// section. The parent stays selected.
    func placeChild(_ child: ChatSession, after parent: ChatSession) {
        let selectedID = showingRemote ? nil : active.id
        configure(child)
        try? child.saveSection(parent.tabMetadata.sectionID)
        let parentIndex = sessions.firstIndex { $0.id == parent.id } ?? (sessions.count - 1)
        let lastSibling = sessions.indices.last { parentID(ofChild: sessions[$0].id) == parent.id }
        sessions.insert(child, at: max(parentIndex, lastSibling ?? parentIndex) + 1)
        if let selectedID, let index = sessions.firstIndex(where: { $0.id == selectedID }) { activeIndex = index }
        anyStreaming = managedSessions.contains { $0.isStreaming }
        persistOpenSessions()
    }

    /// `list` with each open child right after its parent (children keep their order).
    static func keepingChildrenWithParents(_ list: [ChatSession]) -> [ChatSession] {
        let store = ChildTabStore.shared
        let openIDs = Set(list.map(\.id))
        func parent(_ session: ChatSession) -> UUID? {
            guard store.isActiveChild(session.id), let id = store.record(session.id)?.parentID,
                  openIDs.contains(id) else { return nil }
            return id
        }
        let children = list.filter { parent($0) != nil }
        guard !children.isEmpty else { return list }
        var result: [ChatSession] = []
        for session in list where parent(session) == nil {
            result.append(session)
            result += children.filter { parent($0) == session.id }
        }
        return result
    }


    /// After launch, each tab Cantrip quit with work in continues it: the interrupted run, then
    /// its queue. Tabs start a few seconds apart so their Copilot runtimes don't launch at once.
    func continueRestoredWork(after initialDelay: TimeInterval = 3, spacing: TimeInterval = 2) {
        for tab in sessions where ClusterRunner.mustWait(tab.id) { tab.childMergeHold = true }
        let tabs = ([homeSession, familiarSession] + sessions + Array(agentSessions.values)).filter(\.hasRestoredWork)
        guard !tabs.isEmpty else { return }
        Log.write("launch: continuing work restored in \(tabs.count) tab(s)")
        for (index, tab) in tabs.enumerated() {
            tab.continueAfterLaunch(after: initialDelay + spacing * Double(index))
        }
    }

    /// Home came from another device: what was queued there goes on here.
    func continueHome() {
        for tab in [homeSession, familiarSession] + Array(agentSessions.values) where tab.hasRestoredWork { tab.continueAfterLaunch(after: 1) }
    }

    /// Called after every tab mutation/selection, so a crash or force-quit
    /// still restores the right tabs.
    func persistOpenSessions() {
        CantripPaths.defaults.set(sessions.map(\.id.uuidString),
                                  forKey: Self.openIDsKey)
        let clamped = min(max(activeIndex, 0), sessions.count - 1)
        if sessions.indices.contains(clamped) {
            CantripPaths.defaults.set(sessions[clamped].id.uuidString,
                                      forKey: Self.activeIDKey)
        }
    }

    nonisolated static var chatsDir: URL {
        let dir = CantripPaths.cache("chats")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @discardableResult
    private func configure(_ session: ChatSession) -> [AnyCancellable] {
        session.upcoming = upcoming
        session.onRunFinished = { [weak self, weak session] in
            if let session { self?.onAnyRunFinished?(session) }
        }
        session.onInputNeeded = { [weak self, weak session] input in
            if let session { self?.onAnyInputNeeded?(session, input) }
        }
        session.onInputResolved = { [weak self] id in self?.onAnyInputResolved?(id) }
        if !Self.isCantripHomeReserved(session) { wireAutoFork(session) }
        // Forward child changes so views observing the manager re-render.
        let subscriptions = [
            session.objectWillChange
                .sink { [weak self] _ in self?.objectWillChange.send() },
            session.$isStreaming
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    self?.anyStreaming = self?.managedSessions.contains { $0.isStreaming } ?? false
                },
        ]
        if !session.isCantripHomeRun { cancellables.formUnion(subscriptions) }
        return subscriptions
    }

    func adopt(_ session: ChatSession) {
        configure(session)
        sessions.append(session)
    }

    /// Ensures the dedicated visible "Watch Voice" tab (`ChatSession.watchVoiceID`) exists in the
    /// open tab list without changing the user's currently selected tab.
    @discardableResult
    func ensureWatchVoiceSession() -> ChatSession {
        if let existing = sessions.first(where: \.isWatchVoice) { return existing }
        let selectedID = sessions.isEmpty ? nil : active.id
        let session = ChatSession(id: ChatSession.watchVoiceID)
        adopt(session)
        if let selectedID, let index = sessions.firstIndex(where: { $0.id == selectedID }), index != activeIndex {
            activeIndex = index
        }
        persistOpenSessions()
        return session
    }

    /// Shows the Muse tab (`MuseTab`) while Muse is on; hides it, keeping its history, while off.
    func setMuseTab(shown: Bool) {
        let index = sessions.firstIndex(where: \.isMuseTab)
        if shown, index == nil {
            adopt(ChatSession(id: ChatSession.museID))
            persistOpenSessions()
        } else if !shown, let index {
            let selectedID = active.id
            sessions.remove(at: index)
            if sessions.isEmpty { adopt(ChatSession()) }
            activeIndex = sessions.firstIndex(where: { $0.id == selectedID }) ?? min(index, sessions.count - 1)
            persistOpenSessions()
        }
    }

    @discardableResult
    func newSession() -> ChatSession {
        let session = ChatSession()
        adopt(session)
        activeIndex = sessions.count - 1
        showingRemote = false
        persistOpenSessions()
        return session
    }

    /// Adds a tab Cantrip Home opened, filed under a section. The selected tab stays selected:
    /// Home never switches what the user is looking at.
    @discardableResult
    func addTab(_ session: ChatSession, inSection sectionID: UUID?) throws -> ChatSession {
        if let sectionID, !tabSections.contains(where: { $0.id == sectionID }) { throw TabSectionError.unavailable }
        let selectedID = sessions.isEmpty ? nil : active.id
        adopt(session)
        if let selectedID, let index = sessions.firstIndex(where: { $0.id == selectedID }), index != activeIndex {
            activeIndex = index
        }
        persistOpenSessions()
        if let sectionID { try setSection(sectionID, for: session.id) }
        return session
    }

    func select(_ index: Int) {
        if sessions.indices.contains(index), sessions[index].isMuseTab { MuseTab.shared.viewed() }
        guard sessions.indices.contains(index) else { return }
        activeIndex = index
        showingRemote = false
        persistOpenSessions()
    }

    func select(_ id: UUID) {
        guard let index = sessions.firstIndex(where: { $0.id == id }) else {
            tabActionError = SessionTabError.unavailable.localizedDescription
            return
        }
        select(index)
    }

    func selectRemote() {
        showingRemote = true
    }

    func moveSession(_ id: UUID, relativeTo targetID: UUID, after: Bool) throws {
        guard let source = sessions.firstIndex(where: { $0.id == id }),
              sessions.contains(where: { $0.id == targetID }) else {
            throw SessionTabError.unavailable
        }
        guard id != targetID else { return }
        if parentID(ofChild: id) != nil {
            throw ChildTabError.notAllowed("A child tab stays under its parent tab until its work merges.")
        }
        // Beside a child tab means beside its parent's group: before the parent, or after its last child.
        var targetID = targetID
        var after = after
        if let parent = parentID(ofChild: targetID) {
            guard parent != id else { return }
            if after, let last = sessions.last(where: { $0.id == parent || parentID(ofChild: $0.id) == parent }) {
                targetID = last.id
            } else {
                targetID = parent
                after = false
            }
        }
        let selectedID = active.id
        var reordered = sessions
        let moved = reordered.remove(at: source)
        guard let target = reordered.firstIndex(where: { $0.id == targetID }) else {
            throw SessionTabError.unavailable
        }
        reordered.insert(moved, at: target + (after ? 1 : 0))
        // Dropping a tab beside another files it in that tab's section.
        if let target = sessions.first(where: { $0.id == targetID }), !Self.isCantripHomeReserved(moved),
           moved.tabMetadata.sectionID != sectionID(of: target) {
            try moved.saveSection(sectionID(of: target))
        }
        // A parent's children move with it.
        reordered = Self.keepingChildrenWithParents(reordered)
        for child in reordered where parentID(ofChild: child.id) == moved.id {
            try? child.saveSection(moved.tabMetadata.sectionID)
        }
        guard reordered.map(\.id) != sessions.map(\.id) else { return }
        sessions = reordered
        activeIndex = reordered.firstIndex(where: { $0.id == selectedID })!
        persistOpenSessions()
    }

    func selectPrevious() {
        if showingRemote {
            showingRemote = false
            activeIndex = sessions.count - 1
        } else if activeIndex == 0 {
            showingRemote = true
        } else {
            activeIndex -= 1
        }
        persistOpenSessions()
    }

    func selectNext() {
        if showingRemote {
            showingRemote = false
            activeIndex = 0
        } else if activeIndex == sessions.count - 1 {
            showingRemote = true
        } else {
            activeIndex += 1
        }
        persistOpenSessions()
    }

    func closeSelectedTab() {
        if showingRemote {
            showingRemote = false
        } else {
            close(activeIndex)
        }
    }

    /// Closing a tab ARCHIVES it — the transcript stays on disk and the
    /// session can be reopened from the history view's session list.
    func close(_ id: UUID) {
        guard let index = sessions.firstIndex(where: { $0.id == id }) else {
            tabActionError = SessionTabError.unavailable.localizedDescription
            return
        }
        close(index)
    }

    func close(_ index: Int) {
        guard sessions.indices.contains(index) else { return }
        let session = sessions[index]
        do {
            if session.isLocalPrivate {
                throw SessionModelSettingsError(409, "Private Local is a permanent tab and cannot be closed.")
            }
            if session.isMuseTab {
                throw SessionModelSettingsError(409, ChatSession.museTabPermanence)
            }
            try session.tabMetadata.requireUnlocked()
        }
        catch {
            tabActionError = error.localizedDescription
            return
        }
        let selectedID = active.id
        let closedWorkdir = session.workdir
        // A question this tab just answered is collected while the tab can still be read.
        tabAsks?.refresh()
        RemoteMVCCSnapshotHub.revokeSessionAcrossAllHubs(session.id)
        RemoteSSEBroker.shared.disconnectAndClear(sessionID: session.id)
        session.cancel()
        if session.isPrivate { session.deleteTranscript() } else {
            // A child tab's later steps go to the tab it worked for; any other tab's go to Home.
            let child = ChildTabStore.shared.record(session.id)
            let parent = child.flatMap { child in sessions.first { $0.id == child.parentID && $0.id != session.id } }
            let name = child.map { "“\(session.title)”, a child tab" + ($0.state == .discarded ? " whose work was discarded," : $0.branch.map { " on branch \($0)," } ?? "") } ?? "The tab “\(session.title)”"
            session.upcomingSource.rehome(tab: session.id, called: name, to: parent?.id ?? homeSession.id)
        }
        sessions.remove(at: index)
        MainTabGateRuntimeStore.shared.clear(sessionID: session.id)
        // Its backends are stopped, so the MCP relay no longer accepts them for this tab.
        WorkspaceSandboxRuntimeRegistry.shared.removeTab(id: session.id)
        LSPManager.shared.workspaceClosed(closedWorkdir, remainingOpenWorkdirs: sessions.map(\.workdir))
        childTabs?.sessionClosed(session.id)
        ClusterRunner.closed(session.id)
        if sessions.isEmpty { adopt(ChatSession()) }
        activeIndex = sessions.firstIndex(where: { $0.id == selectedID }) ?? min(index, sessions.count - 1)
        anyStreaming = managedSessions.contains { $0.isStreaming }
        persistOpenSessions()
    }

    // MARK: - Archived sessions (transcripts on disk, not open as tabs)

    struct ArchivedSession: Identifiable {
        let id: UUID
        let title: String
        let date: Date
        let messageCount: Int
    }

    /// What a transcript file says about itself, kept until the file changes. The toolbar's
    /// "Reopen session" menu lists archived sessions on every redraw.
    private struct TranscriptSummary {
        let modified: Date
        let size: Int
        /// nil when the file isn't a readable transcript.
        let messageCount: Int?
        let firstUserText: String?
    }
    private var transcriptSummaries: [UUID: TranscriptSummary] = [:]

    func archivedSessions() -> [ArchivedSession] {
        let openIDs = Set(sessions.map(\.id))
        var byID: [UUID: ArchivedSession] = [:]

        // Primary source: SQLite sessions table.
        for item in StateStore.shared.listArchivedSessions(excluding: openIDs) {
            guard !Self.isCantripHomeReserved(item.id), TabPlacements.hasLeft(item.id) == nil else { continue }
            let metadata = SessionTabMetadata.load(id: item.id)
            guard item.messageCount > 0 || metadata.customTitle != nil || metadata.isLocked else { continue }
            let title = metadata.customTitle ?? item.customTitle ?? item.firstUserText ?? (item.title.isEmpty ? "Untitled" : item.title)
            byID[item.id] = ArchivedSession(
                id: item.id,
                title: title,
                date: item.updatedAt,
                messageCount: item.messageCount
            )
        }

        // Legacy fallback: unmigrated JSON files in chats/.
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
        let files = ((try? FileManager.default.contentsOfDirectory(
            at: Self.chatsDir, includingPropertiesForKeys: Array(keys))) ?? [])
            .filter { $0.pathExtension == "json" }
        var present = Set<UUID>()
        for file in files {
            guard let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent),
                  !Self.isCantripHomeReserved(id), TabPlacements.hasLeft(id) == nil else { continue }
            present.insert(id)
            guard !openIDs.contains(id), byID[id] == nil else { continue }
            let values = try? file.resourceValues(forKeys: keys)
            let date = values?.contentModificationDate ?? .distantPast
            let size = values?.fileSize ?? -1
            let summary: TranscriptSummary
            if let cached = transcriptSummaries[id], cached.modified == date, cached.size == size {
                summary = cached
            } else {
                let messages = (try? Data(contentsOf: file))
                    .flatMap { try? JSONDecoder().decode([ChatMessage].self, from: $0) }
                summary = TranscriptSummary(
                    modified: date, size: size, messageCount: messages?.count,
                    firstUserText: messages?.first(where: { $0.role == .user }).map { String($0.text.prefix(60)) })
                transcriptSummaries[id] = summary
            }
            guard let messageCount = summary.messageCount else { continue }
            let metadata = SessionTabMetadata.load(id: id)
            guard messageCount > 0 || metadata.customTitle != nil || metadata.isLocked else { continue }
            let title = metadata.customTitle ?? summary.firstUserText ?? "Untitled"
            byID[id] = ArchivedSession(id: id, title: title, date: date, messageCount: messageCount)
        }
        transcriptSummaries = transcriptSummaries.filter { present.contains($0.key) }
        return byID.values.sorted { $0.date > $1.date }
    }

    /// Reopen an archived session as a tab (or select it if already open).
    func restore(_ id: UUID) {
        guard !Self.isCantripHomeReserved(id) else {
            tabActionError = "Cantrip Home is available only through its focused Remote mode."
            return
        }
        if let device = TabPlacements.hasLeft(id) {
            tabActionError = "This tab runs on \(device). Move it back to open it here."
            return
        }
        if let existing = sessions.firstIndex(where: { $0.id == id }) {
            activeIndex = existing
            persistOpenSessions()
            return
        }
        let session = ChatSession(id: id)
        adopt(session)
        activeIndex = sessions.count - 1
        persistOpenSessions()
        childTabs?.sessionOpened(session)
    }

    func deleteArchived(_ id: UUID) {
        guard id != ChatSession.privateLocalID, !Self.isCantripHomeReserved(id), TabPlacements.hasLeft(id) == nil,
              !sessions.contains(where: { $0.id == id }),
              !SessionTabMetadata.load(id: id).isLocked else {
            tabActionError = "Open tabs and locked tabs cannot be deleted from history."
            return
        }
        ChatSession(id: id).deleteTranscript()
    }
}
