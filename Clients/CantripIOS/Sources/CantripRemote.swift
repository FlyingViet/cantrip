import CryptoKit
import Foundation
import UserNotifications
import Network
import Security
import Combine
#if canImport(UIKit)
import UIKit
#endif

/// Home's saved lists, decoded off the main thread.
struct CantripSavedLists: @unchecked Sendable {
    let tasks: CantripHomeTasksSnapshot?
    let artifacts: (artifacts: [CantripHomeArtifact], supportsDownloads: Bool)?
    let views: [CantripHomeViewSummary]?
}

/// A switch `CantripRemoteModel.showSession` or `showHome` has shown and still has to load.
struct CantripSelectionLoad: Equatable {
    /// The tab; nil for Cantrip Home.
    let id: String?
    let selection: Int
    let revision: Int
}

/// Where a client lands right after switching to a different paired Mac.
enum CantripServerSwitchDestination {
    /// Legacy standalone Remote view: falls back to the Mac's first listed tab.
    case firstTab
    /// Cantrip Agent & Cantrip Home Window: defaults directly to Cantrip Home chat.
    case home
    /// Familiar: defaults directly to Familiar chat.
    case familiar
}

/// Only the mounted live reply reads this side channel. The authoritative transcript
/// stays in detailCache; transient text never invalidates the whole chat shell.
@MainActor
@Observable
final class CantripLiveStreamingTextStore {
    private var current: (id: String, text: String)?

    func text(for messageID: String?) -> String? {
        current?.id == messageID ? current?.text : nil
    }

    func set(_ text: String, for messageID: String) {
        current = (messageID, text)
    }

    func clear() {
        if current != nil { current = nil }
    }
}

@MainActor
final class CantripRemoteModel: ObservableObject {
    let privateMascot = CantripPrivateMascotStore()
    let hostMascot = CantripHostMascotStore()
    /// Clients with Home or Familiar set this once on appear so switching Macs lands directly on
    /// Home/Familiar chat without racing against `refresh()` picking `sessions.first`.
    var defaultDestinationOnServerSwitch: CantripServerSwitchDestination = .firstTab
    /// True while a push notification is switching Macs to open a specific project tab so UI
    /// observers don't override that navigation back to Home chat.
    private(set) var suppressAutoHomeForNotification = false
    @Published var modelSettingsSession: CantripRemoteSession?
    @Published var inputRequestsSession: CantripRemoteSession?
    @Published var inputContext: CantripInputContext?
    @Published var inputReplyID: UUID?
    @Published var showingMacAccess = false
    @Published var showingAgentWindows = false
    /// Mac apps agents use in the background right now; 0 from Macs that can't.
    @Published var agentWindowCount = 0
    /// On-demand interactive Agent Chrome frontend inspector (`CantripBrowserViewer`).
    @Published var showingBrowserInspector = false
    /// Originating session ID that opened the browser inspector so attachments always target that tab.
    @Published var browserInspectorTargetSessionID: String?
    /// Latest live Agent Chrome status (memory-only, refreshed on tab switch / demand).
    @Published var browserStatus: CantripBrowserStatus?
    /// In-memory composer context attachments keyed by `"<serverID>:<sessionID>"`, surviving Home ↔ Tab switches.
    @Published var browserContextDrafts: [String: CantripBrowserContextAttachment] = [:]
    /// The MCP Servers sheet, and the tab it was opened from.
    @Published var showingMCPServers = false
    var mcpServersTab: String?
    /// The Skills & Rules sheet (Mac-wide, not per tab).
    @Published var showingSkills = false
    /// The Backends sheet, opened by the alert that a backend went signed out or came back.
    @Published var showingBackends = false
    /// Sections the Mac groups its tabs into, in order (empty: one flat list).
    @Published var tabSections: [CantripTabSection] = []
    @Published var supportsTabSections = false
    /// The cluster's Macs a tab can run on (empty with a single one), and the tab one is being picked for.
    @Published var clusterDevices: [CantripClusterDevice] = []
    @Published var devicePrompt: CantripDevicePrompt?
    /// The Mac's settings revision from the last tab list, so open Settings screens refresh.
    @Published var settingsRevision: String?
    /// Why the last settings change didn't save, in the Mac's words.
    @Published var lastSettingsError: String?
    /// A section name being asked for, shown by `cantripSectionPrompt(model:)`.
    @Published var sectionPrompt: CantripSectionPrompt?
    /// Edit Sections is showing (`cantripSectionPrompt(model:)` presents it).
    @Published var editingSections = false
    /// A section with tabs waiting for Delete to be confirmed (`cantripSectionPrompt(model:)`).
    @Published var sectionDeletion: CantripTabSection?
    @Published var connectionState: CantripRemoteConnectionState = .disconnected
    @Published var configuredURL: String
    @Published var configuredFallbackURL: String = ""
    @Published var hasStoredToken: Bool
    @Published var hasStoredAccessToken: Bool = false
    /// The tab list. It and the two listed summaries are published by hand: the event stream
    /// keeps bookkeeping in their rows (`historyRevision`, `latestSeq`) that no view shows, and
    /// while a reply streams it moves many times a second. `keepListBookkeeping` stores it
    /// without telling every view that reads the model to redraw.
    var sessions: [CantripRemoteSession] = [] {
        willSet {
            sessionsWrites &+= 1
            if !keepsListBookkeeping { objectWillChange.send() }
        }
    }
    private(set) var keepsListBookkeeping = false
    /// Every write to `sessions`, announced or not.
    private(set) var sessionsWrites = 0
    /// The tab list as last decoded, with the entity tag of the Mac's answer: a poll the Mac
    /// answers "not modified" for that tag reuses it instead of decoding the same list again.
    /// `comparedAt` is `sessionsWrites` when `sessions` was last brought to this list: while both
    /// stand, the two are equal and the poll has nothing to compare.
    var listingInHand: (etag: String, listing: CantripSessionsResponse, comparedAt: Int?)?
    /// Times a poll compared the whole tab list with the Mac's (tests).
    var listComparisons = 0
    @Published var selectedSessionID: String? {
        // The anchor belongs to the conversation that loaded older history; left set, it would
        // keep that tab's transcript from following its latest message when it's opened again.
        didSet {
            if selectedSessionID != oldValue {
                historyPrependAnchor = nil
                if let oldValue {
                    collapseExpandedHistoryOnSwitchAway(from: oldValue)
                }
            }
        }
    }
    @Published var selectedSession: CantripRemoteSession?
    @Published var isHomeSelected = false
    @Published var isFamiliarSelected = false
    /// Specialist Agents & Shared Rule Library synced from `/api/v1/agents` and `/api/v1/rules`.
    @Published var supportsSpecialistAgents = false
    @Published var agents: [CantripSpecialistAgent] = []
    @Published var sharedRules: [CantripSharedRule] = []
    @Published var agentSessions: [String: CantripRemoteSession] = [:]
    @Published var agentDetails: [String: CantripAgentDetailResponse] = [:]
    @Published var availableAgentMCPServers: [String] = []
    @Published var selectedAgentID: String?
    @Published var isLoadingAgents = false
    @Published var agentsError: String?
    var agentsRevision: String?
    var rulesRevision: String?
    /// Familiar Atmosphere: Mascot Team Rooms, catalog, and Plug-and-Play Connect snapshot.
    @Published var familiarTeamRooms: [FamiliarTeamRoomModel] = []
    @Published var familiarMascotCatalog: [FamiliarMascotPresetModel] = []
    @Published var familiarConnect: FamiliarConnectSnapshotModel? = nil
    var familiarTeamRevision: String?
    /// Cantrip Home's latest listed summary, kept current while a project tab is open.
    var homeSummary: CantripRemoteSession? {
        willSet { if !keepsListBookkeeping { objectWillChange.send() } }
    }
    /// Familiar's latest listed summary, kept current alongside the tab list.
    var familiarSummary: CantripRemoteSession? {
        willSet { if !keepsListBookkeeping { objectWillChange.send() } }
    }
    /// Cantrip Home's session: the open one while Home is selected, else its listed summary.
    var currentHomeSummary: CantripRemoteSession? { isHomeSelected ? selectedSession : homeSummary }
    @Published var homeTasks: [CantripHomeTask] = []
    /// Current versions of the latest runs' live cards; nil until fetched (they show as updating).
    @Published var homeLiveCards: CantripHomeLiveCards?
    @Published var homeArtifacts: [CantripHomeArtifact] = []
    /// The Mac streams original artifact files and folder zips (Save / Share).
    @Published var homeArtifactsSupportDownloads = false
    let artifactThumbnails = CantripArtifactThumbnailStore()
    /// Backend "/" commands per session; views observe it directly so fetches don't redraw everything.
    let slashCommands = BackendSlashCommandStore()
    /// Home's Builds tab: the Mac's over-the-air install page; nil until first loaded.
    @Published var homeBuilds: CantripOTABuildsSnapshot?
    @Published var homeBuildsError: String?
    @Published var homeDataError: String?
    @Published var isLoadingHomeData = false
    @Published var homeTasksSupportReordering = false
    /// Home's views (Tasks → Views), pinned first; empty unless the tasks snapshot says `supportsViews`.
    @Published var homeViews: [CantripHomeViewSummary] = []
    @Published var homeViewsSupported = false
    /// Why the views list couldn't be read (the last list stays shown).
    @Published var homeViewsError: String?
    /// Home's interactive Spaces (pinned first), served by `/api/v1/home/spaces`.
    @Published var homeSpaces: [CantripSpaceSummary] = []
    @Published var homeSpacesSupported = true
    @Published var homeSpacesError: String?
    /// Tabs the Mac lets publish Spaces; nil hides that setting (an older Mac).
    @Published var homeSpacePublisherCount: Int?
    @Published var isLoadingHomeSpaces = false
    /// In-memory cache of the last loaded Space HTML/CSS/JS bundle per Space ID so re-opens and
    /// data-only refreshes skip re-downloading unchanged bundles when `bundleRevision` matches.
    var cachedHomeSpaceBundles: [String: CantripSpaceBundle] = [:]
    /// Each listed view's resolved card for its thumbnail, by view ID (a view's screen keeps it current too).
    @Published var homeViewThumbnails: [String: CantripHomeViewDetail] = [:]
    /// Tasks → Upcoming: everything set to run later, in the Mac's groups and order.
    @Published var homeUpcoming: [CantripHomeUpcomingItem] = []
    /// The Mac lists Upcoming; older Macs answer 404 and the section stays hidden.
    @Published var homeUpcomingSupported = false
    /// Why Upcoming couldn't be read or an item couldn't be changed (the last list stays shown).
    @Published var homeUpcomingError: String?
    /// The item a cancel or resume is being sent for.
    @Published var homeUpcomingChangingID: String?
    /// Phase-1 & Phase-2 Goal Engine, Decision Queue & Resource Lease state.
    @Published var homeGoals: [CantripGoal] = []
    @Published var homeGoalsSupported = false
    @Published var homeGoalsError: String?
    @Published var homeGoalChangingID: String?
    @Published var homeLeases: [CantripResourceLease] = []
    @Published var homeLeaseDefinitions: [CantripResourceDefinition] = []
    @Published var homeLeaseMemory: CantripResourceMemoryStatus?
    @Published var homeHardwareGates: [CantripHardwareGateEvaluation] = []
    @Published var homeLeasesSupported = false
    @Published var homeLeasesError: String?
    @Published var homeLeaseChangingID: String?
    @Published var homeDecisions: [CantripGoalDecision] = []
    @Published var homeDecisionsSupported = false
    @Published var homeDecisionsError: String?
    @Published var homeDecisionResolvingID: String?
    var homeGoalsFetched: (revision: String, goals: [CantripGoal])?
    var homeGoalsRefreshInFlight = false
    var homeLeasesFetched: (revision: String, leases: [CantripResourceLease])?
    var homeLeasesRefreshInFlight = false
    var homeDecisionsFetched: (revision: String, decisions: [CantripGoalDecision])?
    var homeDecisionsRefreshInFlight = false
    @Published var homeBackground: CantripHomeBackgroundSnapshot?
    /// The hidden run (by session ID) the Background sheet should reveal, e.g. from a push.
    @Published var homeBackgroundFocus: String?
    /// Action cards waiting for approval on this Mac, newest first (CantripRemoteModel+Approvals.swift).
    @Published var openApprovals: [CantripRemoteActionCard] = []
    /// Everything else that waits for the user, in the Mac's order; empty from an older Mac.
    @Published var openPrompts: [CantripWaitingPrompt] = []
    /// Cards answered while the Inspector shows them: their receipts stay until it closes.
    @Published var approvalReceipts: [CantripRemoteActionCard] = []
    /// The card the Live pane brings into view.
    @Published var approvalFocus: String?
    /// Asks the window to open the Inspector on Live.
    @Published var approvalRequest: UUID?
    var approvalsRefreshInFlight = false
    /// Bumped to open Cantrip Home's tab drawer, e.g. from a widget's "all tabs" link.
    @Published var tabDrawerRequest = 0

    func requestTabDrawer() { tabDrawerRequest += 1 }
    @Published var homeBackgroundError: String?
    var homeBackgroundRefreshInFlight = false
    /// Opened once by the next regular-lane selection even though it is not a tab.
    var pendingUnlistedSessionID: String?
    /// A hidden run or log opened explicitly by ID. Polling keeps it selected even though it is
    /// never listed, instead of falling back to the first tab, until it is gone or replaced.
    var unlistedSessionID: String?
    var homeDataRefreshInFlight = false
    /// Home's chat reads in flight (`loadHome`).
    var homeLoadsInFlight = 0
    var homeBuildsRefreshInFlight = false
    var homeTaskOrderRevision = 0
    @Published var errorMessage: String?
    var isRefreshing = false
    /// Deferred refresh requested (e.g. SSE `turnComplete` or `messageUpdated`) while `isRefreshing`
    /// or `isMutating` was active so post-turn card/protocol stripping is never silently dropped.
    var pendingRefreshAfterBusy = false
    @Published var isMutating = false {
        didSet {
            if oldValue && !isMutating && pendingRefreshAfterBusy {
                pendingRefreshAfterBusy = false
                Task { [weak self] in await self?.refresh() }
            }
        }
    }
    /// Locally queued/sending user prompts for weak-signal resilience (persisted per pairing;
    /// memory-only for Private Local sessions).
    @Published var outboxItems: [CantripOutboxItem] = []
    /// True while 1–2 transient cellular poll blips are being absorbed quietly on cached content.
    @Published var isRetryingTransientBlip = false
    var transientPollFailures = 0
    var transientDetailFailures = 0
    var outboxFlushTask: Task<Void, Never>?
    var outboxFlushID: UUID?
    var outboxRetryTask: Task<Void, Never>?
    /// Live SSE subscription state for the currently active tab (automatic fallback to delta polling).
    var sseTask: Task<Void, Never>?
    var sseTextFlushTask: Task<Void, Never>?
    var ssePendingTextSessionID: String?
    var lastSSETextPublishTime: TimeInterval = 0
    var sseTargetSessionID: String?
    var sseConnectedSessionID: String?
    var sseUnsupportedForPairing = false
    var sseLastEventIDBySession: [String: String] = [:]
    /// Message IDs mutated locally via raw SSE `textDelta` (or flagged by `turnComplete` /
    /// `messageUpdated`) that still require authoritative HTTP reconciliation to apply stripped
    /// protocol blocks and resolved smart cards, even if a queued message immediately starts.
    var unreconciledSSEMessageIDsBySession: [String: Set<String>] = [:]
    /// Live `textDelta`s held while a batched resync snapshot loads, applied right after it.
    var sseResyncBuffers: [String: (startedAt: Date, deltas: [CantripSSEEvent.TextDelta])] = [:]
    /// Back after at least this long: show the open tab from one batched snapshot instead of
    /// waiting for the stream to replay what was missed.
    static let foregroundResyncThreshold: TimeInterval = 60
    var backgroundedAt: Date?
    var backgroundInterfaceGeneration: Int?
    static let backgroundSocketFlushThreshold: TimeInterval = 25
    @Published var videoUploadProgress: VideoUploadProgress?
    var videoUploadTask: Task<Void, Error>?
    var isUploadingVideo: Bool { videoUploadTask != nil }
    @Published var isReorderingTabs = false
    @Published var stoppingSessionID: String?
    /// The queued message being sent now, so every queue control can show it in flight.
    @Published var sendingQueuedPromptID: String?
    /// A queued message being moved into a child tab.
    @Published var forkingQueuedPromptID: String?
    /// A child tab card action in flight, as "childID/action".
    @Published var childActionInFlight: String?
    @Published var detailError: String?
    @Published var isLoadingHistory = false
    @Published var historyPrependRevision = 0
    var historyPrependAnchor: String?
    var detailCache: [String: CantripRemoteSession] = [:]
    /// Saved tabs not decoded yet, by part name (`CantripRemoteModel+SavedTabs.swift`).
    var pendingSavedTabs: [String: Data] = [:]
    var stepDetailsCache: [CantripRemoteStepRef: CantripRemoteActivity] = [:]
    /// Reasoning text loaded for replies that came with step titles only, by session and message.
    var reasoningCache: [String: [CantripRemoteReasoningStep]] = [:]
    let savedCopy: CantripSavedCopy
    var savedCopyPairing: String?
    /// Parts of the saved copy on screen that the Mac hasn't confirmed or replaced yet
    /// (`CantripSavedCopy.Part` names).
    @Published var savedCopyParts: Set<String> = []
    var regularSelectedSessionID: String?
    var cacheOrder: [String] = []
    var expandedHistory: Set<String> = []
    /// Sessions whose last delta failed to stitch cleanly and must request a full recent page next.
    var forceFullResyncSessionIDs: Set<String> = []
    /// Tabs whose last older-history page failed. Automatic loading pauses until a manual retry.
    @Published var olderHistoryFailures: [String: String] = [:]
    var canAutomaticallyLoadHistory: Bool {
        guard let session = selectedSession, session.hasOlderMessages == true else { return false }
        return olderHistoryFailures[session.id] == nil
    }
    var olderHistoryError: String? {
        guard let session = selectedSession, session.hasOlderMessages == true else { return nil }
        return olderHistoryFailures[session.id]
    }
    var selectionRevision = 0
    var selectingSessionID: String?
    var mutationRevision = 0
    @Published var transcriptRevision = 0
    /// Optional synchronous hook so `ChatViewModel` updates `turns` inside the exact same
    /// RunLoop turn as `selectedSession` / `transcriptRevision`, avoiding a second SwiftUI pass.
    var onTranscriptRevisionDidChange: (() -> Void)?
    /// Per-message `@Observable` text buffer observed strictly by the active streaming `TurnView`.
    let liveStreamingText = CantripLiveStreamingTextStore()
    @Published var isLocalNetworkAvailable = false
    @Published var tailscaleOnly: Bool
    @Published var usageIdentity = UUID()
    let servers: ServerProfiles
    /// The saved entry for the Cantrip running on this device itself (the Home window inside
    /// Cantrip.app, which hands over its address and token). It can't be removed or re-keyed here.
    /// Nil on devices that only connect to other Macs.
    @Published var localServerID: UUID? { didSet { if localServerID != oldValue { bindCluster() } } }
    /// This app's place in the selected device's cluster, and the device it follows now when that is another one.
    var clusterFollower: CantripClusterFollower?
    @Published var followedDevice: String?
    /// The device in use is gone, and this one could take its place if the owner says so.
    @Published var clusterTakeover: CantripClusterTakeover?
    /// The one whose sheet is open: its notice stays until that closes.
    @Published var takeoverOpen: CantripClusterTakeover?
    var takeoverShown: CantripClusterTakeover? { takeoverOpen ?? clusterTakeover }
    @Published var selectedServerID: UUID?
    @Published var notificationStatus: String?
    @Published var isUpdatingNotifications = false
    @Published var notificationNavigationID = UUID()
    var notificationRegistrationTask: Task<Void, Never>?
    var appOpenedTask: Task<Void, Never>?
    var markSeenTask: Task<Void, Never>?
    let completionAlerts: CantripNotifications
    var notificationRegistrationSucceeded = false
    var notificationRegistrationAttempt: Date?

    var isConnected: Bool { connectionState == .connected }
    var connectionLabel: String {
        switch connectionState {
        case .connected: return "Connected"
        case .reconnecting: return "Reconnecting..."
        case .disconnected: return "Disconnected"
        }
    }
    var reconnectAttempts = 0
    static let detailCacheLimit = 24

    /// Fast only while the tab on screen (or Home) is working; other tabs' status still refreshes
    /// every 5 s, and every 15 s while the Mac app is behind other apps. While actively
    /// reconnecting after a wake-up or brief drop, ramp quickly (350 ms -> 750 ms -> 1.5 s).
    var pollDelay: Duration {
        if connectionState == .reconnecting {
            let reconnectDelay: Duration = switch reconnectAttempts {
            case 0, 1: .milliseconds(350)
            case 2: .milliseconds(750)
            default: Self.pollInterval
            }
            return isFrontmost ? reconnectDelay : max(reconnectDelay, Self.backgroundPollInterval)
        }
        let viewedBusy = selectedSession?.isStreaming == true || (selectedSession?.queuedCount ?? 0) > 0
            || sessions.contains { $0.id == selectedSessionID && ($0.isStreaming || $0.queuedCount > 0) }
        // When SSE is healthy for the active session, tab status & Home revisions are multiplexed
        // over the same stream, so HTTP polling relaxes to a 45s/60s safety heartbeat. Whenever SSE
        // disconnects or hits an older host, immediately fall back to 1.5s busy / 5s idle polling.
        if isSSEActiveForSelectedSession, isConnected, detailError == nil {
            return isFrontmost ? Self.sseHeartbeatPollInterval : Self.sseBackgroundHeartbeatPollInterval
        }
        let needsFastPoll = viewedBusy || detailError != nil || !isConnected
        let delay = needsFastPoll ? Self.pollInterval : .seconds(5)
        return isFrontmost ? delay : max(delay, Self.backgroundPollInterval)
    }
    /// The HTTPS address of the device in use: the paired one's own, or that of the one which took over from it.
    var currentBaseURL: URL? { clusterFollower?.isAway == true ? clusterFollower?.awayURL : baseURL }
    var hasConfiguration: Bool { baseURL != nil || fallbackBaseURL != nil || token != nil }
    var isConfigured: Bool {
        token != nil && (baseURL != nil || fallbackBaseURL != nil || directEndpoint != nil || (!tailscaleOnly && !lanEndpoints.isEmpty)
            || clusterFollower?.saved?.members.isEmpty == false)
    }

    var isUsingFallbackRemote: Bool {
        isConnected && activeTransport?.isFallbackRemote == true
    }

    /// Scopes the saved Cloudflare Access Service Token strictly to the configured HTTPS Fallback
    /// Remote origin. Never falls back to the primary URL, LAN, Direct, or plaintext HTTP.
    var scopedAccessToken: CantripScopedAccessToken? {
        guard let accessServiceToken,
              let fallbackBaseURL,
              fallbackBaseURL.scheme?.lowercased() == "https" else { return nil }
        return CantripScopedAccessToken(targetOrigin: fallbackBaseURL, token: accessServiceToken)
    }

    var endpointHost: String {
        if case .lan(let endpoint) = activeTransport {
            return endpoint == directEndpoint ? directAddress ?? "Direct address" : "Local network"
        }
        if case .fallbackRemote(let url) = activeTransport {
            if let port = url.port { return "\(url.host ?? url.absoluteString):\(port)" }
            return url.host ?? url.absoluteString
        }
        if activeTransport == nil, isLocalNetworkAvailable {
            return "Local network"
        }
        guard let effectiveURL = currentBaseURL ?? fallbackBaseURL else { return directAddress ?? "Not configured" }
        if let port = effectiveURL.port {
            return "\(effectiveURL.host ?? effectiveURL.absoluteString):\(port)"
        }
        return effectiveURL.host ?? effectiveURL.absoluteString
    }

    /// How this device reaches the Mac now, for Settings' status card.
    var routeLabel: String { followedDevice.map { isConnected ? "\(routeKind), through \($0)" : routeKind } ?? routeKind }

    private var routeKind: String {
        guard isConnected else { return connectionLabel }
        if case .lan(let endpoint) = activeTransport {
            return endpoint == directEndpoint ? "Direct address, encrypted" : "Local network, encrypted"
        }
        if case .fallbackRemote = activeTransport {
            return "Fallback HTTPS"
        }
        guard let host = currentBaseURL?.host?.lowercased() else { return "Connected" }
        return host.hasSuffix(".ts.net") || host.hasPrefix("100.") ? "Tailscale" : "HTTPS"
    }

    /// The Mac's browser remote opened on one tab, for clients without Remote tabs of their own.
    /// Nil when the Mac is paired only over the local network, which browsers can't reach.
    var canOpenWebTabs: Bool { clusterFollower?.isAway == true ? currentBaseURL != nil : baseURL != nil || fallbackBaseURL != nil }

    func webTabURL(_ tabID: String) -> URL? {
        let paired = (activeTransport?.isFallbackRemote == true ? fallbackBaseURL : baseURL) ?? baseURL ?? fallbackBaseURL
        guard let remoteURL = clusterFollower?.isAway == true ? currentBaseURL : paired,
              UUID(uuidString: tabID) != nil,
              var components = URLComponents(url: remoteURL, resolvingAgainstBaseURL: false) else { return nil }
        components.path = "/"
        components.fragment = "tab=\(tabID.uppercased())"
        return components.url
    }

    static let endpointKey = "cantrip.remote.base-url"
    static let tailscaleOnlyKey = "cantrip.remote.tailscale-only"
    // Allow a bounded HTTPS-to-LAN failover plus the polling interval.
    static let staleInterval: Duration = .seconds(10)
    static let pollInterval: Duration = .milliseconds(1500)
    static let backgroundPollInterval: Duration = .seconds(15)
    static let sseHeartbeatPollInterval: Duration = .seconds(45)
    static let sseBackgroundHeartbeatPollInterval: Duration = .seconds(60)

    var baseURL: URL?
    var fallbackBaseURL: URL?
    var accessServiceToken: CantripAccessServiceToken?
    var token: String?
    var appIsActive = false
    /// The tab on screen; while the app is active its alerts stop counting toward the badge.
    var visibleTabID: String?
    /// False while the Mac app is visible but another app is frontmost; iOS never sets it.
    var isFrontmost = true
    /// The revision each Home list came from, with the list as fetched: the revision is sent
    /// only while the shown list is still that one, so any other change refetches in full.
    var homeTasksFetched: (revision: String, tasks: [CantripHomeTask])?
    var homeArtifactsFetched: (revision: String, artifacts: [CantripHomeArtifact])?
    var homeViewsFetched: (revision: String, views: [CantripHomeViewSummary])?
    var homeViewsRefreshInFlight = false
    var homeSpacesFetched: (revision: String, spaces: [CantripSpaceSummary])?
    var homeSpacesRefreshInFlight = false
    var homeLiveCardsRefreshInFlight = false
    var homeViewThumbnailsFetchedAt: [String: Date] = [:]
    var homeViewThumbnailsInFlight = false
    var homeUpcomingFetched: (revision: String, items: [CantripHomeUpcomingItem])?
    var homeUpcomingRefreshInFlight = false
    /// Bumped by each cancel or resume: a read sent before one finished is older than its answer.
    var homeUpcomingChanges = 0
    /// Tasks screens showing now: the poll reads Upcoming only while one is.
    var homeUpcomingViewers = 0
    /// Home sub-tab screens currently visible (for lazy revision-gated loading off Home Chat).
    var homeTasksViewers = 0
    var homeArtifactsViewers = 0
    var homeSpacesViewers = 0
    /// Inspector panes showing now: the poll keeps Spaces, Upcoming and Background current even while a project tab is open.
    var homeInspectorViewers = 0
    /// Latest Home section revision tokens advertised by the host via `/api/v1/sessions` or SSE
    /// `homeRevisions` (nil on older hosts -> legacy behavior).
    var hostHomeRevisions: CantripHomeSectionRevisions?
    /// Last host revision token synced for each Home section.
    var syncedHomeRevisions = CantripHomeSectionRevisions()
    /// Revision tokens embedded inside the cold-launch SavedCopy lists so unchanged saved lists
    /// confirm in zero HTTP requests once `/api/v1/sessions` advertises matching stamps.
    var savedCopyHomeRevisions = CantripHomeSectionRevisions()
    var pollingTask: Task<Void, Never>?
    var detailRefreshTask: Task<Void, Never>?
    var detailRefreshKey: String?
    var detailRefreshID = UUID()
    var staleTask: Task<Void, Never>?
    var lastAuthenticatedAt: Date?
    var configurationGeneration = 0
    var lanEndpoints: [NWEndpoint] = []
    /// Live Bonjour endpoints for all Cantrip hosts on this LAN, keyed by 8-byte token fingerprint.
    var lanEndpointsByFingerprint: [String: [NWEndpoint]] = [:]
    /// Live reachability of non-selected saved servers, updated asynchronously as probes settle.
    @Published var serverReachability: [UUID: CantripServerReachability] = [:]
    var serverReachabilityTasks: [UUID: Task<Void, Never>] = [:]
    var serverReachabilityProbeIDs: [UUID: UUID] = [:]
    var lastServerReachabilityRefresh: Date?
    /// The selected profile's saved direct address (host:port of the Mac's TLS-PSK listener).
    @Published var directAddress: String?
    var directEndpoint: NWEndpoint?
    var activeTransport: CantripTransport?
    let lanBrowser = CantripLANBrowser()
    let requestGate = CantripRequestGate()
    /// Independent FIFO write lane for Outbox POSTs so stalled GET polls never block sends.
    let outboxWriteGate = CantripRequestGate()
    let router = CantripRemoteRouter()
    let networkMonitor: CantripNetworkMonitor
    var networkObserverID: UUID?
    let outboxStore: CantripOutboxStore
    var now: () -> Date = Date.init
    var onFlushIdleConnections: () -> Void = { CantripRemoteAPI.flushIdleConnections() }
    /// Acquires an OS background-execution assertion while Outbox delivery runs (iOS `beginBackgroundTask`).
    var beginOutboxBackgroundTask: @MainActor (String, @escaping @MainActor () -> Void) -> (@MainActor () -> Void) = CantripRemoteModel.defaultBeginOutboxBackgroundTask
    var endActiveOutboxBackgroundTask: (@MainActor () -> Void)?
    let urlSession: URLSession?
    let imageCache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.totalCostLimit = 12 << 20
        return cache
    }()

    let authorizeSensitiveAction: (String) async throws -> Void
    /// Only the app's model feeds the widget and Live Activity; test models don't.
    let liveStatus: CantripLiveStatusController?

    init(urlSession: URLSession? = nil, servers: ServerProfiles? = nil,
         completionAlerts: CantripNotifications? = nil,
         liveStatus: CantripLiveStatusController? = nil,
         savedCopy: CantripSavedCopy? = nil,
         outboxStore: CantripOutboxStore? = nil,
         networkMonitor: CantripNetworkMonitor? = nil,
         authorizeSensitiveAction: @escaping (String) async throws -> Void = CantripBiometrics.authorize) {
        self.urlSession = urlSession
        self.savedCopy = savedCopy ?? CantripSavedCopy(directory: nil)
        self.outboxStore = outboxStore ?? CantripOutboxStore(directory: nil)
        self.networkMonitor = networkMonitor ?? .shared
        self.liveStatus = liveStatus
        self.authorizeSensitiveAction = authorizeSensitiveAction
        self.completionAlerts = completionAlerts ?? .shared
        self.servers = servers ?? ServerProfiles(kind: .cantrip)
        let storedURL = UserDefaults.standard.string(forKey: Self.endpointKey) ?? ""
        configuredURL = storedURL
        tailscaleOnly = UserDefaults.standard.bool(forKey: Self.tailscaleOnlyKey)
        token = CantripRemoteCredentials.loadToken()
        hasStoredToken = token != nil
        do {
            if !self.servers.hasSavedState, let token {
                try self.servers.migrate(url: storedURL, credential: token, tailscaleOnly: tailscaleOnly)
            }
            if let server = self.servers.selected {
                token = try self.servers.credential(for: server)
                configuredURL = server.url
                tailscaleOnly = server.tailscaleOnly
                directAddress = try CantripDirectAddress.normalized(server.directAddress)
                directEndpoint = CantripDirectAddress.endpoint(directAddress)
                fallbackBaseURL = try Self.normalizedFallbackURL(server.fallbackURL)
                configuredFallbackURL = fallbackBaseURL?.absoluteString ?? ""
                accessServiceToken = try? self.servers.accessToken(for: server)
                hasStoredAccessToken = accessServiceToken != nil
                selectedServerID = server.id
            } else if self.servers.hasSavedState {
                configuredURL = ""
                configuredFallbackURL = ""
                fallbackBaseURL = nil
                accessServiceToken = nil
                hasStoredAccessToken = false
                token = nil
                tailscaleOnly = false
            }
            if let issue = self.servers.loadIssue {
                throw ServerConfigurationError(message: issue)
            }
            hasStoredToken = token != nil
            baseURL = try Self.normalizedBaseURL(configuredURL)
            if baseURL == nil, !configuredURL.isEmpty {
                errorMessage = "The saved Remote URL is invalid. Open settings and save it again."
            }
            openSavedCopy()
        } catch {
            baseURL = nil
            fallbackBaseURL = nil
            configuredFallbackURL = ""
            accessServiceToken = nil
            hasStoredAccessToken = false
            token = nil
            hasStoredToken = false
            errorMessage = error.localizedDescription
        }
        if let liveStatus {
            liveStatus.uploader = { [weak self] body in
                guard let self else { throw CancellationError() }
                return try await self.performAuthenticated(allowFallback: true) {
                    try await $0.liveStatusSubscription(body: body)
                }
            }
            liveStatus.fetcher = { [weak self] in
                guard let self else { throw CancellationError() }
                return try await self.performAuthenticated(allowFallback: true) { try await $0.liveStatus() }
            }
            syncLiveStatusPairing()
        }
        bindHostMascotStore()
        bindCluster()
        startNetworkMonitoring()
    }

    deinit {
        if let observerID = networkObserverID {
            networkMonitor.removeObserver(observerID)
        }
    }

    /// Shares the selected pairing with the widget (nil clears it).
    func syncLiveStatusPairing() {
        liveStatus?.pairingChanged(serverID: token == nil ? nil : selectedServerID, token: token, baseURL: baseURL,
                                   tailscaleOnly: tailscaleOnly, installationID: completionAlerts.installationID)
    }

    /// Opens the Mac tab a widget or Live Activity row points at.
    func openLiveStatusLink(_ target: CantripDeepLink.Target) async {
        let serverID: String?
        let sessionID: String?
        switch target {
        case .tabs(let server): serverID = server; sessionID = nil
        case .tab(let id, let server): serverID = server; sessionID = id
        }
        do {
            if let serverID, serverID != selectedServerID?.uuidString {
                guard let server = servers.servers.first(where: { $0.id.uuidString == serverID }) else {
                    throw ServerConfigurationError(message: "That widget belongs to a Mac that is no longer paired.")
                }
                try await selectServer(server)
            }
            guard let sessionID else { return }
            guard !isMutating, !isUploadingVideo else {
                throw ServerConfigurationError(message: "Finish the current upload or request before opening another tab.")
            }
            await selectSession(sessionID)
            notificationNavigationID = UUID()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func addServer(_ draft: ServerDraft) throws {
        let added = try servers.add(draft)
        if appIsActive, !added.tailscaleOnly {
            startLANDiscovery()
        }
    }

    func selectServer(_ server: SavedServer) async throws {
        guard selectedServerID != server.id else { return }
        try await connect(to: server)
    }

    /// Connects again to the Mac in use after its saved credential changed outside this model, as
    /// when Cantrip.app hands its Home window a new token after `cantrip pair --rotate`.
    func reconnectSelectedServer() async throws {
        guard let server = servers.selected, server.id == selectedServerID else { return }
        try await connect(to: server)
    }

    /// Saves a saved server's re-entered pairing token (e.g. after moving to a new device, where
    /// Keychain tokens don't follow) and connects to it, keeping its entry and history.
    func reenterCredential(_ credential: String, for server: SavedServer) async throws {
        guard server.id != localServerID else {
            throw ServerConfigurationError(message: "This Mac's pairing token comes from Cantrip itself.")
        }
        guard !isMutating, !isUploadingVideo, !isUpdatingNotifications else {
            throw ServerConfigurationError(message: "Wait for the current request to finish before changing servers.")
        }
        let previousPairing = selectedServerID == server.id ? savedCopyPairing : nil
        try servers.replaceCredential(credential, for: server)
        if let previousPairing {
            outboxStore.discard(pairing: previousPairing)
        }
        try await connect(to: server)
    }

    /// Why there's no token: for a saved server whose token isn't on this device (e.g. after moving
    /// to a new one), how to re-enter it rather than a generic prompt.
    var missingTokenError: Error {
        if let server = servers.selected {
            do { _ = try servers.credential(for: server) } catch { return error }
        }
        return CantripRemoteError.missingToken
    }

    func connect(to server: SavedServer) async throws {
        let credential = try servers.credential(for: server)
        let accessToken = try? servers.accessToken(for: server)
        let previousServerID = selectedServerID
        let previousRoute = isConnected ? routeLabel : nil
        guard await configure(
            url: server.url, pairingToken: credential, tailscaleOnly: server.tailscaleOnly,
            directAddress: server.directAddress,
            fallbackURL: server.fallbackURL,
            accessToken: accessToken,
            startPollingImmediately: false
        ) else {
            throw ServerConfigurationError(message: errorMessage ?? "Could not select the server.")
        }
        try servers.select(server)
        selectedServerID = server.id
        bindCluster()
        serverReachabilityTasks.removeValue(forKey: server.id)?.cancel()
        serverReachabilityProbeIDs.removeValue(forKey: server.id)
        serverReachability.removeValue(forKey: server.id)
        if let previousServerID, previousServerID != server.id, let previousRoute {
            serverReachability[previousServerID] = .online(route: previousRoute)
        }
        syncLiveStatusPairing()
        notificationStatus = nil
        refreshCompletionNotificationRegistration(force: true)

        var pendingHomeLoad: CantripSelectionLoad?
        var shouldSelectFamiliar = false
        if !suppressAutoHomeForNotification {
            switch defaultDestinationOnServerSwitch {
            case .home:
                // Select Home synchronously before polling starts so `refresh()` never races and
                // selects `sessions.first` (a project tab) instead of Home chat.
                pendingHomeLoad = showHome()
            case .familiar:
                isFamiliarSelected = true
                isHomeSelected = false
                let familiarID = CantripFamiliarIdentity.sessionID
                let cached = detailCache[familiarID].flatMap { $0.isFamiliar == true ? $0 : nil }
                selectedSessionID = cached?.id ?? familiarID
                selectedSession = cached
                transcriptRevision += 1
                shouldSelectFamiliar = true
            case .firstTab:
                break
            }
        }

        if appIsActive {
            startLANDiscovery()
            startPolling()
        }
        if let pendingHomeLoad {
            Task { [weak self] in
                await self?.loadHome(pendingHomeLoad)
            }
        } else if shouldSelectFamiliar {
            Task { [weak self] in
                await self?.selectFamiliar()
            }
        }
    }

    func removeServer(_ server: SavedServer) throws {
        guard server.id != localServerID else {
            throw ServerConfigurationError(message: "This Mac's own Cantrip stays in the list.")
        }
        guard !isUpdatingNotifications else {
            throw ServerConfigurationError(message: "Wait for notification settings to finish updating.")
        }
        let subscribed = completionAlerts.hasSubscription(serverID: server.id)
        // Without its credential this device can't turn the Mac's alerts off, and on a device that
        // received another's settings an unregister would remove that device's alerts. Removing
        // such a server forgets its alert state here only.
        if subscribed, try servers.storedCredential(for: server) != nil {
            throw ServerConfigurationError(message: "Select this Mac and turn off its completion alerts before removing it.")
        }
        guard !isMutating, !isUploadingVideo else {
            throw ServerConfigurationError(message: "Wait for the current request to finish before removing a server.")
        }
        if selectedServerID == server.id {
            guard clearConfiguration() else {
                throw ServerConfigurationError(message: errorMessage ?? "Could not disconnect the server.")
            }
        } else if let credential = try? servers.storedCredential(for: server) {
            let key = CantripSavedCopy.pairingKey(
                url: (try? Self.normalizedBaseURL(server.url))??.absoluteString ?? "",
                directAddress: (try? CantripDirectAddress.normalized(server.directAddress)) ?? nil,
                token: credential
            )
            savedCopy.discard(pairing: key)
            outboxStore.discard(pairing: key)
        }
        serverReachabilityTasks.removeValue(forKey: server.id)?.cancel()
        serverReachabilityProbeIDs.removeValue(forKey: server.id)
        serverReachability.removeValue(forKey: server.id)
        try servers.remove(server)
        ClusterHostPin().forget(server.id.uuidString)
        if subscribed { completionAlerts.forget(serverID: server.id) }
    }

    /// The Mac's Home window: slows polling while another app is frontmost and catches up on return.
    func setFrontmost(_ frontmost: Bool) {
        guard isFrontmost != frontmost else { return }
        isFrontmost = frontmost
    }

    func setAppActive(_ active: Bool) {
        guard appIsActive != active else { return }
        appIsActive = active
        if active {
            let currentGeneration = networkMonitor.currentProfile.interfaceGeneration
            let backgroundDuration = backgroundedAt.map { now().timeIntervalSince($0) } ?? 0
            let pathChangedWhileBackgrounded = backgroundInterfaceGeneration.map { $0 != currentGeneration } ?? false
            backgroundedAt = nil
            backgroundInterfaceGeneration = nil
            if backgroundDuration >= Self.backgroundSocketFlushThreshold || pathChangedWhileBackgrounded {
                onFlushIdleConnections()
            }
            if backgroundDuration >= Self.foregroundResyncThreshold, let open = selectedSessionID {
                beginSSEResync(for: open, messageID: nil)
            }
            reconnectAttempts = 0
            transientPollFailures = 0
            transientDetailFailures = 0
            isRetryingTransientBlip = false
            router.clearCooldowns()
            if isConfigured, lastAuthenticatedAt != nil, connectionState == .disconnected {
                connectionState = .reconnecting
            }
            startLANDiscovery()
            startPolling()
            refreshCompletionNotificationRegistration(force: false)
            reportAppOpened()
            markVisibleTabSeen()
            if hasPendingOutboxItems {
                flushOutbox(immediate: true)
            }
        } else {
            backgroundedAt = now()
            backgroundInterfaceGeneration = networkMonitor.currentProfile.interfaceGeneration
            videoUploadTask?.cancel()
            outboxRetryTask?.cancel()
            outboxRetryTask = nil
            stopSSEStream()
            lanBrowser.stop()
            stopPolling()
            cancelServerReachabilityProbes()
            savedCopy.writePending()
            outboxStore.flush()
        }
    }

    func completionNotificationStatus() async throws -> CantripPushStatus {
        let topic = completionAlerts.pushTopic
        return try await performHistoryRead {
            try await $0.completionNotifications(topic: topic)
        }
    }

    /// The tab (or Home) on screen, nil when none is. Opening one clears its alerts from the
    /// app icon's badge on every paired device, and from Notification Center here.
    func setVisibleTab(_ id: String?) {
        guard visibleTabID != id else { return }
        visibleTabID = id
        markVisibleTabSeen()
    }

    /// An alert arrived while the app is open: it's seen already, so the next badge starts after
    /// it, and the tab on screen counts as opened.
    func noteAlert(forSessionID id: UUID) {
        reportAppOpened()
        guard visibleTabID?.uppercased() == id.uuidString else { return }
        markVisibleTabSeen()
    }

    /// The app is open, which clears its icon badge (`CantripNotifications.clearBadge`, at once):
    /// this Mac's later pushes count only tabs alerted after now. Older Macs answer 404; the badge
    /// still clears.
    func reportAppOpened() {
        #if os(iOS)
        guard appIsActive, isConfigured, let serverID = selectedServerID,
              completionAlerts.hasSubscription(serverID: serverID) else { return }
        let installationID = completionAlerts.installationID
        let topic = completionAlerts.pushTopic
        appOpenedTask?.cancel()
        appOpenedTask = Task { [weak self] in
            guard let self, let body = try? JSONSerialization.data(withJSONObject: [
                "installationID": installationID.uuidString,
                "serverID": serverID.uuidString,
                "topic": topic,
            ]) else { return }
            _ = try? await performHistoryRead { try await $0.notificationsOpened(body: body) }
        }
        #endif
    }

    func markVisibleTabSeen() {
        guard appIsActive, isConfigured, let id = visibleTabID else { return }
        #if os(iOS)
        // Only devices with alerts on for this Mac have a badge to keep current.
        guard let serverID = selectedServerID, completionAlerts.hasSubscription(serverID: serverID) else { return }
        completionAlerts.removeDelivered(sessionID: id, serverID: serverID)
        #endif
        markSeenTask?.cancel()
        markSeenTask = Task { [weak self] in
            // Other devices' badges drop; this one's cleared when the app opened. Older Macs
            // don't track badges. Run off requestGate so foreground refresh never waits on it.
            _ = try? await self?.performHistoryRead { try await $0.markSeen(sessionID: id) }
        }
    }

    func setCompletionNotifications(enabled: Bool) async throws {
        guard !isUpdatingNotifications else {
            throw ServerConfigurationError(message: "Wait for notification settings to finish updating.")
        }
        guard let serverID = selectedServerID, let token else {
            throw ServerConfigurationError(message: "Save and select a Cantrip server first.")
        }
        isUpdatingNotifications = true
        defer { isUpdatingNotifications = false }
        let identity = usageIdentity
        let notifications = completionAlerts
        let topic = notifications.pushTopic
        var body: [String: Any] = ["installationID": notifications.installationID.uuidString,
                                      "serverID": serverID.uuidString,
                                      "topic": topic]
        if enabled {
            let status = try await completionNotificationStatus()
            guard status.configured else { throw ServerConfigurationError(message: status.message) }
            if topic != CantripNotifications.cantripAgentTopic, status.supportsTopics != true {
                throw ServerConfigurationError(message: "Update and reopen Cantrip on the Mac to enable Familiar notifications.")
            }
            body["deviceToken"] = try await notifications.register()
            guard let environment = notifications.resolvePushEnvironment(),
                  ["development", "production"].contains(environment) else {
                throw ServerConfigurationError(message: "This build has no valid Apple push environment.")
            }
            body["environment"] = environment
            body["inputNeeded"] = true
            // What this app knows its alerts by, also when another device of a cluster sends them.
            body["mark"] = CantripLANProtocol.tokenFingerprint(token)
        }
        guard usageIdentity == identity, selectedServerID == serverID else { throw CancellationError() }
        let data = try JSONSerialization.data(withJSONObject: body)
        if enabled {
            notifications.prepareRegistration(serverID: serverID, fingerprint: CantripLANProtocol.tokenFingerprint(token))
        }
        // Registration/removal are idempotent, so an uncertain response can
        // safely retry over the other authenticated route.
        _ = try await performAuthenticated(allowFallback: true) {
            try await $0.completionNotifications(method: enabled ? "POST" : "DELETE", body: data)
        }
        guard usageIdentity == identity, selectedServerID == serverID else { throw CancellationError() }
        notifications.save(serverID: serverID, fingerprint: enabled ? CantripLANProtocol.tokenFingerprint(token) : nil)
        notificationStatus = nil
        notificationRegistrationSucceeded = enabled
    }

    func refreshCompletionNotificationRegistration(force: Bool = false) {
        if force {
            notificationRegistrationSucceeded = false
            notificationRegistrationAttempt = nil
        }
        guard appIsActive, isConfigured, !isUpdatingNotifications, notificationRegistrationTask == nil,
              !notificationRegistrationSucceeded,
              notificationRegistrationAttempt.map({ Date().timeIntervalSince($0) >= 60 }) ?? true,
              completionAlerts.hasSubscription(serverID: selectedServerID) else { return }
        notificationRegistrationAttempt = Date()
        let identity = usageIdentity
        notificationRegistrationTask = Task { [weak self] in
            guard let self else { return }
            defer { notificationRegistrationTask = nil }
            do { try await setCompletionNotifications(enabled: true) }
            catch is CancellationError {}
            catch {
                if usageIdentity == identity { notificationStatus = error.localizedDescription }
            }
        }
    }

    func selectNotificationServer(_ target: CantripNotificationTarget) async throws {
        await notificationRegistrationTask?.value
        guard let server = servers.servers.first(where: { $0.id == target.serverID }),
              CantripLANProtocol.tokenFingerprint(try servers.credential(for: server)) == target.fingerprint else {
            throw ServerConfigurationError(message: "This notification belongs to a removed or re-paired Cantrip server.")
        }
        try await selectServer(server)
        guard !isMutating, !isUploadingVideo else {
            throw ServerConfigurationError(message: "Finish the current upload or request before opening this notification.")
        }
    }

    /// A background run's request opens Home's Background list on that run, where it is
    /// answered in place; the run's hidden session never opens as a tab.
    func openHomeRunNotification(_ target: CantripNotificationTarget) async {
        do {
            try await selectNotificationServer(target)
            await selectHome()
            homeBackgroundFocus = target.sessionID.uuidString
            await refreshHomeBackground()
            notificationNavigationID = UUID()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Opens a Familiar push notification (reply completion, pending approval/input, or Scout
    /// suggestion) against the verified paired Mac and clears Familiar's delivered notifications.
    @discardableResult
    func openFamiliarNotification(_ target: CantripNotificationTarget) async -> Bool {
        do {
            try await selectNotificationServer(target)
            if target.kind != "proactiveSuggestion" {
                let id = target.sessionID.uuidString
                if id != CantripFamiliarIdentity.sessionID, !agents.contains(where: { $0.id == id }) {
                    await refreshAgentsAndRules(silent: true)
                }
                if agents.contains(where: { $0.id == id && !$0.canAccessCodingProjects }) {
                    await selectAgent(id: id)
                } else {
                    await selectFamiliar()
                }
                await refreshNow()
                if target.kind == "input" || target.kind == CantripNotificationTarget.approvalKind {
                    showingMacAccess = false
                    showingAgentWindows = false
                    inputRequestsSession = nil
                }
            }
            #if os(iOS)
            completionAlerts.clearBadge()
            completionAlerts.removeDelivered(sessionID: target.sessionID.uuidString, serverID: target.serverID)
            #endif
            noteAlert(forSessionID: target.sessionID)
            notificationNavigationID = UUID()
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    /// An "Approval needed" alert: that card, in the Live pane over whatever is open.
    func openApprovalNotification(_ target: CantripNotificationTarget) async {
        do {
            try await selectNotificationServer(target)
            notificationNavigationID = UUID()
            openApproval(target.eventID.uuidString)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func openCompletionNotification(_ target: CantripNotificationTarget) async {
        suppressAutoHomeForNotification = true
        defer { suppressAutoHomeForNotification = false }
        do {
            try await selectNotificationServer(target)
            await selectSession(target.sessionID.uuidString)
            if target.kind == "input" {
                showingMacAccess = false
                showingAgentWindows = false
                inputRequestsSession = nil
            }
            if target.kind == "macAttention" {
                inputRequestsSession = nil
                showingMacAccess = true
            }
            if target.kind == "mcpSignIn" {
                inputRequestsSession = nil
                mcpServersTab = nil
                showingMCPServers = true
            }
            if target.kind == "backendStatus" {
                inputRequestsSession = nil
                showingBackends = true
            }
            notificationNavigationID = UUID()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Updates a saved Mac's optional HTTPS Fallback Remote URL and Keychain Cloudflare Access
    /// Service Token in place, keeping history, Saved copy, and Outbox continuous.
    func updateServerFallback(
        for server: SavedServer,
        fallbackURL rawFallbackURL: String,
        accessClientID: String?,
        accessClientSecret: String?,
        clearAccessToken: Bool = false
    ) async throws {
        guard server.id != localServerID else {
            throw ServerConfigurationError(message: "This Mac's own Cantrip connects directly on this Mac.")
        }
        let updated = try servers.updateFallback(
            for: server,
            fallbackURL: rawFallbackURL,
            accessClientID: accessClientID,
            accessClientSecret: accessClientSecret,
            clearAccessToken: clearAccessToken
        )
        if selectedServerID == updated.id {
            fallbackBaseURL = try Self.normalizedFallbackURL(updated.fallbackURL)
            configuredFallbackURL = fallbackBaseURL?.absoluteString ?? ""
            accessServiceToken = try? servers.accessToken(for: updated)
            hasStoredAccessToken = accessServiceToken != nil
            router.clearCooldowns()
            updateRoutes()
            if errorMessage?.contains("Cloudflare Access") == true {
                errorMessage = nil
            }
            if hasPendingOutboxItems {
                flushOutbox(immediate: true)
            }
            if appIsActive {
                Task { [weak self] in await self?.refresh() }
            }
        }
    }

    func configure(
        url rawURL: String,
        pairingToken rawToken: String,
        tailscaleOnly: Bool = false,
        directAddress rawDirectAddress: String? = nil,
        fallbackURL rawFallbackURL: String? = nil,
        accessToken rawAccessToken: CantripAccessServiceToken? = nil,
        startPollingImmediately: Bool = true
    ) async -> Bool {
        guard !isMutating, !isUploadingVideo, !isUpdatingNotifications else {
            errorMessage = "Wait for the current request to finish before switching servers."
            return false
        }
        do {
            let normalized = try Self.normalizedBaseURL(rawURL)
            let normalizedFallback = try Self.normalizedFallbackURL(rawFallbackURL)
            if let normalized, let normalizedFallback, normalized == normalizedFallback {
                throw CantripRemoteError.invalidURL("Fallback Remote URL must be different from the primary address.")
            }
            let direct = try CantripDirectAddress.normalized(rawDirectAddress)
            guard !tailscaleOnly || normalized != nil || normalizedFallback != nil else {
                throw CantripRemoteError.invalidURL("Enter a Tailscale or Fallback HTTPS URL to skip local discovery.")
            }
            let enteredToken = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
            let effectiveToken = enteredToken.isEmpty ? token : enteredToken
            guard let effectiveToken, !effectiveToken.isEmpty else {
                throw CantripRemoteError.missingToken
            }
            if !enteredToken.isEmpty {
                try CantripRemoteCredentials.saveToken(enteredToken)
            }

            stopPolling()
            lanBrowser.stop()
            configurationGeneration += 1
            unbindCluster()
            privateMascot.reset()
            hostMascot.reset()
            usageIdentity = UUID()
            imageCache.removeAllObjects()
            artifactThumbnails.removeAll()
            slashCommands.removeAll()
            resetHistory()
            router.reset()
            baseURL = normalized
            fallbackBaseURL = normalizedFallback
            configuredFallbackURL = normalizedFallback?.absoluteString ?? ""
            accessServiceToken = rawAccessToken
            hasStoredAccessToken = rawAccessToken != nil
            directAddress = direct
            directEndpoint = CantripDirectAddress.endpoint(direct)
            self.tailscaleOnly = tailscaleOnly
            UserDefaults.standard.set(tailscaleOnly, forKey: Self.tailscaleOnlyKey)
            token = effectiveToken
            configuredURL = normalized?.absoluteString ?? ""
            hasStoredToken = true
            activeTransport = nil
            lanEndpoints = []
            isLocalNetworkAvailable = false
            sessions = []
            homeSummary = nil
            tabSections = []
            supportsTabSections = false
            clusterDevices = []
            selectedSessionID = nil
            selectedSession = nil
            isHomeSelected = false
            isFamiliarSelected = false
            homeTasks = []
            homeTasksSupportReordering = false
            homeArtifacts = []
            homeArtifactsSupportDownloads = false
            homeTasksFetched = nil
            homeLiveCards = nil
            homeArtifactsFetched = nil
            homeViews = []
            homeViewsSupported = false
            homeViewsError = nil
            homeViewsFetched = nil
            homeSpaces = []
            homeSpacesSupported = true
            homeSpacesError = nil
            homeSpacePublisherCount = nil
            homeSpacesFetched = nil
            cachedHomeSpaceBundles = [:]
            isLoadingHomeSpaces = false
            homeViewThumbnails = [:]
            homeViewThumbnailsFetchedAt = [:]
            resetHomeUpcoming()
            resetAutonomyState()
            homeBuilds = nil
            homeBuildsError = nil
            homeBackground = nil
            homeBackgroundError = nil
            transcriptRevision += 1
            if configuredURL.isEmpty {
                UserDefaults.standard.removeObject(forKey: Self.endpointKey)
            } else {
                UserDefaults.standard.set(configuredURL, forKey: Self.endpointKey)
            }
            errorMessage = nil
            savedCopyPairing = nil
            openSavedCopy()
            if startPollingImmediately, appIsActive {
                startLANDiscovery()
                startPolling()
            }
            return true
        } catch is CancellationError {
            return false
        } catch {
            errorMessage = error.localizedDescription
            markDisconnected()
            return false
        }
    }

    func bindHostMascotStore() {
        hostMascot.fetchCatalog = { [weak self] in
            guard let self else { throw CancellationError() }
            return try await self.performHistoryRead { api in
                try await api.mascotCatalog()
            }
        }
        hostMascot.fetchPack = { [weak self] id, revision in
            guard let self else { throw CancellationError() }
            return try await self.performHistoryRead { api in
                try await api.mascotPack(id: id, revision: revision)
            }
        }
        hostMascot.pushProfile = { [weak self] name, activeMascotID in
            guard let self else { throw CancellationError() }
            return try await self.performIndependentWrite { api in
                try await api.updateMascotProfile(name: name, activeMascotID: activeMascotID)
            }
        }
        hostMascot.generatePack = { [weak self] prompt, title, style, mode, activate in
            guard let self else { throw CancellationError() }
            return try await self.performIndependentWrite { api in
                try await api.generateMascot(prompt: prompt, title: title, style: style, mode: mode, activate: activate)
            }
        }
        hostMascot.importPack = { [weak self] imageData, title, removeBackground, activate in
            guard let self else { throw CancellationError() }
            return try await self.performIndependentWrite { api in
                try await api.importMascot(imageData: imageData, title: title, removeBackground: removeBackground, activate: activate)
            }
        }
        hostMascot.deletePack = { [weak self] id in
            guard let self else { throw CancellationError() }
            return try await self.performIndependentWrite { api in
                try await api.deleteMascot(id: id)
            }
        }
    }

    @discardableResult
    func clearConfiguration() -> Bool {
        guard !isMutating, !isUploadingVideo, !isUpdatingNotifications else {
            errorMessage = "Wait for the current request to finish before disconnecting."
            return false
        }
        do {
            try CantripRemoteCredentials.removeToken()
            if let savedCopyPairing {
                savedCopy.discard(pairing: savedCopyPairing)
                outboxStore.discard(pairing: savedCopyPairing)
            }
            savedCopyPairing = nil
            savedCopy.open(pairing: nil)
            savedCopyParts = []
            pendingSavedTabs = [:]
            listingInHand = nil
            cancelOutboxTasks()
            stopSSEStream(clearUnsupported: true)
            outboxItems = []
            transientPollFailures = 0
            transientDetailFailures = 0
            isRetryingTransientBlip = false
            stopPolling()
            lanBrowser.stop()
            cancelServerReachabilityProbes()
            serverReachability = [:]
            lanEndpointsByFingerprint = [:]
            lastServerReachabilityRefresh = nil
            configurationGeneration += 1
            unbindCluster()
            agentWindowCount = 0
            showingAgentWindows = false
            privateMascot.reset()
            hostMascot.reset()
            usageIdentity = UUID()
            imageCache.removeAllObjects()
            artifactThumbnails.removeAll()
            slashCommands.removeAll()
            resetHistory()
            router.reset()
            UserDefaults.standard.removeObject(forKey: Self.endpointKey)
            UserDefaults.standard.removeObject(forKey: Self.tailscaleOnlyKey)
            tailscaleOnly = false
            baseURL = nil
            fallbackBaseURL = nil
            configuredFallbackURL = ""
            accessServiceToken = nil
            hasStoredAccessToken = false
            directAddress = nil
            directEndpoint = nil
            token = nil
            activeTransport = nil
            lanEndpoints = []
            isLocalNetworkAvailable = false
            configuredURL = ""
            hasStoredToken = false
            sessions = []
            homeSummary = nil
            tabSections = []
            supportsTabSections = false
            clusterDevices = []
            selectedSessionID = nil
            selectedSession = nil
            isHomeSelected = false
            isFamiliarSelected = false
            homeTasks = []
            homeTasksSupportReordering = false
            homeArtifacts = []
            homeArtifactsSupportDownloads = false
            homeTasksFetched = nil
            homeLiveCards = nil
            homeArtifactsFetched = nil
            homeViews = []
            homeViewsSupported = false
            homeViewsError = nil
            homeViewsFetched = nil
            homeSpaces = []
            homeSpacesSupported = true
            homeSpacesError = nil
            homeSpacePublisherCount = nil
            homeSpacesFetched = nil
            cachedHomeSpaceBundles = [:]
            isLoadingHomeSpaces = false
            homeViewThumbnails = [:]
            homeViewThumbnailsFetchedAt = [:]
            resetHomeUpcoming()
            resetAutonomyState()
            homeBuilds = nil
            homeBuildsError = nil
            homeBackground = nil
            homeBackgroundError = nil
            selectedServerID = nil
            errorMessage = nil
            transcriptRevision += 1
            syncLiveStatusPairing()
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    func refreshNow() async {
        await refresh()
        await detailRefreshTask?.value
    }

    func githubBuilds() async throws -> CantripBuildSnapshot {
        guard isConfigured else {
            throw CantripRemoteError.transport("Configure Cantrip Remote in Settings and connect to your Mac to view GitHub builds.")
        }
        return try await performAuthenticated(allowFallback: true) { api in
            try await api.githubBuilds()
        }
    }

    func memoryCatalog(query: String, after: String?) async throws -> CantripMemoryCatalog {
        guard isConfigured else {
            throw CantripRemoteError.transport("Configure Cantrip Remote in Settings and connect to your Mac to view its saved memory.")
        }
        return try await performHistoryRead { try await $0.memoryCatalog(query: query, after: after) }
    }

    func maintenanceStatus() async throws -> CantripMaintenanceSnapshot {
        try await performHistoryRead { try await $0.maintenance() }
    }

    func startMaintenance(_ request: CantripMaintenanceRequest) async throws -> CantripMaintenanceSnapshot {
        guard let token else { throw missingTokenError }
        let generation = configurationGeneration
        updateRoutes()
        let reader = router.independentReader()
        let accessToken = scopedAccessToken
        let profile = networkMonitor.currentProfile
        let result = try await reader.performMutation { transport in
            try await CantripRemoteAPI(transport: transport, token: token, urlSession: urlSession,
                                       networkProfile: profile, accessToken: accessToken).maintenance()
        } operation: { transport, _ in
            guard generation == self.configurationGeneration else { throw CancellationError() }
            return try await CantripRemoteAPI(transport: transport, token: token, urlSession: urlSession,
                                              networkProfile: profile, accessToken: accessToken).maintenance(request)
        }
        guard generation == configurationGeneration else { throw CancellationError() }
        return result
    }

    func memoryDocument(id: String, offset: Int, revision: String?) async throws -> CantripMemoryPage {
        try await performHistoryRead { try await $0.memoryDocument(id: id, offset: offset, revision: revision) }
    }

    func voiceVocabulary() async throws -> CantripVoiceVocabulary? {
        guard isConfigured else { return nil }
        return try await performHistoryRead { try await $0.voiceVocabulary() }
    }

    func copilotUsage() async throws -> CopilotUsageSnapshot {
        guard isConfigured else {
            throw CantripRemoteError.transport("Configure Cantrip Remote in Settings and connect to your Mac to view usage limits.")
        }
        return try await performAuthenticated(allowFallback: true) { api in
            try await api.copilotUsage()
        }
    }

    func browserContextKey(for sessionID: String) -> String {
        "\(selectedServerID?.uuidString ?? "none"):\(sessionID)"
    }

    func openBrowserInspector(for sessionID: String? = nil) {
        browserInspectorTargetSessionID = sessionID ?? selectedSessionID
        showingBrowserInspector = true
    }

    func browserContextDraft(for sessionID: String?) -> CantripBrowserContextAttachment? {
        guard let sessionID else { return nil }
        return browserContextDrafts[browserContextKey(for: sessionID)]
    }

    func setBrowserContextDraft(_ attachment: CantripBrowserContextAttachment?, for sessionID: String?) {
        guard let sessionID else { return }
        let key = browserContextKey(for: sessionID)
        if let attachment {
            browserContextDrafts[key] = attachment
        } else {
            browserContextDrafts.removeValue(forKey: key)
        }
    }

    /// A picture of the agent-only Chrome, decoded off the main thread. `image` is nil when the Mac
    /// answered `after` with the same picture (nothing changed). Runs on the independent read lane
    /// so an 8-second long-poll never stalls `browserPick`, `browserDiagnostics`, or tab polling.
    func browserFrame(
        width: Int,
        after: Int? = nil,
        onDemand: Bool = false
    ) async throws -> (frame: CantripBrowserFrame, image: UIImage?) {
        let frame = try await performHistoryRead { api in
            try await api.browserFrame(width: width, after: after, onDemand: onDemand)
        }
        if let after, frame.seq == after { return (frame, nil) }
        let image = try await Task.detached(priority: .userInitiated) {
            try ChatImageDecoder.decode(frame.data, maximumDimension: 1920)
        }.value
        return (frame, image)
    }

    /// Queries `/api/v1/browser` quietly to see if Agent Chrome has an inspectable non-private page open.
    func refreshBrowserStatus() async {
        guard isConfigured, connectionState == .connected else {
            browserStatus = nil
            return
        }
        if let status = try? await performHistoryRead({ try await $0.browserStatus() }) {
            browserStatus = status
        }
    }

    /// Read-only DOM element pick at normalized `[0, 1]` viewport coordinates.
    func browserPick(x: Double, y: Double, onDemand: Bool = true) async throws -> CantripBrowserPickedElement {
        try await performHistoryRead { api in
            try await api.browserPick(x: x, y: y, onDemand: onDemand)
        }
    }

    /// Fetches the scrubbed in-memory console & 4xx/5xx network error buffer from the Mac.
    func browserDiagnostics(onDemand: Bool = false) async throws -> CantripBrowserDiagnosticsSnapshot {
        try await performHistoryRead { api in
            try await api.browserDiagnostics(onDemand: onDemand)
        }
    }

    func image(sessionID: String, imageID: String, thumbnail: Bool) async throws -> UIImage {
        let identity = usageIdentity
        let key = "\(usageIdentity)/\(sessionID)/\(imageID)/\(thumbnail)" as NSString
        if let cached = imageCache.object(forKey: key) { return cached }
        // Not through the polling gate: a full image on a slow link would hold up the tab list.
        let data = try await performHistoryRead { api in
            try await api.imageData(sessionID: sessionID, imageID: imageID, thumbnail: thumbnail)
        }
        let isPreview = ChatMessageImage.validPreviewID(imageID)
        let image = try await Task.detached(priority: .userInitiated) {
            try ChatImageDecoder.decode(
                data, maximumDimension: isPreview
                    ? (thumbnail ? GeneratedImagePreview.thumbnailDimension : GeneratedImagePreview.maximumDimension)
                    : (thumbnail ? 320 : ImageAttachmentProcessor.maximumDimension),
                maximumBytes: isPreview ? GeneratedImagePreview.maximumImageBytes : ImageAttachmentProcessor.maximumImageBytes
            )
        }.value
        try Task.checkCancellation()
        guard identity == usageIdentity else { throw CancellationError() }
        let cost = image.cgImage.map { $0.bytesPerRow * $0.height } ?? data.count
        imageCache.setObject(image, forKey: key, cost: cost)
        return image
    }

    func selectSession(_ id: String) async {
        guard let load = showSession(id) else { return }
        await loadSession(load)
    }

    /// The switch itself, in the caller's update: selects `id` and shows its last copy (if one is
    /// cached) while `loadSession` fetches it, so a list's highlight and the conversation change
    /// together. Nil when `id` is already showing or loading.
    func showSession(_ id: String) -> CantripSelectionLoad? {
        guard id != selectedSessionID || (selectedSession?.id != id && selectingSessionID != id) else { return nil }
        isHomeSelected = false
        isFamiliarSelected = false
        if agents.contains(where: { $0.id == id }) || agentSessions[id] != nil {
            selectedAgentID = id
        } else if selectedAgentID != id {
            selectedAgentID = nil
        }
        regularSelectedSessionID = id
        unlistedSessionID = sessions.contains(where: { $0.id == id }) ? nil : id
        cancelDetailRefresh()
        selectionRevision += 1
        selectingSessionID = id
        selectedSessionID = id
        takeSavedTab(id)
        selectedSession = detailCache[id]
        detailError = nil
        transcriptRevision += 1
        return CantripSelectionLoad(id: id, selection: selectionRevision, revision: mutationRevision)
    }

    /// Fetches the tab `showSession` switched to; a later switch makes it a no-op.
    /// When a cached copy already has a `historyRevision`, sends a lightweight conditional update
    /// (`?revision=...`) so unchanged tabs return 18 bytes instead of downloading full history.
    func loadSession(_ load: CantripSelectionLoad) async {
        guard let id = load.id else { return }
        let selection = load.selection, revision = load.revision
        let cachedRevision = detailCache[id]?.historyRevision
        defer {
            if selection == selectionRevision { selectingSessionID = nil }
        }
        do {
            let detail: CantripRemoteSession?
            if let cachedRevision {
                detail = try await performHistoryRead { api in
                    try await api.sessionUpdate(id: id, revision: cachedRevision)
                }
            } else {
                detail = try await performHistoryRead { api in
                    try await api.session(id: id)
                }
            }
            guard selectedSessionID == id, selection == selectionRevision,
                  revision == mutationRevision else { return }
            if let detail {
                cancelDetailRefresh()
                apply(detail)
            } else {
                confirmSaved(Self.savedPart(forSession: id))
                if detailError != nil { detailError = nil }
            }
            errorMessage = nil
        } catch is CancellationError {
            return
        } catch {
            guard selectedSessionID == id, selection == selectionRevision else { return }
            if shouldAbsorbTransientFailure(error, detailOnly: true) { return }
            detailError = "Could not update this conversation. \(error.localizedDescription)"
            errorMessage = error.localizedDescription
            handleReadFailure(error, detailOnly: true)
        }
    }

    /// Makes the next switch to the Remote lane open this tab instead of the last one.
    func prepareToOpenTab(_ id: String) {
        regularSelectedSessionID = id
    }

    /// Home's background log is reachable by ID but never listed as a tab.
    func prepareToOpenHomeBackgroundLog() {
        pendingUnlistedSessionID = homeBackground?.sessionID
    }

    /// A live hidden background run is reachable by ID while it runs.
    func prepareToOpenHomeRun(sessionID: String) {
        pendingUnlistedSessionID = sessionID
    }

    /// Stops one background run (or skips one still waiting) and refreshes the list.
    func stopHomeBackgroundRun(_ id: UUID) async -> Bool {
        guard homeBackground?.supportsStop == true, !isMutating else { return false }
        isMutating = true
        defer { isMutating = false }
        do {
            let snapshot = try await performAuthenticated(allowFallback: false) {
                try await $0.stopHomeBackgroundRun(id: id)
            }
            if homeBackground != snapshot { homeBackground = snapshot }
            homeBackgroundError = nil
            return true
        } catch {
            homeBackgroundError = error.localizedDescription
            return false
        }
    }

    /// The tab on screen whose conversation hasn't arrived yet (its entry from the tab list, for the
    /// title), so it reads as loading, or as failed with `detailError`, never as "No tab open".
    var loadingTab: CantripRemoteSession? {
        guard !isHomeSelected, let id = selectedSessionID, selectedSession?.id != id else { return nil }
        return sessions.first { $0.id == id }
    }

    /// Waits (up to 15 s) while Home's chat or lists, or the open tab's history, are still loading.
    func screenReadsSettled() async throws {
        for _ in 0..<150 {
            let busy = homeLoadsInFlight > 0 || homeDataRefreshInFlight || homeViewsRefreshInFlight
                || homeUpcomingRefreshInFlight || detailRefreshTask != nil || selectingSessionID != nil
            if !busy { return }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    #if DEBUG
    var savedCopyForTests: CantripSavedCopy { savedCopy }
    #endif

    var savedCopyUse: (store: CantripSavedCopy, pairing: String)? {
        savedCopyPairing.map { (savedCopy, $0) }
    }

    static func savedPart(forSession id: String) -> String {
        if id == CantripHomeIdentity.sessionID { return CantripSavedCopy.Part.home }
        if id == CantripFamiliarIdentity.sessionID { return CantripSavedCopy.Part.familiar }
        return CantripSavedCopy.Part.tab(id)
    }

    /// Runs `write`, which may only move bookkeeping no view shows in `sessions`, `homeSummary`
    /// or `familiarSummary` (`CantripListedRowChange.bookkeeping`), without announcing a change.
    func keepListBookkeeping(_ write: () -> Void) {
        keepsListBookkeeping = true
        defer { keepsListBookkeeping = false }
        write()
    }

    func confirmSaved(_ part: String) {
        if savedCopyParts.contains(part) { savedCopyParts.remove(part) }
        if !pendingSavedTabs.isEmpty { pendingSavedTabs.removeValue(forKey: part) }
    }

    /// The chat on screen (Home or a tab) or the tab list still shows the saved copy.
    var showsSavedCopy: Bool {
        guard !savedCopyParts.isEmpty else { return false }
        return savedCopyParts.contains(CantripSavedCopy.Part.sessions)
            || selectedSessionID.map { savedCopyParts.contains(Self.savedPart(forSession: $0)) } == true
    }

    /// Home's Tasks (with its views) or Artifacts still show the saved copy.
    var homeTasksShowSavedCopy: Bool {
        savedCopyParts.contains(CantripSavedCopy.Part.tasks) || savedCopyParts.contains(CantripSavedCopy.Part.views)
    }

    var homeArtifactsShowSavedCopy: Bool { savedCopyParts.contains(CantripSavedCopy.Part.artifacts) }

    /// Opens the pairing's saved copy and, on a cold launch or a switch of Macs, draws it at once:
    /// the tab list, Home and the tabs last open, Tasks, artifacts and views. Each part stays marked
    /// (`savedCopyParts`) until the Mac confirms or replaces it; sending still needs the Mac.
    func openSavedCopy() {
        guard let token, baseURL != nil || directEndpoint != nil || fallbackBaseURL != nil else {
            savedCopyPairing = nil
            savedCopy.open(pairing: nil)
            if !savedCopyParts.isEmpty { savedCopyParts = [] }
            pendingSavedTabs = [:]
            cancelOutboxTasks()
            stopSSEStream(clearUnsupported: true)
            if !outboxItems.isEmpty { outboxItems = [] }
            return
        }
        let primaryOrFallbackURL = baseURL?.absoluteString
            ?? (directEndpoint == nil ? (fallbackBaseURL?.absoluteString ?? "") : "")
        let key = CantripSavedCopy.pairingKey(url: primaryOrFallbackURL, directAddress: directAddress, token: token)
        let changed = key != savedCopyPairing
        savedCopyPairing = key
        let saved = savedCopy.open(pairing: key)
        if changed {
            openOutbox(forPairing: key)
        }
        guard changed else { return }
        typealias Part = CantripSavedCopy.Part
        var parts: Set<String> = []
        if sessions.isEmpty, let body = saved[Part.sessions]?.body, let listing = CantripRemoteAPI.savedListing(body) {
            sessions = listing.sessions.map(\.listingSummary)
            homeSummary = listing.home?.listingSummary
            familiarSummary = listing.familiar?.listingSummary
            tabSections = listing.sections ?? []
            supportsTabSections = listing.supportsTabSections == true
            clusterDevices = listing.devices ?? []
            parts.insert(Part.sessions)
        }
        // Home and Familiar are what a launch shows. The tabs' transcripts are decoded off the main
        // thread, or one at once when it is opened (`deferSavedTabs`).
        for (name, entry) in saved where name == Part.home || name == Part.familiar {
            guard let session = CantripRemoteAPI.savedSession(entry.body), detailCache[session.id] == nil,
                  Self.savedPart(forSession: session.id) == name else { continue }
            detailCache[session.id] = session
            cacheOrder.append(session.id)
            parts.insert(name)
        }
        if !parts.isEmpty { transcriptRevision += 1 }
        savedCopyParts = parts
        deferSavedTabs(saved.filter { Part.isTab($0.key) }.mapValues(\.body), pairing: key)
        // Home's lists can be over a megabyte: they decode off the main thread so the first frame
        // (with the chat above) isn't held for them.
        let tasks = saved[Part.tasks]?.body, artifacts = saved[Part.artifacts]?.body, views = saved[Part.views]?.body
        guard tasks != nil || artifacts != nil || views != nil else { return }
        Task.detached(priority: .userInitiated) { [weak self] in
            let lists = CantripSavedLists(tasks: tasks.flatMap(CantripRemoteAPI.savedTasks),
                                          artifacts: artifacts.flatMap(CantripRemoteAPI.savedArtifacts),
                                          views: views.flatMap(CantripRemoteAPI.savedViews))
            await self?.drawSavedLists(lists, pairing: key)
        }
    }

    /// Draws the saved lists unless the Mac's own answer came first (or the pairing changed).
    func drawSavedLists(_ lists: CantripSavedLists, pairing key: String) {
        typealias Part = CantripSavedCopy.Part
        guard savedCopyPairing == key else { return }
        if let snapshot = lists.tasks, homeTasksFetched == nil, homeTasks.isEmpty {
            homeTasks = snapshot.tasks
            homeTasksSupportReordering = snapshot.supportsReordering
            homeViewsSupported = snapshot.supportsViews
            savedCopyHomeRevisions.tasks = snapshot.revision
            savedCopyParts.insert(Part.tasks)
        }
        if let artifacts = lists.artifacts, homeArtifactsFetched == nil, homeArtifacts.isEmpty {
            homeArtifacts = artifacts.artifacts
            homeArtifactsSupportDownloads = artifacts.supportsDownloads
            savedCopyHomeRevisions.artifacts = nil
            savedCopyParts.insert(Part.artifacts)
        }
        if let views = lists.views, homeViewsSupported, homeViewsFetched == nil, homeViews.isEmpty {
            homeViews = views.filter(\.pinned) + views.filter { !$0.pinned }
            savedCopyParts.insert(Part.views)
        }
    }

    func selectHome() async {
        guard let load = showHome() else { return }
        await loadHome(load)
    }

    /// Selects Cantrip Home in the caller's update, showing its last copy (if one is cached) while
    /// `loadHome` fetches it. Nil when Home is already showing.
    func showHome() -> CantripSelectionLoad? {
        selectedAgentID = nil
        if isHomeSelected, !isFamiliarSelected,
           selectedSession?.isCantripHome == true || homeLoadsInFlight > 0 {
            return nil
        }
        if !isHomeSelected && !isFamiliarSelected { regularSelectedSessionID = selectedSessionID }
        cancelDetailRefresh()
        selectionRevision += 1
        isHomeSelected = true
        isFamiliarSelected = false
        // Home's ID is the same on every Mac, so its last copy shows even before the tab list loaded.
        let cached = detailCache[homeSummary?.id ?? CantripHomeIdentity.sessionID].flatMap { $0.isCantripHome == true ? $0 : nil }
        selectedSessionID = cached?.id
        selectedSession = cached
        detailError = nil
        transcriptRevision += 1
        return CantripSelectionLoad(id: nil, selection: selectionRevision, revision: mutationRevision)
    }

    /// Selects Familiar's dedicated personal conversation (separate from Cantrip Home).
    /// Falls back to Cantrip Home only when paired with an older Mac host that lacks `/api/v1/home/familiar`.
    func selectFamiliar() async {
        selectedAgentID = nil
        let familiarID = CantripFamiliarIdentity.sessionID
        if isFamiliarSelected, selectedSession?.isFamiliar == true || selectingSessionID == familiarID { return }
        if !isHomeSelected && !isFamiliarSelected { regularSelectedSessionID = selectedSessionID }
        cancelDetailRefresh()
        selectionRevision += 1
        let selection = selectionRevision
        let revision = mutationRevision
        isFamiliarSelected = true
        isHomeSelected = false
        selectingSessionID = familiarID
        defer {
            if selection == selectionRevision { selectingSessionID = nil }
        }
        let cached = detailCache[familiarID].flatMap { $0.isFamiliar == true ? $0 : nil }
        let cachedRevision = cached?.historyRevision
        selectedSessionID = cached?.id ?? familiarID
        selectedSession = cached
        detailError = nil
        transcriptRevision += 1

        do {
            let detail: CantripRemoteSession?
            if let cachedRevision {
                detail = try await performHistoryRead { api in
                    try await api.familiarSessionUpdate(revision: cachedRevision)
                }
            } else {
                detail = try await performHistoryRead { api in
                    try await api.familiarSession()
                }
            }
            guard isFamiliarSelected, selection == selectionRevision,
                  revision == mutationRevision else { return }
            if let detail {
                cancelDetailRefresh()
                selectedSessionID = detail.id
                apply(detail)
            } else {
                confirmSaved(CantripSavedCopy.Part.familiar)
                if detailError != nil { detailError = nil }
            }
            errorMessage = nil
        } catch is CancellationError {
            return
        } catch CantripRemoteError.http(404, _), CantripRemoteError.rejected(_) {
            // Older Mac host without `/api/v1/home/familiar`: fall back cleanly to Cantrip Home.
            guard isFamiliarSelected, selection == selectionRevision else { return }
            isFamiliarSelected = false
            await selectHome()
        } catch {
            guard isFamiliarSelected, selection == selectionRevision else { return }
            if shouldAbsorbTransientFailure(error, detailOnly: true) { return }
            detailError = "Familiar chat is unavailable. \(error.localizedDescription)"
            errorMessage = error.localizedDescription
            handleReadFailure(error, detailOnly: true)
        }
    }

}

#if DEBUG
extension CantripRemoteModel {
    /// UI tests build push payloads the paired server would send.
    static func notificationFingerprintForUITest(_ token: String) -> String {
        CantripLANProtocol.tokenFingerprint(token)
    }
}
#endif
