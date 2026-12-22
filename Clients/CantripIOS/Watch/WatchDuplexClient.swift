import Foundation
import OSLog
import WatchKit

// MARK: - watchOS Extended Runtime Keep-Alive (Prevents 30 s Background Suspension)

/// Abstraction over `WKExtendedRuntimeSession` so unit tests can verify keep-alive lifecycle
/// without invoking WatchKit runtime sessions on simulator.
@MainActor
protocol WatchExtendedRuntimeKeeping: AnyObject {
    var isActive: Bool { get }
    func start(
        onStarted: @escaping @MainActor (Date?) -> Void,
        onWillExpire: @escaping @MainActor () -> Void,
        onInvalidated: @escaping @MainActor (String) -> Void
    )
    func stop()
}

extension WatchExtendedRuntimeKeeping {
    func start(
        onWillExpire: @escaping @MainActor () -> Void,
        onInvalidated: @escaping @MainActor (String) -> Void
    ) {
        start(onStarted: { _ in }, onWillExpire: onWillExpire, onInvalidated: onInvalidated)
    }
}

/// Holds a Frontmost `WKExtendedRuntimeSession` (`WKBackgroundModes: mindfulness`, up to 1 hour)
/// while full-duplex voice is live on Apple Watch so watchOS does NOT suspend the app, microphone,
/// speaker, or WebSocket after ~30 seconds of dimmed/off-wrist pendant wear or quiet thinking turns.
@MainActor
final class WatchExtendedRuntimeKeeper: NSObject, WatchExtendedRuntimeKeeping, WKExtendedRuntimeSessionDelegate {
    private static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "CantripWatch", category: "watch-runtime")
    private var session: WKExtendedRuntimeSession?
    private var onStarted: (@MainActor (Date?) -> Void)?
    private var onWillExpire: (@MainActor () -> Void)?
    private var onInvalidated: (@MainActor (String) -> Void)?
    private var intentionalStop = false

    var isActive: Bool {
        guard let session else { return false }
        return session.state == .running || session.state == .scheduled
    }

    func start(
        onStarted: @escaping @MainActor (Date?) -> Void,
        onWillExpire: @escaping @MainActor () -> Void,
        onInvalidated: @escaping @MainActor (String) -> Void
    ) {
        stop()
        intentionalStop = false
        self.onStarted = onStarted
        self.onWillExpire = onWillExpire
        self.onInvalidated = onInvalidated
        let created = WKExtendedRuntimeSession()
        created.delegate = self
        session = created
        created.start()
        Self.log.info("Started WKExtendedRuntimeSession for live duplex voice")
    }

    func stop() {
        intentionalStop = true
        onStarted = nil
        onWillExpire = nil
        onInvalidated = nil
        if let existing = session {
            existing.delegate = nil
            if existing.state == .running || existing.state == .scheduled {
                existing.invalidate()
            }
        }
        session = nil
    }

    nonisolated func extendedRuntimeSessionDidStart(_ extendedRuntimeSession: WKExtendedRuntimeSession) {
        let expires = extendedRuntimeSession.expirationDate
        Task { @MainActor [weak self] in
            guard let self, self.session === extendedRuntimeSession, !self.intentionalStop else { return }
            Self.log.info("WKExtendedRuntimeSession active (expires \(String(describing: expires), privacy: .public))")
            self.onStarted?(expires)
        }
    }

    nonisolated func extendedRuntimeSessionWillExpire(_ extendedRuntimeSession: WKExtendedRuntimeSession) {
        Task { @MainActor [weak self] in
            guard let self, self.session === extendedRuntimeSession, !self.intentionalStop else { return }
            Self.log.notice("WKExtendedRuntimeSession nearing expiration; notifying duplex controller")
            self.onWillExpire?()
        }
    }

    nonisolated func extendedRuntimeSession(
        _ extendedRuntimeSession: WKExtendedRuntimeSession,
        didInvalidateWith reason: WKExtendedRuntimeSessionInvalidationReason,
        error: Error?
    ) {
        Task { @MainActor [weak self] in
            guard let self, self.session === extendedRuntimeSession else { return }
            self.session = nil
            guard !self.intentionalStop else { return }
            let detail = error?.localizedDescription ?? "reason=\(reason.rawValue)"
            Self.log.notice("WKExtendedRuntimeSession invalidated unexpectedly (\(detail, privacy: .public))")
            self.onInvalidated?(detail)
        }
    }
}

// Apple Watch Option 2 local full-duplex voice client targeting Familiar's Dual-Brain streaming
// voice pipeline.
// Uses strictly URLSession (URLSessionWebSocketTask) per TN3135 (no NWConnection on watchOS),
// asynchronously activates AVAudioSession + starts WatchDuplexAudioEngine BEFORE opening the
// WebSocket (required by TN3135 on real watchOS hardware to unlock URLSessionWebSocketTask),
// signs the /api/v1/voice/duplex handshake with Secure Enclave P-256 (`cantrip-device-v1`) across
// both Tailscale and :10000 Funnel routes with failover, and reports explicit diagnostics + host
// telemetry if last-resort fallback to /api/v1/voice/turns ever occurs.

// MARK: - CantripWatchClient Duplex Extensions

extension CantripWatchClient {
    /// Checks `/api/v1/voice/duplex/status` using the Watch's P-256 signature over the active route
    /// (iPhone Tailscale or LTE Funnel :10000). Returns `.offline` on 404 (older Mac host).
    func duplexStatus(refresh: Bool = false) async throws -> CantripDuplexVoiceStatus {
        let target = refresh ? "/api/v1/voice/duplex/status?refresh=1" : "/api/v1/voice/duplex/status"
        do {
            let data = try await performSignedGET(target: target, timeout: 6)
            return try JSONDecoder().decode(CantripDuplexVoiceStatus.self, from: data)
        } catch CantripWatchError.server(404, _) {
            return .offline
        }
    }

    /// Builds a P-256-signed WebSocket URLRequest (`wss://` or loopback `ws://`) for `/api/v1/voice/duplex`.
    func signedDuplexWebSocketRequest() throws -> URLRequest {
        try buildSignedDuplexRequest()
    }

    /// Builds P-256-signed WebSocket URLRequests for all configured routes in preference order
    /// (last working route first, then failover route).
    func signedDuplexWebSocketRequests() throws -> [(route: CantripWatchRoute, request: URLRequest)] {
        try buildSignedDuplexRequests()
    }
}

/// Coordinates a live Watch full-duplex WebSocket + hardware-AEC audio session targeting Familiar,
/// with explicit diagnostics and last-resort fallback to `/api/v1/voice/turns` when Studio duplex
/// is genuinely unreachable.
@MainActor
final class WatchDuplexController: ObservableObject {
    /// System hint sent in `session.start`: includes "Familiar" so DuplexVoiceGateway routes the
    /// Watch duplex session through Familiar's Dual-Brain streaming voice pipeline (`delegationKind="familiar"`).
    static let familiarSystemHint = "Familiar Watch full-duplex voice assistant — keep answers concise and spoken-friendly."

    enum Mode: Equatable {
        case idle
        case connecting
        case live(model: String)
        case fallback(reason: String)

        var isLive: Bool {
            if case .live = self { return true }
            return false
        }
    }

    enum AssistantState: String, Equatable {
        case listening
        case thinking
        case speaking
    }

    struct ActiveDelegation: Equatable {
        let callID: String
        var status: String
        var detail: String
    }

    @Published private(set) var mode: Mode = .idle
    @Published private(set) var assistantState: AssistantState = .listening
    @Published private(set) var userTranscript: String?
    @Published private(set) var assistantTranscript: String?
    @Published private(set) var activeDelegation: ActiveDelegation?
    @Published private(set) var level: Float = 0
    @Published private(set) var isMuted: Bool = false
    @Published private(set) var hardwareAECActive: Bool = false
    @Published private(set) var routeDegraded: Bool = false
    @Published private(set) var bargeInCount: Int = 0
    @Published private(set) var lastFallbackReason: String?
    @Published private(set) var lastConnectedRoute: CantripWatchRoute?

    /// Live Watch Surface push callbacks from `/api/v1/voice/duplex`.
    var onSurfaceUpsert: ((WatchSurface) -> Void)?
    var onSurfaceState: ((String, String, String?) -> Void)?
    var onSurfaceRemove: ((String, String?) -> Void)?

    /// Injectable seams for deterministic unit tests.
    var statusFetcher: (() async throws -> CantripDuplexVoiceStatus)?
    var requestBuilder: (() async throws -> URLRequest)?
    var requestsBuilder: (() async throws -> [(route: CantripWatchRoute, request: URLRequest)])?
    var audioStarter: (() async throws -> Void)?
    var socketConnector: ((_ request: URLRequest, _ startJSON: String) async throws -> URLSessionWebSocketTask?)?
    var telemetryReporter: ((_ event: String, _ route: String?, _ reason: String?, _ detail: String?) async -> Void)?
    var permissionRequester: (() async -> Bool)?
    var locationProvider: (() async -> CantripWatchLocation?)?
    var controlMessageSink: ((String) -> Void)?
    var skipAudioEngineForTests = false
    /// Periodic WebSocket ping interval while live duplex is open (overridable for fast unit tests).
    var keepaliveInterval: TimeInterval = 15
    /// Number of automatic WebSocket reconnect attempts on transient mid-session drops.
    var maxReconnectAttempts: Int = 2
    /// Backoff delays (seconds) between automatic reconnect attempts.
    var reconnectBackoffSeconds: [TimeInterval] = [0.6, 1.5]
    /// Injectable extended-runtime keeper (uses real `WKExtendedRuntimeSession` on Watch hardware).
    var runtimeKeeper: (any WatchExtendedRuntimeKeeping)?
    /// Injectable active-state check so `WKExtendedRuntimeSession` is only started/re-armed while
    /// watchOS reports `.active` (prevents tight invalidation spin loops when dimmed/backgrounded).
    var applicationIsActiveProvider: () -> Bool = { WKApplication.shared().applicationState == .active }
    /// Minimum cooldown (seconds) between automatic `WKExtendedRuntimeSession` re-arms.
    var runtimeSessionRearmCooldown: TimeInterval = 5.0

    private final class WatchAudioSendTransport {
        private static let maxBufferedControlTexts = 32
        private let lock = NSLock()
        private var socket: URLSessionWebSocketTask?
        private var controlSink: ((String) -> Void)?
        private var bufferedControlTexts: [String] = []
        private var sequence: UInt32 = 0
        private var lastLevelReportTime: CFAbsoluteTime = 0
        private var reportedSendError = false

        func attach(_ task: URLSessionWebSocketTask, observer: ((String) -> Void)? = nil) {
            lock.lock()
            socket = task
            controlSink = observer
            sequence = 0
            lastLevelReportTime = 0
            reportedSendError = false
            let pending = bufferedControlTexts
            bufferedControlTexts.removeAll(keepingCapacity: false)
            lock.unlock()

            for json in pending {
                observer?(json)
                task.send(.string(json)) { _ in }
            }
        }

        func attachControlObserver(_ observer: @escaping (String) -> Void) {
            lock.lock()
            controlSink = observer
            let pending = bufferedControlTexts
            bufferedControlTexts.removeAll(keepingCapacity: false)
            lock.unlock()

            for json in pending {
                observer(json)
            }
        }

        func detach(clearBuffer: Bool = true) {
            lock.lock()
            socket = nil
            controlSink = nil
            reportedSendError = false
            if clearBuffer {
                bufferedControlTexts.removeAll(keepingCapacity: false)
            }
            lock.unlock()
        }

        func sendPCM16Frame(_ pcmData: Data, onFirstError: ((Error) -> Void)? = nil) -> Bool {
            lock.lock()
            guard let ws = socket else {
                lock.unlock()
                return false
            }
            sequence &+= 1
            let seq = sequence
            lock.unlock()

            let packet = DuplexVoiceAudioPacket(
                codec: .pcm16,
                sampleRate: DuplexVoiceAudioPacket.defaultSampleRate,
                sequence: seq,
                payload: pcmData
            )
            ws.send(.data(packet.encode())) { [weak self] error in
                guard let error, let self else { return }
                self.lock.lock()
                let shouldReport = !self.reportedSendError
                self.reportedSendError = true
                self.lock.unlock()
                if shouldReport {
                    onFirstError?(error)
                }
            }
            return true
        }

        func sendControlText(_ json: String, bufferUntilAttached: Bool = false) {
            lock.lock()
            let ws = socket
            let sink = controlSink
            if ws == nil, sink == nil {
                if bufferUntilAttached {
                    if bufferedControlTexts.count >= Self.maxBufferedControlTexts {
                        bufferedControlTexts.removeFirst()
                    }
                    bufferedControlTexts.append(json)
                }
                lock.unlock()
                return
            }
            lock.unlock()
            sink?(json)
            ws?.send(.string(json)) { _ in }
        }

        func shouldReportLevel(now: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if now - lastLevelReportTime >= 0.05 {
                lastLevelReportTime = now
                return true
            }
            return false
        }
    }

    private final class WebSocketDiagnosticDelegate: NSObject, URLSessionWebSocketDelegate {
        private let lock = NSLock()
        private var httpStatuses: [Int: Int] = [:]

        func statusCode(for task: URLSessionTask) -> Int? {
            if let http = task.response as? HTTPURLResponse { return http.statusCode }
            lock.lock()
            defer { lock.unlock() }
            return httpStatuses[task.taskIdentifier]
        }

        func clear(for task: URLSessionTask) {
            lock.lock()
            httpStatuses.removeValue(forKey: task.taskIdentifier)
            lock.unlock()
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            didCompleteWithError error: Error?
        ) {
            if let http = task.response as? HTTPURLResponse {
                lock.lock()
                httpStatuses[task.taskIdentifier] = http.statusCode
                lock.unlock()
            }
        }
    }

    private static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "CantripWatch", category: "watch-duplex")
    private let audioEngine: WatchDuplexAudioEngine
    private let audioTransport = WatchAudioSendTransport()
    private let playbackIngress = DuplexPlaybackIngressGate()
    private let wsDelegate = WebSocketDiagnosticDelegate()
    private let wsSession: URLSession
    private var webSocket: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var keepaliveTask: Task<Void, Never>?
    private var activeClient: CantripWatchClient?
    private var activeModelLabel: String = "Familiar Duplex"
    private var lastClientLocation: CantripWatchLocation?
    private var epoch: Int = 0
    /// Exposed internally for deterministic state-machine fuzz assertions.
    var currentEpochForTests: Int { epoch }
    private var workerControlsAssistantState = false
    private var bargeInSuppressUntil: Date?
    private var needsRuntimeSessionRearm = false
    private var lastRuntimeSessionStartAt: Date = .distantPast
    private var sessionID = UUID().uuidString
    private var onFallbackCallback: ((String) -> Void)?
    private(set) var reconnectCount: Int = 0

    init(
        audioEngine: WatchDuplexAudioEngine = WatchDuplexAudioEngine(),
        runtimeKeeper: (any WatchExtendedRuntimeKeeping)? = nil
    ) {
        self.audioEngine = audioEngine
        self.runtimeKeeper = runtimeKeeper ?? WatchExtendedRuntimeKeeper()
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.waitsForConnectivity = false
        config.allowsExpensiveNetworkAccess = true
        config.allowsConstrainedNetworkAccess = true
        config.networkServiceType = .avStreaming
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 3_600
        self.wsSession = URLSession(configuration: config, delegate: wsDelegate, delegateQueue: nil)
        wireAudioCallbacks()
    }

    private func wireAudioCallbacks() {
        let transport = audioTransport
        audioEngine.onCapturedFrame = { [weak self] pcmData, rms in
            guard transport.sendPCM16Frame(pcmData, onFirstError: { err in
                transport.sendControlText(
                    DuplexVoiceControlEvent.audioTelemetryJSON(
                        event: "ws_send_error",
                        strategy: "ws",
                        detail: err.localizedDescription
                    ),
                    bufferUntilAttached: true
                )
            }) else { return }
            if transport.shouldReportLevel() {
                Task { @MainActor [weak self] in
                    guard let self, self.mode.isLive else { return }
                    self.level = min(1, rms * 5)
                }
            }
        }
        let ingress = playbackIngress
        audioEngine.onPlaybackLevel = { [weak self] rms in
            guard ingress.shouldReportPlaybackLevel(interval: 0.075, forceZero: rms == 0) else { return }
            Task { @MainActor [weak self] in
                guard let self, self.mode.isLive else { return }
                self.level = min(1, rms * 4)
            }
        }
        audioEngine.onBargeIn = { [weak self] in
            Task { @MainActor [weak self] in
                self?.triggerBargeIn()
            }
        }
        audioEngine.onRouteChanged = { [weak self] aecActive, _ in
            Task { @MainActor [weak self] in
                self?.hardwareAECActive = aecActive
                self?.routeDegraded = !aecActive
            }
        }
        audioEngine.onTelemetry = { event, strategy, detail in
            // Buffer pre-connect telemetry (e.g. `started`, early `first_frame`, `watchdog_escalate`)
            // emitted during TN3135 audio startup so it flushes to the host right after WS attach.
            transport.sendControlText(
                DuplexVoiceControlEvent.audioTelemetryJSON(event: event, strategy: strategy, detail: detail),
                bufferUntilAttached: true
            )
        }
        audioEngine.onCaptureFailed = { [weak self] reason in
            Task { @MainActor [weak self] in
                guard let self, self.mode.isLive else { return }
                self.activateFallback(reason)
            }
        }
    }

    /// Attempts to start a live Familiar full-duplex Watch session.
    /// Per Apple TN3135, asynchronously activates `AVAudioSession` and starts `WatchDuplexAudioEngine`
    /// BEFORE opening `URLSessionWebSocketTask`, then tries each signed route (`tailnet`, `internet`)
    /// with failover. Returns `true` when live duplex is active, or `false` after reporting explicit
    /// diagnostics + host telemetry and triggering `onFallback`.
    @discardableResult
    func start(
        client: CantripWatchClient,
        onFallback: @escaping (String) -> Void
    ) async -> Bool {
        stop(clearFallback: true)
        isMuted = false
        audioEngine.isMuted = false
        onFallbackCallback = onFallback
        lastFallbackReason = nil
        mode = .connecting
        userTranscript = nil
        assistantTranscript = nil
        activeDelegation = nil

        let status: CantripDuplexVoiceStatus
        do {
            if let fetcher = statusFetcher {
                status = try await fetcher()
            } else {
                status = try await client.duplexStatus(refresh: false)
            }
        } catch {
            let reason = "Studio check failed (\(Self.shortError(error)))"
            await reportFallbackTelemetry(client: client, route: nil, reason: reason, detail: error.localizedDescription)
            activateFallback(reason)
            return false
        }

        guard status.enabled, status.reachable, !status.fallbackToOnDevice else {
            let reason = status.reason ?? "Studio duplex offline"
            await reportFallbackTelemetry(client: client, route: nil, reason: reason, detail: "enabled=\(status.enabled) reachable=\(status.reachable)")
            activateFallback(reason)
            return false
        }

        let resolveLocation = locationProvider ?? { await WatchLocationSharing.provider() }
        async let pendingLocation = resolveLocation()

        if !skipAudioEngineForTests && audioStarter == nil {
            let granted: Bool
            if let requester = permissionRequester {
                granted = await requester()
            } else {
                granted = await WatchRecorder.requestPermission()
            }
            guard granted else {
                let reason = "Microphone permission required"
                await reportFallbackTelemetry(client: client, route: nil, reason: reason, detail: "mic_denied")
                activateFallback(reason)
                return false
            }
        }

        // CRITICAL (Apple TN3135): Activate AVAudioSession asynchronously and start audio streaming
        // BEFORE opening URLSessionWebSocketTask on watchOS; otherwise watchOS blocks the WebSocket
        // locally (ENETDOWN) before a single packet reaches the Mac host.
        isMuted = false
        audioEngine.isMuted = false
        if let starter = audioStarter {
            do {
                try await starter()
            } catch {
                let reason = "Audio session failed (\(Self.shortError(error)))"
                await reportFallbackTelemetry(client: client, route: nil, reason: reason, detail: error.localizedDescription)
                activateFallback(reason)
                return false
            }
        } else if !skipAudioEngineForTests {
            do {
                try await audioEngine.start()
                hardwareAECActive = audioEngine.hardwareAECEnabled
                routeDegraded = audioEngine.voiceProcessingDegraded
            } catch {
                let reason = "Watch audio failed (\(Self.shortError(error)))"
                await reportFallbackTelemetry(client: client, route: nil, reason: reason, detail: error.localizedDescription)
                activateFallback(reason)
                return false
            }
        }

        let candidateRequests: [(route: CantripWatchRoute, request: URLRequest)]
        do {
            if let multiBuilder = requestsBuilder {
                candidateRequests = try await multiBuilder()
            } else if let singleBuilder = requestBuilder {
                candidateRequests = [(route: .tailnet, request: try await singleBuilder())]
            } else {
                candidateRequests = try await client.signedDuplexWebSocketRequests()
            }
        } catch {
            let reason = "Couldn't sign duplex request (\(Self.shortError(error)))"
            await reportFallbackTelemetry(client: client, route: nil, reason: reason, detail: error.localizedDescription)
            activateFallback(reason)
            return false
        }

        guard !candidateRequests.isEmpty else {
            let reason = "No Watch duplex routes configured"
            await reportFallbackTelemetry(client: client, route: nil, reason: reason, detail: "empty_routes")
            activateFallback(reason)
            return false
        }

        sessionID = UUID().uuidString
        epoch = 0
        reconnectCount = 0
        workerControlsAssistantState = false
        bargeInSuppressUntil = nil
        activeClient = client
        activeModelLabel = status.model ?? "Familiar Duplex"

        let clientLocation = await pendingLocation
        lastClientLocation = clientLocation
        let startJSON = DuplexVoiceControlEvent.sessionStartJSON(
            sessionID: sessionID,
            codec: .pcm16,
            sampleRate: DuplexVoiceAudioPacket.defaultSampleRate,
            frameMs: DuplexVoiceAudioPacket.defaultFrameMs,
            systemHint: Self.familiarSystemHint,
            location: clientLocation?.jsonObject
        )

        let (connectedTask, activeRoute, routeFailures) = await openWebSocket(
            candidateRequests: candidateRequests,
            startJSON: startJSON
        )

        guard let activeRoute else {
            let summary = routeFailures.joined(separator: "; ")
            let reason = summary.isEmpty ? "Duplex handshake failed" : "Duplex handshake failed (\(summary))"
            await reportFallbackTelemetry(
                client: client,
                route: candidateRequests.map(\.route.rawValue).joined(separator: ","),
                reason: reason,
                detail: summary
            )
            activateFallback(reason)
            return false
        }

        lastConnectedRoute = activeRoute
        await client.rememberConfirmedRoute(activeRoute)

        if !skipAudioEngineForTests && audioStarter == nil && !audioEngine.isRunning {
            connectedTask?.cancel(with: .goingAway, reason: nil)
            webSocket = nil
            let reason = "Watch microphone capture stopped during connect"
            await reportFallbackTelemetry(client: client, route: activeRoute.rawValue, reason: reason, detail: "audio_stopped_pre_attach")
            activateFallback(reason)
            return false
        }

        let connectedStrategy = audioEngine.currentStrategy.rawValue
        let connectedInputs = audioEngine.currentInputsSummary
        let connectedAudioRoute = audioEngine.currentRouteSummary
        let watchConnectedJSON = DuplexVoiceControlEvent.audioTelemetryJSON(
            event: "watch_connected",
            strategy: connectedStrategy,
            detail: "route=\(activeRoute.rawValue) aec=\(hardwareAECActive) inputs=\(connectedInputs) audio=\(connectedAudioRoute)"
        )

        mode = .live(model: activeModelLabel)
        assistantState = .listening
        playbackIngress.reset(markActiveNow: true)

        if let task = connectedTask {
            webSocket = task
            audioTransport.attach(task, observer: controlMessageSink)
            audioTransport.sendControlText(watchConnectedJSON)
            startKeepaliveLoop(for: task)
            startDetachedReceiveLoop(for: task)
        } else if let sink = controlMessageSink {
            audioTransport.attachControlObserver(sink)
            audioTransport.sendControlText(watchConnectedJSON)
            startKeepaliveLoop(for: nil)
        }

        // Start a Frontmost WKExtendedRuntimeSession (up to 1 hour) AFTER `mode = .live` and
        // socket attach so lifecycle telemetry (`started`/`invalidated`) is captured reliably.
        startExtendedRuntimeSessionIfNeeded()
        Self.log.info("watch Familiar duplex live: route=\(activeRoute.rawValue, privacy: .public) strategy=\(connectedStrategy, privacy: .public) model=\(self.activeModelLabel, privacy: .public) aec=\(self.hardwareAECActive) inputs=\(connectedInputs, privacy: .public)")

        Task {
            await self.reportEventTelemetry(
                client: client,
                event: "duplex_started",
                route: activeRoute.rawValue,
                reason: nil,
                detail: "model=\(self.activeModelLabel) strategy=\(connectedStrategy) aec=\(self.hardwareAECActive) inputs=\(connectedInputs)",
                audioRoute: connectedAudioRoute
            )
        }
        return true
    }

    private func openWebSocket(
        candidateRequests: [(route: CantripWatchRoute, request: URLRequest)],
        startJSON: String
    ) async -> (URLSessionWebSocketTask?, CantripWatchRoute?, [String]) {
        var routeFailures: [String] = []
        for (route, wsRequest) in candidateRequests {
            do {
                if let customConnector = socketConnector {
                    let task = try await customConnector(wsRequest, startJSON)
                    return (task, route, routeFailures)
                }
                let task = wsSession.webSocketTask(with: wsRequest)
                webSocket = task
                task.resume()
                do {
                    try await task.send(.string(startJSON))
                    wsDelegate.clear(for: task)
                    return (task, route, routeFailures)
                } catch {
                    let statusCode = wsDelegate.statusCode(for: task)
                    wsDelegate.clear(for: task)
                    task.cancel(with: .goingAway, reason: nil)
                    webSocket = nil
                    let detail = Self.formatRouteFailure(route: route, statusCode: statusCode, error: error)
                    routeFailures.append(detail)
                    Self.log.error("watch duplex handshake failed: \(detail, privacy: .public)")
                }
            } catch {
                let detail = Self.formatRouteFailure(route: route, statusCode: nil, error: error)
                routeFailures.append(detail)
                Self.log.error("watch duplex connector failed: \(detail, privacy: .public)")
            }
        }
        return (nil, nil, routeFailures)
    }

    private func startExtendedRuntimeSessionIfNeeded() {
        guard let keeper = runtimeKeeper else { return }
        if skipAudioEngineForTests && keeper is WatchExtendedRuntimeKeeper {
            return
        }
        guard applicationIsActiveProvider() else {
            needsRuntimeSessionRearm = true
            return
        }
        needsRuntimeSessionRearm = false
        lastRuntimeSessionStartAt = Date()
        keeper.start(
            onStarted: { [weak self] expires in
                guard let self, self.mode.isLive else { return }
                let detail = expires.map { "expiresIn=\(Int(max(0, $0.timeIntervalSinceNow)))s" } ?? "active"
                self.audioTransport.sendControlText(
                    DuplexVoiceControlEvent.audioTelemetryJSON(
                        event: "runtime_session_started",
                        strategy: self.audioEngine.currentStrategy.rawValue,
                        detail: detail
                    )
                )
            },
            onWillExpire: { [weak self] in
                guard let self, self.mode.isLive else { return }
                self.audioTransport.sendControlText(
                    DuplexVoiceControlEvent.audioTelemetryJSON(
                        event: "runtime_session_expiring",
                        strategy: self.audioEngine.currentStrategy.rawValue,
                        detail: "rearming"
                    )
                )
            },
            onInvalidated: { [weak self] detail in
                guard let self, self.mode.isLive else { return }
                self.audioTransport.sendControlText(
                    DuplexVoiceControlEvent.audioTelemetryJSON(
                        event: "runtime_session_invalidated",
                        strategy: self.audioEngine.currentStrategy.rawValue,
                        detail: detail
                    )
                )
                // Never spin-loop re-arming WKExtendedRuntimeSession while inactive or right after
                // a failed start: watchOS requires `.active` state before `applicationWillResignActive`.
                let requiresActiveError = detail.localizedCaseInsensitiveContains("must be active")
                let cooledDown = Date().timeIntervalSince(self.lastRuntimeSessionStartAt) >= self.runtimeSessionRearmCooldown
                if !requiresActiveError, cooledDown, self.applicationIsActiveProvider() {
                    self.startExtendedRuntimeSessionIfNeeded()
                } else {
                    self.needsRuntimeSessionRearm = true
                }
            }
        )
    }

    private func startKeepaliveLoop(for task: URLSessionWebSocketTask?) {
        keepaliveTask?.cancel()
        let interval = max(0.02, keepaliveInterval)
        // Treat a WebSocket with no inbound audio, control frame, or pong across ~2 keepalive
        // intervals as silently black-holed and force clean reconnect instead of hanging forever.
        let staleThreshold = max(25.0, interval * 2.2)
        keepaliveTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(interval))
                guard !Task.isCancelled, let self, self.mode.isLive else { return }
                let pingJSON = DuplexVoiceControlEvent.pingJSON()
                self.audioTransport.sendControlText(pingJSON)
                if let task, self.webSocket === task {
                    let silentFor = self.playbackIngress.secondsSinceLastInboundActivity()
                    if silentFor > staleThreshold {
                        Self.log.notice("watch duplex socket silent for \(Int(silentFor))s; forcing reconnect")
                        task.cancel(with: .goingAway, reason: nil)
                        return
                    }
                    task.sendPing { [weak self] error in
                        if error == nil {
                            self?.playbackIngress.markInboundActivity()
                            return
                        }
                        Task { @MainActor [weak self] in
                            guard let self, self.webSocket === task, let error else { return }
                            Self.log.notice("watch duplex ping failed (\(Self.shortError(error), privacy: .public)); forcing reconnect")
                            task.cancel(with: .goingAway, reason: nil)
                        }
                    }
                }
            }
        }
    }

    func resumeAudioIfInterrupted() {
        guard mode.isLive else { return }
        if !skipAudioEngineForTests {
            audioEngine.resumeFromInterruptionIfNeeded()
        }
        if needsRuntimeSessionRearm || runtimeKeeper?.isActive == false {
            startExtendedRuntimeSessionIfNeeded()
        }
    }

    func toggleMute() {
        isMuted.toggle()
        audioEngine.isMuted = isMuted
        if isMuted { level = 0 }
        sendControl(DuplexVoiceControlEvent.audioMuteJSON(isMuted))
    }

    func sendLocationUpdate(_ location: CantripWatchLocation?) {
        guard mode.isLive else { return }
        audioTransport.sendControlText(DuplexVoiceControlEvent.clientLocationJSON(location?.jsonObject))
    }

    func triggerBargeIn() {
        guard mode.isLive else { return }
        epoch += 1
        bargeInCount += 1
        let suppressUntil = Date().addingTimeInterval(0.35)
        bargeInSuppressUntil = suppressUntil
        playbackIngress.setBargeInSuppression(until: suppressUntil)
        assistantState = .listening
        audioEngine.isAssistantSpeaking = false
        audioEngine.flushPlayback()
        sendControl(DuplexVoiceControlEvent.bargeInJSON(epoch: epoch))
    }

    func stop(clearFallback: Bool = true) {
        receiveTask?.cancel()
        receiveTask = nil
        keepaliveTask?.cancel()
        keepaliveTask = nil
        runtimeKeeper?.stop()
        audioTransport.detach()
        if let ws = webSocket {
            let stopText = DuplexVoiceControlEvent.sessionStopJSON()
            ws.send(.string(stopText)) { _ in
                ws.cancel(with: .normalClosure, reason: nil)
            }
            webSocket = nil
        }
        audioEngine.stop()
        audioEngine.isMuted = false
        hardwareAECActive = false
        routeDegraded = false
        workerControlsAssistantState = false
        bargeInSuppressUntil = nil
        needsRuntimeSessionRearm = false
        lastRuntimeSessionStartAt = .distantPast
        playbackIngress.reset()
        activeClient = nil
        level = 0
        isMuted = false
        assistantState = .listening
        activeDelegation = nil
        if clearFallback {
            onFallbackCallback = nil
            mode = .idle
        }
    }

    // MARK: - Diagnostics & Telemetry

    private func reportFallbackTelemetry(
        client: CantripWatchClient,
        route: String?,
        reason: String,
        detail: String
    ) async {
        await reportEventTelemetry(
            client: client,
            event: "duplex_fallback",
            route: route,
            reason: reason,
            detail: detail,
            audioRoute: audioEngine.currentRouteSummary
        )
    }

    private func reportEventTelemetry(
        client: CantripWatchClient,
        event: String,
        route: String?,
        reason: String?,
        detail: String?,
        audioRoute: String?
    ) async {
        if let reporter = telemetryReporter {
            await reporter(event, route, reason, detail)
            return
        }
        guard statusFetcher == nil, socketConnector == nil else { return }
        await client.reportDuplexTelemetry(
            event: event,
            route: route,
            reason: reason,
            detail: detail,
            audioRoute: audioRoute
        )
    }

    static func shortError(_ error: Error) -> String {
        if let watchError = error as? CantripWatchError {
            switch watchError {
            case .unauthorized: return "401 unauthorized"
            case .unreachable: return "Mac unreachable"
            case .server(let code, _): return "HTTP \(code)"
            default: return watchError.errorDescription ?? "error"
            }
        }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            return "URLError \(ns.code)"
        }
        if ns.domain == NSPOSIXErrorDomain {
            return "POSIX \(ns.code)"
        }
        return "\(ns.domain) \(ns.code)"
    }

    private static func formatRouteFailure(route: CantripWatchRoute, statusCode: Int?, error: Error) -> String {
        if let statusCode {
            return "\(route.rawValue): HTTP \(statusCode)"
        }
        return "\(route.rawValue): \(shortError(error))"
    }

    // MARK: - Internal event handling

    private func activateFallback(_ reason: String) {
        let cb = onFallbackCallback
        stop(clearFallback: false)
        lastFallbackReason = reason
        mode = .fallback(reason: reason)
        onFallbackCallback = nil
        Self.log.notice("watch duplex fallback activated: \(reason, privacy: .public)")
        cb?(reason)
    }

    private func sendControl(_ json: String) {
        audioTransport.sendControlText(json)
    }

    /// Receives WebSocket frames off `@MainActor` so binary TTS audio chunks enqueue straight
    /// into `WatchDuplexAudioEngine` without waiting on Watch SwiftUI animations or redraws.
    private func startDetachedReceiveLoop(for task: URLSessionWebSocketTask) {
        receiveTask?.cancel()
        let ingress = playbackIngress
        let engine = audioEngine
        let skipAudio = skipAudioEngineForTests
        receiveTask = Task.detached(priority: .userInitiated) { [weak self] in
            while !Task.isCancelled {
                do {
                    let message = try await task.receive()
                    ingress.markInboundActivity()
                    switch message {
                    case .data(let data):
                        switch ingress.evaluateIncomingAudio(data) {
                        case .enqueue(let payload, let sampleRate, let flipToSpeaking):
                            if !skipAudio {
                                engine.enqueuePlayback(pcm16Data: payload, sampleRate: sampleRate)
                            }
                            if flipToSpeaking {
                                await MainActor.run { [weak self] in
                                    guard let self, self.webSocket === task else { return }
                                    self.assistantState = .speaking
                                    self.audioEngine.isAssistantSpeaking = true
                                }
                            }
                        case .drop:
                            break
                        }
                    case .string(let text):
                        if let event = DuplexVoiceControlEvent.parse(text) {
                            await MainActor.run { [weak self] in
                                guard let self, self.webSocket === task else { return }
                                self.handleControlEvent(event)
                            }
                        }
                    @unknown default:
                        break
                    }
                } catch {
                    await MainActor.run { [weak self] in
                        guard let self, !Task.isCancelled, self.mode.isLive, self.webSocket === task else { return }
                        Task { @MainActor [weak self] in
                            guard let self, self.mode.isLive, self.webSocket === task else { return }
                            let shortErr = Self.shortError(error)
                            Self.log.notice("watch duplex socket dropped (\(shortErr, privacy: .public)); attempting transparent reconnect")
                            if await self.attemptTransparentReconnect(afterError: shortErr) {
                                return
                            }
                            guard !Task.isCancelled, self.mode.isLive else { return }
                            self.activateFallback("Familiar duplex dropped (\(shortErr))")
                        }
                    }
                    return
                }
            }
        }
    }

    /// Re-establishes the duplex WebSocket without tearing down the Watch audio engine or kicking
    /// the user out of full-duplex mode when a transient network/Funnel/sleep drop occurs mid-turn.
    private func attemptTransparentReconnect(afterError dropReason: String) async -> Bool {
        guard maxReconnectAttempts > 0, let client = activeClient else { return false }
        if !skipAudioEngineForTests && audioStarter == nil && !audioEngine.isRunning {
            return false
        }

        keepaliveTask?.cancel()
        keepaliveTask = nil
        audioTransport.detach(clearBuffer: false)
        webSocket?.cancel(with: .goingAway, reason: nil)
        webSocket = nil

        for attempt in 0..<maxReconnectAttempts {
            guard !Task.isCancelled, mode.isLive else { return false }
            let delay = attempt < reconnectBackoffSeconds.count ? reconnectBackoffSeconds[attempt] : 1.5
            if delay > 0 {
                try? await Task.sleep(for: .seconds(delay))
            }
            guard !Task.isCancelled, mode.isLive else { return false }
            if !skipAudioEngineForTests && audioStarter == nil && !audioEngine.isRunning {
                return false
            }

            // Refresh watchOS's TN3135 audio-session networking grant before opening a fresh socket.
            if !skipAudioEngineForTests && audioStarter == nil {
                await audioEngine.renewNetworkGrant()
            }

            let candidateRequests: [(route: CantripWatchRoute, request: URLRequest)]
            do {
                if let multiBuilder = requestsBuilder {
                    candidateRequests = try await multiBuilder()
                } else if let singleBuilder = requestBuilder {
                    candidateRequests = [(route: .tailnet, request: try await singleBuilder())]
                } else {
                    candidateRequests = try await client.signedDuplexWebSocketRequests()
                }
            } catch {
                continue
            }
            guard !candidateRequests.isEmpty else { continue }

            sessionID = UUID().uuidString
            epoch = 0
            workerControlsAssistantState = false
            bargeInSuppressUntil = nil
            let startJSON = DuplexVoiceControlEvent.sessionStartJSON(
                sessionID: sessionID,
                codec: .pcm16,
                sampleRate: DuplexVoiceAudioPacket.defaultSampleRate,
                frameMs: DuplexVoiceAudioPacket.defaultFrameMs,
                systemHint: Self.familiarSystemHint,
                location: lastClientLocation?.jsonObject
            )

            let (newTask, route, _) = await openWebSocket(candidateRequests: candidateRequests, startJSON: startJSON)
            guard let route else { continue }

            reconnectCount += 1
            lastConnectedRoute = route
            await client.rememberConfirmedRoute(route)

            let reconnectedJSON = DuplexVoiceControlEvent.audioTelemetryJSON(
                event: "watch_reconnected",
                strategy: audioEngine.currentStrategy.rawValue,
                detail: "route=\(route.rawValue) attempt=\(attempt + 1) reason=\(dropReason)"
            )
            if let task = newTask {
                webSocket = task
                playbackIngress.reset(markActiveNow: true)
                audioTransport.attach(task, observer: controlMessageSink)
                audioTransport.sendControlText(reconnectedJSON)
                startKeepaliveLoop(for: task)
                startDetachedReceiveLoop(for: task)
            } else if let sink = controlMessageSink {
                audioTransport.attachControlObserver(sink)
                audioTransport.sendControlText(reconnectedJSON)
                startKeepaliveLoop(for: nil)
            }
            assistantState = .listening
            audioEngine.isAssistantSpeaking = false
            Self.log.info("watch duplex reconnected transparently on attempt \(attempt + 1) via \(route.rawValue, privacy: .public)")
            return true
        }
        return false
    }

    func handleIncomingAudio(_ data: Data) {
        guard let packet = DuplexVoiceAudioPacket.decode(data),
              packet.codec == .pcm16 else { return }
        if let until = bargeInSuppressUntil {
            if Date() < until { return }
            bargeInSuppressUntil = nil
        }
        let rms = DuplexPCMHelper.rms(ofPCM16: packet.payload)
        if !workerControlsAssistantState, rms >= DuplexPCMHelper.speechActivityRMSThreshold, assistantState != .speaking {
            assistantState = .speaking
            audioEngine.isAssistantSpeaking = true
        }
        if assistantState != .speaking, rms < DuplexPCMHelper.idleSilenceRMSThreshold {
            return
        }
        if !skipAudioEngineForTests {
            audioEngine.enqueuePlayback(pcm16Data: packet.payload, sampleRate: packet.sampleRate)
        }
    }

    func handleControlEvent(_ event: DuplexVoiceControlEvent) {
        switch event {
        case .sessionReady(_, let model, _, let readyEpoch):
            if case .fallback = mode { return }
            mode = .live(model: model)
            epoch = max(epoch, readyEpoch)
        case .transcriptDelta(let role, let text, _, _):
            let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { return }
            if role == "user" {
                userTranscript = cleaned
            } else {
                assistantTranscript = CantripWatchText.plain(cleaned)
            }
        case .assistantState(let rawState, let stateEpoch):
            workerControlsAssistantState = true
            if stateEpoch >= epoch, let parsed = AssistantState(rawValue: rawState) {
                bargeInSuppressUntil = nil
                assistantState = parsed
                audioEngine.isAssistantSpeaking = (parsed == .speaking)
                playbackIngress.setWorkerAssistantState(speaking: parsed == .speaking)
            }
        case .delegateRequest(let callID, let prompt, let ackSpoken):
            activeDelegation = ActiveDelegation(
                callID: callID,
                status: "queued",
                detail: ackSpoken ?? String(prompt.prefix(50))
            )
        case .delegateProgress(let callID, let status, let detail):
            activeDelegation = ActiveDelegation(callID: callID, status: status, detail: detail)
        case .delegateResult(let callID, let ok, let spoken, let summary, let error):
            if activeDelegation?.callID == callID { activeDelegation = nil }
            let text = ok ? (spoken.isEmpty ? summary : spoken) : (error ?? spoken)
            if !text.isEmpty { assistantTranscript = CantripWatchText.plain(text) }
        case .watchSurface(let json):
            if let surface = WatchSurface.decode(from: json) {
                onSurfaceUpsert?(surface)
            }
        case .watchSurfaceState(let surfaceID, let status, let detail):
            onSurfaceState?(surfaceID, status, detail)
        case .watchSurfaceRemove(let surfaceID, let reason):
            onSurfaceRemove?(surfaceID, reason)
        case .sessionError(_, let message, let recoverable, let fallback):
            if !recoverable || fallback {
                activateFallback(message)
            }
        case .screen, .pong, .unknown:
            break
        }
    }
}
