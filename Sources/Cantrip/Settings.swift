import Foundation
import Security
import ServiceManagement
import LocalAuthentication

enum BackendKind: String, CaseIterable, Identifiable {
    case claudeCode = "Claude Code"
    case copilot = "Copilot"
    case copilotRemote = "Copilot Remote"
    case codex = "Codex"
    case antigravity = "Antigravity"
    case acp = "ACP"
    case localModel = "Local Model"
    var id: String { rawValue }
}

/// A council seat: a backend plus a model override, so the same backend
/// can appear twice with different models (e.g. Copilot · gpt-5.6-sol AND
/// Copilot · claude-opus-4.8).
struct CouncilMember: Codable, Equatable, Identifiable {
    var backend: String     // BackendKind rawValue
    var model: String       // model override; empty = backend's configured model
    var id: String { backend + "|" + model }
    var kind: BackendKind? { BackendKind(rawValue: backend) }

    var label: String {
        let name = kind?.rawValue ?? backend
        return model.isEmpty ? name : "\(name) · \(model)"
    }
}

/// UserDefaults-backed settings.
final class AppSettings: ObservableObject {
    static let shared = AppSettings()
    private static let isXCTestHost: Bool = CantripPaths.isXCTestHost
    private let d: UserDefaults = CantripPaths.defaults
    private let launchAtLoginBundlePathKey = "launchAtLoginBundlePath"
    @Published private(set) var launchAtLoginError: String?
    @Published private(set) var remoteControlError: String?
    @Published private(set) var remoteControlCredentialRevision = 0

    /// Opt-in for loopback HTTP through Tailscale and encrypted Bonjour LAN access.
    @Published var remoteControlEnabled: Bool {
        didSet { d.set(remoteControlEnabled, forKey: "remoteControlEnabled") }
    }
    /// Cantrip's interface on this Mac: the floating panel, or Cantrip Gateway's Home window
    /// (`HomeWindow`, macOS 26). Both run on this host; the window talks to its server on loopback.
    @Published var interfaceMode: InterfaceMode {
        didSet { d.set(interfaceMode.rawValue, forKey: "interfaceMode") }
    }
    @Published var remoteControlPort: Int {
        didSet { d.set(remoteControlPort, forKey: "remoteControlPort") }
    }
    /// Fixed port for the encrypted (TLS-PSK) LAN listener, so a client can save this Mac's
    /// direct address (e.g. through a Tailscale subnet router). 0 = automatic (dynamic) port.
    @Published var remoteLANPort: Int {
        didSet { d.set(remoteLANPort, forKey: "remoteLANPort") }
    }
    /// Cantrip's Settings window is open: the loopback server keeps running for it, even with
    /// Remote control off and the panel as the interface. Not saved.
    @Published var localSettingsWindowOpen = false
    /// Where the encrypted LAN listener is actually listening; nil while it is off.
    @Published private(set) var remoteLANStatus: RemoteLANStatus?
    /// Permanent hidden session used by Cantrip Agent's focused Home mode.
    @Published var cantripHomeEnabled: Bool {
        didSet { d.set(cantripHomeEnabled, forKey: "cantripHomeEnabled") }
    }
    /// How many Home background jobs may run at once, each in its own hidden session.
    @Published var cantripHomeParallelRuns: Int {
        didSet {
            let clamped = min(max(cantripHomeParallelRuns, 1),
                              CantripHomeBackgroundRunner.maximumParallelLimit)
            if clamped != cantripHomeParallelRuns { cantripHomeParallelRuns = clamped }
            d.set(cantripHomeParallelRuns, forKey: "cantripHomeParallelRuns")
        }
    }
    /// Whether Home background jobs (scheduled tasks, Proactive Scout, automated incidents) post
    /// Mac banners and iPhone push notifications when they finish or hand off to a tab. Off by
    /// default so routine background jobs stay quiet; input-needed approval prompts still notify.
    @Published var cantripHomeBackgroundNotifications: Bool {
        didSet { d.set(cantripHomeBackgroundNotifications, forKey: "cantripHomeBackgroundNotifications") }
    }

    /// Daily cleanup of agent session folders and worktrees nothing uses (`StorageUpkeep`).
    @Published var storageUpkeepEnabled: Bool {
        didSet { d.set(storageUpkeepEnabled, forKey: "storageUpkeepEnabled") }
    }
    /// The daily cleanup also removes simulators the pool didn't make (`SimulatorPool.sweep`).
    @Published var storageSimulatorCleanup: Bool {
        didSet { d.set(storageSimulatorCleanup, forKey: "storageSimulatorCleanup") }
    }
    /// The simulator pool's one iPhone and its iOS version (empty: the newest that runs it), and the
    /// iPhone Duo's iOS version when a lease names none (`SimulatorPool.Policy`).
    @Published var simulatorPoolPhone: String {
        didSet { d.set(simulatorPoolPhone, forKey: SimulatorPool.Policy.Key.phone) }
    }
    @Published var simulatorPoolPhoneOS: String {
        didSet { d.set(simulatorPoolPhoneOS, forKey: SimulatorPool.Policy.Key.phoneOS) }
    }
    @Published var simulatorPoolDuoOS: String {
        didSet { d.set(simulatorPoolDuoOS, forKey: SimulatorPool.Policy.Key.duoOS) }
    }
    /// Pool simulators booted at once, the free memory (GB) one needs to boot, and how long a lease
    /// waits in line for room (`SimulatorPool.Policy`).
    @Published var simulatorPoolMaxBooted: Int {
        didSet { d.set(simulatorPoolMaxBooted, forKey: SimulatorPool.Policy.Key.maxBooted) }
    }
    @Published var simulatorPoolMinFreeMemoryGB: Int {
        didSet { d.set(simulatorPoolMinFreeMemoryGB, forKey: SimulatorPool.Policy.Key.minFreeMemoryGB) }
    }
    @Published var simulatorPoolWaitMinutes: Int {
        didSet { d.set(simulatorPoolWaitMinutes, forKey: SimulatorPool.Policy.Key.waitMinutes) }
    }
    /// Minutes a pool simulator stays booted with no lease before it's shut down.
    @Published var simulatorPoolIdleMinutes: Int {
        didSet { d.set(simulatorPoolIdleMinutes, forKey: SimulatorPool.Policy.Key.idleMinutes) }
    }
    /// Days an unused Copilot session folder is kept before the cleanup removes it.
    @Published var storageSessionRetentionDays: Int {
        didSet {
            let range = StorageUpkeep.sessionRetentionDays
            let clamped = min(max(storageSessionRetentionDays, range.lowerBound), range.upperBound)
            if clamped != storageSessionRetentionDays { storageSessionRetentionDays = clamped }
            d.set(storageSessionRetentionDays, forKey: "storageSessionRetentionDays")
        }
    }
    /// Optional local or mounted folder for periodic online SQLite backups (`sqlite3_backup_*`).
    /// Empty string disables backups by default (never hardcoded to any external path).
    @Published var stateBackupDirectory: String {
        didSet {
            let trimmed = stateBackupDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed != stateBackupDirectory { stateBackupDirectory = trimmed }
            d.set(stateBackupDirectory, forKey: "stateBackupDirectory")
        }
    }
    /// Hours between automatic online SQLite backups when `stateBackupDirectory` is set.
    @Published var stateBackupIntervalHours: Int {
        didSet {
            let range = StateBackup.intervalHoursRange
            let clamped = min(max(stateBackupIntervalHours, range.lowerBound), range.upperBound)
            if clamped != stateBackupIntervalHours { stateBackupIntervalHours = clamped }
            d.set(stateBackupIntervalHours, forKey: "stateBackupIntervalHours")
        }
    }

    /// Cantrip's OpenAI-compatible API on loopback (`OpenAIEndpoint`). Off until turned on.
    @Published var openAIEndpointEnabled: Bool {
        didSet { d.set(openAIEndpointEnabled, forKey: "openAIEndpointEnabled") }
    }
    @Published var openAIEndpointPort: Int {
        didSet { d.set(openAIEndpointPort, forKey: "openAIEndpointPort") }
    }
    /// The model requests without one run with, as `backend:model` (e.g. `copilot:gpt-5.6-sol`).
    /// It applies when that backend answers; empty uses the backend's own default, as tabs do.
    @Published var openAIEndpointModel: String {
        didSet { d.set(openAIEndpointModel, forKey: "openAIEndpointModel") }
    }
    /// Effort and Copilot context tier that go with `openAIEndpointModel`.
    @Published var openAIEndpointEffort: String {
        didSet { d.set(openAIEndpointEffort, forKey: "openAIEndpointEffort") }
    }
    @Published var openAIEndpointContextTier: String {
        didSet { d.set(openAIEndpointContextTier, forKey: "openAIEndpointContextTier") }
    }
    /// Bumped when the endpoint key changes, so the running endpoint picks it up.
    @Published private(set) var openAIEndpointKeyRevision = 0
    /// Where the endpoint is listening, or why it isn't.
    @Published private(set) var openAIEndpointListeningPort: Int?
    @Published private(set) var openAIEndpointError: String?

    func reportOpenAIEndpoint(listening port: Int?, error: String?) {
        openAIEndpointListeningPort = port
        openAIEndpointError = error
    }

    var openAIEndpointStatusText: String {
        if let error = openAIEndpointError { return error }
        guard openAIEndpointEnabled else { return "Off." }
        guard let port = openAIEndpointListeningPort else { return "Starting…" }
        let chain = openAIEndpointChain().map(\.label).joined(separator: ", then ")
        return "Listening at http://127.0.0.1:\(port)/v1 · \(chain)"
    }

    /// The key requests that come through a proxy must send; nil when none is set.
    var openAIEndpointKey: String? {
        (try? OpenAIEndpointCredentials.load()).flatMap { $0?.isEmpty == false ? $0 : nil }
    }

    /// Makes a new endpoint key and returns it (shown once), or nil if the Keychain refused it.
    func generateOpenAIEndpointKey() -> String? {
        guard let key = RemoteControlCredentials.generate(),
              OpenAIEndpointCredentials.store(key) == errSecSuccess else { return nil }
        openAIEndpointKeyRevision += 1
        return key
    }

    func clearOpenAIEndpointKey() {
        OpenAIEndpointCredentials.delete()
        openAIEndpointKeyRevision += 1
    }

    var remoteControlToken: String {
        do { return try RemoteControlCredentials.load() ?? "" }
        catch {
            MacAttention.report(.keychain)
            return ""
        }
    }

    @discardableResult
    func ensureRemoteControlToken() -> String? {
        do {
            if let existing = try RemoteControlCredentials.load(), !existing.isEmpty {
                remoteControlError = nil
                return existing
            }
        } catch {
            // A headless host reached over SSH can't use the locked login Keychain.
            if HostMode.isHeadless { return useRemoteTokenFile(because: "Keychain unavailable (\(error.localizedDescription))") }
            MacAttention.report(.keychain)
            remoteControlError = "Keychain access is blocked. Review Cantrip's access on the Mac; the existing pairing token was not replaced."
            return nil
        }
        guard let token = RemoteControlCredentials.generate() else {
            remoteControlError = "Could not generate a secure pairing token."
            return nil
        }
        let status = RemoteControlCredentials.store(token)
        guard status == errSecSuccess else {
            if HostMode.isHeadless { return useRemoteTokenFile(because: "Keychain save failed (OSStatus \(status))") }
            remoteControlError = "Could not save the pairing token in Keychain (OSStatus \(status))."
            return nil
        }
        remoteControlError = nil
        remoteControlCredentialRevision += 1
        return token
    }

    /// Replaces the pairing token in whichever store holds it; paired devices must pair again.
    @discardableResult
    func regenerateRemoteControlToken() -> Bool {
        guard let token = RemoteControlCredentials.generate() else {
            remoteControlError = "Could not generate a secure pairing token."
            return false
        }
        return replaceRemoteControlToken(with: token)
    }

    /// A new random pairing token (not saved).
    static func makePairingToken() -> String? { RemoteControlCredentials.generate() }

    /// Saves `token` as the pairing token (a new one, or the previous one when a paired device's
    /// replacement is undone) and immediately revokes the old token on the active remote server.
    @discardableResult
    func replaceRemoteControlToken(with token: String, except keeping: RemoteRequestConnection? = nil, sparingClients: Bool = false) -> Bool {
        PairingTicketStore.shared.revokeAll()
        let status = RemoteControlCredentials.store(token)
        if status == errSecSuccess {
            remoteControlError = nil
            RemoteControlServer.activeServer?.revokeTokenImmediately(newToken: token, except: keeping, sparingClients: sparingClients)
            remoteControlCredentialRevision += 1
            return true
        }
        if HostMode.isHeadless, !RemoteTokenFile.inUse {
            let saved = useRemoteTokenFile(because: "Keychain save failed (OSStatus \(status))", token: token) != nil
            if saved {
                RemoteControlServer.activeServer?.revokeTokenImmediately(newToken: token, except: keeping, sparingClients: sparingClients)
            }
            return saved
        }
        remoteControlError = RemoteTokenFile.inUse
            ? "Could not save the pairing token file at \(RemoteTokenFile.url.path)."
            : "Could not save the pairing token in Keychain (OSStatus \(status))."
        return false
    }

    /// Moves the token to a file only this user can read. From then on the app uses it too.
    private func useRemoteTokenFile(because reason: String, token: String? = nil) -> String? {
        do {
            if token == nil, let existing = try RemoteTokenFile.load() {
                remoteControlError = nil
                return existing
            }
            guard let token = token ?? RemoteControlCredentials.generate() else {
                remoteControlError = "Could not generate a secure pairing token."
                return nil
            }
            try RemoteTokenFile.store(token)
            Log.write("remote-control: \(reason); the pairing token is now in \(RemoteTokenFile.url.path)")
            remoteControlError = nil
            remoteControlCredentialRevision += 1
            return token
        } catch {
            remoteControlError = "Could not save the pairing token file at \(RemoteTokenFile.url.path): \(error.localizedDescription)"
            return nil
        }
    }

    func reportRemoteControlError(_ message: String?) {
        remoteControlError = message
    }

    func reportRemoteLANStatus(_ status: RemoteLANStatus?) {
        if remoteLANStatus != status { remoteLANStatus = status }
    }

    @Published var backend: BackendKind {
        didSet { d.set(backend.rawValue, forKey: "backend") }
    }
    /// Path to the `claude` binary. Empty = auto-detect via login shell.
    @Published var claudePath: String {
        didSet {
            d.set(claudePath, forKey: "claudePath")
            claudeCatalogUpdatedAt = nil
        }
    }
    /// Working directory for Claude Code runs (its tool/file context).
    @Published var claudeWorkdir: String {
        didSet { d.set(claudeWorkdir, forKey: "claudeWorkdir") }
    }
    /// Model passed to claude via --model. Empty = account default.
    /// Aliases (sonnet, opus, haiku, fable) resolve to the newest in family.
    @Published var claudeModel: String {
        didSet { d.set(claudeModel, forKey: "claudeModel") }
    }
    static let claudeModelAliases = ["sonnet", "opus", "haiku", "fable", "opusplan", "sonnet[1m]"]
    /// Reasoning effort passed as --effort. Empty = CLI default.
    @Published var claudeEffort: String {
        didSet { d.set(claudeEffort, forKey: "claudeEffort") }
    }
    static let claudeEffortLevels: [(value: String, label: String)] = [
        ("", "Default"),
        ("low", "Low — fast & cheap"),
        ("medium", "Medium"),
        ("high", "High — deeper reasoning"),
        ("xhigh", "Extra high"),
        ("max", "Max — thinks hardest"),
    ]
    /// Claude Code --permission-mode. In headless runs nobody can approve
    /// prompts, so tools are denied unless this loosens the policy.
    @Published var claudePermissionMode: String {
        didSet { d.set(claudePermissionMode, forKey: "claudePermissionMode") }
    }
    static let claudePermissionModes: [(value: String, label: String)] = [
        ("default", "Safe — answers only, no actions"),
        ("acceptEdits", "Allow file edits"),
        ("bypassPermissions", "Allow everything (run commands, send messages…)"),
    ]
    /// Path to the `copilot` binary. Empty = auto-detect.
    @Published var copilotPath: String {
        didSet {
            d.set(copilotPath, forKey: "copilotPath")
            copilotCatalogUpdatedAt = nil
        }
    }
    /// host:port of a Copilot CLI ACP server (`copilot --acp --port N`).
    /// It binds loopback by default, so remote instances are reached via
    /// a tunnel (ssh -L / tailscale) — the address here is where the
    /// tunnel lands, e.g. 127.0.0.1:3000.
    @Published var acpAddress: String {
        didSet { d.set(acpAddress, forKey: "acpAddress") }
    }
    /// Default Agent Client Protocol (ACP) profile ID for new tabs using the generic ACP backend.
    @Published var acpDefaultProfileID: String {
        didSet { d.set(acpDefaultProfileID, forKey: "acpDefaultProfileID") }
    }
    /// Saved + auto-detected ACP agent profiles (`ACPAgentProfileStore`).
    @Published var acpProfiles: [ACPAgentProfile] = []
    var effectiveACPProfiles: [ACPAgentProfile] {
        ACPAgentProfileStore.shared.effectiveProfiles()
    }
    var acpModelCatalog: [CopilotModelInfo] {
        effectiveACPProfiles.map { profile in
            CopilotModelInfo(id: profile.id, displayName: profile.name, contextWindow: nil, reasoningEfforts: [], contextTiers: [])
        }
    }
    func acpProfileLabel(_ id: String) -> String {
        if let match = effectiveACPProfiles.first(where: { $0.id == id }) {
            return match.name
        }
        return id
    }
    func reloadACPProfiles() {
        acpProfiles = ACPAgentProfileStore.shared.loadProfiles()
    }
    /// Optional model override passed as --model.
    @Published var copilotModel: String {
        didSet { d.set(copilotModel, forKey: "copilotModel") }
    }
    /// Pass --allow-all-tools so Copilot can run tools headlessly.
    @Published var copilotAllowTools: Bool {
        didSet { d.set(copilotAllowTools, forKey: "copilotAllowTools") }
    }
    /// Reasoning effort passed as --reasoning-effort. Empty = default.
    @Published var copilotEffort: String {
        didSet { d.set(copilotEffort, forKey: "copilotEffort") }
    }
    static let copilotEffortLevels: [(value: String, label: String)] = [
        ("", "Default"),
        ("low", "Low — fast & cheap"),
        ("medium", "Medium"),
        ("high", "High — deeper reasoning"),
        ("xhigh", "XHigh — very high reasoning"),
        ("max", "Max — maximum reasoning"),
        ("none", "None — no reasoning"),
        ("minimal", "Minimal"),
    ]
    /// Context tier passed as --context. Empty = ~/.copilot/settings.json default.
    @Published var copilotContextTier: String {
        didSet { d.set(copilotContextTier, forKey: "copilotContextTier") }
    }
    /// Let Copilot delegate to subagents, guided toward token-saving uses.
    /// Off removes the subagent tools from the session entirely.
    /// Auto-fork: a queued message sent with Auto delivery that the planner rates independent
    /// starts in a child tab on its own (ChildTabCoordinator.considerAutoFork).
    @Published var childTabsAutoFork: Bool {
        didSet { d.set(childTabsAutoFork, forKey: "childTabsAutoFork") }
    }
    /// Muse (the user's Meta Muse agent, through muse-cli): `@muse` messages and feeds. Off by default.
    @Published var museEnabled: Bool {
        didSet {
            d.set(museEnabled, forKey: "museEnabled")
            if oldValue != museEnabled { Task { @MainActor in MuseConnector.shared.settingsChanged() } }
        }
    }
    /// Muse with muse-cli's made-up demo account instead of the real one (no login, no network).
    @Published var museDemo: Bool {
        didSet {
            d.set(museDemo, forKey: "museDemo")
            if oldValue != museDemo { Task { @MainActor in MuseConnector.shared.settingsChanged() } }
        }
    }
    /// Local full-duplex voice relay to a Studio MLX worker (off by default; falls back to on-device voice).
    @Published var duplexVoiceEnabled: Bool {
        didSet { d.set(duplexVoiceEnabled, forKey: "duplexVoiceEnabled") }
    }
    /// Local or Tailscale base URL of the Studio MLX duplex worker (never a public cloud endpoint).
    @Published var duplexVoiceWorkerURL: String {
        didSet { d.set(duplexVoiceWorkerURL, forKey: "duplexVoiceWorkerURL") }
    }
    /// Cantrip model option for the Full-Duplex Voice brain: "" / "fast" / "standard" / "deep" /
    /// "auto" / "<backend>" / "<backend>:<tier-or-model>" (e.g. "claude:fast", "antigravity:fast",
    /// "codex:fast", "local"). Empty defaults to Cantrip's Fast tier on the active backend + backup chain.
    @Published var duplexVoiceModel: String {
        didSet { d.set(duplexVoiceModel, forKey: "duplexVoiceModel") }
    }
    /// Optional reasoning effort override for the Full-Duplex Voice brain ("" = tier/model default).
    @Published var duplexVoiceEffort: String {
        didSet { d.set(duplexVoiceEffort, forKey: "duplexVoiceEffort") }
    }
    /// Child tabs one tab may run at once (`ChildTabCapacity`).
    @Published var childTabsPerParentLimit: Int {
        didSet {
            let clamped = min(max(childTabsPerParentLimit, 1), ChildTabCapacity.maximumPerParent)
            if clamped != childTabsPerParentLimit { childTabsPerParentLimit = clamped }
            d.set(childTabsPerParentLimit, forKey: "childTabsPerParentLimit")
        }
    }
    /// Child tabs running at once across all tabs; auto-fork starts fewer while the Mac is busy.
    @Published var childTabsOverallLimit: Int {
        didSet {
            let clamped = min(max(childTabsOverallLimit, 1), ChildTabCapacity.maximumOverall)
            if clamped != childTabsOverallLimit { childTabsOverallLimit = clamped }
            d.set(childTabsOverallLimit, forKey: "childTabsOverallLimit")
        }
    }
    /// Stack finished remote-pushing child tabs of one repository, test once, and push together.
    @Published var childTabsLandingLine: Bool {
        didSet { d.set(childTabsLandingLine, forKey: "childTabsLandingLine") }
    }
    /// Heavy builds on this Mac take turns for a few slots (`BuildQueue`); off by default.
    @Published var buildQueueEnabled: Bool {
        didSet {
            d.set(buildQueueEnabled, forKey: "buildQueueEnabled")
            if HostMode.isHostProcess { BuildQueue.apply(enabled: buildQueueEnabled) }
        }
    }
    /// Builds at once while the queue is on; one while the Mac is busy or short of memory.
    @Published var buildQueueSlots: Int {
        didSet {
            let clamped = min(max(buildQueueSlots, 1), BuildQueue.maximumSlots)
            if clamped != buildQueueSlots { buildQueueSlots = clamped }
            d.set(buildQueueSlots, forKey: "buildQueueSlots")
        }
    }
    /// Long turns in project and child tabs continue in a fresh context from a checkpoint the
    /// agent writes (`ContextCheckpoint`), once their context passes `contextCheckpointTokens`.
    @Published var contextCheckpointsEnabled: Bool {
        didSet { d.set(contextCheckpointsEnabled, forKey: ContextCheckpointPolicy.Key.enabled) }
    }
    @Published var contextCheckpointTokens: Int {
        didSet {
            let range = ContextCheckpointPolicy.contextTokenRange
            let clamped = min(max(contextCheckpointTokens, range.lowerBound), range.upperBound)
            if clamped != contextCheckpointTokens { contextCheckpointTokens = clamped }
            d.set(contextCheckpointTokens, forKey: ContextCheckpointPolicy.Key.contextTokens)
        }
    }
    @Published var copilotAllowSubagents: Bool {
        didSet { d.set(copilotAllowSubagents, forKey: "copilotAllowSubagents") }
    }
    /// Opt Copilot sessions into MCP Apps so tools such as Mobbin's searches
    /// return interactive views that render inline in the chat.
    @Published var copilotMCPApps: Bool {
        didSet { d.set(copilotMCPApps, forKey: "copilotMCPApps") }
    }
    /// Fetch Open Graph metadata and preview images on the Mac for public web links in replies.
    @Published var linkPreviewsEnabled: Bool {
        didSet { d.set(linkPreviewsEnabled, forKey: "linkPreviewsEnabled") }
    }
    /// Keeps the backends' CLIs (Copilot, Claude Code, Codex, Antigravity) current with their own
    /// `update` commands, checking each one afterwards (`BackendUpdater`).
    @Published var backendAutoUpdate: Bool {
        didSet { d.set(backendAutoUpdate, forKey: "backendAutoUpdate") }
    }
    /// Publishes the voice API to signed Apple Watch requests on the internet (Tailscale Funnel,
    /// port 10000). Off by default: watches then reach the Mac through the iPhone's Tailscale.
    @Published var watchInternetRouteEnabled: Bool {
        didSet { d.set(watchInternetRouteEnabled, forKey: "watchInternetRouteEnabled") }
    }
    /// Minutes a tab's Copilot runtime may sit idle before Cantrip stops it to free memory;
    /// the next prompt resumes the same session in a new runtime. 0 keeps runtimes running.
    @Published var copilotIdleReleaseMinutes: Int {
        didSet { d.set(copilotIdleReleaseMinutes, forKey: "copilotIdleReleaseMinutes") }
    }
    static let copilotIdleReleaseChoices: [(minutes: Int, label: String)] = [
        (10, "10 minutes"), (30, "30 minutes"), (60, "1 hour"), (120, "2 hours"), (0, "Never"),
    ]
    /// Cached account model list from the configured Copilot runtime.
    @Published var copilotAvailableModels: [String] {
        didSet { d.set(copilotAvailableModels, forKey: "copilotAvailableModels") }
    }
    /// Per-model metadata matching copilotAvailableModels.
    @Published var copilotModelCatalog: [CopilotModelInfo] {
        didSet {
            if let data = try? JSONEncoder().encode(copilotModelCatalog) {
                d.set(data, forKey: "copilotModelCatalog")
            }
        }
    }
    @Published private(set) var copilotRefreshInFlight = false
    @Published private(set) var copilotModelRefreshError: String?
    @Published private(set) var copilotCatalogUpdatedAt: Date? {
        didSet { d.set(copilotCatalogUpdatedAt, forKey: "copilotCatalogUpdatedAt") }
    }

    /// Claude Code's models (from its `initialize` reply) for per-tab model settings.
    @Published var claudeModelCatalog: [CopilotModelInfo] {
        didSet {
            if let data = try? JSONEncoder().encode(claudeModelCatalog) { d.set(data, forKey: "claudeModelCatalog") }
        }
    }
    @Published var claudeRefreshInFlight = false
    @Published var claudeModelRefreshError: String?
    @Published var claudeCatalogUpdatedAt: Date? {
        didSet { d.set(claudeCatalogUpdatedAt, forKey: "claudeCatalogUpdatedAt") }
    }

    func copilotModelInfo(_ id: String) -> CopilotModelInfo? {
        copilotModelCatalog.first { $0.id == id }
    }
    /// Council seats for multi-model runs (backend + model pairs).
    @Published var councilMembers: [CouncilMember] {
        didSet {
            if let data = try? JSONEncoder().encode(councilMembers) {
                d.set(data, forKey: "councilMembers")
            }
        }
    }
    /// When councils convene: "planReview" (default — execution prompts
    /// go straight to the single worker) or "always".
    @Published var councilScope: String {
        didSet { d.set(councilScope, forKey: "councilScope") }
    }
    /// The backups, in order, a run moves through when the backend and model it's on report a
    /// usage limit (`BackendFallback`): each a backend with the model and effort it runs. A backend
    /// can be listed more than once with different models, the Mac's own included. Empty = off:
    /// the run stops with the error.
    @Published var limitFallbackEntries: [FallbackEntry] {
        didSet {
            let cleaned = Self.fallbackEntries(limitFallbackEntries)
            // Setting a property inside its own didSet doesn't run didSet again.
            if cleaned != limitFallbackEntries { limitFallbackEntries = cleaned }
            if let data = try? JSONEncoder().encode(cleaned) { d.set(data, forKey: "limitFallbackEntries") }
            // Builds from before entries read the backend list.
            d.set(cleaned.map(\.backend), forKey: "limitFallbackBackends")
            var remembered = limitFallbackModels
            for (backend, entry) in Self.firstEntries(cleaned) { remembered[backend] = entry.selection }
            if remembered != limitFallbackModels { limitFallbackModels = remembered }
        }
    }

    /// The chain's backends in order (a backend twice when it's listed twice). Setting it keeps
    /// each entry's model: a backend's entries are reused in order, extra ones get its remembered
    /// model, and entries of a backend the list names fewer times stay after it, so a client that
    /// knows only backends can reorder the chain without collapsing a backend's models.
    var limitFallbackBackends: [String] {
        get { limitFallbackEntries.map(\.backend) }
        set { limitFallbackEntries = Self.entries(forBackends: newValue, current: limitFallbackEntries, remembered: limitFallbackModels) }
    }

    /// Each backend's model and effort as a backup, by BackendKind rawValue: its first entry in the
    /// chain, remembered when the backend is removed so adding it back restores them. Setting it
    /// (older clients and settings files) updates each backend's first entry.
    @Published var limitFallbackModels: [String: SessionModelSelection] {
        didSet {
            if let data = try? JSONEncoder().encode(limitFallbackModels) { d.set(data, forKey: "limitFallbackModels") }
            var synced = limitFallbackEntries
            var seen = Set<String>()
            for index in synced.indices where seen.insert(synced[index].backend).inserted {
                let chosen = limitFallbackModels[synced[index].backend]
                synced[index].model = chosen?.model ?? ""
                synced[index].effort = chosen?.effort ?? ""
            }
            if synced != limitFallbackEntries { limitFallbackEntries = synced }
        }
    }

    /// Each backend's models per model tier (fast, standard, deep), first choice first. Only the
    /// edited cells are kept; the rest follow `ModelTierMap.defaults`.
    @Published var modelTiers = ModelTierMap() {
        didSet { d.set(try? JSONEncoder().encode(modelTiers), forKey: "modelTiers") }
    }
    /// Opt-in Smart tier routing reserves automatic Fast downgrades for bounded lookups.
    @Published var smartTierRoutingEnabled: Bool {
        didSet { d.set(smartTierRoutingEnabled, forKey: "smartTierRoutingEnabled") }
    }
    @Published var adaptivePromptConstruction: Bool {
        didSet { d.set(adaptivePromptConstruction, forKey: AdaptivePrompt.preference) }
    }

    /// Known backends only, in the order given, without repeating a backend and model.
    static func fallbackEntries(_ raw: [FallbackEntry]) -> [FallbackEntry] {
        var seen = Set<FallbackEntry>()
        return raw.map { FallbackEntry(backend: $0.backend, model: $0.model.trimmingCharacters(in: .whitespaces),
                                       effort: $0.effort.trimmingCharacters(in: .whitespaces)) }
            .filter { $0.kind != nil && seen.insert(FallbackEntry(backend: $0.backend, model: $0.model)).inserted }
    }

    /// Known backends only, each once, in the order given (the chain before entries).
    static func fallbackChain(_ raw: [String]) -> [String] {
        var seen = Set<String>()
        return raw.filter { BackendKind(rawValue: $0) != nil && seen.insert($0).inserted }
    }

    private static func firstEntries(_ entries: [FallbackEntry]) -> [(String, FallbackEntry)] {
        var seen = Set<String>()
        return entries.compactMap { seen.insert($0.backend).inserted ? ($0.backend, $0) : nil }
    }

    /// A chain from a list of backends (see `limitFallbackBackends`).
    static func entries(forBackends names: [String], current: [FallbackEntry],
                        remembered: [String: SessionModelSelection]) -> [FallbackEntry] {
        let known = names.filter { BackendKind(rawValue: $0) != nil }
        var pools = Dictionary(grouping: current, by: \.backend)
        var result: [FallbackEntry] = []
        var last: [String: Int] = [:]
        for name in known {
            if let pool = pools[name], let first = pool.first {
                result.append(first)
                pools[name] = Array(pool.dropFirst())
            } else {
                let chosen = remembered[name]
                result.append(FallbackEntry(backend: name, model: chosen?.model ?? "", effort: chosen?.effort ?? ""))
            }
            last[name] = result.count - 1
        }
        for (name, index) in last.sorted(by: { $0.value > $1.value }) {
            if let rest = pools[name], !rest.isEmpty { result.insert(contentsOf: rest, at: index + 1) }
        }
        return result
    }
    /// Union of the account models' advertised reasoning efforts.
    @Published var copilotEffortChoices: [String] {
        didSet { d.set(copilotEffortChoices, forKey: "copilotEffortChoices") }
    }
    /// Union of the account models' advertised context tiers.
    @Published var copilotContextTierChoices: [String] {
        didSet { d.set(copilotContextTierChoices, forKey: "copilotContextTierChoices") }
    }
    /// Path to the `codex` binary. Empty = login-shell lookup.
    @Published var codexPath: String {
        didSet { d.set(codexPath, forKey: "codexPath") }
    }
    /// Optional model override passed as -m (e.g. gpt-5-codex).
    /// Codex's reasoning effort (empty = the model's default).
    @Published var codexEffort: String {
        didSet { d.set(codexEffort, forKey: "codexEffort") }
    }
    /// "default": commands and edits run in Codex's workspace sandbox and each one asks Cantrip.
    /// "bypassPermissions": no sandbox and no prompts (Codex's full access), like Act on my behalf.
    @Published var codexPermissionMode: String {
        didSet { d.set(codexPermissionMode, forKey: "codexPermissionMode") }
    }
    @Published var codexModel: String {
        didSet { d.set(codexModel, forKey: "codexModel") }
    }
    /// Path to the `agy` binary. Empty = login-shell lookup.
    @Published var agyPath: String {
        didSet { d.set(agyPath, forKey: "agyPath") }
    }
    /// Optional model override passed as --model (from `agy models`).
    @Published var agyModel: String {
        didSet { d.set(agyModel, forKey: "agyModel") }
    }
    /// Reasoning effort passed as --effort (low, medium, high).
    @Published var agyEffort: String {
        didSet { d.set(agyEffort, forKey: "agyEffort") }
    }
    /// Permission mode for `agy` ("default", "sandbox", "bypassPermissions").
    @Published var agyPermissionMode: String {
        didSet { d.set(agyPermissionMode, forKey: "agyPermissionMode") }
    }
    /// Model slugs advertised by `agy models`, used until the first lookup
    /// (`refreshAntigravityModels`) replaces them with the signed-in account's list.
    static let agyDefaultModels: [String] = [
        "gemini-4-neon-high",
        "gemini-4-neon-xhigh",
        "gemini-4-neon-medium",
        "gemini-4-neon-low",
        "gemini-4-carbon-medium",
        "gemini-4-carbon-high",
        "gemini-4-carbon-low",
        "gemini-4-hydrogen-high",
        "gemini-4-hydrogen-xhigh",
        "gemini-4-hydrogen-medium",
        "gemini-4-hydrogen-low",
        "claude-opus-5-5-low",
        "claude-opus-5-5-medium",
        "claude-opus-5-5-high",
        "claude-sonnet-5-5-low",
        "claude-sonnet-5-5-medium",
        "claude-sonnet-5-5-high",
    ]
    static let agyDefaultModelNames: [String: String] = [
        "gemini-4-neon-high": "Gemini 4 Neon (High)",
        "gemini-4-neon-xhigh": "Gemini 4 Neon (XHigh)",
        "gemini-4-neon-medium": "Gemini 4 Neon (Medium)",
        "gemini-4-neon-low": "Gemini 4 Neon (Low)",
        "gemini-4-carbon-medium": "Gemini 4 Carbon (Medium)",
        "gemini-4-carbon-high": "Gemini 4 Carbon (High)",
        "gemini-4-carbon-low": "Gemini 4 Carbon (Low)",
        "gemini-4-hydrogen-high": "Gemini 4 Hydrogen (High)",
        "gemini-4-hydrogen-xhigh": "Gemini 4 Hydrogen (XHigh)",
        "gemini-4-hydrogen-medium": "Gemini 4 Hydrogen (Medium)",
        "gemini-4-hydrogen-low": "Gemini 4 Hydrogen (Low)",
        "claude-opus-5-5-low": "Claude Opus 5.5 (Low)",
        "claude-opus-5-5-medium": "Claude Opus 5.5 (Medium)",
        "claude-opus-5-5-high": "Claude Opus 5.5 (High)",
        "claude-sonnet-5-5-low": "Claude Sonnet 5.5 (Low)",
        "claude-sonnet-5-5-medium": "Claude Sonnet 5.5 (Medium)",
        "claude-sonnet-5-5-high": "Claude Sonnet 5.5 (High)",
    ]
    /// Opt-in: Antigravity's Gemini Flash also routes, plans and checks "Done when" for tabs on
    /// other backends (their messages then go to Google). Off: only Antigravity tabs use it.
    @Published var agyAuxiliaryRouting: Bool {
        didSet { d.set(agyAuxiliaryRouting, forKey: "agyAuxiliaryRouting") }
    }
    /// Opt-in: memory consolidation runs on Antigravity's Gemini Flash first (the vault's notes
    /// then go to Google). Off: memory stays on Cantrip's own Claude Code / Copilot pass.
    @Published var agyMemoryConsolidation: Bool {
        didSet { d.set(agyMemoryConsolidation, forKey: "agyMemoryConsolidation") }
    }
    @Published var agyAvailableModels: [String] {
        didSet { d.set(agyAvailableModels, forKey: "agyAvailableModels") }
    }
    /// Display names from `agy models`, keyed by slug.
    @Published var agyModelNames: [String: String] = [:] {
        didSet { d.set(agyModelNames, forKey: "agyModelNames") }
    }
    @Published var agyCatalogUpdatedAt: Date? = nil
    /// Codex's models from the app server's `model/list`, with their efforts.
    @Published var codexAvailableModels: [CodexModel] = [] {
        didSet { d.set(try? JSONEncoder().encode(codexAvailableModels), forKey: "codexAvailableModels") }
    }
    @Published var codexCatalogUpdatedAt: Date? = nil
    @Published var codexRefreshInFlight = false
    @Published var codexModelRefreshError: String? = nil
    @Published var agyRefreshInFlight = false
    @Published var agyModelRefreshError: String? = nil
    /// OpenAI-compatible base URL, e.g. http://hermes.local:8000/v1
    @Published var localBaseURL: String {
        didSet { d.set(localBaseURL, forKey: "localBaseURL") }
    }
    @Published var localModel: String {
        didSet { d.set(localModel, forKey: "localModel") }
    }
    @Published var localAPIKey: String {
        didSet { d.set(localAPIKey, forKey: "localAPIKey") }
    }
    @Published var localSystemPrompt: String {
        didSet { d.set(localSystemPrompt, forKey: "localSystemPrompt") }
    }
    /// Global autonomy switch: let any CLI backend take actions without
    /// per-tool approval (claude --permission-mode bypassPermissions,
    /// copilot --allow-all-tools). Overrides the per-backend settings.
    @Published var allowActions: Bool {
        didSet { d.set(allowActions, forKey: "allowActions") }
    }
    /// Attach the user's current location as context to every query.
    @Published var shareLocation: Bool {
        didSet { d.set(shareLocation, forKey: "shareLocation") }
    }
    /// Inject file-content excerpts (Spotlight index) matching queries.
    @Published var fileRAGEnabled: Bool {
        didSet { d.set(fileRAGEnabled, forKey: "fileRAGEnabled") }
    }
    /// Attach upcoming calendar events (via Calendar.app AppleScript).
    @Published var shareCalendar: Bool {
        didSet { d.set(shareCalendar, forKey: "shareCalendar") }
    }
    /// Attach a screenshot of the screen (taken when the panel is summoned).
    @Published var attachScreen: Bool {
        didSet { d.set(attachScreen, forKey: "attachScreen") }
    }
    /// Voice mode: speak replies aloud and auto-listen for follow-ups.
    @Published var voiceMode: Bool {
        didSet { d.set(voiceMode, forKey: "voiceMode") }
    }
    /// Whole-panel opacity (0.5–1.0).
    @Published var panelOpacity: Double {
        didSet { d.set(panelOpacity, forKey: "panelOpacity") }
    }
    /// Memory vault: folder of markdown notes backends read & maintain.
    @Published var memoryEnabled: Bool {
        didSet { d.set(memoryEnabled, forKey: "memoryEnabled") }
    }
    @Published var memoryPath: String {
        didSet { d.set(memoryPath, forKey: "memoryPath") }
    }
    /// Pick RETRIEVED memory snippets with a local SQLite full-text index (`MemorySearchIndex`)
    /// instead of counting words. Off by default; the index is derived from the vault.
    @Published var memorySearchIndex: Bool {
        didSet { d.set(memorySearchIndex, forKey: "memorySearchIndex") }
    }
    /// Link new or changed skills in Cantrip's skills library on their own (`SkillsAutoLink`),
    /// instead of waiting for `cantrip skills sync` or Relink. Off by default.
    @Published var skillsAutoLink: Bool {
        didSet { d.set(skillsAutoLink, forKey: "skillsAutoLink") }
    }
    /// Code mode (`CodeMode`): backends get `cantrip_code` to chain read-only tool calls in one
    /// program. Off by default.
    @Published var codeModeEnabled: Bool {
        didSet {
            d.set(codeModeEnabled, forKey: CodeMode.settingKey)
            if oldValue != codeModeEnabled { CodeMode.settingChanged(codeModeEnabled) }
        }
    }
    /// A build disk (a NAS, say) exported to every agent as `CANTRIP_BUILD_ROOT`: build scripts
    /// put large output there and build locally whenever it isn't mounted. Empty: build locally.
    @Published var buildRoot: String {
        didSet {
            d.set(buildRoot, forKey: "buildRoot")
            BuildCaches.exportBuildRoot(buildRoot, replacing: true)
        }
    }

    /// Default model from ~/.copilot/settings.json, if set.
    var copilotFileDefaultModel: String? {
        copilotFileSetting("model")
    }

    /// Default context tier from ~/.copilot/settings.json, if set.
    var copilotFileContextTier: String? {
        copilotFileSetting("contextTier")
    }

    /// Remote polls read these per tab, so the file is parsed again only after it changes.
    private let copilotFileLock = NSLock()
    private var copilotFileCache: (modified: Date, size: Int, object: [String: Any]?)?

    private func copilotFileSetting(_ key: String) -> String? {
        let path = NSHomeDirectory() + "/.copilot/settings.json"
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let modified = attributes[.modificationDate] as? Date else { return nil }
        let size = (attributes[.size] as? NSNumber)?.intValue ?? -1
        let object: [String: Any]? = copilotFileLock.withLock {
            if let cache = copilotFileCache, cache.modified == modified, cache.size == size {
                return cache.object
            }
            let parsed = FileManager.default.contents(atPath: path)
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            copilotFileCache = (modified, size, parsed)
            return parsed
        }
        guard let value = object?[key] as? String, !value.isEmpty else { return nil }
        return value
    }

    /// The model Copilot will actually use: the override if set,
    /// otherwise the default from ~/.copilot/settings.json.
    var effectiveCopilotModel: String? {
        let override = copilotModel.trimmingCharacters(in: .whitespaces)
        return override.isEmpty ? copilotFileDefaultModel : override
    }

    var effectiveCopilotContextTier: String? {
        let override = copilotContextTier.trimmingCharacters(in: .whitespaces)
        return override.isEmpty ? copilotFileContextTier : override
    }

    func refreshCopilotModels(
        using loader: (String, @escaping (Result<[CopilotModelInfo], Error>) -> Void) -> Void = CopilotModelFetcher.fetch
    ) {
        guard !copilotRefreshInFlight else { return }
        copilotRefreshInFlight = true
        copilotModelRefreshError = nil
        let configured = copilotPath.trimmingCharacters(in: .whitespaces)
        let command = ToolLocator.shared.copilotCommand(configured: configured)
        loader(command) { [weak self] result in
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.copilotRefreshInFlight = false
                guard self.copilotPath.trimmingCharacters(in: .whitespaces) == configured else {
                    self.copilotModelRefreshError = "Copilot path changed during refresh. Refresh again for the new installation."
                    return
                }
                switch result {
                case .success(let catalog) where !catalog.isEmpty:
                    self.copilotModelCatalog = catalog
                    self.copilotAvailableModels = catalog.map(\.id)
                    self.copilotEffortChoices = CopilotModelInfo.choices(
                        supported: nil, fallback: catalog.flatMap { $0.reasoningEfforts ?? [] }, selected: "")
                    self.copilotContextTierChoices = CopilotModelInfo.choices(
                        supported: nil, fallback: catalog.flatMap { $0.contextTiers ?? [] }, selected: "")
                    self.copilotCatalogUpdatedAt = Date()
                    Log.write("model discovery: found \(catalog.count) entries via Copilot runtime")
                case .success, .failure:
                    let error: CopilotModelError
                    if case .failure(let failure) = result {
                        error = (failure as? CopilotModelError) ?? .runtime
                    } else {
                        error = .response
                    }
                    self.copilotModelRefreshError = error.localizedDescription
                    Log.write("model discovery failed: \(error.rawValue); keeping cached catalog")
                }
            }
        }
    }

    func refreshCopilotModelsIfNeeded() {
        if copilotCatalogUpdatedAt.map({ Date().timeIntervalSince($0) < 6 * 60 * 60 }) != true {
            refreshCopilotModels()
        }
    }

    /// Backend + current model, for pickers and badges.
    func backendLabel(_ kind: BackendKind) -> String {
        switch kind {
        case .claudeCode:
            let model = claudeModel.trimmingCharacters(in: .whitespaces)
            return model.isEmpty ? "Claude Code" : "Claude Code · \(model)"
        case .copilot:
            if let model = effectiveCopilotModel { return "Copilot · \(model)" }
            return "Copilot"
        case .copilotRemote:
            let address = acpAddress.trimmingCharacters(in: .whitespaces)
            return "Copilot Remote · \(address.isEmpty ? "127.0.0.1:3000" : address)"
        case .codex:
            let model = codexModel.trimmingCharacters(in: .whitespaces)
            return model.isEmpty ? "Codex" : "Codex · \(codexModelLabel(model))"
        case .antigravity:
            let model = agyModel.trimmingCharacters(in: .whitespaces)
            return model.isEmpty ? "Antigravity" : "Antigravity · \(agyModelLabel(model))"
        case .acp:
            if let profile = ACPAgentProfileStore.shared.profile(id: nil, defaultID: acpDefaultProfileID) {
                return "ACP · \(profile.name)"
            }
            return "ACP"
        case .localModel:
            return "Local · \(localModel)"
        }
    }

    // MARK: - Dotfile config (~/.cantriprc)

    private var rcURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cantriprc")
    }

    /// Settings by their ~/.cantriprc names; `cantrip config` reads and writes the same names.
    var dotfileValues: [String: Any] {
        [
            "backend": backend.rawValue,
            "claudePath": claudePath, "claudeWorkdir": claudeWorkdir,
            "claudeModel": claudeModel, "claudePermissionMode": claudePermissionMode,
            "claudeEffort": claudeEffort,
            "copilotPath": copilotPath, "copilotModel": copilotModel,
            "acpAddress": acpAddress,
            "acpDefaultProfileID": acpDefaultProfileID,
            "copilotAllowTools": copilotAllowTools, "copilotEffort": copilotEffort,
            "copilotContextTier": copilotContextTier,
            "codexPath": codexPath, "codexModel": codexModel, "codexEffort": codexEffort,
            "codexPermissionMode": codexPermissionMode,
            "agyPath": agyPath, "agyModel": agyModel,
            "agyEffort": agyEffort, "agyPermissionMode": agyPermissionMode,
            "localBaseURL": localBaseURL, "localModel": localModel,
            "localSystemPrompt": localSystemPrompt,
            "councilScope": councilScope, "limitFallbackBackends": limitFallbackBackends,
            "limitFallbackModels": limitFallbackModels.mapValues { ["model": $0.model, "effort": $0.effort] },
            "limitFallbackEntries": limitFallbackEntries.map { ["backend": $0.backend, "model": $0.model, "effort": $0.effort] },
            "modelTiers": modelTiers.overrides.mapValues { $0.mapValues { $0.map { ["model": $0.model, "effort": $0.effort] } } },
            "allowActions": allowActions, "shareLocation": shareLocation,
            "shareCalendar": shareCalendar, "attachScreen": attachScreen,
            "voiceMode": voiceMode, "memoryEnabled": memoryEnabled,
            "memoryPath": memoryPath, "memorySearchIndex": memorySearchIndex, "skillsAutoLink": skillsAutoLink, "codeModeEnabled": codeModeEnabled,
            "buildRoot": buildRoot, "fileRAGEnabled": fileRAGEnabled,
            "panelOpacity": panelOpacity,
            "remoteControlEnabled": remoteControlEnabled,
            "remoteControlPort": remoteControlPort,
            "remoteLANPort": remoteLANPort,
            "cantripHomeEnabled": cantripHomeEnabled,
            "cantripHomeParallelRuns": cantripHomeParallelRuns,
            "cantripHomeBackgroundNotifications": cantripHomeBackgroundNotifications,
            "copilotAllowSubagents": copilotAllowSubagents,
            "copilotMCPApps": copilotMCPApps,
            "agyAuxiliaryRouting": agyAuxiliaryRouting,
            "agyMemoryConsolidation": agyMemoryConsolidation,
            "smartTierRoutingEnabled": smartTierRoutingEnabled,
            AdaptivePrompt.preference: adaptivePromptConstruction,
            "interfaceMode": interfaceMode.rawValue,
            "childTabsAutoFork": childTabsAutoFork,
            "museEnabled": museEnabled,
            "museDemo": museDemo,
            "childTabsPerParentLimit": childTabsPerParentLimit,
            "childTabsOverallLimit": childTabsOverallLimit,
            "childTabsLandingLine": childTabsLandingLine,
            "buildQueueEnabled": buildQueueEnabled,
            "buildQueueSlots": buildQueueSlots,
            ContextCheckpointPolicy.Key.enabled: contextCheckpointsEnabled,
            ContextCheckpointPolicy.Key.contextTokens: contextCheckpointTokens,
            "linkPreviewsEnabled": linkPreviewsEnabled,
            "backendAutoUpdate": backendAutoUpdate,
            "watchInternetRouteEnabled": watchInternetRouteEnabled,
            "copilotIdleReleaseMinutes": copilotIdleReleaseMinutes,
            "storageUpkeepEnabled": storageUpkeepEnabled,
            "storageSessionRetentionDays": storageSessionRetentionDays,
            "storageSimulatorCleanup": storageSimulatorCleanup,
            "stateBackupDirectory": stateBackupDirectory,
            "stateBackupIntervalHours": stateBackupIntervalHours,
            "simulatorPoolPhone": simulatorPoolPhone,
            "simulatorPoolPhoneOS": simulatorPoolPhoneOS,
            "simulatorPoolDuoOS": simulatorPoolDuoOS,
            "simulatorPoolMaxBooted": simulatorPoolMaxBooted,
            "simulatorPoolMinFreeMemoryGB": simulatorPoolMinFreeMemoryGB,
            "simulatorPoolWaitMinutes": simulatorPoolWaitMinutes,
            "simulatorPoolIdleMinutes": simulatorPoolIdleMinutes,
            "openAIEndpointEnabled": openAIEndpointEnabled,
            "openAIEndpointPort": openAIEndpointPort,
            "openAIEndpointModel": openAIEndpointModel,
            "openAIEndpointEffort": openAIEndpointEffort,
            "openAIEndpointContextTier": openAIEndpointContextTier,
            "duplexVoiceEnabled": duplexVoiceEnabled,
            "duplexVoiceWorkerURL": duplexVoiceWorkerURL,
            "duplexVoiceModel": duplexVoiceModel,
            "duplexVoiceEffort": duplexVoiceEffort,
        ]
    }

    func exportDotfile() {
        if let data = try? JSONSerialization.data(
            withJSONObject: dotfileValues, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: rcURL)
            Log.write("dotfile: exported to \(rcURL.path)")
        }
    }

    func importDotfile() {
        guard let data = try? Data(contentsOf: rcURL),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            Log.write("dotfile: nothing to import at \(rcURL.path)")
            return
        }
        applySettings(dict)
        Log.write("dotfile: imported from \(rcURL.path)")
    }

    /// Applies settings by their ~/.cantriprc names and returns the names it accepted; unknown
    /// names and values of the wrong type are skipped.
    @discardableResult
    func applySettings(_ dict: [String: Any]) -> [String] {
        var applied: [String] = []
        func str(_ key: String, _ apply: (String) -> Void) {
            if let v = dict[key] as? String { apply(v); applied.append(key) }
        }
        func bool(_ key: String, _ apply: (Bool) -> Void) {
            if let v = dict[key] as? NSNumber, CFGetTypeID(v) == CFBooleanGetTypeID() {
                apply(v.boolValue); applied.append(key)
            }
        }
        func int(_ key: String, _ range: ClosedRange<Int>, _ apply: (Int) -> Void) {
            if let v = dict[key] as? NSNumber, CFGetTypeID(v) != CFBooleanGetTypeID(),
               v.doubleValue == Double(v.intValue), range.contains(v.intValue) {
                apply(v.intValue); applied.append(key)
            }
        }
        if let raw = dict["backend"] as? String, let kind = BackendKind(rawValue: raw) {
            backend = kind
            applied.append("backend")
        }
        str("claudePath") { self.claudePath = $0 }
        str("claudeWorkdir") { self.claudeWorkdir = $0 }
        str("claudeModel") { self.claudeModel = $0 }
        str("claudePermissionMode") { self.claudePermissionMode = $0 }
        str("claudeEffort") { self.claudeEffort = $0 }
        str("copilotPath") { self.copilotPath = $0 }
        str("acpAddress") { self.acpAddress = $0 }
        str("acpDefaultProfileID") { self.acpDefaultProfileID = $0 }
        str("copilotModel") { self.copilotModel = $0 }
        bool("copilotAllowTools") { self.copilotAllowTools = $0 }
        str("copilotEffort") { self.copilotEffort = $0 }
        str("copilotContextTier") { self.copilotContextTier = $0 }
        str("codexPath") { self.codexPath = $0 }
        str("codexModel") { self.codexModel = $0 }
        str("codexEffort") { self.codexEffort = $0 }
        if let mode = dict["codexPermissionMode"] as? String, ["default", "bypassPermissions"].contains(mode) {
            codexPermissionMode = mode
            applied.append("codexPermissionMode")
        }
        str("agyPath") { self.agyPath = $0 }
        str("agyModel") { self.agyModel = $0 }
        str("agyEffort") { self.agyEffort = $0 }
        str("agyPermissionMode") { self.agyPermissionMode = $0 }
        str("localBaseURL") { self.localBaseURL = $0 }
        str("localModel") { self.localModel = $0 }
        str("localSystemPrompt") { self.localSystemPrompt = $0 }
        str("councilScope") { self.councilScope = $0 }
        if let raw = dict["limitFallbackModels"] as? [String: [String: String]],
           raw.keys.allSatisfy({ BackendKind(rawValue: $0) != nil }) {
            limitFallbackModels = raw.compactMapValues {
                let selection = SessionModelSelection(model: $0["model"] ?? "", effort: $0["effort"] ?? "", contextTier: "")
                return selection.model.isEmpty && selection.effort.isEmpty ? nil : selection
            }
            applied.append("limitFallbackModels")
        }
        if let raw = dict["limitFallbackBackends"] as? [String], raw.allSatisfy({ BackendKind(rawValue: $0) != nil }) {
            limitFallbackBackends = raw
            applied.append("limitFallbackBackends")
        }
        // Older ~/.cantriprc files name one backend.
        if let raw = dict["limitFallbackBackend"] as? String, raw.isEmpty || BackendKind(rawValue: raw) != nil {
            limitFallbackBackends = raw.isEmpty ? [] : [raw]
            applied.append("limitFallbackBackend")
        }
        // The whole chain, last, so it wins over the backend list and models above.
        if let raw = dict["limitFallbackEntries"] as? [[String: String]],
           raw.allSatisfy({ BackendKind(rawValue: $0["backend"] ?? "") != nil }) {
            limitFallbackEntries = raw.map { FallbackEntry(backend: $0["backend"] ?? "", model: $0["model"] ?? "", effort: $0["effort"] ?? "") }
            applied.append("limitFallbackEntries")
        }
        // Edited tier cells; a file without the key leaves the map alone.
        if let raw = dict["modelTiers"] as? [String: [String: [[String: String]]]] {
            modelTiers = ModelTierMap.cleaned(raw.mapValues { $0.mapValues { $0.map {
                ModelTierChoice(model: $0["model"] ?? "", effort: $0["effort"] ?? "")
            } } })
            applied.append("modelTiers")
        }
        bool("allowActions") { self.allowActions = $0 }
        bool("shareLocation") { self.shareLocation = $0 }
        bool("shareCalendar") { self.shareCalendar = $0 }
        bool("attachScreen") { self.attachScreen = $0 }
        bool("voiceMode") { self.voiceMode = $0 }
        bool("memoryEnabled") { self.memoryEnabled = $0 }
        str("memoryPath") { self.memoryPath = $0 }
        bool("memorySearchIndex") { self.memorySearchIndex = $0 }
        bool("skillsAutoLink") { self.skillsAutoLink = $0 }
        bool("codeModeEnabled") { self.codeModeEnabled = $0 }
        str("buildRoot") { self.buildRoot = $0 }
        bool("fileRAGEnabled") { self.fileRAGEnabled = $0 }
        bool("remoteControlEnabled") { self.remoteControlEnabled = $0 }
        bool("cantripHomeEnabled") { self.cantripHomeEnabled = $0 }
        bool("cantripHomeBackgroundNotifications") { self.cantripHomeBackgroundNotifications = $0 }
        bool("copilotAllowSubagents") { self.copilotAllowSubagents = $0 }
        bool("copilotMCPApps") { self.copilotMCPApps = $0 }
        bool("agyAuxiliaryRouting") { self.agyAuxiliaryRouting = $0 }
        bool("agyMemoryConsolidation") { self.agyMemoryConsolidation = $0 }
        bool("smartTierRoutingEnabled") { self.smartTierRoutingEnabled = $0 }
        bool(AdaptivePrompt.preference) { self.adaptivePromptConstruction = $0 }
        if let raw = dict["interfaceMode"] as? String, let mode = InterfaceMode(rawValue: raw) {
            interfaceMode = mode
            applied.append("interfaceMode")
        }
        bool("childTabsAutoFork") { self.childTabsAutoFork = $0 }
        bool("museEnabled") { self.museEnabled = $0 }
        bool("museDemo") { self.museDemo = $0 }
        int("childTabsPerParentLimit", 1...ChildTabCapacity.maximumPerParent) { self.childTabsPerParentLimit = $0 }
        int("childTabsOverallLimit", 1...ChildTabCapacity.maximumOverall) { self.childTabsOverallLimit = $0 }
        bool("childTabsLandingLine") { self.childTabsLandingLine = $0 }
        bool("buildQueueEnabled") { self.buildQueueEnabled = $0 }
        int("buildQueueSlots", 1...BuildQueue.maximumSlots) { self.buildQueueSlots = $0 }
        bool(ContextCheckpointPolicy.Key.enabled) { self.contextCheckpointsEnabled = $0 }
        int(ContextCheckpointPolicy.Key.contextTokens, ContextCheckpointPolicy.contextTokenRange) { self.contextCheckpointTokens = $0 }
        bool("linkPreviewsEnabled") { self.linkPreviewsEnabled = $0 }
        bool("backendAutoUpdate") { self.backendAutoUpdate = $0 }
        bool("watchInternetRouteEnabled") { self.watchInternetRouteEnabled = $0 }
        int("cantripHomeParallelRuns", 1...CantripHomeBackgroundRunner.maximumParallelLimit) {
            self.cantripHomeParallelRuns = $0
        }
        int("copilotIdleReleaseMinutes", 0...1440) { self.copilotIdleReleaseMinutes = $0 }
        bool("storageUpkeepEnabled") { self.storageUpkeepEnabled = $0 }
        int("storageSessionRetentionDays", StorageUpkeep.sessionRetentionDays) {
            self.storageSessionRetentionDays = $0
        }
        bool("storageSimulatorCleanup") { self.storageSimulatorCleanup = $0 }
        str("stateBackupDirectory") { self.stateBackupDirectory = $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        int("stateBackupIntervalHours", StateBackup.intervalHoursRange) { self.stateBackupIntervalHours = $0 }
        if let phone = (dict["simulatorPoolPhone"] as? String)?.trimmingCharacters(in: .whitespaces), !phone.isEmpty {
            simulatorPoolPhone = phone
            applied.append("simulatorPoolPhone")
        }
        str("simulatorPoolPhoneOS") { self.simulatorPoolPhoneOS = $0.trimmingCharacters(in: .whitespaces) }
        str("simulatorPoolDuoOS") { self.simulatorPoolDuoOS = $0.trimmingCharacters(in: .whitespaces) }
        int("simulatorPoolMaxBooted", SimulatorPool.Policy.maxBootedRange) { self.simulatorPoolMaxBooted = $0 }
        int("simulatorPoolMinFreeMemoryGB", SimulatorPool.Policy.minFreeMemoryRange) { self.simulatorPoolMinFreeMemoryGB = $0 }
        int("simulatorPoolWaitMinutes", SimulatorPool.Policy.waitRange) { self.simulatorPoolWaitMinutes = $0 }
        int("simulatorPoolIdleMinutes", SimulatorPool.Policy.idleRange) { self.simulatorPoolIdleMinutes = $0 }
        bool("openAIEndpointEnabled") { self.openAIEndpointEnabled = $0 }
        int("openAIEndpointPort", 1...65535) { self.openAIEndpointPort = $0 }
        // "copilot:gpt-5.6-sol", a bare backend name, or empty for the backend's default.
        if let raw = dict["openAIEndpointModel"] as? String {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || HostControl.backend(named: String(trimmed.split(separator: ":", maxSplits: 1)[0])) != nil {
                openAIEndpointModel = trimmed
                applied.append("openAIEndpointModel")
            }
        }
        str("openAIEndpointEffort") { self.openAIEndpointEffort = $0.trimmingCharacters(in: .whitespaces) }
        str("openAIEndpointContextTier") { self.openAIEndpointContextTier = $0.trimmingCharacters(in: .whitespaces) }
        bool("duplexVoiceEnabled") { self.duplexVoiceEnabled = $0 }
        str("duplexVoiceWorkerURL") { self.duplexVoiceWorkerURL = $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        if let raw = dict["duplexVoiceModel"] as? String {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if DuplexVoiceBrainPlanner.isValidModelSpec(trimmed) {
                duplexVoiceModel = trimmed
                applied.append("duplexVoiceModel")
            }
        }
        str("duplexVoiceEffort") { self.duplexVoiceEffort = $0.trimmingCharacters(in: .whitespaces).lowercased() }
        int("remoteControlPort", 1...65535) { self.remoteControlPort = $0 }
        int("remoteLANPort", 0...65535) { self.remoteLANPort = $0 }
        if let opacity = dict["panelOpacity"] as? NSNumber, CFGetTypeID(opacity) != CFBooleanGetTypeID(),
           opacity.doubleValue.isFinite {
            panelOpacity = min(max(opacity.doubleValue, 0.5), 1.0)
            applied.append("panelOpacity")
        }
        return applied
    }

    /// Launch at login via SMAppService (source of truth is the system).
    var launchAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            objectWillChange.send()
            do {
                if newValue {
                    if SMAppService.mainApp.status == .enabled,
                       d.string(forKey: launchAtLoginBundlePathKey) != Bundle.main.bundlePath {
                        try SMAppService.mainApp.unregister()
                    }
                    registerCurrentBundleForLogin(retryOnce: true)
                } else {
                    try SMAppService.mainApp.unregister()
                    d.removeObject(forKey: launchAtLoginBundlePathKey)
                    launchAtLoginError = nil
                    Log.write("launchAtLogin: unregistered")
                }
            } catch {
                recordLaunchAtLoginFailure(error)
            }
        }
    }

    /// Existing registrations can retain the URL of an older checkout.
    /// Refresh once per bundle path so login always opens this exact build.
    func refreshLaunchAtLoginRegistrationIfNeeded() {
        guard SMAppService.mainApp.status == .enabled else {
            d.removeObject(forKey: launchAtLoginBundlePathKey)
            return
        }
        let currentPath = Bundle.main.bundlePath
        guard d.string(forKey: launchAtLoginBundlePathKey) != currentPath else { return }
        do {
            try SMAppService.mainApp.unregister()
            registerCurrentBundleForLogin(retryOnce: true)
        } catch {
            recordLaunchAtLoginFailure(error)
        }
    }

    private func registerCurrentBundleForLogin(retryOnce: Bool) {
        do {
            try SMAppService.mainApp.register()
            d.set(Bundle.main.bundlePath, forKey: launchAtLoginBundlePathKey)
            launchAtLoginError = nil
            Log.write("launchAtLogin: registered \(Bundle.main.bundlePath)")
        } catch {
            recordLaunchAtLoginFailure(error)
            guard retryOnce else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                self?.registerCurrentBundleForLogin(retryOnce: false)
            }
        }
    }

    private func recordLaunchAtLoginFailure(_ error: Error) {
        let message = "Launch at login could not be updated: \(error.localizedDescription)"
        launchAtLoginError = message
        Log.write("launchAtLogin failed: \(error.localizedDescription)")
    }

    /// Why this process must not open its settings: it has a bundle ID without being an app. A test
    /// or QA binary takes the ID of a folder macOS reads as a bundle (one holding Info.plist or
    /// Resources/Info.plist), and with Cantrip's its writes would land in Cantrip.app's real
    /// settings. Nil for Cantrip.app and for binaries without a bundle.
    static func borrowedIdentityProblem(bundleIdentifier: String?, bundlePath: String) -> String? {
        guard let bundleIdentifier, URL(fileURLWithPath: bundlePath).pathExtension != "app" else { return nil }
        return "This process has the bundle ID \(bundleIdentifier) from \(bundlePath) without being an app, "
            + "so it would change that app's real settings. Run it from a folder without an Info.plist."
    }

    /// The settings naming a CLI's executable; empty means auto-detect.
    static let cliPathKeys = ["claudePath", "copilotPath", "codexPath", "agyPath"]
    /// Stand-ins tests and QA hosts use so they never start a real CLI.
    static let placeholderCLIPaths: Set<String> = ["/usr/bin/false", "/bin/false", "/usr/bin/true", "/bin/true"]

    /// Why `path` can't be run as a CLI, or nil when it can be used: empty (auto-detect), a bare
    /// command name (looked up on PATH), or an executable file.
    static func unusableCLIPath(_ path: String, fileManager: FileManager = .default) -> String? {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let expanded = (trimmed as NSString).expandingTildeInPath
        guard expanded.hasPrefix("/") else { return nil }
        let resolved = URL(fileURLWithPath: expanded).resolvingSymlinksInPath().path
        if placeholderCLIPaths.contains(expanded) || placeholderCLIPaths.contains(resolved) {
            return "a test placeholder, not the CLI"
        }
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: expanded, isDirectory: &isDirectory) else { return "it doesn't exist" }
        guard !isDirectory.boolValue, fileManager.isExecutableFile(atPath: expanded) else { return "it isn't an executable" }
        return nil
    }

    /// Clears CLI paths that can't run, so each of those CLIs is auto-detected instead, and returns
    /// what it cleared. A path that runs is left alone.
    @discardableResult
    static func repairCLIPaths(in defaults: UserDefaults,
                               fileManager: FileManager = .default) -> [(key: String, path: String, reason: String)] {
        cliPathKeys.compactMap { key in
            guard let path = defaults.string(forKey: key), let reason = unusableCLIPath(path, fileManager: fileManager) else {
                return nil
            }
            defaults.set("", forKey: key)
            return (key, path, reason)
        }
    }

    /// Fresh installs default all four personal-context toggles (`shareLocation`, `fileRAGEnabled`,
    /// `shareCalendar`, `memoryEnabled`) to OFF (opt-in). Existing upgraded installs whose
    /// `UserDefaults` already hold earlier Cantrip preferences preserve their pre-upgrade `true`
    /// default for any unset keys among those four, and explicit saved values always win.
    static let privacyDefaultsMigratedKey = "cantripPrivacyDefaultsMigratedV1"
    private static let legacyInstallIndicatorKeys = [
        "backend", "claudeWorkdir", "remoteControlEnabled", "cantripHomeEnabled",
        "memoryPath", "copilotModel", "claudeModel", "panelOpacity",
        "allowActions", "remoteControlPort",
    ]
    private static let personalContextKeys = [
        "shareLocation", "fileRAGEnabled", "shareCalendar", "memoryEnabled",
    ]

    struct PersonalContextDefaults: Equatable {
        let shareLocation: Bool
        let fileRAGEnabled: Bool
        let shareCalendar: Bool
        let memoryEnabled: Bool
    }

    static func resolvePersonalContextDefaults(in defaults: UserDefaults) -> PersonalContextDefaults {
        if !defaults.bool(forKey: privacyDefaultsMigratedKey) {
            let isExistingInstall = legacyInstallIndicatorKeys.contains { defaults.object(forKey: $0) != nil }
            if isExistingInstall {
                for key in personalContextKeys where defaults.object(forKey: key) == nil {
                    defaults.set(true, forKey: key)
                }
            }
            defaults.set(true, forKey: privacyDefaultsMigratedKey)
        }
        return PersonalContextDefaults(
            shareLocation: defaults.object(forKey: "shareLocation") == nil ? false : defaults.bool(forKey: "shareLocation"),
            fileRAGEnabled: defaults.object(forKey: "fileRAGEnabled") == nil ? false : defaults.bool(forKey: "fileRAGEnabled"),
            shareCalendar: defaults.object(forKey: "shareCalendar") == nil ? false : defaults.bool(forKey: "shareCalendar"),
            memoryEnabled: defaults.object(forKey: "memoryEnabled") == nil ? false : defaults.bool(forKey: "memoryEnabled")
        )
    }

    /// `shared` everywhere; the parity gate makes one per saved configuration.
    init() {
        if !Self.isXCTestHost,
           let problem = Self.borrowedIdentityProblem(bundleIdentifier: Bundle.main.bundleIdentifier,
                                                      bundlePath: Bundle.main.bundlePath) {
            FileHandle.standardError.write(Data(("cantrip: " + problem + "\n").utf8))
            exit(78)
        }
        for repaired in Self.repairCLIPaths(in: d) {
            Log.write("settings: \(repaired.key) was \(repaired.path) (\(repaired.reason)); the CLI is auto-detected instead")
        }
        remoteControlEnabled = d.bool(forKey: "remoteControlEnabled")
        interfaceMode = InterfaceMode(rawValue: d.string(forKey: "interfaceMode") ?? "") ?? .panel
        let storedRemotePort = d.integer(forKey: "remoteControlPort")
        remoteControlPort = storedRemotePort == 0 ? 8765 : storedRemotePort
        remoteLANPort = min(max(d.integer(forKey: "remoteLANPort"), 0), 65535)
        cantripHomeEnabled = d.bool(forKey: "cantripHomeEnabled")
        cantripHomeBackgroundNotifications = d.bool(forKey: "cantripHomeBackgroundNotifications")
        storageUpkeepEnabled = d.object(forKey: "storageUpkeepEnabled") == nil ? true : d.bool(forKey: "storageUpkeepEnabled")
        storageSessionRetentionDays = StorageUpkeep.Configuration.retentionDays(d)
        storageSimulatorCleanup = d.bool(forKey: "storageSimulatorCleanup")
        stateBackupDirectory = (d.string(forKey: "stateBackupDirectory") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let savedBackupInterval = d.integer(forKey: "stateBackupIntervalHours")
        stateBackupIntervalHours = savedBackupInterval == 0 ? 24 : min(max(savedBackupInterval, StateBackup.intervalHoursRange.lowerBound), StateBackup.intervalHoursRange.upperBound)
        let simulatorPolicy = SimulatorPool.Policy.standard(d)
        simulatorPoolPhone = simulatorPolicy.phone
        simulatorPoolPhoneOS = simulatorPolicy.phoneOS
        simulatorPoolDuoOS = simulatorPolicy.duoOS
        simulatorPoolMaxBooted = simulatorPolicy.maxBooted
        simulatorPoolMinFreeMemoryGB = simulatorPolicy.minFreeMemoryGB
        simulatorPoolWaitMinutes = simulatorPolicy.waitMinutes
        simulatorPoolIdleMinutes = simulatorPolicy.idleMinutes
        openAIEndpointEnabled = d.bool(forKey: "openAIEndpointEnabled")
        let storedEndpointPort = d.integer(forKey: "openAIEndpointPort")
        openAIEndpointPort = (1...65535).contains(storedEndpointPort) ? storedEndpointPort : OpenAIEndpoint.defaultPort
        openAIEndpointModel = d.string(forKey: "openAIEndpointModel") ?? ""
        openAIEndpointEffort = d.string(forKey: "openAIEndpointEffort") ?? ""
        openAIEndpointContextTier = d.string(forKey: "openAIEndpointContextTier") ?? ""
        let storedParallelRuns = d.integer(forKey: "cantripHomeParallelRuns")
        cantripHomeParallelRuns = storedParallelRuns == 0
            ? CantripHomeBackgroundRunner.defaultParallelRuns
            : min(max(storedParallelRuns, 1), CantripHomeBackgroundRunner.maximumParallelLimit)
        backend = BackendKind(rawValue: d.string(forKey: "backend") ?? "") ?? .claudeCode
        claudePath = d.string(forKey: "claudePath") ?? ""
        claudeWorkdir = d.string(forKey: "claudeWorkdir") ?? NSHomeDirectory()
        claudeModel = d.string(forKey: "claudeModel") ?? ""
        claudePermissionMode = d.string(forKey: "claudePermissionMode") ?? "default"
        claudeEffort = d.string(forKey: "claudeEffort") ?? ""
        copilotPath = d.string(forKey: "copilotPath") ?? ""
        acpAddress = d.string(forKey: "acpAddress") ?? "127.0.0.1:3000"
        acpDefaultProfileID = d.string(forKey: "acpDefaultProfileID") ?? ""
        acpProfiles = ACPAgentProfileStore.shared.loadProfiles()
        copilotModel = d.string(forKey: "copilotModel") ?? ""
        copilotAllowTools = d.bool(forKey: "copilotAllowTools")
        copilotEffort = d.string(forKey: "copilotEffort") ?? ""
        copilotContextTier = d.string(forKey: "copilotContextTier") ?? ""
        // Replaces the old prompt-only "discourage" preference, whose default was on.
        copilotAllowSubagents = d.object(forKey: "copilotAllowSubagents") == nil
            ? true : d.bool(forKey: "copilotAllowSubagents")
        childTabsAutoFork = d.object(forKey: "childTabsAutoFork") == nil
            ? true : d.bool(forKey: "childTabsAutoFork")
        museEnabled = d.bool(forKey: "museEnabled")
        museDemo = d.bool(forKey: "museDemo")
        duplexVoiceEnabled = d.bool(forKey: "duplexVoiceEnabled")
        duplexVoiceWorkerURL = d.string(forKey: "duplexVoiceWorkerURL") ?? ""
        duplexVoiceModel = d.string(forKey: "duplexVoiceModel") ?? ""
        duplexVoiceEffort = d.string(forKey: "duplexVoiceEffort") ?? ""
        let storedPerParent = d.integer(forKey: "childTabsPerParentLimit")
        childTabsPerParentLimit = storedPerParent == 0
            ? ChildTabCapacity.defaultPerParent : min(max(storedPerParent, 1), ChildTabCapacity.maximumPerParent)
        let storedOverall = d.integer(forKey: "childTabsOverallLimit")
        childTabsOverallLimit = storedOverall == 0
            ? ChildTabCapacity.defaultOverall : min(max(storedOverall, 1), ChildTabCapacity.maximumOverall)
        childTabsLandingLine = d.object(forKey: "childTabsLandingLine") == nil ? true : d.bool(forKey: "childTabsLandingLine")
        buildQueueEnabled = d.bool(forKey: "buildQueueEnabled")
        let storedSlots = d.integer(forKey: "buildQueueSlots")
        buildQueueSlots = storedSlots == 0 ? BuildQueue.defaultSlots : min(max(storedSlots, 1), BuildQueue.maximumSlots)
        let checkpoints = ContextCheckpointPolicy.standard(d)
        contextCheckpointsEnabled = checkpoints.enabled
        contextCheckpointTokens = checkpoints.contextTokens
        copilotMCPApps = d.object(forKey: "copilotMCPApps") == nil
            ? true : d.bool(forKey: "copilotMCPApps")
        linkPreviewsEnabled = d.object(forKey: "linkPreviewsEnabled") == nil
            ? true : d.bool(forKey: "linkPreviewsEnabled")
        backendAutoUpdate = d.object(forKey: "backendAutoUpdate") == nil
            ? true : d.bool(forKey: "backendAutoUpdate")
        watchInternetRouteEnabled = d.bool(forKey: "watchInternetRouteEnabled")
        copilotIdleReleaseMinutes = d.object(forKey: "copilotIdleReleaseMinutes") as? Int ?? 30
        copilotAvailableModels = d.stringArray(forKey: "copilotAvailableModels") ?? []
        copilotModelCatalog = (d.data(forKey: "copilotModelCatalog")
            .flatMap { try? JSONDecoder().decode([CopilotModelInfo].self, from: $0) }) ?? []
        copilotCatalogUpdatedAt = d.object(forKey: "copilotCatalogUpdatedAt") as? Date
        let cachedClaudeModels = (d.data(forKey: "claudeModelCatalog"))
            .flatMap { try? JSONDecoder().decode([CopilotModelInfo].self, from: $0) } ?? []
        claudeModelCatalog = cachedClaudeModels
        // A catalog saved before the CLI's names were kept refreshes at its next use, not hours later.
        claudeCatalogUpdatedAt = ClaudeModelNames.lacksNames(cachedClaudeModels) ? nil : d.object(forKey: "claudeCatalogUpdatedAt") as? Date
        copilotEffortChoices = d.stringArray(forKey: "copilotEffortChoices") ?? []
        copilotContextTierChoices = d.stringArray(forKey: "copilotContextTierChoices") ?? []
        councilMembers = (d.data(forKey: "councilMembers")
            .flatMap { try? JSONDecoder().decode([CouncilMember].self, from: $0) }) ?? []
        councilScope = d.string(forKey: "councilScope") ?? "planReview"
        // Before the chain, one backend was saved under limitFallbackBackend.
        let savedFallbackModels = d.data(forKey: "limitFallbackModels")
            .flatMap { try? JSONDecoder().decode([String: SessionModelSelection].self, from: $0) } ?? [:]
        limitFallbackModels = savedFallbackModels
        if let saved = d.data(forKey: "limitFallbackEntries").flatMap({ try? JSONDecoder().decode([FallbackEntry].self, from: $0) }) {
            limitFallbackEntries = Self.fallbackEntries(saved)
        } else {
            // Before entries: one model per backend, each backend once.
            limitFallbackEntries = Self.fallbackChain(d.stringArray(forKey: "limitFallbackBackends")
                ?? [d.string(forKey: "limitFallbackBackend") ?? ""]).map { backend in
                    let chosen = savedFallbackModels[backend]
                    return FallbackEntry(backend: backend, model: chosen?.model ?? "", effort: chosen?.effort ?? "")
                }
        }
        codexPath = d.string(forKey: "codexPath") ?? ""
        modelTiers = d.data(forKey: "modelTiers").flatMap { try? JSONDecoder().decode(ModelTierMap.self, from: $0) }
            .map { ModelTierMap.cleaned($0.overrides) } ?? ModelTierMap()
        codexModel = d.string(forKey: "codexModel") ?? ""
        codexEffort = d.string(forKey: "codexEffort") ?? ""
        codexAvailableModels = d.data(forKey: "codexAvailableModels").flatMap { try? JSONDecoder().decode([CodexModel].self, from: $0) } ?? []
        codexPermissionMode = d.string(forKey: "codexPermissionMode") ?? "default"
        agyPath = d.string(forKey: "agyPath") ?? ""
        agyModel = d.string(forKey: "agyModel") ?? ""
        agyEffort = d.string(forKey: "agyEffort") ?? ""
        agyPermissionMode = d.string(forKey: "agyPermissionMode") ?? "default"
        agyAvailableModels = d.stringArray(forKey: "agyAvailableModels") ?? Self.agyDefaultModels
        agyAuxiliaryRouting = d.bool(forKey: "agyAuxiliaryRouting")
        agyMemoryConsolidation = d.bool(forKey: "agyMemoryConsolidation")
        smartTierRoutingEnabled = d.bool(forKey: "smartTierRoutingEnabled")
        adaptivePromptConstruction = d.bool(forKey: AdaptivePrompt.preference)
        agyModelNames = (d.dictionary(forKey: "agyModelNames") as? [String: String]) ?? Self.agyDefaultModelNames
        localBaseURL = d.string(forKey: "localBaseURL") ?? "http://localhost:8000/v1"
        localModel = d.string(forKey: "localModel") ?? "hermes"
        localAPIKey = d.string(forKey: "localAPIKey") ?? ""
        localSystemPrompt = d.string(forKey: "localSystemPrompt") ?? "You are a helpful assistant. Be concise."
        allowActions = d.bool(forKey: "allowActions")
        let personalDefaults = Self.resolvePersonalContextDefaults(in: d)
        shareLocation = personalDefaults.shareLocation
        attachScreen = d.bool(forKey: "attachScreen")
        voiceMode = d.bool(forKey: "voiceMode")
        fileRAGEnabled = personalDefaults.fileRAGEnabled
        shareCalendar = personalDefaults.shareCalendar
        let storedOpacity = d.double(forKey: "panelOpacity")
        panelOpacity = storedOpacity == 0 ? 1.0 : min(max(storedOpacity, 0.5), 1.0)
        memoryEnabled = personalDefaults.memoryEnabled
        memoryPath = d.string(forKey: "memoryPath") ?? "\(NSHomeDirectory())/Cantrip Memory"
        memorySearchIndex = d.bool(forKey: "memorySearchIndex")
        skillsAutoLink = d.bool(forKey: "skillsAutoLink")
        codeModeEnabled = d.bool(forKey: CodeMode.settingKey)
        buildRoot = d.string(forKey: "buildRoot") ?? ""
    }
}

/// The pairing token as a file only this user can read: used when a headless host can't reach
/// the Keychain (SSH-only Macs, later Linux). Once it exists, the app reads it too.
enum RemoteTokenFile {
    static var url: URL { CantripPaths.appSupport("remote-token") }

    private static var exists: Bool { FileManager.default.fileExists(atPath: url.path) }
    /// A test always uses the file in its own scratch home: the Keychain item belongs to the live host.
    static var inUse: Bool { CantripPaths.isXCTestHost || exists }

    static func load() throws -> String? {
        guard exists else { return nil }
        // Never trust a token others could have read or replaced.
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let mode = (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0
        guard mode & 0o077 == 0, (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid() else {
            throw CocoaError(.fileReadNoPermission, userInfo: [
                NSLocalizedDescriptionKey: "\(url.path) must belong to you and be readable only by you (chmod 600)."
            ])
        }
        let token = try String(contentsOf: url, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        return token.isEmpty ? nil : token
    }

    static func store(_ token: String) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let temporary = directory.appendingPathComponent(".remote-token-\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: temporary.path, contents: Data((token + "\n").utf8),
                                             attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        guard rename(temporary.path, url.path) == 0 else {
            try? FileManager.default.removeItem(at: temporary)
            throw CocoaError(.fileWriteUnknown)
        }
    }
}

/// The OpenAI-compatible endpoint's key, in the login Keychain.
private enum OpenAIEndpointCredentials {
    private static let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "com.brian.agentspotlight.openai-endpoint",
        kSecAttrAccount as String: "api-key",
    ]

    static func load() throws -> String? {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        let context = LAContext()
        context.interactionNotAllowed = true
        defer { context.invalidate() }
        request[kSecUseAuthenticationContext as String] = context
        var result: AnyObject?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status), userInfo: nil)
        }
        return String(data: data, encoding: .utf8)
    }

    static func store(_ key: String) -> OSStatus {
        let attributes: [String: Any] = [
            kSecValueData as String: Data(key.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        guard status == errSecItemNotFound else { return status }
        return SecItemAdd(query.merging(attributes) { _, new in new } as CFDictionary, nil)
    }

    static func delete() {
        SecItemDelete(query as CFDictionary)
    }
}

private enum RemoteControlCredentials {
    private static let service = "com.brian.agentspotlight.remote-control"
    private static let account = "pairing-token"

    static func load() throws -> String? {
        if RemoteTokenFile.inUse { return try RemoteTokenFile.load() }
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let context = LAContext()
        context.interactionNotAllowed = true
        defer { context.invalidate() }
        query[kSecUseAuthenticationContext as String] = context
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status), userInfo: nil)
        }
        guard let token = String(data: data, encoding: .utf8), !token.isEmpty else { throw CocoaError(.coderReadCorrupt) }
        Task { @MainActor in MacAttention.shared.clear(.keychain) }
        return token
    }

    static func store(_ token: String) -> OSStatus {
        if RemoteTokenFile.inUse {
            do { try RemoteTokenFile.store(token) } catch { return errSecIO }
            return errSecSuccess
        }
        let attributes: [String: Any] = [
            kSecValueData as String: Data(token.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        let updateStatus = SecItemUpdate(
            baseQuery as CFDictionary,
            attributes as CFDictionary
        )
        if updateStatus == errSecSuccess { return updateStatus }
        guard updateStatus == errSecItemNotFound else { return updateStatus }
        var item = baseQuery
        for (key, value) in attributes { item[key] = value }
        return SecItemAdd(item as CFDictionary, nil)
    }

    static func generate() -> String? {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            return nil
        }
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }
}
