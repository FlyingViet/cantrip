import AppKit
import SwiftUI

/// Window-level state shared by the Home window, its toolbar and the menu bar commands.
@MainActor
final class MacHomeNavigation: ObservableObject {
    static let windowID = "home"

    @Published var section: CantripHomeSection = .chat
    @Published var launchedSpaceID: String?
    @Published var showingBackground = false
    @Published var sheet: MacHomeSheet?
    /// Text to place in the composer when switching to Chat (from Tasks/Artifacts "+").
    @Published var composerPrefill: String?
    /// Bumped to move keyboard focus into the composer.
    @Published var composerFocusRequest = 0
    /// Keys typed while the sidebar list had focus, for the composer (never type-to-select).
    @Published var composerTyping: String?
    /// The last switch walked the sidebar with the arrow keys, so the list keeps focus.
    var switchedWithListKeys = false
    /// The project tab being renamed from the sidebar or the tab's More menu.
    @Published var renamingTab: CantripRemoteSession?
    /// A `cantrip pair` link opened on this Mac, waiting for the user to confirm.
    @Published var pairing: CantripPairingPrompt?
    /// Direct local mode (a model served on this Mac, not through Cantrip) fills the detail pane.
    @Published var showingDirectLocal = false
    @Published var showingDirectLocalSettings = false
    /// Familiar Atmosphere OS workspace on macOS (kept cleanly separate from Cantrip's dev tabs).
    @Published var showingFamiliar = false
    @Published var familiarTab: FamiliarAtmosphereTab = .home
    @Published var familiarTeamRoomID: String? = nil
    @Published var familiarRightPane: FamiliarRightPaneContent? = nil
    /// The open tab's terminal pane (`MacTerminalPane`), kept across tabs and launches.
    @Published var showingTerminal = UserDefaults.standard.bool(forKey: "cantrip.terminal.open") {
        didSet {
            UserDefaults.standard.set(showingTerminal, forKey: "cantrip.terminal.open")
            if showingTerminal, !oldValue { terminalWantsFocus = true }
        }
    }
    /// Concept 2 collapsible right Inspector pane (`Live` | `Spaces` | `Terminal`), persisted across launches.
    @Published var showingInspector = UserDefaults.standard.bool(forKey: "cantrip.inspector.open") {
        didSet {
            UserDefaults.standard.set(showingInspector, forKey: "cantrip.inspector.open")
        }
    }
    @Published var inspectorSegment: CantripInspectorSegment = .live
    @Published var inspectorSpaceID: String? = nil
    @Published var inspectedActivityMessageID: String? = nil
    @Published var agentInspectorSegment: CantripAgentInspectorSegment = .profile
    @Published var editingAgent: CantripSpecialistAgent? = nil
    /// The terminal was just opened, so its command line takes the cursor; a tab switch with it
    /// open leaves the cursor in the composer.
    var terminalWantsFocus = false
    /// The terminal's command line has the cursor.
    var terminalFocused = false
    private weak var env: HermesEnv?
    private weak var remote: CantripRemoteModel?
    /// The window's conversation: a switch updates it in the same update as the sidebar.
    weak var chat: ChatViewModel?

    /// Project tabs open in Home's detail pane; the lane records which one is showing.
    func attach(env: HermesEnv, remote: CantripRemoteModel) {
        self.env = env
        self.remote = remote
    }

    /// A tab is showing, not just requested (a switch waits for an in-flight send).
    var isTabOpen: Bool { env?.executionLane == .cantrip && remote?.isHomeSelected == false }

    /// Opens a Specialist Agent thread in the detail pane and switches the right Inspector to Profile/Spaces/Comms.
    func openAgent(_ id: String) {
        guard let env, let remote else { return }
        switchedWithListKeys = Self.isListNavigation(NSApp.currentEvent)
        closeAll()
        showingFamiliar = false
        showingDirectLocal = false
        if isTabOpen {
            let load = remote.showAgent(id)
            chat?.syncRemoteTranscript()
            Task {
                if let load { await remote.loadSession(load) }
                _ = await remote.loadAgentDetail(id: id)
            }
        } else if let chat, !chat.sending, chat.activeLane == env.executionLane {
            let load = remote.showAgent(id)
            env.select(.cantrip)
            chat.switchLane(to: .cantrip)
            Task {
                if let load { await remote.loadSession(load) }
                _ = await remote.loadAgentDetail(id: id)
            }
        } else {
            remote.selectedAgentID = id
            remote.prepareToOpenTab(id)
            env.select(.cantrip)
            Task { _ = await remote.loadAgentDetail(id: id) }
        }
    }

    /// Opens a project tab (or Specialist Agent thread) in the detail pane: sidebar rows, handoff cards and Background.
    func openTab(_ id: String) {
        guard let env, let remote else { return }
        if remote.agents.contains(where: { $0.id == id }) || remote.agentSessions[id] != nil {
            openAgent(id)
            return
        }
        switchedWithListKeys = Self.isListNavigation(NSApp.currentEvent)
        closeAll()
        showingFamiliar = false
        showingDirectLocal = false
        // The highlight, the tab and its last copy change in this update (the fresh copy loads
        // after); switching a beat later made the sidebar bounce back to the previous row.
        if isTabOpen {
            if let load = remote.showSession(id) {
                chat?.syncRemoteTranscript()
                Task { await remote.loadSession(load) }
            }
        } else if let chat, !chat.sending, chat.activeLane == env.executionLane {
            let load = remote.showSession(id)
            env.select(.cantrip)
            chat.switchLane(to: .cantrip)
            if let load { Task { await remote.loadSession(load) } }
        } else {
            // Also retargets a tab switch still waiting for Home's send to finish.
            remote.prepareToOpenTab(id)
            env.select(.cantrip)
        }
    }

    /// Opens Home's background log (the runs' reports, with their cards) in the detail pane, as
    /// Background's Full Log does on iPhone. The log is reachable by ID but never listed as a tab.
    func openBackgroundLog() {
        guard let env, let remote, let id = remote.homeBackground?.sessionID else { return }
        closeAll()
        showingDirectLocal = false
        if isTabOpen {
            Task { await remote.selectSession(id) }
        } else {
            remote.prepareToOpenHomeBackgroundLog()
            env.select(.cantrip)
        }
    }

    /// Leaves an open tab (or any non-Home session such as Familiar) for Cantrip Home, optionally on one section.
    func showHome(_ section: CantripHomeSection? = nil) {
        switchedWithListKeys = Self.isListNavigation(NSApp.currentEvent)
        showingFamiliar = false
        showingDirectLocal = false
        if let section { self.section = section }
        guard let env else { return }
        let needsHomeSession = env.executionLane != .home
            || remote?.isFamiliarSelected == true
            || remote?.isHomeSelected == false
        guard needsHomeSession else { return }
        if let remote, let chat, !chat.sending, chat.activeLane == env.executionLane {
            let load = remote.showHome()
            if env.executionLane != .home {
                env.select(.home)
                chat.switchLane(to: .home)
            } else {
                chat.syncRemoteTranscript()
            }
            if let load { Task { await remote.loadHome(load) } }
        } else {
            env.select(.home)
            if let remote, let load = remote.showHome() {
                Task { await remote.loadHome(load) }
            }
        }
    }

    func createTab() {
        guard let remote, remote.isConfigured, !remote.isMutating else { return }
        Task {
            if let id = await remote.createTab() { openTab(id) }
        }
    }

    /// Closes a tab; closing the open one returns to Home.
    func closeTab(_ id: String) {
        guard let remote else { return }
        let wasOpen = isTabOpen && remote.selectedSessionID == id
        Task {
            if await remote.closeSession(id), wasOpen, isTabOpen { showHome() }
        }
    }

    /// Direct local mode: chats with a model on this Mac without the paired host.
    func showDirectLocal() {
        closeAll()
        showingFamiliar = false
        showingDirectLocal = true
    }

    /// Opens the dedicated Familiar Atmosphere workspace on macOS.
    func showFamiliar(_ tab: FamiliarAtmosphereTab = .home) {
        closeAll()
        showingDirectLocal = false
        familiarTab = tab
        showingFamiliar = true
    }

    func toggleInspector() {
        showingInspector.toggle()
    }

    func openInspector(_ segment: CantripInspectorSegment, spaceID: String? = nil) {
        inspectorSegment = segment
        if let spaceID { inspectorSpaceID = spaceID }
        showingInspector = true
    }

    /// Toggles the Inspector's Terminal segment so terminal sits side-by-side without crushing chat height.
    func toggleTerminalInspector() {
        if showingInspector && inspectorSegment == .terminal {
            showingInspector = false
        } else {
            inspectorSegment = .terminal
            showingInspector = true
            terminalWantsFocus = true
        }
    }

    /// Background runs load from Home, so the list opens there.
    func showBackground() {
        showHome()
        showingBackground = true
    }

    func openChat(prefill: String? = nil) {
        showHome(.chat)
        if let prefill { composerPrefill = prefill }
        composerFocusRequest += 1
    }

    func sendToHomeChat(_ prompt: String) {
        showHome(.chat)
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if let chat {
            chat.send(trimmed)
        } else {
            composerPrefill = trimmed
            composerFocusRequest += 1
        }
    }

    func openSpace(_ id: String) {
        showHome(.spaces)
        launchedSpaceID = id
    }

    /// Shows a waiting background run's request in Home's Background list.
    func openRun(_ sessionID: String, remote: CantripRemoteModel) {
        remote.homeBackgroundFocus = sessionID
        showingBackground = true
    }

    /// Arrow keys moving through the sidebar list; anything else that switches (a click, a
    /// shortcut, a card, a notification) puts the cursor in the composer.
    static func isListNavigation(_ event: NSEvent?) -> Bool {
        guard let event, event.type == .keyDown,
              event.modifierFlags.isDisjoint(with: [.command, .control, .option]) else { return false }
        // Left, right, down, up, Home, End, Page Up, Page Down.
        return [123, 124, 125, 126, 115, 119, 116, 121].contains(event.keyCode)
    }

    /// The conversation on screen has a composer to type into.
    var showsComposer: Bool { !showingDirectLocal && (isTabOpen || section == .chat) }

    /// A key typed while the sidebar list has focus goes to the composer instead of picking a tab
    /// by its first letter. Ignored where there's no composer.
    func typeIntoComposer(_ text: String) {
        guard showsComposer else { return }
        composerTyping = (composerTyping ?? "") + text
        composerFocusRequest += 1
    }

    func closeAll() {
        sheet = nil
        showingBackground = false
        renamingTab = nil
        editingAgent = nil
    }

    /// Shows a pairing link's confirmation in place of any open sheet (a window shows one at a time).
    func showPairing(_ result: Result<CantripPairingLink, CantripPairingLinkError>) {
        closeAll()
        remote?.modelSettingsSession = nil
        remote?.inputRequestsSession = nil
        remote?.showingMacAccess = false
        remote?.showingAgentWindows = false
        DispatchQueue.main.async { self.pairing = CantripPairingPrompt(result: result) }
    }
}

enum MacHomeSheet: String, Identifiable {
    case usage, memory, builds, mascot, maintenance, voiceMode, queue, backgroundTasks
    case agentCreator, ruleLibrary

    var id: String { rawValue }
}
