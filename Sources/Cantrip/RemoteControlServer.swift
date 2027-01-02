import Foundation
import Network
import CryptoKit
import Combine
import os

/// Bounded, isolated worker pool backed by serial `DispatchQueue`s.
///
/// On Darwin/libdispatch, serial queues execute on GCD's overcommit thread pool instead of the
/// 64-thread non-overcommit `com.apple.root.<qos>` pool shared by `DispatchQueue.global(qos:)`.
/// Routing HTTP response finalization, downloads, and detail encoding through a bounded pool of
/// serial lanes keeps remote requests responsive even if unrelated subsystems saturate global queues
/// while capping concurrent CPU work (e.g. parallel gzip compression).
final class IsolatedWorkPool: @unchecked Sendable {
    private let lanes: [DispatchQueue]
    private let lock = NSLock()
    private var nextIndex = 0

    init(label: String, laneCount: Int = 4, qos: DispatchQoS = .userInitiated) {
        let count = max(1, laneCount)
        self.lanes = (0..<count).map { idx in
            DispatchQueue(label: "\(label).\(idx)", qos: qos)
        }
    }

    func async(_ work: @escaping @Sendable () -> Void) {
        let lane = lock.withLock { () -> DispatchQueue in
            let queue = lanes[nextIndex]
            nextIndex = (nextIndex + 1) % lanes.count
            return queue
        }
        lane.async(execute: work)
    }
}

/// Authenticated HTTP control plane for the live sessions owned by the app.
/// Loopback HTTP remains available for Tailscale Serve. A separate Bonjour
/// listener uses forward-secret TLS with the pairing token as a PSK for LAN use.
final class RemoteControlServer {
    var onError: ((String?) -> Void)?
    /// The encrypted LAN listener's actual port, and whether a pinned port had to fall back.
    var onLANStatus: ((RemoteLANStatus?) -> Void)?
    /// Whether the Mac is showing this tab right now; its finished alert then doesn't add to the badge.
    var isOnScreen: (@MainActor (UUID) -> Bool)?
    /// Bonjour advertisement of the encrypted LAN listener. Tests turn it off to prove that
    /// clients reach it through a direct host:port.
    var advertisesLANService = true
    /// The agent CLIs' status and sign-ins (tests bring one that runs stub CLIs).
    lazy var backendMonitor = BackendStatusMonitor.shared

    weak var manager: SessionManager?
    let queue = DispatchQueue(label: "com.cantrip.remote-control")
    let encodingQueue: DispatchQueue
    /// Parallel `.userInitiated` isolated lanes for reasoning, step details, messages, threads,
    /// and full session snapshots so interactive Inspector loads never stall behind serial `.utility` work.
    let detailWorkPool = IsolatedWorkPool(label: "cantrip.remote-details", laneCount: 4, qos: .userInitiated)
    let responseWorkPool = IsolatedWorkPool(label: "cantrip.remote-response", laneCount: 4, qos: .userInitiated)
    let downloadWorkPool = IsolatedWorkPool(label: "cantrip.remote-download", laneCount: 4, qos: .userInitiated)
    let sseBroker: RemoteSSEBroker
    let memoryQueue = DispatchQueue(label: "cantrip.remote-memory", qos: .utility)
    /// Serial, so a request that arrives while the vocabulary is being gathered reuses its result.
    let vocabularyQueue = DispatchQueue(label: "cantrip.remote-voice-vocabulary", qos: .utility)
    let voiceVocabulary: VoiceVocabularyService
    let requestLog: (String) -> Void
    let sendTimeout: TimeInterval
    /// Single-device health body; `ClusterHost.healthBody()` adds the cluster fields when a cluster exists.
    static let healthBody = Data(#"{"protocol":1,"status":"ok"}"#.utf8)
    static weak var activeServer: RemoteControlServer?
    var listener: NWListener?
    var lanListener: NWListener?
    /// Ephemeral TLS-PSK listener keyed by an active single-use pairing ticket (`cantrip-ticket-v1`),
    /// accepting ONLY `POST /api/v1/pair/exchange` and auto-cancelled on exchange, revoke, or expiry.
    var pairLANListener: NWListener?
    var activePairLANPort: Int?
    /// SHA-256 fingerprint of the exact single ticket that owns `pairLANListener`.
    var activePairLANTicketFingerprint: String?
    private var pairLANExpiryWork: DispatchWorkItem?
    /// Loopback listener for the watch's internet route: the voice API only, watch signatures only.
    var voiceListener: NWListener?
    /// The public address of that route (Tailscale Funnel), told to watches; nil while it's off.
    var internetVoiceURL: String?
    var activePort: Int?
    var activeLANPort: Int?
    /// Bumped whenever the LAN listener is replaced on purpose, cancelling scheduled retries.
    var lanGeneration = 0
    /// A busy pinned port is retried this often before falling back (an old listener, or the
    /// previous Cantrip process after an update, may still be releasing it)...
    var lanPinnedRetries = 12
    var lanPinnedRetryDelay: TimeInterval = 0.25
    /// ...and after a fallback, the pinned port is reclaimed once it is free again.
    var lanReclaimInterval: TimeInterval = 30
    /// Bounded HTTP/1.1 persistent connection settings (overridable in tests).
    var keepAliveEnabled: Bool = true
    var keepAliveIdleTimeout: TimeInterval = 45
    var keepAliveMaxRequests: Int = 100
    /// Absolute deadline to receive a complete HTTP request (headers + body), preventing Slowloris stalls.
    var requestReadTimeout: TimeInterval = 15
    /// Hard cap on simultaneous active HTTP connections (excess sockets receive 503 and close).
    var maxActiveConnections: Int = 256
    private final class WeakConnection {
        weak var value: RemoteRequestConnection?
        init(_ value: RemoteRequestConnection) { self.value = value }
    }
    /// Active connections tracked on `queue` so `stop()`, connection caps, and token rotation close sockets cleanly.
    private var activeConnections: [ObjectIdentifier: WeakConnection] = [:]
    /// Sockets that became streams, with whose they are. On `queue`.
    private struct Stream { let caller: String; weak var socket: NWConnection? }
    private var streams: [Stream] = []
    static let tokenCaller = "token"
    /// Main queue: the token that the LAN port and push run with, the clients' LAN keys, and the port they were opened on.
    private var activatedToken = "", lanClients: [String: String] = [:], boundLANPort: Int?
    /// The ones that came in on the watch's internet route; they end with it.
    private var voiceConnections: Set<ObjectIdentifier> = []
    /// Thread-safe pairing token storage so off-`@MainActor` MVCC GET/SSE handlers authenticate without locking main.
    private let tokenLock = OSAllocatedUnfairLock(initialState: "")
    var token: String {
        get { tokenLock.withLock { $0 } }
        set {
            let changed = tokenLock.withLock { current -> Bool in
                let diff = current != newValue
                current = newValue
                return diff
            }
            if changed { closeActiveConnections() }
        }
    }

    /// Atomically replaces the active pairing token and immediately closes all SSE streams and
    /// active HTTP connections (optionally keeping `keeping` alive only long enough to flush its
    /// final `Connection: close` rotation reply).
    /// `sparingClients`: those with a key of their own stay connected; a removed one knew the token.
    func revokeTokenImmediately(newToken: String, except keeping: RemoteRequestConnection? = nil, sparingClients: Bool = false) {
        tokenLock.withLock { $0 = newToken }
        if sparingClients { return endConnections(of: Self.tokenCaller) }
        sseBroker.closeAll(sendTerminator: true)
        keeping?.configureKeepAlive(allowed: false, remaining: 0, idleTimeoutSeconds: 0)
        closeActiveConnections(except: keeping)
    }
    /// Lock-free MVCC snapshot hub serving read-only GETs and SSE initial status off `@MainActor`.
    let mvccHub = RemoteMVCCSnapshotHub()
    var mvccCancellables: Set<AnyCancellable> = []
    var mvccPublishScheduled = false
    /// Scheduled full publishes run at most this often on average; two may run back to back, so a
    /// lone change shows at once even just after another. No change waits longer than this.
    var mvccPublishInterval: DispatchTimeInterval = .milliseconds(100)
    /// When the publishes so far, spread `mvccPublishInterval` apart, end.
    var mvccPublishesSpreadUntil: DispatchTime?
    var mvccPublishTimer: DispatchSourceTimer?
    /// Tabs with streamed text that isn't in the hub yet.
    var mvccStreamedSessions: [UUID: ChatSession] = [:]
    var mvccStreamedRefreshScheduled = false
    private(set) lazy var homeTasksPublisher = RemoteHomeTasksPublisher(hub: mvccHub, broker: sseBroker)
    /// One-tab states built outside a full publish (`notifySessionMutated`), and full publishes.
    var mvccSessionStateBuilds = 0
    var mvccFullPublishes = 0
    let buildMonitor: GitHubBuildMonitor
    let usage: UsageTracker
    let notifications: RemoteNotifications
    let liveStatus: RemoteLiveStatus
    let generatedImages = RemoteGeneratedImages.Store()
    let privateMascot = PrivateMascot.Store()
    var mascotLibrary = MascotLibrary.shared
    var mascotGenerator = MascotGenerator.shared
    var privateMascotError: String?
    var maintenance: RemoteMaintenance?
    /// Single-use MCP App view addresses (main actor), valid for a minute.
    var mcpAppViewTokens: [String: (sessionID: UUID, appID: String, expires: Date)] = [:]
    let desktopOverride: RemoteDesktop?
    let agentWindowsOverride: AgentWindows?
    @MainActor var agentWindows: AgentWindows { agentWindowsOverride ?? .shared }
    let messageIdempotencyOverride: RemoteMessageIdempotencyStore?
    @MainActor
    var messageIdempotency: RemoteMessageIdempotencyStore {
        messageIdempotencyOverride ?? .shared
    }
    let goalEngineOverride: GoalEngine?
    @MainActor
    var goalEngine: GoalEngine {
        goalEngineOverride ?? .shared
    }
    let resourceLeasesOverride: ResourceLeaseManager?
    @MainActor
    var resourceLeases: ResourceLeaseManager {
        resourceLeasesOverride ?? .shared
    }
    let notificationLifecycleLock = NSLock()
    var notificationLifecycleTask: Task<Void, Never>?
    let liveStatusLifecycleLock = NSLock()
    var liveStatusLifecycleTask: Task<Void, Never>?
    var liveStatusObservation: AnyCancellable?
    let maximumRequestBytes = RemoteImageAttachments.maximumRequestBytes
    /// Speech-to-text for voice turns' clips; tests replace it.
    var transcribe: VoiceTranscription.Transcriber = VoiceTranscription.onDevice
    /// Apple Watches whose signed requests may use the voice API.
    let watchDevices: WatchDeviceRegistry
    /// Optional Home Assistant GPS forwarder for incoming Watch locations (tests replace it).
    var haLocationForwarder: HomeAssistantLocationForwarder = .shared
    var voiceTurnsStore: VoiceTurns?
    static let maximumVoiceClipBytes = 4 << 20

    init(manager: SessionManager, buildMonitor: GitHubBuildMonitor = GitHubBuildMonitor(),
         usage: UsageTracker = .shared,
         notifications: RemoteNotifications = RemoteNotifications(),
         liveStatus: RemoteLiveStatus = RemoteLiveStatus(),
         maintenance: RemoteMaintenance? = nil,
         desktop: RemoteDesktop? = nil,
         agentWindows: AgentWindows? = nil,
         messageIdempotency: RemoteMessageIdempotencyStore? = nil,
         goalEngine: GoalEngine? = nil,
         resourceLeases: ResourceLeaseManager? = nil,
         voiceVocabulary: VoiceVocabularyService? = nil,
         watchDevices: WatchDeviceRegistry = .shared,
         sseBroker: RemoteSSEBroker = .shared,
         encodingQueue: DispatchQueue = DispatchQueue(label: "cantrip.remote-encoding", qos: .userInitiated),
         sendTimeout: TimeInterval = 15,
         requestLog: @escaping (String) -> Void = Log.write) {
        self.manager = manager
        self.watchDevices = watchDevices
        self.sseBroker = sseBroker
        self.buildMonitor = buildMonitor
        self.usage = usage
        self.notifications = notifications
        self.liveStatus = liveStatus
        self.maintenance = maintenance
        desktopOverride = desktop
        agentWindowsOverride = agentWindows
        messageIdempotencyOverride = messageIdempotency
        goalEngineOverride = goalEngine
        resourceLeasesOverride = resourceLeases
        self.voiceVocabulary = voiceVocabulary ?? VoiceVocabularyService(log: requestLog)
        self.encodingQueue = encodingQueue
        self.sendTimeout = sendTimeout
        self.requestLog = requestLog
    }

    /// `lanPort` pins the encrypted LAN listener (for direct addresses such as a Tailscale
    /// subnet route to this Mac); nil, or a port that is busy, uses a dynamic port.
    /// `servesLAN` false keeps the server on loopback only (the Home window on this Mac while
    /// Remote control is off): no encrypted LAN listener and no Bonjour advertising.
    func start(port: Int, token: String, lanPort: Int? = nil, servesLAN: Bool = true) {
        let lanPort = lanPort.flatMap { (1...65535).contains($0) && $0 != port ? $0 : nil }
        guard (1...65535).contains(port) else {
            onError?("Remote control port must be between 1 and 65535.")
            stop()
            return
        }
        guard !token.isEmpty else {
            onError?("Remote control pairing token is unavailable.")
            stop()
            return
        }
        if listener != nil, (lanListener != nil) == servesLAN, activePort == port, self.token == token,
           activeLANPort == lanPort, activatedToken == token {
            return
        }
        // Only the LAN port (or whether there is one) changed: keep the loopback listener, whose
        // port can't be rebound until the old socket finishes closing on the listener queue.
        // Or the token was replaced while running (`revokeTokenImmediately`): the LAN port and push still have the old one.
        if listener != nil, activePort == port, self.token == token {
            cancelLANListener()
            if activeLANPort != lanPort { boundLANPort = nil }
            activeLANPort = lanPort
            onLANStatus?(nil)
            if token != activatedToken { activatePush(token) }
            if servesLAN { startLANListener(token: token, pinnedPort: lanPort) }
            return
        }
        stop()

        do {
            try startHTTPListener(port: port)
            RemoteStaticPage.prepare()
            activePort = port
            activeLANPort = lanPort
            self.token = token
            Self.activeServer = self
            attachMVCCObservers()
            PairingTicketStore.shared.onActiveTicketsChanged = { [weak self] remaining in
                if remaining == 0 { self?.stopPairExchangeLANListener() }
            }
            activatePush(token)
            Task { @MainActor [weak self] in
                HomeSuggestions.shared.onHighUrgencySuggestionPush = { [weak self] suggestion, title, body in
                    self?.notifyNotice(title: title, body: body, kind: "proactiveSuggestion",
                                       sessionID: suggestion.id, topic: RemotePushTopic.familiar, seen: false)
                }
                FamiliarRoundUps.shared.attach()
                FamiliarRoundUps.shared.onNotify = { [weak self] title, body, id in
                    self?.notifyNotice(title: title, body: body, kind: "proactiveSuggestion",
                                       sessionID: id, topic: RemotePushTopic.familiar, seen: false)
                }
            }
            if servesLAN { startLANListener(token: token, pinnedPort: lanPort) }
        } catch {
            onError?("Remote control daemon failed: \(error.localizedDescription)")
            Log.write("remote-control: listener failed: \(error.localizedDescription)")
        }
    }

    private func activatePush(_ token: String) {
        activatedToken = token
        updateNotificationActivation(fingerprint: RemoteLANProtocol.tokenFingerprint(token))
        syncClusterPush()
        updateLiveStatusActivation(fingerprint: RemoteLANProtocol.tokenFingerprint(token))
    }

    /// The bound loopback HTTP port ONLY after `NWListener` reaches `.ready` (nil while binding,
    /// retrying an occupied port, or stopped). Thread-safe for onboarding readiness checks.
    private let httpReadyLock = NSLock()
    private var _readyHTTPPort: Int?
    var readyHTTPPort: Int? {
        httpReadyLock.withLock { _readyHTTPPort }
    }
    var isHTTPListenerReady: Bool {
        readyHTTPPort != nil
    }
    private func setReadyHTTPPort(_ port: Int?) {
        httpReadyLock.withLock { _readyHTTPPort = port }
    }

    /// The loopback HTTP listener. Restarting on the same port (e.g. a new pairing token) can find
    /// the old socket still closing, so a port conflict is retried briefly before giving up.
    func startHTTPListener(port: Int, attempt: Int = 0) throws {
        setReadyHTTPPort(nil)
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcpOptions)
        parameters.requiredLocalEndpoint = .hostPort(
            host: NWEndpoint.Host("127.0.0.1"),
            port: NWEndpoint.Port(rawValue: UInt16(port))!
        )
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, let listener, self.listener === listener else { return }
            switch state {
            case .ready:
                self.setReadyHTTPPort(port)
                self.onError?(nil)
                Log.write("remote-control: listening at http://127.0.0.1:\(port)")
            case .failed(let error) where Self.isPortConflict(error) && attempt + 1 < self.lanPinnedRetries:
                self.setReadyHTTPPort(nil)
                listener.stateUpdateHandler = nil
                listener.cancel()
                DispatchQueue.main.asyncAfter(deadline: .now() + self.lanPinnedRetryDelay) { [weak self] in
                    guard let self, self.listener === listener, self.activePort == port else { return }
                    do {
                        try self.startHTTPListener(port: port, attempt: attempt + 1)
                    } catch {
                        self.setReadyHTTPPort(nil)
                        self.onError?("Remote control daemon failed: \(error.localizedDescription)")
                        self.stop()
                    }
                }
            case .failed(let error):
                self.setReadyHTTPPort(nil)
                self.onError?("Remote control daemon failed: \(error.localizedDescription)")
                Log.write("remote-control: listener failed: \(error.localizedDescription)")
                self.stop()
            default:
                break
            }
        }
        self.listener = listener
        listener.start(queue: queue)
    }

    func stop() {
        setReadyHTTPPort(nil)
        sseBroker.closeAll(sendTerminator: true)
        closeActiveConnections()
        detachMVCCObservers()
        let desktop = desktopOverride
        Task { @MainActor in (desktop ?? RemoteDesktop.shared).stop() }
        updateNotificationActivation(fingerprint: nil)
        updateLiveStatusActivation(fingerprint: nil)
        listener?.stateUpdateHandler = nil
        listener?.cancel()
        listener = nil
        cancelLANListener()
        stopPairExchangeLANListener()
        if Self.activeServer === self { Self.activeServer = nil }
        activePort = nil
        activeLANPort = nil
        boundLANPort = nil
        token = ""
        onLANStatus?(nil)
    }

    @MainActor
    func notifyCompletion(for session: ChatSession) {
        guard !token.isEmpty, !session.isPrivate, !session.isLocalPrivate, !session.isStreaming, session.queued.isEmpty,
              !(session.isCantripHomeBackground && !AppSettings.shared.cantripHomeBackgroundNotifications),
              let baseCompletion = session.remoteCompletion else { return }
        guard !ClusterRunner.passesOn(completion: baseCompletion) else { return }
        let topics = session.pushTopics
        let isPersonalOnly = session.isFamiliar || topics == [RemotePushTopic.familiar]
        let seen = isPersonalOnly ? false : (isOnScreen?(session.id) ?? false)
        notificationLifecycleLock.lock()
        let activation = notificationLifecycleTask
        notificationLifecycleLock.unlock()
        Task {
            await activation?.value
            await notifications.enqueue(baseCompletion, topics: topics, seen: seen)
        }
    }

    /// The tab is on screen at the Mac: its alerts stop counting toward the app icon's badge.
    func markSeen(_ sessionID: UUID) {
        Task { await notifications.markSeen(sessionID) }
    }

    /// Pushes a notice that isn't a session's own completion, such as a Home handoff.
    @MainActor
    func notify(_ completion: RemoteCompletion, topics: [String]? = nil, seen: Bool = false) {
        guard !token.isEmpty else { return }
        notificationLifecycleLock.lock()
        let activation = notificationLifecycleTask
        notificationLifecycleLock.unlock()
        Task {
            await activation?.value
            if let topics {
                await notifications.enqueue(completion, topics: topics, seen: seen)
            } else {
                await notifications.enqueue(completion, seen: seen)
            }
        }
    }

    @MainActor
    func notifyInput(for session: ChatSession, request: InputRequestSnapshot) {
        guard !token.isEmpty, !session.isPrivate, !session.isLocalPrivate else { return }
        guard !ClusterRunner.passesOn(input: request.id, session: session.id, expiresAt: request.expiresAt) else { return }
        let topics = session.pushTopics
        notificationLifecycleLock.lock()
        let activation = notificationLifecycleTask
        notificationLifecycleLock.unlock()
        Task {
            await activation?.value
            guard session.pendingInputs.contains(where: { $0.id == request.id }) else { return }
            await notifications.enqueueInput(id: request.id, sessionID: session.id,
                                            expiresAt: Date(timeIntervalSince1970: request.expiresAt),
                                            homeRun: session.isCantripHomeRun,
                                            topics: topics)
            if !session.pendingInputs.contains(where: { $0.id == request.id }) {
                await notifications.resolveInput(request.id)
            }
        }
    }

    /// An action card was raised: its push opens that card. `session` is where it was raised, or Home.
    @MainActor
    func notifyApproval(_ card: ActionBrokerCard, for session: ChatSession) {
        guard !token.isEmpty, !session.isPrivate, !session.isLocalPrivate else { return }
        let topics = session.pushTopics, sessionID = session.id
        notificationLifecycleLock.lock()
        let activation = notificationLifecycleTask
        notificationLifecycleLock.unlock()
        Task {
            await activation?.value
            guard ActionBroker.shared.cards[card.id]?.isOpen == true else { return }
            await notifications.enqueueInput(id: card.id, sessionID: sessionID, expiresAt: card.expiresAt,
                                            kind: RemoteCompletion.approvalKind, topics: topics)
            if ActionBroker.shared.cards[card.id]?.isOpen != true { await notifications.resolveInput(card.id) }
        }
    }

    func resolveInputNotification(_ id: UUID) {
        ClusterRunner.passesOnResolved(id)
        Task { await notifications.resolveInput(id) }
    }

    @MainActor
    func notifyMacAttention(sessionID: UUID, issueID: UUID) {
        guard !token.isEmpty else { return }
        notificationLifecycleLock.lock()
        let activation = notificationLifecycleTask
        notificationLifecycleLock.unlock()
        Task {
            await activation?.value
            guard MacAttention.shared.issues.contains(where: { $0.id == issueID }),
                  manager?.sessions.contains(where: { $0.id == sessionID && !$0.isPrivate && !$0.isLocalPrivate }) == true else { return }
            await notifications.enqueueInput(id: issueID, sessionID: sessionID,
                expiresAt: Date().addingTimeInterval(600), kind: "macAttention")
            if !MacAttention.shared.issues.contains(where: { $0.id == issueID }) {
                await notifications.resolveInput(issueID)
            }
        }
    }

    @MainActor
    func notifyMCPSignIn(id: UUID, title: String, body: String) {
        guard !token.isEmpty else { return }
        notificationLifecycleLock.lock()
        let activation = notificationLifecycleTask
        notificationLifecycleLock.unlock()
        Task {
            await activation?.value
            // No tab: clients open their MCP Servers screen for this kind.
            await notifications.enqueueInput(id: id, sessionID: UUID(uuid: UUID_NULL),
                                            expiresAt: Date().addingTimeInterval(15 * 60), kind: "mcpSignIn",
                                            title: title, summary: body)
        }
    }

    /// A backend went signed out or out of quota, or is back (BackendStatusMonitor sends each once).
    func notifyBackendStatus(title: String, body: String) {
        notifyNotice(title: title, body: body, kind: "backendStatus")
    }

    /// A one-off push to paired devices with its own words (`kind`: backendStatus, storageLow, proactiveSuggestion).
    func notifyNotice(title: String, body: String, kind: String,
                      sessionID: UUID = UUID(uuid: UUID_NULL),
                      topic: String = RemotePushTopic.cantripAgent,
                      seen: Bool = true) {
        guard !token.isEmpty else { return }
        notificationLifecycleLock.lock()
        let activation = notificationLifecycleTask
        notificationLifecycleLock.unlock()
        Task {
            await activation?.value
            await notifications.enqueueNotice(title: title, body: body, kind: kind,
                                              sessionID: sessionID, topic: topic, seen: seen)
        }
    }

    func updateNotificationActivation(fingerprint: String?) {
        afterNotificationActivation { [notifications] in await notifications.activate(fingerprint: fingerprint) }
    }

    /// One after the other, before any alert that is raised from now on.
    func afterNotificationActivation(_ next: @escaping @Sendable () async -> Void) {
        notificationLifecycleLock.lock()
        defer { notificationLifecycleLock.unlock() }
        let previous = notificationLifecycleTask
        notificationLifecycleTask = Task {
            await previous?.value
            await next()
        }
    }

    func updateLiveStatusActivation(fingerprint: String?) {
        liveStatusLifecycleLock.lock()
        let previous = liveStatusLifecycleTask
        liveStatusLifecycleTask = Task {
            await previous?.value
            await liveStatus.activate(fingerprint: fingerprint)
        }
        liveStatusLifecycleLock.unlock()
        Task { @MainActor [weak self] in
            if fingerprint == nil { self?.liveStatusObservation = nil }
            else { self?.startLiveStatusObservation() }
        }
    }

    func currentLiveStatusActivation() -> Task<Void, Never>? {
        liveStatusLifecycleLock.lock()
        defer { liveStatusLifecycleLock.unlock() }
        return liveStatusLifecycleTask
    }

    @MainActor
    func startLiveStatusObservation() {
        guard liveStatusObservation == nil else {
            publishLiveStatusSnapshot()
            return
        }
        // Throttle, not debounce: a streaming tab changes constantly, and another
        // tab finishing must still be published.
        liveStatusObservation = manager?.objectWillChange
            .throttle(for: .milliseconds(1500), scheduler: DispatchQueue.main, latest: true)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in self?.publishLiveStatusSnapshot() }
            }
        publishLiveStatusSnapshot()
    }

    @MainActor
    func publishLiveStatusSnapshot() {
        guard !token.isEmpty, let manager else { return }
        let snapshot = liveStatusSnapshot(from: manager)
        let activation = currentLiveStatusActivation()
        Task { [liveStatus] in
            await activation?.value
            await liveStatus.update(snapshot)
        }
    }

    @MainActor
    func liveStatusSnapshot(from manager: SessionManager) -> LiveStatusSnapshot {
        LiveStatusSnapshot.build(from: manager.sessions.map { session in
            LiveStatusSession(
                id: session.id,
                title: session.title,
                customTitle: session.tabMetadata.customTitle,
                isPrivate: session.isPrivate,
                isLocalPrivate: session.isLocalPrivate,
                isStreaming: session.isStreaming,
                statusText: session.statusText,
                currentActivityTitle: session.currentActivity?.title,
                queued: session.queued.count,
                pendingInputs: session.pendingInputs.map { LiveStatusInput(title: $0.title, kind: $0.kind.rawValue) },
                currentRunStartedAt: session.currentRunStart,
                lastRunOutcome: session.lastRunOutcome,
                activeSubagents: activeSubagents(in: session)
            )
        } + AwayTabs.liveStatus)
    }

    @MainActor
    func activeSubagents(in session: ChatSession) -> Int {
        let messages: [ChatMessage]
        if let runID = session.currentRunIdentifier {
            messages = session.messages.filter { $0.runID == runID && $0.role == .assistant }
        } else if let latest = session.messages.last(where: { $0.role == .assistant }) {
            messages = [latest]
        } else {
            messages = []
        }
        return messages.flatMap(\.activities).flatMap(\.subagentActivities)
            .filter { $0.subagent?.isActive == true }.count
    }

    func cancelLANListener() {
        lanGeneration += 1
        lanListener?.stateUpdateHandler = nil
        lanListener?.cancel()
        lanListener = nil
    }

    /// Starts the TLS-PSK listener, on `pinnedPort` when given. A pinned port that can't be bound
    /// is retried briefly, then falls back to a dynamic port so Bonjour clients keep working.
    func startLANListener(token: String, pinnedPort: Int?, fallbackFrom: Int? = nil, attempt: Int = 0) {
        let generation = lanGeneration
        lanClients = clientLANKeys()
        do {
            let parameters = RemoteLANProtocol.listenerParameters(token: token, clients: lanClients)
            // Only its keys changed: clients that are connected keep the port busy, and the others know it.
            let kept = fallbackFrom == nil && (pinnedPort == nil || pinnedPort == boundLANPort) ? boundLANPort : nil
            if kept != nil { parameters.allowLocalEndpointReuse = true }
            let listener = try (pinnedPort ?? kept).flatMap { NWEndpoint.Port(rawValue: UInt16($0)) }
                .map { try NWListener(using: parameters, on: $0) } ?? NWListener(using: parameters)
            if advertisesLANService {
                listener.service = NWListener.Service(
                    name: Host.current().localizedName ?? "Cantrip",
                    type: RemoteLANProtocol.serviceType,
                    txtRecord: NWTXTRecord([
                        "id": RemoteLANProtocol.tokenFingerprint(token),
                        "v": "1",
                    ])
                )
            }
            listener.newConnectionHandler = { [weak self] connection in
                self?.accept(connection)
            }
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                guard let self, let listener, self.lanListener === listener else { return }
                switch state {
                case .ready:
                    self.onError?(nil)
                    if let port = listener.port {
                        DispatchQueue.main.async { [weak self] in
                            if let self, self.lanListener === listener { self.boundLANPort = Int(port.rawValue) }
                        }
                        Log.write("remote-control: encrypted LAN service ready on port \(port)"
                            + (fallbackFrom.map { " (port \($0) was unavailable)" } ?? ""))
                        self.onLANStatus?(RemoteLANStatus(
                            port: Int(port.rawValue), requestedPort: fallbackFrom ?? pinnedPort
                        ))
                    }
                case .waiting(let error) where pinnedPort == nil && kept != nil && Self.isPortConflict(error),
                     .failed(let error) where pinnedPort == nil && kept != nil:
                    listener.stateUpdateHandler = nil
                    listener.cancel()
                    DispatchQueue.main.asyncAfter(deadline: .now() + self.lanPinnedRetryDelay) { [weak self] in // check:allow-timer: the port is busy until the last listener has closed; twelve tries at most
                        guard let self, generation == self.lanGeneration, self.lanListener === listener, self.token == token else { return }
                        self.lanListener = nil
                        if attempt + 1 >= self.lanPinnedRetries {
                            Log.write("remote-control: LAN port \(kept!) unavailable: \(error.localizedDescription)")
                            self.boundLANPort = nil
                        }
                        self.startLANListener(token: token, pinnedPort: nil, attempt: attempt + 1)
                    }
                case .waiting(let error) where pinnedPort != nil && Self.isPortConflict(error),
                     .failed(let error) where pinnedPort != nil:
                    listener.stateUpdateHandler = nil
                    listener.cancel()
                    // start() and stop() run on the main queue; continue there unless they replaced us.
                    DispatchQueue.main.async { [weak self] in
                        guard let self, generation == self.lanGeneration, self.lanListener === listener else { return }
                        self.lanListener = nil
                        if attempt == 0 || attempt + 1 >= self.lanPinnedRetries {
                            Log.write("remote-control: LAN port \(pinnedPort!) unavailable: \(error.localizedDescription)")
                        }
                        self.pinnedLANPortUnavailable(token: token, pinnedPort: pinnedPort!, attempt: attempt)
                    }
                case .failed(let error):
                    self.onError?(
                        "Direct local-network control failed: \(error.localizedDescription)"
                    )
                    Log.write("remote-control: LAN listener failed: \(error.localizedDescription)")
                    listener.stateUpdateHandler = nil
                    listener.cancel()
                    self.lanListener = nil
                    self.onLANStatus?(nil)
                default:
                    break
                }
            }
            lanListener = listener
            listener.start(queue: queue)
        } catch {
            if let pinnedPort {
                Log.write("remote-control: LAN port \(pinnedPort) unavailable: \(error.localizedDescription)")
                pinnedLANPortUnavailable(token: token, pinnedPort: pinnedPort, attempt: lanPinnedRetries)
                return
            }
            if boundLANPort != nil {
                boundLANPort = nil // Another port, then.
                return startLANListener(token: token, pinnedPort: nil, attempt: attempt + 1)
            }
            onError?("Direct local-network control failed: \(error.localizedDescription)")
            Log.write("remote-control: LAN listener failed: \(error.localizedDescription)")
        }
    }

    /// Main queue. Retries the pinned port, then serves on a dynamic port and keeps checking
    /// whether the pinned one has been released.
    func pinnedLANPortUnavailable(token: String, pinnedPort: Int, attempt: Int) {
        let generation = lanGeneration
        if attempt + 1 < lanPinnedRetries {
            DispatchQueue.main.asyncAfter(deadline: .now() + lanPinnedRetryDelay) { [weak self] in
                guard let self, generation == self.lanGeneration, self.lanListener == nil,
                      self.token == token else { return }
                self.startLANListener(token: token, pinnedPort: pinnedPort, attempt: attempt + 1)
            }
            return
        }
        startLANListener(token: token, pinnedPort: nil, fallbackFrom: pinnedPort)
        scheduleLANReclaim(token: token, pinnedPort: pinnedPort, generation: generation)
    }

    func scheduleLANReclaim(token: String, pinnedPort: Int, generation: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + lanReclaimInterval) { [weak self] in
            guard let self, generation == self.lanGeneration, self.token == token,
                  self.activeLANPort == pinnedPort else { return }
            guard Self.portIsFree(pinnedPort) else {
                self.scheduleLANReclaim(token: token, pinnedPort: pinnedPort, generation: generation)
                return
            }
            Log.write("remote-control: LAN port \(pinnedPort) is free again; moving back to it")
            self.cancelLANListener()
            self.startLANListener(token: token, pinnedPort: pinnedPort)
        }
    }

    /// Whether a dual-stack wildcard bind of `port` would succeed right now.
    static func portIsFree(_ port: Int) -> Bool {
        let fd = socket(AF_INET6, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var off: Int32 = 0
        setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &off, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in6()
        address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        address.sin6_family = sa_family_t(AF_INET6)
        address.sin6_port = in_port_t(UInt16(port).bigEndian)
        address.sin6_addr = in6addr_any
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) == 0
            }
        }
    }

    static func isPortConflict(_ error: NWError) -> Bool {
        guard case .posix(let code) = error else { return false }
        return [.EADDRINUSE, .EACCES, .EADDRNOTAVAIL].contains(code)
    }

    func accept(_ connection: NWConnection, voiceOnly: Bool = false, pairExchangeOnly: Bool = false) {
        // NWListener delivers new connections directly on `queue`; enforce the connection cap synchronously.
        activeConnections = activeConnections.filter { $0.value.value != nil }
        if activeConnections.count >= max(1, maxActiveConnections) {
            let body = Data(#"{"error":"Too many concurrent connections. Try again shortly."}"#.utf8)
            let head = "HTTP/1.1 503 Service Unavailable\r\n"
                + "Content-Type: application/json; charset=utf-8\r\n"
                + "Content-Length: \(body.count)\r\n"
                + "Retry-After: 5\r\n"
                + "Connection: close\r\n\r\n"
            var reply = Data(head.utf8)
            reply.append(body)
            connection.start(queue: queue)
            connection.send(content: reply, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                connection.cancel()
            })
            return
        }
        let request = RemoteRequestConnection(socket: connection, queue: queue,
                                              sendTimeout: sendTimeout, log: requestLog)
        let key = ObjectIdentifier(request)
        activeConnections[key] = WeakConnection(request)
        request.onDetached = { [weak self, weak request] socket in
            guard let self, let caller = request?.caller else { return }
            self.streams = self.streams.filter { $0.socket != nil } + [Stream(caller: caller, socket: socket)]
        }
        voiceConnections.remove(key)
        if voiceOnly { voiceConnections.insert(key) }
        request.onClosed = { [weak self] in
            self?.activeConnections.removeValue(forKey: key)
            self?.voiceConnections.remove(key)
        }
        request.start()
        armReadDeadline(on: request)
        receiveRequest(on: request, buffer: Data(), voiceOnly: voiceOnly, pairExchangeOnly: pairExchangeOnly)
    }

    private func armReadDeadline(on connection: RemoteRequestConnection) {
        let timeout = max(0.2, requestReadTimeout)
        connection.armRequestReadDeadline(timeout) { [weak self, weak connection] in
            guard let self, let connection, !connection.isTerminated else { return }
            connection.markTerminated()
            self.sendError(408, "request timeout", on: connection)
        }
    }

    /// Ends the connections and streams of one paired client, or of everyone who uses the shared token.
    func endConnections(of caller: String) {
        queue.async { [weak self] in
            guard let self else { return }
            for stream in self.streams where stream.caller == caller { stream.socket?.cancel() }
            self.streams.removeAll { $0.socket == nil || $0.caller == caller }
            for connection in self.activeConnections.values.compactMap(\.value) where connection.caller == caller { connection.closeAfterAnswer() }
        }
    }

    /// A paired client was removed: nothing of it stays connected, and it hears nothing more.
    func forget(client: String) {
        endConnections(of: client)
        DispatchQueue.main.async { [watchDevices] in watchDevices.remove(client: client) }
        Task { [notifications, liveStatus] in
            await notifications.remove(client: client)
            await liveStatus.remove(client: client)
        }
    }

    /// Main queue. The LAN port's keys are fixed when it opens, so it opens again when a client came or went.
    func refreshClientLANKeys() {
        guard lanListener != nil, !token.isEmpty, clientLANKeys() != lanClients else { return }
        cancelLANListener()
        startLANListener(token: token, pinnedPort: activeLANPort)
    }

    func closeActiveConnections(except keeping: RemoteRequestConnection? = nil) {
        let keepID = keeping.map(ObjectIdentifier.init)
        queue.async { [weak self] in
            guard let self else { return }
            var retained: [ObjectIdentifier: WeakConnection] = [:]
            for (id, weakConn) in self.activeConnections {
                guard let conn = weakConn.value else { continue }
                if id == keepID {
                    retained[id] = weakConn
                } else {
                    conn.closeImmediately()
                }
            }
            self.activeConnections = retained
        }
    }

    /// Starts (or replaces) a short-lived forward-secret TLS-PSK LAN listener keyed strictly by
    /// `ticket` (`identity = "cantrip-ticket-v1"`, `key = SHA256(ticket)`), accepting ONLY
    /// `POST /api/v1/pair/exchange` and shutting down on exchange, revoke, or TTL expiry.
    func startPairExchangeLANListener(for ticket: PairingTicket) -> Int? {
        stopPairExchangeLANListener()
        let semaphore = DispatchSemaphore(value: 0)
        var boundPort: Int?
        var signaled = false
        func signalOnce(_ port: Int?) {
            guard !signaled else { return }
            signaled = true
            boundPort = port
            semaphore.signal()
        }
        queue.async { [weak self] in
            guard let self else { signalOnce(nil); return }
            do {
                let parameters = RemoteLANProtocol.ticketListenerParameters(ticket: ticket.ticket)
                let listener = try NWListener(using: parameters)
                listener.newConnectionHandler = { [weak self] connection in
                    self?.accept(connection, voiceOnly: false, pairExchangeOnly: true)
                }
                listener.stateUpdateHandler = { [weak self, weak listener] state in
                    guard let self, let listener, self.pairLANListener === listener else { return }
                    switch state {
                    case .ready:
                        let port = listener.port.map { Int($0.rawValue) }
                        self.activePairLANPort = port
                        signalOnce(port)
                    case .failed, .cancelled:
                        self.activePairLANPort = nil
                        signalOnce(nil)
                    default:
                        break
                    }
                }
                self.pairLANListener = listener
                self.activePairLANTicketFingerprint = PairingTicketStore.tokenFingerprint(ticket.ticket)
                listener.start(queue: self.queue)
                let ttl = max(1, ticket.expiresAt.timeIntervalSinceNow)
                let expiry = DispatchWorkItem { [weak self, weak listener] in
                    guard let self, let listener, self.pairLANListener === listener else { return }
                    self.stopPairExchangeLANListener()
                }
                self.pairLANExpiryWork = expiry
                self.queue.asyncAfter(deadline: .now() + ttl, execute: expiry) // check:allow-timer: bounded TTL auto-teardown for ephemeral pairing ticket LAN listener
            } catch {
                Log.write("remote-control: ephemeral pairing LAN listener failed: \(error.localizedDescription)")
                signalOnce(nil)
            }
        }
        _ = semaphore.wait(timeout: .now() + 2.0)
        return boundPort
    }

    func stopPairExchangeLANListener() {
        queue.async { [weak self] in
            guard let self else { return }
            self.pairLANExpiryWork?.cancel()
            self.pairLANExpiryWork = nil
            self.pairLANListener?.stateUpdateHandler = nil
            self.pairLANListener?.cancel()
            self.pairLANListener = nil
            self.activePairLANPort = nil
            self.activePairLANTicketFingerprint = nil
        }
    }

    func stopPairExchangeLANListenerIfOwned(byTicket rawTicket: String) {
        let fp = PairingTicketStore.tokenFingerprint(rawTicket.trimmingCharacters(in: .whitespacesAndNewlines))
        queue.async { [weak self] in
            guard let self, self.activePairLANTicketFingerprint == fp else { return }
            self.pairLANExpiryWork?.cancel()
            self.pairLANExpiryWork = nil
            self.pairLANListener?.stateUpdateHandler = nil
            self.pairLANListener?.cancel()
            self.pairLANListener = nil
            self.activePairLANPort = nil
            self.activePairLANTicketFingerprint = nil
        }
    }

    /// Serves the voice API to signed watch requests on `127.0.0.1:<port>`, for Tailscale Funnel to
    /// publish. Nothing else is answered there, the pairing token included.
    func startVoiceListener(port: Int) throws {
        cancelVoiceListener()
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcpOptions)
        parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host("127.0.0.1"),
                                                     port: NWEndpoint.Port(rawValue: UInt16(port))!)
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection, voiceOnly: true)
        }
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, let listener, self.voiceListener === listener else { return }
            switch state {
            case .ready: Log.write("remote-control: watch internet route listening at 127.0.0.1:\(port)")
            case .failed(let error):
                Log.write("remote-control: watch internet route listener failed: \(error.localizedDescription)")
                self.stopVoiceListener()
            default: break
            }
        }
        voiceListener = listener
        listener.start(queue: queue)
    }

    private func cancelVoiceListener() {
        voiceListener?.stateUpdateHandler = nil
        voiceListener?.cancel()
        voiceListener = nil
    }

    func stopVoiceListener() {
        cancelVoiceListener()
        // Cancelling a listener leaves its open connections answered: a kept-alive one would still
        // reach the voice API after the user turned the internet route off.
        queue.async { [weak self] in
            guard let self else { return }
            let open = self.voiceConnections.compactMap { self.activeConnections[$0]?.value }
            self.voiceConnections = []
            open.forEach { $0.closeImmediately() }
        }
    }

    func receiveRequest(on connection: RemoteRequestConnection, buffer: Data, voiceOnly: Bool = false, pairExchangeOnly: Bool = false) {
        func process(_ next: Data, isComplete: Bool, error: NWError?) {
            guard !connection.isTerminated else { return }
            if next.isEmpty && (isComplete || error != nil) {
                // Clean peer EOF between HTTP/1.1 keep-alive requests: close silently without a 400 error.
                connection.closeImmediately()
                return
            }
            if HTTPRequest.headersExceedLimit(next) {
                connection.configureKeepAlive(allowed: false, remaining: 0, idleTimeoutSeconds: 0)
                self.sendError(431, "request headers too large", on: connection)
                return
            }
            if next.count > self.maximumRequestBytes {
                connection.configureKeepAlive(allowed: false, remaining: 0, idleTimeoutSeconds: 0)
                self.sendError(413, "request too large", on: connection)
                return
            }
            if let request = HTTPRequest.parse(next) {
                connection.cancelIdleTimeout()
                connection.cancelRequestReadDeadline()
                connection.requestsServed += 1
                let leftover = (request.rawByteCount > 0 && request.rawByteCount < next.count)
                    ? Data(next[request.rawByteCount...])
                    : Data()
                let remaining = max(0, self.keepAliveMaxRequests - connection.requestsServed)
                let canKeepAlive = self.keepAliveEnabled
                    && !pairExchangeOnly
                    && request.wantsKeepAlive
                    && remaining > 0
                    && !isComplete
                    && !connection.isPeerReadClosed
                connection.configureKeepAlive(
                    allowed: canKeepAlive,
                    remaining: remaining,
                    idleTimeoutSeconds: max(1, Int(self.keepAliveIdleTimeout.rounded()))
                )
                if canKeepAlive {
                    connection.onKeepAliveCycleComplete = { [weak self, weak connection] in
                        guard let self, let connection else { return }
                        connection.armIdleTimeout(self.keepAliveIdleTimeout)
                        self.receiveRequest(
                            on: connection,
                            buffer: leftover,
                            voiceOnly: voiceOnly,
                            pairExchangeOnly: pairExchangeOnly
                        )
                    }
                } else {
                    connection.onKeepAliveCycleComplete = nil
                }

                connection.trace.identify(request)
                connection.trace.enter(.parse)
                if !voiceOnly, !pairExchangeOnly, request.method == "GET", request.path == "/health" {
                    self.send(status: 200, contentType: "application/json; charset=utf-8",
                              body: ClusterHost.shared.healthBody(), on: connection)
                    return
                }
                connection.caller = nil
                connection.coordinator = nil
                connection.crossOrigin = ""
                if !voiceOnly, !pairExchangeOnly, self.clientTakes(request, on: connection) { return }
                if !voiceOnly, !pairExchangeOnly, self.clusterTakes(request, on: connection) { return }
                if !voiceOnly, !pairExchangeOnly, request.method == "GET",
                   self.tryHandleMVCCRead(request, on: connection) {
                    return
                }
                let json = authorized(request.headers["authorization"]) ? request.json : nil
                connection.trace.enter(.mainWait)
                Task { @MainActor [weak self] in
                    connection.trace.enter(.handler)
                    self?.route(request, json: json, on: connection, voiceOnly: voiceOnly, pairExchangeOnly: pairExchangeOnly)
                }
            } else if !HTTPRequest.needsMoreData(next) {
                connection.configureKeepAlive(allowed: false, remaining: 0, idleTimeoutSeconds: 0)
                self.sendError(400, "malformed request", on: connection)
            } else if isComplete || error != nil {
                connection.configureKeepAlive(allowed: false, remaining: 0, idleTimeoutSeconds: 0)
                self.sendError(400, "incomplete request", on: connection)
            } else {
                if !connection.hasRequestReadDeadline {
                    self.armReadDeadline(on: connection)
                }
                self.receiveMore(on: connection, buffer: next, voiceOnly: voiceOnly, pairExchangeOnly: pairExchangeOnly)
            }
        }

        if !buffer.isEmpty {
            connection.noteRequestBytesArrived()
            process(buffer, isComplete: false, error: nil)
            return
        }
        receiveMore(on: connection, buffer: buffer, voiceOnly: voiceOnly, pairExchangeOnly: pairExchangeOnly)
    }

    private func receiveMore(on connection: RemoteRequestConnection, buffer: Data, voiceOnly: Bool, pairExchangeOnly: Bool) {
        connection.socket.receive(
            minimumIncompleteLength: 1,
            maximumLength: 64 * 1024
        ) { [weak self] data, _, isComplete, error in
            guard let self else {
                connection.socket.cancel()
                return
            }
            guard !connection.isTerminated else { return }
            var next = buffer
            if let data, !data.isEmpty {
                connection.cancelIdleTimeout()
                connection.noteRequestBytesArrived()
                if !connection.hasRequestReadDeadline {
                    self.armReadDeadline(on: connection)
                }
                next.append(data)
            }
            if isComplete {
                connection.markPeerReadClosed()
            }
            if next.isEmpty && (isComplete || error != nil) {
                connection.closeImmediately()
                return
            }
            if HTTPRequest.headersExceedLimit(next) {
                connection.configureKeepAlive(allowed: false, remaining: 0, idleTimeoutSeconds: 0)
                self.sendError(431, "request headers too large", on: connection)
                return
            }
            if next.count > self.maximumRequestBytes {
                connection.configureKeepAlive(allowed: false, remaining: 0, idleTimeoutSeconds: 0)
                self.sendError(413, "request too large", on: connection)
                return
            }
            if HTTPRequest.parse(next) != nil {
                self.receiveRequest(on: connection, buffer: next, voiceOnly: voiceOnly, pairExchangeOnly: pairExchangeOnly)
            } else if !HTTPRequest.needsMoreData(next) {
                connection.configureKeepAlive(allowed: false, remaining: 0, idleTimeoutSeconds: 0)
                self.sendError(400, "malformed request", on: connection)
            } else if isComplete || error != nil {
                connection.configureKeepAlive(allowed: false, remaining: 0, idleTimeoutSeconds: 0)
                self.sendError(400, "incomplete request", on: connection)
            } else {
                self.receiveMore(on: connection, buffer: next, voiceOnly: voiceOnly, pairExchangeOnly: pairExchangeOnly)
            }
        }
    }

    /// Explicit least-privilege route allowlist for the opt-in `:8799` voice-only listener
    /// behind Tailscale Funnel `:10000`. Only Watch voice, duplex, surface, approval, and
    /// location-update endpoints are reachable there (all requiring P-256 `cantrip-device-v1`
    /// signatures); general host admin routes and config mutation endpoints always return 404.
    static func isAllowedVoiceOnlyPath(_ path: String) -> Bool {
        if path == "/api/v1/watch/location" || path == "/api/v1/watch/decisions" { return true }
        if path.hasPrefix("/api/v1/watch/decisions/") {
            let parts = path.split(separator: "/").map(String.init)
            return parts.count == 6 && UUID(uuidString: parts[4]) != nil && parts[5] == "resolve"
        }
        guard path.hasPrefix("/api/v1/voice/") else { return false }
        let parts = path.split(separator: "/").dropFirst(3).map(String.init)
        switch (parts.count, parts.first) {
        case (1, "config"), (1, "turns"), (2, "turns"),
             (1, "duplex"),
             (1, "surfaces"), (2, "inputs"),
             (1, "mascots"), (2, "mascots"):
            return true
        case (2, "duplex") where parts[1] == "status" || parts[1] == "telemetry":
            return true
        case (3, "surfaces") where parts[2] == "action":
            return true
        default:
            return false
        }
    }

    /// The shared pairing token, or a pass that a client's own key got.
    func authorized(_ header: String?) -> Bool {
        holdsToken(header) || holdsPass(header)
    }

    func holdsToken(_ header: String?) -> Bool {
        guard let header, header.hasPrefix("Bearer ") else { return false }
        let candidate = String(header.dropFirst("Bearer ".count))
        let lhs = Array(candidate.utf8)
        let rhs = Array(token.utf8)
        guard lhs.count == rhs.count else { return false }
        var difference: UInt8 = 0
        for index in lhs.indices {
            difference |= lhs[index] ^ rhs[index]
        }
        return difference == 0
    }

    func sendJSON(
        _ object: [String: Any],
        status: Int = 200,
        on connection: RemoteRequestConnection
    ) {
        // Only the immutable snapshot is captured; encoding large transcripts
        // must not monopolize the main actor or the socket receive queue.
        sendEncoded(status: status, on: connection) {
            try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        }
    }

    func sendEncoded(status: Int = 200, on connection: RemoteRequestConnection,
                     queue: DispatchQueue? = nil,
                     encode: @escaping () throws -> Data) {
        connection.trace.enter(.encodeWait)
        (queue ?? encodingQueue).async {
            self.finishSendEncoded(status: status, on: connection, encode: encode)
        }
    }

    func sendEncoded(status: Int = 200, on connection: RemoteRequestConnection,
                     pool: IsolatedWorkPool,
                     encode: @escaping @Sendable () throws -> Data) {
        connection.trace.enter(.encodeWait)
        pool.async { [self] in
            self.finishSendEncoded(status: status, on: connection, encode: encode)
        }
    }

    private func finishSendEncoded(status: Int, on connection: RemoteRequestConnection,
                                   encode: () throws -> Data) {
        connection.trace.enter(.encode)
        do {
            let data = try encode()
            self.send(
                status: status,
                contentType: "application/json; charset=utf-8",
                body: data,
                on: connection
            )
        } catch {
            self.requestLog("remote-request: id=\(connection.trace.id) outcome=encoding_error")
            self.send(status: 500, contentType: "application/json; charset=utf-8",
                      body: Data(#"{"error":"response serialization failed"}"#.utf8),
                      on: connection)
        }
    }

    func sendError(_ status: Int, _ message: String, on connection: RemoteRequestConnection) {
        sendJSON(["error": message], status: status, on: connection)
    }

    /// Upgrades an authenticated `GET …/events` request into a non-blocking HTTP/1.1 chunked
    /// Server-Sent Events stream for `session` (`Last-Event-ID` / `?afterSeq=` / `?afterMessageID=`).
    @MainActor
    func handleSSEStream(session: ChatSession, request: HTTPRequest, on connection: RemoteRequestConnection) {
        guard !session.isPrivate, !session.isLocalPrivate else {
            sendError(404, "session not found", on: connection)
            return
        }
        let lastEventID = (request.headers["last-event-id"]
            ?? request.query("afterSeq")
            ?? request.query("lastEventID")).flatMap(UInt64.init)
        let summary = snapshot(session, includeMessages: false, on: connection)
        var initialStatus: [String: Any] = [
            "sessionID": session.id.uuidString,
            "isStreaming": session.isStreaming,
            "queuedCount": session.queued.count,
            "latestSeq": session.latestSeq,
        ]
        if let status = session.statusText, !status.isEmpty {
            initialStatus["status"] = status
        }
        if let rev = summary["historyRevision"] as? String {
            initialStatus["historyRevision"] = rev
        }
        if let lastMsg = session.messages.last {
            initialStatus["latestMessageID"] = lastMsg.id.uuidString
            let visibleLen: Int
            if SessionManager.isCantripHomeReserved(session), lastMsg.role == .assistant {
                visibleLen = CantripHomeProtocol.visibleText(lastMsg.text, streaming: session.isStreaming).count
            } else {
                visibleLen = lastMsg.text.count
            }
            initialStatus["latestTextLength"] = visibleLen
        }
        guard let socket = connection.detachForSSE() else {
            return
        }
        var initialBroadcasts: [(event: String, payloadJSON: Data)] = []
        if let manager {
            let homeEnabled = AppSettings.shared.cantripHomeEnabled
            let statusObj = buildSessionsStatusPayload(manager: manager, homeEnabled: homeEnabled)
            if let statusJSON = try? JSONSerialization.data(withJSONObject: statusObj, options: [.sortedKeys]) {
                initialBroadcasts.append((event: "sessionsStatus", payloadJSON: statusJSON))
            }
            if let revsJSON = try? JSONSerialization.data(withJSONObject: homeSectionRevisions(), options: [.sortedKeys]) {
                initialBroadcasts.append((event: "homeRevisions", payloadJSON: revsJSON))
            }
        }
        let admitted = sseBroker.subscribe(
            sessionID: session.id,
            connection: socket,
            requestID: connection.trace.id,
            crossOrigin: connection.crossOrigin,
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

    /// Streams an artifact (or a folder zip) from disk; files are opened and measured off the
    /// main actor, and an error before the first byte still gets a JSON error response.
    func sendDownload(_ download: CantripHomeArtifactDownload, on connection: RemoteRequestConnection) {
        connection.trace.enter(.encodeWait)
        downloadWorkPool.async { [self] in
            connection.trace.enter(.encode)
            let body: RemoteStreamBody
            do {
                body = try download.makeBody()
            } catch {
                let failure = error as? CantripHomeError ?? CantripHomeArtifactDownload.unavailable
                self.sendError(failure.status, failure.message, on: connection)
                return
            }
            let head = "HTTP/1.1 200 OK\r\n"
                + "Content-Type: \(download.contentType)\r\n"
                + "Content-Length: \(body.length)\r\n"
                + "Content-Disposition: \(download.contentDisposition)\r\n"
                + "Cache-Control: no-store\r\n"
                + "X-Content-Type-Options: nosniff\r\n"
                + "X-Cantrip-Request-ID: \(connection.trace.id)\r\n"
                + "Content-Security-Policy: default-src 'none'; sandbox; frame-ancestors 'none'\r\n"
                + connection.crossOrigin
                + "Referrer-Policy: no-referrer\r\n"
                + "Connection: close\r\n\r\n"
            connection.sendStream(head: Data(head.utf8), body: body, status: 200)
        }
    }

    func send(
        status: Int,
        contentType: String,
        body: Data,
        contentSecurityPolicy: String = RemoteControlServer.pagePolicy(),
        prepared: RemoteStaticPage? = nil,
        on connection: RemoteRequestConnection
    ) {
        let reason: String
        switch status {
        case 200: reason = "OK"
        case 201: reason = "Created"
        case 202: reason = "Accepted"
        case 400: reason = "Bad Request"
        case 401: reason = "Unauthorized"
        case 403: reason = "Forbidden"
        case 404: reason = "Not Found"
        case 405: reason = "Method Not Allowed"
        case 408: reason = "Request Timeout"
        case 409: reason = "Conflict"
        case 413: reason = "Payload Too Large"
        case 422: reason = "Unprocessable Content"
        case 431: reason = "Request Header Fields Too Large"
        case 503: reason = "Service Unavailable"
        default: reason = "Internal Server Error"
        }
        let compress = connection.trace.acceptsGzip && body.count >= HTTPCompression.minimumBytes
            && body.count <= HTTPCompression.maximumBytes
            && HTTPCompression.isCompressible(contentType: contentType)
        let tagged = prepared != nil
            ? status == 200 && connection.trace.isGet
            : HTTPEntityTag.applies(status: status, isGet: connection.trace.isGet, contentType: contentType)
        let eligibleKeepAliveStatus = status != 400 && status != 401 && status != 408 && status != 413 && status != 431 && status < 500
        let useKeepAlive = keepAliveEnabled && connection.allowsKeepAlive && eligibleKeepAliveStatus
        let connectionHeaders = useKeepAlive
            ? "Connection: keep-alive\r\nKeep-Alive: timeout=\(connection.keepAliveIdleTimeoutSeconds), max=\(connection.keepAliveRemainingRequests)\r\n\r\n"
            : "Connection: close\r\n\r\n"
        let coordinator = (connection.coordinator.map { "X-Cantrip-Coordinator: \($0)\r\n" } ?? "") + connection.crossOrigin
        let respond = {
            let entityTag = tagged ? prepared?.entityTag ?? HTTPEntityTag.tag(for: body) : nil
            if let entityTag, HTTPEntityTag.matches(connection.trace.ifNoneMatch, entityTag) {
                // The client's copy is current: no body, only the tag it already holds.
                let header = "HTTP/1.1 304 Not Modified\r\n"
                    + "ETag: \(entityTag)\r\n"
                    + "Content-Length: 0\r\n"
                    + "Cache-Control: no-store\r\n"
                    + "X-Content-Type-Options: nosniff\r\n"
                    + "X-Cantrip-Request-ID: \(connection.trace.id)\r\n"
                    + coordinator
                    + "Referrer-Policy: no-referrer\r\n"
                    + connectionHeaders
                connection.send(Data(header.utf8), status: 304, bodyBytes: 0, wireBytes: 0, keepAlive: useKeepAlive)
                return
            }
            var payload = body
            var encoding = ""
            if compress {
                connection.trace.enter(.compress)
                // A prepared page was compressed once, when it was made.
                let gzipped = prepared.map(\.gzipped) ?? HTTPCompression.gzip(body)
                if let gzipped, gzipped.count < body.count {
                    payload = gzipped
                    encoding = "Content-Encoding: gzip\r\nVary: Accept-Encoding\r\n"
                }
            }
            let header = "HTTP/1.1 \(status) \(reason)\r\n"
                + "Content-Type: \(contentType)\r\n"
                + "Content-Length: \(payload.count)\r\n"
                + encoding
                + (entityTag.map { "ETag: \($0)\r\n" } ?? "")
                + "Cache-Control: no-store\r\n"
                + "X-Content-Type-Options: nosniff\r\n"
                + "X-Cantrip-Request-ID: \(connection.trace.id)\r\n"
                + coordinator
                + "Content-Security-Policy: \(contentSecurityPolicy)\r\n"
                + "Referrer-Policy: no-referrer\r\n"
                + connectionHeaders
            var response = Data(header.utf8)
            response.append(payload)
            connection.send(response, status: status, bodyBytes: body.count, wireBytes: payload.count, keepAlive: useKeepAlive)
        }
        // Never on the caller's queue (main actor or serial JSON queue), and never on the
        // shared global concurrent pool where unrelated blocking work could starve HTTP replies.
        if compress || (tagged && body.count >= HTTPCompression.minimumBytes) {
            responseWorkPool.async(respond)
        } else {
            respond()
        }
    }
}

struct RemoteLANStatus: Equatable {
    let port: Int
    let requestedPort: Int?

    /// The pinned port was busy, so a dynamic port is in use.
    var fellBack: Bool { requestedPort != nil && requestedPort != port }
}

enum RemoteLANStatusText {
    /// Settings' line under the direct port: the address to save in a client profile, or why the
    /// pinned port isn't in use.
    static func describe(_ status: RemoteLANStatus?, pinnedPort: Int, addresses: [String]) -> String {
        guard let status else { return "The encrypted local-network connection is starting." }
        if status.fellBack, let requested = status.requestedPort {
            return "Port \(requested) is in use by another app, so the encrypted connection is on port \(status.port) for now. Choose another direct port."
        }
        guard pinnedPort != 0 else {
            return "Encrypted local-network port \(status.port) (automatic; it changes when Cantrip restarts). Set a direct port to save this Mac's direct address in Cantrip Agent."
        }
        let direct = addresses.map { "\($0):\(status.port)" }
        return direct.isEmpty
            ? "Encrypted local-network port \(status.port). Add <this Mac's IP>:\(status.port) as the direct address in Cantrip Agent."
            : "Direct address: \(direct.joined(separator: " or ")). Add it with this Mac's pairing token in Cantrip Agent, or in another Mac's Cantrip under Settings › Macs; Tailscale subnet routes reach it away from home."
    }
}

