import Foundation

/// Persisted completion & deferral state for the Mac 3-step first-run onboarding wizard.
/// Shows automatically ONLY on genuine fresh installs (never interrupting upgraded existing installs
/// or XCTest hosts), and can always be re-run manually from Settings › General or the menu bar.
enum MacOnboardingState {
    static let completedKey = "cantrip.onboarding.completed.v1"
    static let deferredKey = "cantrip.onboarding.deferred.v1"

    private static let existingInstallIndicatorKeys = [
        "backend", "claudeWorkdir", "remoteControlEnabled", "cantripHomeEnabled",
        "memoryPath", "copilotModel", "claudeModel", "panelOpacity",
        "allowActions", "remoteControlPort",
    ]

    static func shouldShowOnLaunch(defaults: UserDefaults = CantripPaths.defaults) -> Bool {
        if defaults.bool(forKey: completedKey) || defaults.bool(forKey: deferredKey) {
            return false
        }
        // Existing users upgrading from an earlier release already have persisted Cantrip preferences.
        if existingInstallIndicatorKeys.contains(where: { defaults.object(forKey: $0) != nil }) {
            return false
        }
        return true
    }

    static func markCompleted(defaults: UserDefaults = CantripPaths.defaults) {
        defaults.set(true, forKey: completedKey)
        defaults.removeObject(forKey: deferredKey)
    }

    static func markDeferred(defaults: UserDefaults = CantripPaths.defaults) {
        defaults.set(true, forKey: deferredKey)
    }

    static func reset(defaults: UserDefaults = CantripPaths.defaults) {
        defaults.removeObject(forKey: completedKey)
        defaults.removeObject(forKey: deferredKey)
    }
}

/// Hardened localhost-only (`127.0.0.1`) local LLM endpoint prober for Step 1 of Mac onboarding.
///
/// Security invariants:
/// - Probes ONLY fixed loopback IPv4 `127.0.0.1` on allowlisted ports (`11434`, `8000`) — never DNS,
///   arbitrary hostnames, or LAN IPs.
/// - Disables all HTTP/HTTPS/SOCKS proxies (`connectionProxyDictionary = [:]`) and cookies/caches.
/// - Blocks all HTTP redirects (`willPerformHTTPRedirection` returns `nil`) to prevent SSRF via 3xx.
/// - Enforces strict request/resource deadlines (`0.5–2.0s`) and a hard 64 KiB response-size cap.
/// - Requires strict OpenAI `/v1/models` or Ollama `/api/tags` JSON schema validation before registering
///   (rejecting generic web servers, Django/FastAPI apps, or arbitrary JSON on port 8000).
/// - Never uploads or records detection results in telemetry.
enum MacOnboardingLocalProbe {
    static let defaultAllowedPorts: [Int] = [11434, 8000]
    static let maxResponseBytes = 64 * 1024
    static let defaultTimeoutSeconds: TimeInterval = 1.5

    struct DetectedEndpoint: Equatable, Identifiable, Sendable {
        let port: Int
        let baseURL: String
        let serviceKind: String
        let defaultModel: String
        let modelCount: Int

        var id: String { "\(port)-\(serviceKind)" }
    }

    /// Delegate that strictly forbids HTTP redirects and enforces a hard byte cap during download.
    final class HardenedProbeDelegate: NSObject, URLSessionTaskDelegate, URLSessionDataDelegate, @unchecked Sendable {
        let maxBytes: Int
        private let lock = NSLock()
        private var buffers: [Int: Data] = [:]
        private var overflowed: Set<Int> = []
        private var redirected: Set<Int> = []

        init(maxBytes: Int) {
            self.maxBytes = maxBytes
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            lock.withLock { _ = redirected.insert(task.taskIdentifier) }
            // Never follow redirects from localhost probes.
            completionHandler(nil)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            let exceeded: Bool = lock.withLock {
                var current = buffers[dataTask.taskIdentifier] ?? Data()
                if current.count + data.count > maxBytes {
                    overflowed.insert(dataTask.taskIdentifier)
                    buffers.removeValue(forKey: dataTask.taskIdentifier)
                    return true
                }
                current.append(data)
                buffers[dataTask.taskIdentifier] = current
                return false
            }
            if exceeded { dataTask.cancel() }
        }

        func takeResult(for taskID: Int) -> (data: Data, overflowed: Bool, redirected: Bool) {
            lock.withLock {
                let d = buffers.removeValue(forKey: taskID) ?? Data()
                let o = overflowed.remove(taskID) != nil
                let r = redirected.remove(taskID) != nil
                return (d, o, r)
            }
        }
    }

    static func makeHardenedSession(timeout: TimeInterval = defaultTimeoutSeconds, maxBytes: Int = maxResponseBytes) -> (URLSession, HardenedProbeDelegate) {
        let clampedTimeout = min(max(timeout, 0.5), 2.0)
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.timeoutIntervalForRequest = clampedTimeout
        config.timeoutIntervalForResource = clampedTimeout
        let delegate = HardenedProbeDelegate(maxBytes: maxBytes)
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        return (session, delegate)
    }

    /// Validates that `url` strictly targets `http://127.0.0.1:<allowedPort><path>` with no credentials/query/fragment.
    static func isAllowedProbeURL(_ url: URL, allowedPorts: Set<Int> = Set(defaultAllowedPorts)) -> Bool {
        guard url.scheme == "http",
              url.host == "127.0.0.1",
              let port = url.port,
              allowedPorts.contains(port),
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else {
            return false
        }
        return url.path == "/v1/models" || url.path == "/api/tags"
    }

    /// Strictly validates an OpenAI-compatible `/v1/models` JSON payload.
    /// Rejects non-list JSON, empty model lists, or arbitrary web apps listening on generic port 8000.
    static func validateOpenAIModelsJSON(_ data: Data) -> (defaultModel: String, count: Int)? {
        guard data.count <= maxResponseBytes,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (root["object"] as? String) == "list",
              let items = root["data"] as? [[String: Any]],
              !items.isEmpty else {
            return nil
        }
        let ids = items.compactMap { item -> String? in
            guard let id = item["id"] as? String else { return nil }
            let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        guard let first = ids.first else { return nil }
        return (first, ids.count)
    }

    /// Strictly validates an Ollama `/api/tags` JSON payload (used on port 11434).
    static func validateOllamaTagsJSON(_ data: Data) -> (defaultModel: String, count: Int)? {
        guard data.count <= maxResponseBytes,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let models = root["models"] as? [[String: Any]],
              !models.isEmpty else {
            return nil
        }
        let names = models.compactMap { item -> String? in
            guard let name = item["name"] as? String else { return nil }
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        guard let first = names.first else { return nil }
        return (first, names.count)
    }

    /// Performs a single hardened GET to `url` enforcing: `127.0.0.1` allowlist, no proxies,
    /// no HTTP redirects, `Content-Type: application/json`, 64 KiB cap, and 0.5–2.0s timeout.
    static func probeSingleEndpoint(
        port: Int,
        allowedPorts: Set<Int> = Set(defaultAllowedPorts),
        allowOllamaTags: Bool? = nil,
        timeout: TimeInterval = defaultTimeoutSeconds,
        maxBytes: Int = maxResponseBytes
    ) async -> DetectedEndpoint? {
        guard allowedPorts.contains(port) else { return nil }
        let (session, delegate) = makeHardenedSession(timeout: timeout, maxBytes: maxBytes)
        defer { session.invalidateAndCancel() }

        func readValidatedJSON(path: String) async -> Data? {
            guard let url = URL(string: "http://127.0.0.1:\(port)\(path)"),
                  isAllowedProbeURL(url, allowedPorts: allowedPorts) else {
                return nil
            }
            var req = URLRequest(url: url)
            req.httpMethod = "GET"
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            do {
                let (bytes, response) = try await session.bytes(for: req)
                guard let http = response as? HTTPURLResponse,
                      http.statusCode == 200,
                      let finalURL = http.url,
                      isAllowedProbeURL(finalURL, allowedPorts: allowedPorts),
                      let contentType = http.value(forHTTPHeaderField: "Content-Type")?.lowercased(),
                      contentType.contains("application/json") else {
                    return nil
                }
                if http.expectedContentLength > Int64(maxBytes) {
                    return nil
                }
                var data = Data()
                data.reserveCapacity(min(maxBytes, 4096))
                for try await byte in bytes {
                    if data.count >= maxBytes { return nil }
                    data.append(byte)
                }
                _ = delegate // keep delegate strongly retained for the lifetime of the session
                return data
            } catch {
                return nil
            }
        }

        // First try OpenAI-compatible `/v1/models` (works for Ollama >=0.1.24, MLX, vLLM, and other local servers).
        if let data = await readValidatedJSON(path: "/v1/models"),
           let validated = validateOpenAIModelsJSON(data) {
            return DetectedEndpoint(
                port: port,
                baseURL: "http://127.0.0.1:\(port)/v1",
                serviceKind: port == 11434 ? "Ollama (OpenAI-compatible)" : "OpenAI-compatible local server",
                defaultModel: validated.defaultModel,
                modelCount: validated.count
            )
        }
        // On Ollama's canonical port (11434), also accept `/api/tags`.
        let checkOllamaTags = allowOllamaTags ?? (port == 11434)
        if checkOllamaTags,
           let data = await readValidatedJSON(path: "/api/tags"),
           let validated = validateOllamaTagsJSON(data) {
            return DetectedEndpoint(
                port: port,
                baseURL: "http://127.0.0.1:\(port)/v1",
                serviceKind: "Ollama",
                defaultModel: validated.defaultModel,
                modelCount: validated.count
            )
        }
        return nil
    }

    /// Probes ONLY the fixed default loopback ports (`11434`, `8000`) concurrently with zero telemetry.
    static func probeDefaultEndpoints(timeout: TimeInterval = defaultTimeoutSeconds) async -> [DetectedEndpoint] {
        var found: [DetectedEndpoint] = []
        await withTaskGroup(of: DetectedEndpoint?.self) { group in
            for port in defaultAllowedPorts {
                group.addTask {
                    await probeSingleEndpoint(port: port, timeout: timeout)
                }
            }
            for await item in group {
                if let item { found.append(item) }
            }
        }
        return found.sorted { $0.port < $1.port }
    }
}

/// Step 1 CLI + localhost detection snapshot (zero login shell, zero telemetry).
struct MacOnboardingBackendCandidate: Identifiable, Equatable, Sendable {
    enum Readiness: Equatable, Sendable {
        case ready
        case needsSignIn
        case notInstalled
    }

    let id: String
    let backend: BackendKind
    let name: String
    let executablePath: String?
    let readiness: Readiness
    let statusText: String
    let setupCommand: String
}

enum MacOnboardingDiscovery {
    static let supportedCLIs: [(id: String, backend: BackendKind, binary: String, name: String, installCmd: String, signInCmd: String)] = [
        ("claude", .claudeCode, "claude", "Claude Code", "npm install -g @anthropic-ai/claude-code", "claude auth login"),
        ("copilot", .copilot, "copilot", "GitHub Copilot CLI", "npm install -g @github/copilot", "copilot login"),
        ("codex", .codex, "codex", "OpenAI Codex CLI", "npm install -g @openai/codex", "codex login"),
        ("antigravity", .antigravity, "agy", "Antigravity CLI", "Install Antigravity CLI on your Mac", "agy"),
    ]

    /// Directly detects installed CLIs via Phase 0's shell-free `ToolLocator.directFallbackPath`
    /// (NEVER executes `/bin/zsh -l` or user dotfiles, NEVER uploads telemetry).
    static func detectCLIs(
        home: String = NSHomeDirectory(),
        inheritedPATH: String? = ProcessInfo.processInfo.environment["PATH"],
        cachedStatuses: [String: BackendStatus.State] = [:]
    ) -> [MacOnboardingBackendCandidate] {
        supportedCLIs.map { spec in
            let path = ToolLocator.directFallbackPath(spec.binary, home: home, inheritedPATH: inheritedPATH)
            guard let path else {
                return MacOnboardingBackendCandidate(
                    id: spec.id,
                    backend: spec.backend,
                    name: spec.name,
                    executablePath: nil,
                    readiness: .notInstalled,
                    statusText: "Not installed",
                    setupCommand: spec.installCmd
                )
            }
            let cached = cachedStatuses[spec.id]
            let readiness: MacOnboardingBackendCandidate.Readiness
            let text: String
            switch cached {
            case .ready:
                readiness = .ready
                text = "Ready"
            case .signedOut:
                readiness = .needsSignIn
                text = "Installed · Needs sign-in"
            default:
                // Installed locally without prior failed check: show Ready (verified path) with sign-in command handy.
                readiness = .ready
                text = "Installed · Ready"
            }
            return MacOnboardingBackendCandidate(
                id: spec.id,
                backend: spec.backend,
                name: spec.name,
                executablePath: path,
                readiness: readiness,
                statusText: text,
                setupCommand: spec.signInCmd
            )
        }
    }

    /// Auto-selects the first Ready backend (CLI first, then verified `127.0.0.1` local model).
    static func recommendedBackend(
        clis: [MacOnboardingBackendCandidate],
        localEndpoints: [MacOnboardingLocalProbe.DetectedEndpoint]
    ) -> BackendKind? {
        if let firstReady = clis.first(where: { $0.readiness == .ready }) {
            return firstReady.backend
        }
        if !localEndpoints.isEmpty {
            return .localModel
        }
        return clis.first(where: { $0.readiness == .needsSignIn })?.backend
    }
}

/// Step 2 conservative 1-tap starter presets.
/// HARD SECURITY INVARIANT: NO preset may EVER enable `allowActions`, CLI permission bypasses
/// (`claudePermissionMode`, `copilotAllowTools`, `codexPermissionMode`, `agyPermissionMode`),
/// silent personal-context sharing, or silent Remote Control.
enum MacOnboardingPreset: String, CaseIterable, Identifiable, Equatable {
    case personalAssistant
    case codingHarness
    case both

    var id: String { rawValue }

    var title: String {
        switch self {
        case .personalAssistant: return "Personal Assistant"
        case .codingHarness: return "Coding Harness"
        case .both: return "Both (Personal + Coding)"
        }
    }

    var subtitle: String {
        switch self {
        case .personalAssistant:
            return "Cantrip Home with Privacy Gate Enforce. Remote Control, Act on my behalf, and personal-data sources stay OFF until you opt in."
        case .codingHarness:
            return "Agent Policy enabled with verified Seatbelt Workspace Write opt-in guidance. All CLI permission bypasses, Act on my behalf, personal context, and Remote Control stay OFF."
        case .both:
            return "Conservative union with zero cumulative permission escalation. Individually opt in to personal-data sources, CLI symlink, or Background Engine below."
        }
    }

    var systemImage: String {
        switch self {
        case .personalAssistant: return "sparkles"
        case .codingHarness: return "hammer.fill"
        case .both: return "square.stack.3d.up.fill"
        }
    }
}

/// Explicit per-item opt-in confirmations (every single one defaults to `false`).
struct MacOnboardingOptIns: Equatable {
    var memoryVault: Bool = false
    var spotlightDocuments: Bool = false
    var calendarContext: Bool = false
    var macLocation: Bool = false
    var installCLISymlink: Bool = false
    var updateShellRC: Bool = false
    var enableBackgroundEngine: Bool = false
    var enableWorkspaceWriteSandbox: Bool = false
    var workspaceWriteProjectPath: String = ""
}

struct MacOnboardingValidationError: LocalizedError, Equatable {
    let errorDescription: String?
}

/// Deterministic settings mutation plan produced by Step 2 (unit-testable without side effects).
struct MacOnboardingPresetPlan: Equatable {
    let preset: MacOnboardingPreset
    let backend: BackendKind
    let localBaseURL: String?
    let localModel: String?
    let cantripHomeEnabled: Bool
    // Hard safety invariants — always false / safe across every preset:
    let allowActions: Bool
    let claudePermissionMode: String
    let copilotAllowTools: Bool
    let codexPermissionMode: String
    let agyPermissionMode: String
    let remoteControlEnabled: Bool
    let policyEnabled: Bool
    let privacyGateMode: PrivacyGateMode
    // Explicit user opt-ins (all default false):
    let memoryEnabled: Bool
    let fileRAGEnabled: Bool
    let shareCalendar: Bool
    let shareLocation: Bool
    let installCLISymlink: Bool
    let updateShellRC: Bool
    let enableBackgroundEngine: Bool
    let workspaceWriteProjectPath: String?

    /// Fail-closed builder: when Workspace Write sandboxing is opted in on Coding Harness / Both,
    /// validates the requested project folder and throws if empty, nonexistent, or a broad system/home path
    /// rather than silently dropping the requested sandbox.
    static func validateAndBuild(
        preset: MacOnboardingPreset,
        backend: BackendKind,
        localEndpoint: MacOnboardingLocalProbe.DetectedEndpoint? = nil,
        optIns: MacOnboardingOptIns = MacOnboardingOptIns()
    ) throws -> MacOnboardingPresetPlan {
        let allowPersonalOptIns = preset == .personalAssistant || preset == .both
        let allowSandboxOptIn = preset == .codingHarness || preset == .both
        let validatedSandboxPath: String?
        if allowSandboxOptIn && optIns.enableWorkspaceWriteSandbox {
            let trimmedProject = optIns.workspaceWriteProjectPath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedProject.isEmpty else {
                throw MacOnboardingValidationError(
                    errorDescription: "Choose an existing project folder to enable Seatbelt Workspace Write, or turn off the Workspace Write toggle."
                )
            }
            validatedSandboxPath = try WorkspaceSandbox.validatedWorkspaceRoot(trimmedProject)
        } else {
            validatedSandboxPath = nil
        }
        return MacOnboardingPresetPlan(
            preset: preset,
            backend: backend,
            localBaseURL: backend == .localModel ? localEndpoint?.baseURL : nil,
            localModel: backend == .localModel ? localEndpoint?.defaultModel : nil,
            cantripHomeEnabled: preset == .personalAssistant || preset == .both,
            allowActions: false,
            claudePermissionMode: "default",
            copilotAllowTools: false,
            codexPermissionMode: "default",
            agyPermissionMode: "default",
            remoteControlEnabled: false,
            policyEnabled: true,
            privacyGateMode: .enforce,
            memoryEnabled: allowPersonalOptIns && optIns.memoryVault,
            fileRAGEnabled: allowPersonalOptIns && optIns.spotlightDocuments,
            shareCalendar: allowPersonalOptIns && optIns.calendarContext,
            shareLocation: allowPersonalOptIns && optIns.macLocation,
            installCLISymlink: preset == .both && optIns.installCLISymlink,
            updateShellRC: preset == .both && optIns.installCLISymlink && optIns.updateShellRC,
            enableBackgroundEngine: preset == .both && optIns.enableBackgroundEngine,
            workspaceWriteProjectPath: validatedSandboxPath
        )
    }

    static func build(
        preset: MacOnboardingPreset,
        backend: BackendKind,
        localEndpoint: MacOnboardingLocalProbe.DetectedEndpoint? = nil,
        optIns: MacOnboardingOptIns = MacOnboardingOptIns()
    ) -> MacOnboardingPresetPlan {
        // Non-throwing convenience strictly for callers where Workspace Write opt-in is OFF.
        var safeOptIns = optIns
        safeOptIns.enableWorkspaceWriteSandbox = false
        return try! validateAndBuild(preset: preset, backend: backend, localEndpoint: localEndpoint, optIns: safeOptIns)
    }

    /// Fail-closed application: persists Agent Policy (`enabled = true`, `privacyGate.mode = .enforce`)
    /// FIRST and throws on any save/validation/revision error BEFORE mutating any personal-context
    /// toggles or backend settings.
    @MainActor
    func apply(to settings: AppSettings = .shared, policyStore: AgentPolicyStore = .shared) throws {
        var doc = policyStore.current()
        doc.enabled = policyEnabled
        doc.privacyGate.enabled = true
        doc.privacyGate.mode = privacyGateMode
        if let sandboxPath = workspaceWriteProjectPath {
            if let idx = doc.projects.firstIndex(where: { $0.path == sandboxPath }) {
                doc.projects[idx].sandboxMode = .workspaceWrite
            } else {
                doc.projects.append(AgentPolicyProject(path: sandboxPath, sandboxMode: .workspaceWrite))
            }
        }
        _ = try policyStore.save(doc, basedOn: policyStore.exists ? doc.revision : nil)

        // Only after Agent Policy + Privacy Gate Enforce are durably persisted, apply settings:
        settings.backend = backend
        if let localBaseURL { settings.localBaseURL = localBaseURL }
        if let localModel { settings.localModel = localModel }
        settings.cantripHomeEnabled = cantripHomeEnabled
        // Hard safety invariants — never escalated by any preset:
        settings.allowActions = false
        settings.claudePermissionMode = "default"
        settings.copilotAllowTools = false
        settings.codexPermissionMode = "default"
        settings.agyPermissionMode = "default"
        settings.remoteControlEnabled = false
        // Explicit per-item opt-ins:
        settings.memoryEnabled = memoryEnabled
        settings.fileRAGEnabled = fileRAGEnabled
        settings.shareCalendar = shareCalendar
        settings.shareLocation = shareLocation
    }
}

/// Verified listener readiness snapshot required before Step 3 exposes any QR code.
struct MacOnboardingListenerReadiness: Equatable, Sendable {
    let lanReady: Bool
    let httpListenerReady: Bool
    let lanStatus: String
    let tailscaleURL: String?
    let direct: String?

    /// True ONLY when an actual Cantrip listener has bound and reached `.ready`:
    /// either the LAN TLS-PSK listener is active (`lanReady`) OR a Tailscale HTTPS route is
    /// configured AND the local loopback HTTP `NWListener` has actually bound (`httpListenerReady`).
    var hasReachableReadyListener: Bool {
        lanReady || (tailscaleURL != nil && httpListenerReady)
    }

    var activeBannerText: String {
        if lanReady { return "LAN listener active · \(lanStatus)" }
        return "Tailscale HTTPS listener active · Local HTTP listener ready"
    }
}

/// Step 3 optional two-stage pairing state machine.
/// Remote Control stays OFF by default until the user explicitly confirms Stage 1, and actual
/// listener readiness is verified before exposing the QR code or advertising an active banner.
enum MacOnboardingPairingStage: Equatable {
    case off
    case confirmingListener
    case enablingListener
    case showingQR(link: String, ticketExpiresAt: Date, listenerBanner: String, activeTickets: Int)
}

@MainActor
final class MacOnboardingPairingController: ObservableObject {
    @Published private(set) var stage: MacOnboardingPairingStage = .off
    @Published private(set) var statusMessage: String?
    @Published private(set) var errorMessage: String?

    private let store: PairingTicketStore

    init(store: PairingTicketStore = .shared) {
        self.store = store
    }

    /// User taps "Pair iPhone / Watch" -> moves strictly to Stage 1 confirmation (does NOT enable Remote Control yet).
    func beginPairIntent() {
        errorMessage = nil
        statusMessage = nil
        stage = .confirmingListener
    }

    /// User cancels Stage 1 -> returns to `.off` with Remote Control still OFF.
    func cancelPairIntent() {
        errorMessage = nil
        statusMessage = nil
        stage = .off
    }

    /// Stage 1 explicit confirmation -> mints a 5-minute single-use ticket first, enables Remote Control,
    /// awaits verified listener readiness (LAN or verified ready loopback HTTP for Tailscale), and exposes
    /// the QR only after the listener is actually bound. On ANY failure, revokes tickets and turns Remote Control OFF.
    func confirmEnableListenerAndMintTicket(
        tokenProvider: () -> String?,
        enableRemoteControl: () -> Void,
        disableRemoteControl: () -> Void,
        waitForListenerReady: () async -> MacOnboardingListenerReadiness,
        pairDirectProvider: (PairingTicket) -> String? = { _ in nil },
        hostName: String? = nil
    ) async {
        errorMessage = nil
        statusMessage = nil

        // 1. Obtain token & mint single-use ticket BEFORE enabling network exposure.
        guard let token = tokenProvider(), !token.isEmpty else {
            errorMessage = "Could not obtain the host pairing token. Remote Control remains OFF."
            stage = .off
            return
        }
        guard let issued = store.issue(forToken: token) else {
            errorMessage = "Could not generate a single-use pairing ticket. Remote Control remains OFF."
            stage = .off
            return
        }

        // 2. Enable Remote Control and await verified listener startup (handling the 250ms debounce).
        stage = .enablingListener
        enableRemoteControl()
        let readiness = await waitForListenerReady()
        guard readiness.hasReachableReadyListener else {
            _ = store.revokeAll()
            disableRemoteControl()
            errorMessage = "Listener did not finish binding (port may be occupied or network unavailable). Remote Control was turned back OFF."
            stage = .off
            return
        }

        let pairDirect = readiness.lanReady ? pairDirectProvider(issued) : nil
        let effectiveTailscaleURL = readiness.httpListenerReady ? readiness.tailscaleURL : nil
        guard effectiveTailscaleURL != nil || pairDirect != nil else {
            _ = store.revokeAll()
            disableRemoteControl()
            errorMessage = "Could not start a reachable pairing bootstrap route. Remote Control was turned back OFF."
            stage = .off
            return
        }

        let link = CantripCLI.pairingTicketLink(
            name: hostName ?? HostControl.hostName,
            ticket: issued.ticket,
            expiresAt: issued.expiresAt,
            url: effectiveTailscaleURL,
            direct: readiness.lanReady ? readiness.direct : nil,
            pairDirect: pairDirect
        )
        stage = .showingQR(
            link: link,
            ticketExpiresAt: issued.expiresAt,
            listenerBanner: readiness.activeBannerText,
            activeTickets: store.activeCount()
        )
        statusMessage = "Single-use QR ticket active for 5 minutes (never embeds your long-lived bearer token)."
    }

    /// Immediately revokes all pending QR tickets without disabling already-paired devices.
    func revokePendingTickets() {
        let count = store.revokeAll()
        statusMessage = count == 0
            ? "No pending pairing codes were active."
            : "Revoked \(count) pending pairing code(s)."
        stage = .confirmingListener
    }

    /// Rotates the bearer token (revoking all pending tickets and disconnecting paired devices) and returns to Stage 1.
    func rotateToken(performRotate: () -> Bool) {
        _ = store.revokeAll()
        if performRotate() {
            statusMessage = "Pairing token rotated and all pending QR tickets revoked."
            stage = .confirmingListener
        } else {
            errorMessage = "Could not rotate pairing token."
        }
    }
}
