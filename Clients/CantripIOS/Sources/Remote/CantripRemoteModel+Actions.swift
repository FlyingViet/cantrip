import CryptoKit
import Foundation
import UserNotifications
import Network
import Security
import Combine
#if canImport(UIKit)
import UIKit
#endif

@MainActor
extension CantripRemoteModel {
    func requestOlderMessages() {
        guard canAutomaticallyLoadHistory, !isLoadingHistory, !isMutating else { return }
        Task { await loadOlderMessages(automatically: true) }
    }

    func loadOlderMessages(automatically: Bool = false) async {
        guard !automatically || canAutomaticallyLoadHistory else { return }
        guard !isLoadingHistory, !isMutating,
              let current = selectedSession, current.hasOlderMessages == true,
              let before = current.transcript.first?.id else { return }
        let revision = mutationRevision
        let selection = selectionRevision
        isLoadingHistory = true
        defer { isLoadingHistory = false }
        do {
            let page = try await performHistoryRead { api in
                try await api.olderMessages(id: current.id, before: before)
            }
            guard revision == mutationRevision, selection == selectionRevision,
                  var latest = selectedSession, latest.id == current.id,
                  page.id == current.id,
                  latest.historyStartID == page.historyStartID,
                  latest.transcript.first?.id == before else { return }
            let existing = Set(latest.transcript.map(\.id))
            let received = page.transcript.filter { !existing.contains($0.id) }
            guard !received.isEmpty || page.hasOlderMessages == false else {
                throw CantripRemoteError.invalidResponse
            }
            // Pre-parse incoming assistant Markdown & tables off the main thread before splicing
            // so the first frame showing older rows hits CantripRichText's cache with zero hitch.
            if latest.isLocalPrivate != true, !CantripPrivateLocalIdentity.isPrivateLocal(latest.id) {
                let assistantItems = received.compactMap { msg -> (id: String, text: String)? in
                    guard msg.role == "assistant", !msg.text.isEmpty else { return nil }
                    return (id: msg.id, text: msg.text)
                }
                if !assistantItems.isEmpty {
                    await CantripRichText.prewarmMessages(
                        assistantItems,
                        style: CantripRichText.Style(size: CantripRichText.currentBodyPointSize),
                        tableStyle: CantripRichText.Style(size: CantripRichText.currentTablePointSize),
                        isDark: CantripRichText.currentAppearanceIsDark
                    )
                    guard revision == mutationRevision, selection == selectionRevision,
                          let refreshed = selectedSession, refreshed.id == current.id,
                          refreshed.historyStartID == page.historyStartID,
                          refreshed.transcript.first?.id == before else { return }
                    latest = refreshed
                }
            }
            let freshExisting = Set(latest.transcript.map(\.id))
            let freshReceived = received.filter { !freshExisting.contains($0.id) }
            latest.messages = freshReceived + latest.transcript
            latest.hasOlderMessages = page.hasOlderMessages == true
            olderHistoryFailures.removeValue(forKey: current.id)
            expandedHistory.insert(current.id)
            historyPrependAnchor = before
            apply(latest, mergeHistory: false)
            historyPrependRevision += 1
            detailError = nil
        } catch is CancellationError {
            return
        } catch {
            guard selection == selectionRevision else { return }
            let message = "Couldn't load older messages. \(error.localizedDescription)"
            olderHistoryFailures[current.id] = message
            // Announce every failure, so a retry that fails the same way is not silent.
            CantripAccessibility.announce(message)
            handleReadFailure(error, detailOnly: true)
        }
    }

    /// A step the Mac sent as a summary, in full; kept for this pairing so reopening it is instant.
    func stepDetails(_ ref: CantripRemoteStepRef) async throws -> CantripRemoteActivity {
        if let kept = stepDetailsCache[ref] { return kept }
        let generation = configurationGeneration
        let step = try await performHistoryRead { try await $0.step(ref) }
        guard generation == configurationGeneration else { throw CancellationError() }
        if stepDetailsCache.count >= 200 { stepDetailsCache.removeAll() }
        stepDetailsCache[ref] = step
        return step
    }

    /// A reply's reasoning in full (it came with titles only); kept for this pairing so reopening it is
    /// instant. While live streaming, requests only the incremental tail via `?afterStep=` (with
    /// automatic full-list fallback on older hosts) so polling never re-downloads finalized steps.
    func reasoningSteps(sessionID: String, messageID: String, live: Bool) async throws -> [CantripRemoteReasoningStep] {
        let key = sessionID + "/" + messageID
        let existing = reasoningCache[key] ?? []
        if !live, !existing.isEmpty,
           existing.contains(where: { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
            return existing
        }
        let cursor = CantripReasoningFormat.incrementalCursor(for: existing)
        let generation = configurationGeneration
        let response = try await performHistoryRead {
            try await $0.reasoning(sessionID: sessionID, messageID: messageID, afterStep: cursor > 0 ? cursor : nil)
        }
        guard generation == configurationGeneration else { throw CancellationError() }
        let merged = CantripReasoningFormat.mergeDelta(
            existing: existing,
            delta: response.reasoning,
            afterStep: response.afterStep ?? cursor,
            totalSteps: response.totalSteps,
            incremental: response.incremental == true
        )
        if reasoningCache.count >= 100 { reasoningCache.removeAll() }
        reasoningCache[key] = merged
        return merged
    }

    /// For `EnvironmentValues.cantripStepDetails`.
    var stepDetailsLoader: @MainActor (CantripRemoteStepRef) async throws -> CantripRemoteActivity {
        { [weak self] ref in
            guard let self else { throw CancellationError() }
            return try await self.stepDetails(ref)
        }
    }

    func fullMessage(sessionID: String, messageID: String) async throws -> CantripRemoteMessage {
        try await performHistoryRead { api in
            try await api.fullMessage(sessionID: sessionID, messageID: messageID)
        }
    }

    func thread(sessionID: String, threadID: String, before messageID: String? = nil) async throws -> CantripRemoteThread {
        try await performHistoryRead { api in
            try await api.thread(sessionID: sessionID, threadID: threadID, before: messageID)
        }
    }

    func childConversation(parentID: String, childID: String) async throws -> CantripRemoteChildConversation {
        try await performHistoryRead { api in
            try await api.childConversation(parentID: parentID, childID: childID)
        }
    }

    func mcpAppPayload(sessionID: String, appID: String) async throws -> MCPAppPayload {
        try await performHistoryRead { api in
            try await api.mcpAppPayload(sessionID: sessionID, appID: appID)
        }
    }

    func mcpAppServerRequest(sessionID: String, appID: String, method: String,
                             params: [String: Any]) async throws -> [String: Any] {
        try await performAuthenticated(allowFallback: false) { api in
            try await api.mcpAppServerRequest(sessionID: sessionID, appID: appID, method: method, params: params)
        }
    }

    func sendMCPAppMessage(sessionID: String, appID: String, text: String) async throws -> Bool {
        _ = try await performAuthenticated(allowFallback: false) { api in
            try await api.sendMCPAppMessage(sessionID: sessionID, appID: appID, text: text)
        }
        return true
    }

    func updateMCPAppContext(sessionID: String, appID: String, text: String?) async throws {
        try await performAuthenticated(allowFallback: false) { api in
            try await api.updateMCPAppContext(sessionID: sessionID, appID: appID, text: text)
        }
    }

    @discardableResult
    func cancelSubagent(sessionID: String, agentID: String) async throws -> Bool {
        let cancelled = try await performAuthenticated(allowFallback: false) { api in
            try await api.cancelSubagent(sessionID: sessionID, agentID: agentID)
        }
        guard selectedSessionID == sessionID else { return cancelled }
        do {
            let detail = try await performHistoryRead { api in
                try await api.session(id: sessionID)
            }
            guard selectedSessionID == sessionID else { return cancelled }
            apply(detail)
            detailError = nil
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            detailError = "Could not update this conversation. \(error.localizedDescription)"
            handleReadFailure(error, detailOnly: true)
        }
        return cancelled
    }

    func performHistoryRead<T>(
        _ operation: (CantripRemoteAPI) async throws -> T
    ) async throws -> T {
        guard let token else { throw missingTokenError }
        let generation = configurationGeneration
        let (transport, result) = try await followingLeader(repeats: true) {
            // Large history downloads must not hold the polling/mutation request gate.
            let reader = self.router.independentReader()
            let saved = self.savedCopyUse
            let profile = self.networkMonitor.currentProfile
            let access = self.scopedAccessToken
            return try await reader.perform(readOnly: true) { transport in
                let value = try await operation(CantripRemoteAPI(transport: transport, token: token, urlSession: self.urlSession,
                                                                 savedCopy: saved, networkProfile: profile,
                                                                 accessToken: access))
                return (transport, value)
            }
        }
        try Task.checkCancellation()
        guard generation == configurationGeneration else { throw CancellationError() }
        // A successful history read proves this route is alive; reflect `.connected` immediately
        // without letting history failures demote the active polling route.
        router.noteSuccess(transport)
        activeTransport = router.preferred ?? transport
        if appIsActive, pollingTask != nil {
            markAuthenticatedSuccess()
        }
        return result
    }

    func performIndependentWrite<T>(
        _ operation: @escaping (CantripRemoteAPI) async throws -> T
    ) async throws -> T {
        guard let token else { throw missingTokenError }
        let generation = configurationGeneration
        let session = urlSession
        let result = try await followingLeader(repeats: false) {
            let writer = self.router.independentReader()
            let profile = self.networkMonitor.currentProfile
            let access = self.scopedAccessToken
            return try await writer.perform(readOnly: false) { transport in
                try await operation(CantripRemoteAPI(transport: transport, token: token, urlSession: session,
                                                     networkProfile: profile, accessToken: access))
            }
        }
        try Task.checkCancellation()
        guard generation == configurationGeneration else { throw CancellationError() }
        return result
    }

    /// Builds an authenticated WebSocket URLRequest for `/api/v1/voice/duplex` on the active Mac host.
    func duplexVoiceWebSocketRequest() -> URLRequest? {
        guard let token, !token.isEmpty else { return nil }
        let activeOrigin: URL?
        if clusterFollower?.isAway == true {
            activeOrigin = currentBaseURL
        } else if case .fallbackRemote(let url) = activeTransport {
            activeOrigin = url
        } else {
            activeOrigin = baseURL ?? fallbackBaseURL
        }
        guard let origin = activeOrigin,
              var components = URLComponents(url: origin, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased() else { return nil }
        switch scheme {
        case "https": components.scheme = "wss"
        case "http": components.scheme = "ws"
        case "wss", "ws": break
        default: return nil
        }
        var basePath = components.path
        while basePath.hasSuffix("/") { basePath.removeLast() }
        components.path = basePath + "/api/v1/voice/duplex"
        components.query = nil
        components.fragment = nil
        guard let url = components.url else { return nil }
        // Reads keep a pass at hand; the pairing token is only for the device that made it.
        let proof = clusterFollower?.saved == nil ? nil : clusterFollower?.heldProof(for: .remote(origin))
        guard proof != nil || clusterFollower?.isAway != true else { return nil }
        var req = URLRequest(url: url)
        req.setValue("Bearer \(proof?.bearer ?? token)", forHTTPHeaderField: "Authorization")
        if let access = scopedAccessToken {
            for (header, value) in access.headers(for: origin) {
                req.setValue(value, forHTTPHeaderField: header)
            }
        }
        req.timeoutInterval = 15
        return req
    }

    func modelSettings(id: String, refreshModels: Bool = false) async throws -> CantripModelSettings {
        try await performHistoryRead { try await $0.modelSettings(id: id, refreshModels: refreshModels) }
    }

    func updateModelSettings(id: String, change: CantripModelSettingsChange, identity: UUID) async -> Bool {
        guard identity == usageIdentity else {
            errorMessage = "The connected Mac changed. Reopen model settings before saving."
            return false
        }
        let result = await mutate(prepare: { api in
            try await api.prepareModelSettings(id: id, change: change)
        }, { api, body in
            try await api.updateModelSettings(id: id, body: body)
        })
        return result != nil
    }

    func privateLocalSettings(id: String) async throws -> CantripPrivateLocalSettings {
        try await performHistoryRead { try await $0.privateLocalSettings(id: id) }
    }

    func tabSandbox(id: String) async throws -> CantripTabSandboxSnapshot {
        try await performHistoryRead { try await $0.tabSandbox(id: id) }
    }

    func updateTabSandbox(id: String, mode: String?) async throws -> CantripTabSandboxSnapshot {
        try await performHistoryRead { try await $0.updateTabSandbox(id: id, mode: mode) }
    }

    func sandboxHostStatus() async throws -> CantripHostSandboxStatus {
        try await performHistoryRead { try await $0.sandboxHostStatus() }
    }

    func runSandboxSelfTest(mode: String = "workspace-write-offline") async throws -> CantripSandboxSelfTestReport {
        try await performHistoryRead { try await $0.runSandboxSelfTest(mode: mode) }
    }

    func telemetrySummary(days: Int = 7, by: String = "model") async throws -> CantripTelemetrySummary {
        try await performHistoryRead { try await $0.telemetrySummary(days: days, by: by) }
    }

    func latestEvalReport() async throws -> CantripEvalLatestPayload {
        try await performHistoryRead { try await $0.latestEvalReport() }
    }

    func runDeterministicEval(suite: String = "all") async throws -> CantripEvalReport {
        try await performHistoryRead { try await $0.runDeterministicEval(suite: suite) }
    }

    /// Reads a tab's terminal; never holds the polling/mutation gate.
    func terminal(sessionID: String, from: Int?, epoch: String?) async throws -> CantripTerminalSnapshot {
        try await performHistoryRead { try await $0.terminal(sessionID: sessionID, from: from, epoch: epoch) }
    }

    /// Sends a terminal command or action on one route, without retrying elsewhere (a command
    /// must never run twice) and without holding the chat's mutation gate.
    func terminal(_ action: String?, command: String? = nil, sessionID: String,
                  from: Int?, epoch: String?) async throws -> CantripTerminalSnapshot {
        guard let token else { throw missingTokenError }
        let generation = configurationGeneration
        await clusterFollower?.recover()
        updateRoutes()
        let writer = router.independentReader()
        let access = scopedAccessToken
        let profile = networkMonitor.currentProfile
        let result = try await writer.perform(readOnly: false) { transport in
            try await CantripRemoteAPI(transport: transport, token: token, urlSession: urlSession,
                                       networkProfile: profile, accessToken: access)
                .terminal(action, command: command, sessionID: sessionID, from: from, epoch: epoch)
        }
        guard generation == configurationGeneration else { throw CancellationError() }
        return result
    }

    /// The Mac-wide backend runs move to when the Mac's backend reports its usage limit.
    func usageFallback() async throws -> CantripUsageFallback {
        try await performHistoryRead { try await $0.usageFallback() }
    }

    /// The Mac's shared MCP servers and their sign-ins (with `tab`'s own switches).
    func mcpServers(tab: String?) async throws -> CantripMCPSnapshot {
        try await performHistoryRead { try await $0.mcpServers(tab: tab) }
    }

    /// Connect, approve, switch…; nil when it didn't go through (`errorMessage` says why).
    func mcpAction(_ action: [String: Any]) async -> CantripMCPSnapshot? {
        await mutate(prepare: { _ in try JSONSerialization.data(withJSONObject: action) }, { api, body in
            try await api.mcpAction(body: body)
        })
    }

    /// Each agent CLI on the Mac: installed, signed in, its limits and last run.
    func backends() async throws -> CantripBackendsSnapshot {
        try await performHistoryRead { try await $0.backends() }
    }

    /// Check now, Sign In or Cancel a sign-in; nil when it didn't go through (`errorMessage` says why).
    func backendsAction(_ action: [String: Any]) async -> CantripBackendsSnapshot? {
        await mutate(prepare: { _ in try JSONSerialization.data(withJSONObject: action) }, { api, body in
            try await api.backendsAction(body: body)
        })
    }

    /// The Mac's skills library, folder rules and rules drift.
    func skills() async throws -> CantripSkillsSnapshot {
        try await performHistoryRead { try await $0.skills() }
    }

    /// Turns a skill on or off, relinks, or starts the drift check; nil when it didn't go through
    /// (`errorMessage` says why, in the Mac's words for a refusal).
    func skillsAction(_ action: CantripSkillsAction) async -> CantripSkillsSnapshot? {
        await mutate(prepare: { _ in }, { api, _ in try await api.skillsAction(action) })
    }

    /// Saves the fallback (or clears every backend's limit); nil when it didn't save.
    func updateUsageFallback(_ change: CantripUsageFallbackChange) async -> CantripUsageFallback? {
        await mutate(prepare: { _ in try JSONEncoder().encode(change) }, { api, body in
            try await api.updateUsageFallback(body: body)
        })
    }

    /// Each backend's models for fast, standard and deep (Macs from before tiers throw
    /// `modelTiersUnsupported`).
    func modelTiers() async throws -> CantripModelTiers {
        try await performHistoryRead { try await $0.modelTiers() }
    }

    /// Saves one tier cell (or resets it); nil when it didn't save (`errorMessage` says why).
    func updateModelTiers(_ change: CantripModelTiersChange) async -> CantripModelTiers? {
        await mutate(prepare: { _ in try JSONEncoder().encode(change) }, { api, body in
            try await api.updateModelTiers(body: body)
        })
    }

    /// The Mac's own settings (Macs from before the manifest throw `settingsUnsupported`).
    /// `device` asks for another cluster member's own settings.
    func settingsManifest(device: String? = nil) async throws -> CantripSettingsManifest {
        try await performHistoryRead { try await $0.settings(device: device) }
    }

    /// Saves a setting, runs a button, or keeps or undoes a waiting change; nil when it didn't go
    /// through (`lastSettingsError` says why, in the Mac's words for a refusal).
    func updateSettings(_ change: CantripSettingsChange, device: String? = nil) async -> CantripSettingsReply? {
        lastSettingsError = nil
        let outcome: Result<CantripSettingsReply, CantripRemoteError>? = await mutate(prepare: { api in
            let key = CantripSettingsManifest.adaptivePromptsKey
            if case .set(let changes, _, _) = change, changes[key] != nil {
                let manifest = try await api.settings()
                guard let field = manifest.field(key), field.type == .toggle, field.value?.bool != nil,
                      manifest.isVisible(field) else {
                    throw CantripRemoteError.rejected("Update Cantrip on your Mac to use Adaptive Prompts.")
                }
                guard !field.isReadOnly else {
                    throw CantripRemoteError.rejected(field.readOnlyReason ?? "Adaptive Prompts is read-only on this Mac.")
                }
            }
            return try change.body
        }, { api, body in
            do {
                return .success(try await api.updateSettings(body: body, device: device))
            } catch CantripRemoteError.http(let status, let message) where (400..<500).contains(status) && status != 401 {
                // A refusal, not a lost route: say why without disconnecting.
                return .failure(.rejected(message))
            }
        })
        switch outcome {
        case .success(let reply): return reply
        case .failure(let error): lastSettingsError = error.localizedDescription
        case nil: lastSettingsError = errorMessage
        }
        return nil
    }

    /// The Mac's agent policy: every rule tabs and backends follow.
    func agentPolicy() async throws -> CantripPolicySnapshot {
        try await performHistoryRead { try await $0.agentPolicy() }
    }

    /// One policy change with the revision read (`enabled`, `rule`, `removeRule`, `setRuleEnabled`,
    /// `privacyGate`, `privacyRoute`); nil when it didn't save (`errorMessage` says why).
    func updateAgentPolicy(_ change: [String: Any]) async -> CantripPolicySnapshot? {
        await mutate(prepare: { _ in try JSONSerialization.data(withJSONObject: change) }, { api, body in
            try await api.updateAgentPolicy(body: body)
        })
    }

    /// Asks the Privacy Gate's classifier one synthetic question; nil when the Mac didn't answer
    /// (`errorMessage` says why).
    func testPrivacyClassifier() async -> CantripPrivacyTestResult? {
        await mutate(prepare: { _ in Data("{}".utf8) }, { api, body in
            try await api.testPrivacyClassifier(body: body)
        })
    }

    /// Home's scheduled tasks, for per-task settings: the ones Home has loaded, else read now.
    func homeTasksForSettings() async throws -> [CantripHomeTask] {
        if !homeTasks.isEmpty { return homeTasks }
        return try await performHistoryRead { try await $0.homeTasks() }.tasks
    }

    /// The Mac's secrets by name, never a value.
    func secrets() async throws -> CantripSecretsSnapshot {
        try await performHistoryRead { try await $0.secrets() }
    }

    /// Asks the Mac to unlock Bitwarden (its password dialog shows on the Mac) and sync.
    func syncSecrets() async -> CantripSecretsSnapshot? {
        await mutate(prepare: { _ in try JSONSerialization.data(withJSONObject: ["action": "sync"]) }, { api, body in
            try await api.secretsAction(body: body)
        })
    }

    /// After this device replaced the Mac's pairing token: saves the new one for this Mac,
    /// reconnects with it and keeps the change, which the Mac undoes unless it's kept. The Mac
    /// switches tokens a moment after replying, so this retries for a few seconds.
    func adoptReplacedPairingToken(_ token: String, keep id: String) async -> CantripSettingsManifest? {
        guard let server = servers.selected, server.id == selectedServerID, server.id != localServerID else { return nil }
        do { try servers.replaceCredential(token, for: server) } catch {
            lastSettingsError = error.localizedDescription
            return nil
        }
        for attempt in 0..<10 {
            try? await Task.sleep(for: .milliseconds(attempt == 0 ? 800 : 1_000))
            guard (try? await connect(to: server)) != nil else { continue }
            if let reply = await updateSettings(.keep(id)) { return reply.manifest }
        }
        return nil
    }

    /// The backend commands for "/" suggestions; never holds the polling/mutation gate.
    func fetchBackendCommands(sessionID: String) async throws -> BackendCommandsResponse {
        #if DEBUG
        if let fixture = CantripUITestFixtures.backendCommands { return fixture }
        #endif
        return try await performHistoryRead { try await $0.backendCommands(sessionID: sessionID) }
    }

    /// The selected session's cache identity for "/" suggestions, when its Mac lists backend commands.
    var slashCommandContext: BackendSlashCommandStore.Context? {
        guard let session = selectedSession, session.id == selectedSessionID,
              session.offersBackendCommands else { return nil }
        return BackendSlashCommandStore.Context(
            key: "\(usageIdentity.uuidString)/\(session.id)", sessionID: session.id,
            workdir: session.workdir, modelSettingsRevision: session.modelSettingsRevision
        )
    }

    /// Fetches the selected session's commands when the cache is missing, old or for another backend.
    func refreshSlashCommandsIfNeeded() {
        guard let context = slashCommandContext else { return }
        slashCommands.refreshIfNeeded(context) { [weak self] sessionID in
            guard let self else { throw CancellationError() }
            return try await self.fetchBackendCommands(sessionID: sessionID)
        }
    }

    func privateLocalModels(id: String, baseURL: String, api: CantripPrivateLocalAPI? = nil) async throws -> [String] {
        try await performHistoryRead { try await $0.privateLocalModels(id: id, baseURL: baseURL, api: api) }
    }

    func privateLocalTools(id: String, refresh: Bool = false) async throws -> [CantripPrivateLocalToolServer] {
        try await performHistoryRead { try await $0.privateLocalTools(id: id, refresh: refresh) }
    }

    func inputRequests(sessionID: String) async throws -> [CantripInputRequest] {
        try await performHistoryRead { try await $0.inputRequests(sessionID: sessionID) }
    }

    func showInputRequests(sessionID: String) async {
        await selectSession(sessionID)
        inputRequestsSession = nil
        notificationNavigationID = UUID()
    }

    func macAccess() async throws -> CantripMacAccess {
        try await performHistoryRead { try await $0.macAccess() }
    }

    func openMacSettings(_ permission: String, identity: UUID) async throws {
        guard usageIdentity == identity else { throw CancellationError() }
        let result: Bool? = await mutate(prepare: { api in _ = try await api.macAccess() }, { api, _ in
            try await api.openMacSettings(permission)
            return true
        })
        guard result == true else { throw ServerConfigurationError(message: errorMessage ?? "Settings could not be opened.") }
    }

    func startDesktop(control: Bool, identity: UUID) async throws -> CantripDesktopLease {
        guard usageIdentity == identity else { throw CancellationError() }
        try await authorizeSensitiveAction(control ? "Allow viewing and controlling your Mac for five minutes." : "Allow viewing your Mac screen for five minutes.")
        try Task.checkCancellation()
        guard usageIdentity == identity else { throw CancellationError() }
        let result = await mutate(prepare: { api in
            let status = try await api.macAccess()
            guard status.desktopEnabled else { throw ServerConfigurationError(message: "Enable View Mac in Cantrip settings on the Mac first.") }
        }, { api, _ in try await api.startDesktop(control: control) })
        guard let result else { throw ServerConfigurationError(message: errorMessage ?? "View Mac could not start. It may have reached the Mac; check before retrying.") }
        return result
    }

    func desktopFrame(lease: CantripDesktopLease, displayID: UInt32, identity: UUID) async throws -> CantripDesktopFrame {
        guard usageIdentity == identity else { throw CancellationError() }
        return try await performHistoryRead { try await $0.desktopFrame(lease: lease, displayID: displayID) }
    }

    func desktopInput(lease: CantripDesktopLease, sequence: Int, encrypted: String, identity: UUID) async throws {
        guard usageIdentity == identity else { throw CancellationError() }
        let result: Bool? = await mutate(prepare: { api in _ = try await api.macAccess() }, { api, _ in
            try await api.desktopInput(lease: lease, sequence: sequence, encrypted: encrypted)
            return true
        })
        guard result == true else { throw ServerConfigurationError(message: errorMessage ?? "Desktop input could not be confirmed.") }
    }

    func stopDesktop(lease: CantripDesktopLease, identity: UUID) async throws {
        guard usageIdentity == identity else { throw CancellationError() }
        // Stop is idempotent in effect, but still never replay keyboard/pointer commands.
        try await performHistoryRead { try await $0.stopDesktop(lease: lease) }
    }

    func respondToInput(sessionID: String, id: UUID, answer: CantripInputAnswer, identity: UUID,
                        questionOnly: Bool = false) async -> Bool {
        guard usageIdentity == identity else {
            errorMessage = "The connected Mac changed. Reopen the input request before responding."
            return false
        }
        if !questionOnly && (answer.decision == "approve" || answer.decision == "submit") {
            do {
                try await authorizeSensitiveAction("Confirm your response to the pending Cantrip request.")
                try Task.checkCancellation()
                guard usageIdentity == identity else { throw CancellationError() }
            } catch is CancellationError {
                errorMessage = "Authentication was cancelled or the connected Mac changed. Nothing was sent."
                return false
            } catch {
                errorMessage = error.localizedDescription
                return false
            }
        }
        let accepted = await mutate(prepare: { api in
            try await api.prepareInput(sessionID: sessionID, id: id, answer: answer, questionOnly: questionOnly)
        }, { api, data in
            try await api.respondToInput(sessionID: sessionID, id: id, body: data)
        })
        return accepted == true
    }

    func updatePrivateLocalSettings(id: String, change: CantripPrivateLocalChange, identity: UUID) async -> Bool {
        guard identity == usageIdentity else {
            errorMessage = "The connected Mac changed. Reopen Private Local settings before saving."
            return false
        }
        let result = await mutate(prepare: { api in
            try await api.preparePrivateLocalSettings(id: id, change: change)
        }, { api, body in
            try await api.updatePrivateLocalSettings(id: id, body: body)
        })
        return result != nil
    }

    @discardableResult
    func createSession() async -> Bool {
        guard let session = await mutate({ api in
            try await api.createSession()
        }) else { return false }
        if let index = sessions.firstIndex(where: { $0.id == session.id }) {
            sessions[index] = session
        } else {
            sessions.append(session)
        }
        selectedSessionID = session.id
        apply(session)
        return true
    }

    /// Creates a project tab without opening it, so Cantrip Home can open it as a tab (selecting
    /// it here would show it in Home's place). Returns the new tab's ID.
    func createTab() async -> String? {
        guard let session = await mutate({ api in
            try await api.createSession()
        }) else { return nil }
        if let index = sessions.firstIndex(where: { $0.id == session.id }) {
            sessions[index] = session
        } else {
            sessions.append(session)
        }
        return session.id
    }

    @discardableResult
    func send(
        _ text: String,
        mode: CantripDeliveryMode,
        images: [ChatImageAttachment] = [],
        video: ChatVideoAttachment? = nil,
        files: [ChatFileAttachment] = [],
        sessionID: String? = nil,
        macContext: CantripMacContext? = nil,
        replyTo: CantripMessageBody.ReplyTo? = nil
    ) async -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !images.isEmpty || video != nil || !files.isEmpty,
              let sessionID = sessionID ?? selectedSessionID else { return false }
        let question = mode == .auto && sessionID == selectedSessionID ? chatInputRequest : nil
        if let question, selectedSession?.supportsChatInputReplies != true {
            guard images.isEmpty, video == nil, files.isEmpty else {
                errorMessage = "Update and reopen Cantrip on the Mac to attach files to this chat reply."
                return false
            }
            return await respondToInput(sessionID: sessionID, id: question.id,
                answer: .init(decision: "submit", text: trimmed), identity: usageIdentity, questionOnly: true)
        }
        if video != nil || !files.isEmpty {
            guard await uploadAttachments(video: video, files: files, text: trimmed, mode: mode,
                                          images: images, sessionID: sessionID) else { return false }
        }
        // Settings › Location: where this device is, for this message only (nil while it's off
        // or on Private Local sessions). Never blocks on GPS.
        let isPrivateLocal = cachedSession(for: sessionID)?.isLocalPrivate == true
            || CantripPrivateLocalIdentity.isPrivateLocal(sessionID)
        let location = (question == nil && !isPrivateLocal) ? await CantripLocationSharing.provider() : nil
        let targetSupportsIdempotency = cachedSession(for: sessionID)?.supportsIdempotentSend == true
        let clientMessageID: UUID? = targetSupportsIdempotency ? UUID() : nil
        // Skip the redundant preflight `prepareMessage` GET round trip when live cached session
        // capabilities already confirm support for this send (1-RTT send over weak links).
        let confirmedHost = isConnected ? confirmedCachedSessionForSend(
            sessionID: sessionID,
            mode: mode,
            images: images,
            video: video,
            files: files,
            inputRequestID: question?.id,
            macContext: question == nil ? macContext : nil,
            replyTo: question == nil ? replyTo : nil
        ) : nil
        guard let session = await mutate(prepare: { api in
            if let confirmedHost {
                return try api.encodeMessageBody(
                    trimmed, mode: mode, host: confirmedHost, images: images,
                    videoID: video?.id.uuidString, fileIDs: files.map(\.id.uuidString),
                    inputRequestID: question?.id, location: location,
                    macContext: question == nil ? macContext : nil,
                    replyTo: question == nil ? replyTo : nil,
                    clientMessageID: clientMessageID
                )
            }
            return try await api.prepareMessage(trimmed, mode: mode, sessionID: sessionID, images: images,
                                                videoID: video?.id.uuidString, fileIDs: files.map(\.id.uuidString),
                                                inputRequestID: question?.id, location: location,
                                                macContext: question == nil ? macContext : nil,
                                                replyTo: question == nil ? replyTo : nil,
                                                clientMessageID: clientMessageID)
        }, { api, body in
            try await api.sendMessage(body, sessionID: sessionID, clientMessageID: clientMessageID)
        }) else { return false }
        guard selectedSessionID == sessionID else { return true }
        apply(session)
        return true
    }

    func cancelVideoUpload() { videoUploadTask?.cancel() }

    /// Uploads a send's video and files before its prompt. Chunks resume where the Mac left off
    /// and are verified there, so only these transfers retry; the prompt itself never does.
    func uploadAttachments(video: ChatVideoAttachment?, files: [ChatFileAttachment], text: String,
                                   mode: CantripDeliveryMode, images: [ChatImageAttachment],
                                   sessionID: String) async -> Bool {
        guard !isMutating, !isUploadingVideo else {
            errorMessage = "Wait for the current request to finish."
            return false
        }
        let generation = configurationGeneration
        let subject = video != nil && !files.isEmpty ? "attachments"
            : video != nil ? "video" : files.count == 1 ? "file" : "files"
        let total = (video?.bytes ?? 0) + files.reduce(0) { $0 + $1.bytes }
        // Validate capabilities and command/count guards before uploading anything. When live
        // cached capabilities already confirm support, validate locally without an extra GET RTT.
        do {
            if let confirmed = confirmedCachedSessionForSend(
                sessionID: sessionID, mode: mode, images: images, video: video, files: files
            ) {
                _ = try CantripRemoteAPI.encodeMessageBody(
                    text, mode: mode, host: confirmed, images: images,
                    videoID: video?.id.uuidString, fileIDs: files.map(\.id.uuidString)
                )
            } else {
                _ = try await performHistoryRead {
                    try await $0.prepareMessage(text, mode: mode, sessionID: sessionID, images: images,
                                                videoID: video?.id.uuidString, fileIDs: files.map(\.id.uuidString))
                }
            }
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
        guard !isMutating, !isUploadingVideo, generation == configurationGeneration else {
            errorMessage = "Wait for the current request to finish."
            return false
        }
        videoUploadProgress = VideoUploadProgress(fraction: 0, isPreparing: false, subject: subject)
        let task = Task {
            var uploaded = 0
            let report: (Int) -> Void = { offset in
                self.videoUploadProgress = VideoUploadProgress(
                    fraction: total > 0 ? Double(uploaded + offset) / Double(total) : 1,
                    isPreparing: false, subject: subject
                )
            }
            if let video {
                try await self.uploadChunks(
                    bytes: video.bytes, sha256: video.sha256,
                    status: { try await $0.videoStatus(sessionID: sessionID, uploadID: video.id) },
                    chunk: { try VideoAttachmentProcessor.chunk(video, offset: $0) },
                    put: { try await $0.uploadVideoChunk($1, video: video, sessionID: sessionID, offset: $2) },
                    progress: report
                )
                uploaded += video.bytes
            }
            for file in files {
                try await self.uploadChunks(
                    bytes: file.bytes, sha256: file.sha256,
                    status: { try await $0.fileStatus(sessionID: sessionID, uploadID: file.id) },
                    chunk: { try FileAttachmentProcessor.chunk(file, offset: $0) },
                    put: { try await $0.uploadFileChunk($1, file: file, sessionID: sessionID, offset: $2) },
                    progress: report
                )
                uploaded += file.bytes
            }
            if let video {
                self.videoUploadProgress = VideoUploadProgress(fraction: 1, isPreparing: true, subject: subject)
                try await self.performHistoryRead { try await $0.prepareVideo(sessionID: sessionID, uploadID: video.id) }
            }
            try Task.checkCancellation()
            guard generation == self.configurationGeneration else { throw CancellationError() }
        }
        videoUploadTask = task
        defer { videoUploadTask = nil; videoUploadProgress = nil }
        let what = subject == "video" ? "Video" : subject == "file" ? "The file" : "The \(subject)"
        do {
            try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
            return true
        } catch is CancellationError {
            errorMessage = "Upload cancelled. No prompt was sent; your draft has been kept."
            return false
        } catch {
            errorMessage = "\(what) \(subject == "video" || subject == "file" ? "was" : "were") not sent. "
                + "\(error.localizedDescription) Retry to resume the upload."
            return false
        }
    }

    /// One resumable, verified chunked upload. Chunk PUTs check repeated bytes on the Mac.
    func uploadChunks(
        bytes: Int, sha256: String,
        status: (CantripRemoteAPI) async throws -> CantripVideoUploadStatus?,
        chunk: @escaping @Sendable (Int) throws -> Data,
        put: (CantripRemoteAPI, Data, Int) async throws -> CantripVideoUploadStatus,
        progress: (Int) -> Void
    ) async throws {
        var offset = 0
        if let current = try await performHistoryRead({ try await status($0) }) {
            guard current.totalBytes == bytes, current.sha256 == sha256,
                  (0...bytes).contains(current.receivedBytes) else { throw CantripRemoteError.invalidResponse }
            offset = current.receivedBytes
        }
        while offset < bytes {
            try Task.checkCancellation()
            let start = offset
            let data = try await Task.detached(priority: .userInitiated) { try chunk(start) }.value
            let current = try await performHistoryRead { try await put($0, data, start) }
            guard current.totalBytes == bytes, current.sha256 == sha256,
                  current.receivedBytes >= start + data.count, current.receivedBytes <= bytes else {
                throw CantripRemoteError.invalidResponse
            }
            offset = current.receivedBytes
            progress(offset)
        }
    }

    @discardableResult
    func stop(sessionID: String) async -> Bool {
        guard !isMutating else {
            errorMessage = "Wait for the current request to finish, then try stopping again."
            return false
        }
        stoppingSessionID = sessionID
        defer { stoppingSessionID = nil }
        return await sessionAction("cancel", sessionID: sessionID)
    }

    /// Pauses the queue without stopping the currently running turn.
    @discardableResult
    func pauseQueue(sessionID: String) async -> Bool {
        guard !isMutating else {
            errorMessage = "Wait for the current request to finish, then try pausing the queue again."
            return false
        }
        return await sessionAction("pauseQueue", sessionID: sessionID)
    }

    /// Runs a queue that Stop or Pause held, from its first message.
    @discardableResult
    func resumeQueue(sessionID: String) async -> Bool {
        guard !isMutating else {
            errorMessage = "Wait for the current request to finish, then try resuming the queue again."
            return false
        }
        return await sessionAction("resumeQueue", sessionID: sessionID)
    }

    /// Puts a steering note into the tab's running turn at its next step. The host keeps it until the
    /// agent has it, also across a context checkpoint; the reply it was sent during shows it.
    @discardableResult
    func steerSession(sessionID: String, message: String) async -> Bool {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            errorMessage = "Enter a steering note first."
            return false
        }
        guard !isMutating else {
            errorMessage = "Wait for the current request to finish, then try steering again."
            return false
        }
        return await sessionAction("steer", sessionID: sessionID, body: ["message": trimmed])
    }

    /// Cleanly checkpoints an active turn to RunJournal and pauses queue advance without discarding WIP.
    @discardableResult
    func cleanPauseSession(sessionID: String, reason: String? = nil) async -> Bool {
        guard !isMutating else {
            errorMessage = "Wait for the current request to finish, then try pausing again."
            return false
        }
        var body: [String: String] = [:]
        if let reason, !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            body["reason"] = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return await sessionAction("pause", sessionID: sessionID, body: body.isEmpty ? nil : body)
    }

    /// Resumes a cleanly paused tab from its checkpoint and unlocks queued work.
    @discardableResult
    func resumePausedSession(sessionID: String) async -> Bool {
        guard !isMutating else {
            errorMessage = "Wait for the current request to finish, then try resuming again."
            return false
        }
        return await sessionAction("resumeTab", sessionID: sessionID)
    }

    @discardableResult
    func removeQueuedPrompt(_ id: String, sessionID: String) async -> Bool {
        guard !isMutating else {
            errorMessage = "Wait for the current request to finish, then try removing the message again."
            return false
        }
        guard let session = await mutate(prepare: { api in
            try await api.prepareQueueRemoval(sessionID: sessionID)
        }, { api, _ in
            try await api.deleteQueuedPrompt(id: id, sessionID: sessionID)
        }) else { return false }
        guard selectedSessionID == sessionID else { return true }
        apply(session)
        return true
    }

    /// Delivers a queued message into the current turn now, or starts it if the tab is idle.
    @discardableResult
    func sendQueuedPromptNow(_ id: String, sessionID: String) async -> Bool {
        guard !isMutating else {
            errorMessage = "Wait for the current request to finish, then try sending the message again."
            return false
        }
        sendingQueuedPromptID = id
        defer { sendingQueuedPromptID = nil }
        guard let session = await mutate(prepare: { api in
            try await api.prepareQueueSendNow(sessionID: sessionID)
        }, { api, _ in
            try await api.postQueuedPromptNow(id: id, sessionID: sessionID)
        }) else { return false }
        guard selectedSessionID == sessionID else { return true }
        apply(session)
        return true
    }

    @discardableResult
    func editQueuedPrompt(_ id: String, text: String, summary: String? = nil, sessionID: String) async -> Bool {
        guard !isMutating else {
            errorMessage = "Wait for the current request to finish, then try editing the message again."
            return false
        }
        guard let session = await mutate(prepare: { api in
            try await api.prepareQueueEdit(sessionID: sessionID)
        }, { api, _ in
            try await api.patchQueuedPrompt(id: id, text: text, summary: summary, sessionID: sessionID)
        }) else { return false }
        guard selectedSessionID == sessionID else { return true }
        apply(session)
        return true
    }

    @discardableResult
    func mergeQueuedPrompts(_ ids: [String], text: String? = nil, summary: String? = nil, sessionID: String) async -> Bool {
        guard !isMutating else {
            errorMessage = "Wait for the current request to finish, then try merging again."
            return false
        }
        guard let session = await mutate(prepare: { api in
            try await api.prepareQueueMerge(sessionID: sessionID)
        }, { api, _ in
            try await api.postQueueMerge(ids: ids, text: text, summary: summary, sessionID: sessionID)
        }) else { return false }
        guard selectedSessionID == sessionID else { return true }
        apply(session)
        return true
    }

    @discardableResult
    func reorderQueuedPrompts(_ ids: [String], sessionID: String) async -> Bool {
        guard !isMutating else {
            errorMessage = "Wait for the current request to finish, then try reordering again."
            return false
        }
        guard let session = await mutate(prepare: { api in
            try await api.prepareQueueReorder(sessionID: sessionID)
        }, { api, _ in
            try await api.postQueueReorder(ids: ids, sessionID: sessionID)
        }) else { return false }
        guard selectedSessionID == sessionID else { return true }
        apply(session)
        return true
    }

    /// Runs a queued message in a child tab: its own tab after the parent (and, in a git
    /// repository, its own branch) that merges back when done. The parent stays open. Returns the
    /// child's ID.
    @discardableResult
    func forkQueuedPrompt(_ id: String, sessionID: String) async -> String? {
        guard !isMutating else {
            errorMessage = "Wait for the current request to finish, then try again."
            return nil
        }
        forkingQueuedPromptID = id
        defer { forkingQueuedPromptID = nil }
        guard let result = await mutate(prepare: { api in
            try await api.prepareChildTabs(sessionID: sessionID)
        }, { api, _ in
            try await api.forkQueuedPrompt(id: id, sessionID: sessionID)
        }) else { return nil }
        if selectedSessionID == sessionID {
            apply(result.session)
        } else if let index = sessions.firstIndex(where: { $0.id == sessionID }) {
            sessions[index] = result.session
        }
        // The new child is listed right after its parent.
        await refresh()
        return result.childID
    }

    /// One of a child tab card's `actions` (open, discard, resolve, keepParent, keepChild, leave,
    /// retry, merge), run in the parent `parentID`. `open` brings back a finished child's tab.
    @discardableResult
    func performChildAction(_ action: String, childID: String, parentID: String) async -> Bool {
        guard !isMutating else {
            errorMessage = "Wait for the current request to finish, then try again."
            return false
        }
        childActionInFlight = "\(childID)/\(action)"
        defer { childActionInFlight = nil }
        guard let session = await mutate(sessionID: parentID, { api in
            try await api.childAction(action, childID: childID, parentID: parentID)
        }) else {
            // A 409 or state race means the card is stale; reconcile the parent transcript right away.
            if let fresh = try? await performHistoryRead({ try await $0.session(id: parentID) }) {
                if selectedSessionID == parentID {
                    apply(fresh, mergeHistory: false)
                } else {
                    detailCache[parentID] = fresh
                    if let index = sessions.firstIndex(where: { $0.id == parentID }) {
                        sessions[index] = fresh
                    }
                }
            }
            return false
        }
        if selectedSessionID == parentID {
            apply(session)
        } else if let index = sessions.firstIndex(where: { $0.id == parentID }) {
            sessions[index] = session
        }
        await refresh()
        return true
    }

    /// The tab's next prompt starts a new model session. Its title, folder, settings, lock and
    /// visible history stay; the Mac adds a divider so earlier messages read as not sent.
    @discardableResult
    /// Home's Muse request card: Send (after Face ID or Touch ID, like approvals), Edit or Cancel.
    /// `text` is what the card showed, or the edited text.
    func actOnMuseRequest(_ id: String, action: CantripMuseRequestAction) async -> CantripRemoteMuseRequest? {
        guard !isMutating else {
            errorMessage = "Wait for the current request to finish, then try again."
            return nil
        }
        var body: [String: Any] = [:]
        switch action {
        case .send(let text, let override):
            do {
                try await authorizeSensitiveAction(override
                    ? "Send this request to your Muse even though the Privacy Gate held it."
                    : "Send this request to your Muse.")
                try Task.checkCancellation()
            } catch is CancellationError {
                errorMessage = "Authentication was cancelled. Nothing was sent to Muse."
                return nil
            } catch {
                errorMessage = error.localizedDescription
                return nil
            }
            body["text"] = text
            if override { body["override"] = true }
        case .edit(let text):
            body["text"] = text
        case .cancel:
            break
        }
        guard let data = try? JSONSerialization.data(withJSONObject: body) else { return nil }
        let card = await mutate(prepare: { _ in () }, { api, _ in
            try await api.museRequestAction(id: id, action: action.name, body: data)
        })
        if card != nil { await refreshNow() }
        return card
    }

    @discardableResult
    func editActionCard(id: String, payload: CantripRemoteActionCard.EditablePayload) async -> Bool {
        struct Wrapper: Encodable { let payload: CantripRemoteActionCard.EditablePayload }
        guard let data = try? JSONEncoder().encode(Wrapper(payload: payload)) else { return false }
        let ok = await mutate(prepare: { _ in () }, { api, _ in
            let _: CantripRemoteAPI.ActionAck = try await api.actionBrokerAction(id: id, action: "edit", body: data)
            return true
        }) ?? false
        if ok { await refreshNow() }
        return ok
    }

    @discardableResult
    func cancelActionCard(id: String) async -> Bool {
        let data = Data("{}".utf8)
        let ok = await mutate(prepare: { _ in () }, { api, _ in
            let _: CantripRemoteAPI.ActionAck = try await api.actionBrokerAction(id: id, action: "cancel", body: data)
            return true
        }) ?? false
        if ok { await refreshNow() }
        return ok
    }

    func startFresh(sessionID: String) async -> Bool {
        guard !isMutating else {
            errorMessage = "Wait for the current request to finish, then try starting fresh again."
            return false
        }
        guard let session = await mutate(prepare: { api in
            try await api.prepareStartFresh(sessionID: sessionID)
        }, { api, _ in
            try await api.postStartFresh(sessionID: sessionID)
        }) else { return false }
        if selectedSessionID == sessionID {
            apply(session)
        } else if let index = sessions.firstIndex(where: { $0.id == sessionID }) {
            sessions[index] = session
        }
        return true
    }

    @discardableResult
    func resume() async -> Bool {
        await sessionAction("resume")
    }

    /// Continue on a failed run's error row. The Mac re-checks the row, so a stale tap is refused.
    @discardableResult
    func continueFailedRun(messageID: String, sessionID: String) async -> Bool {
        guard !isMutating else {
            errorMessage = "Wait for the current request to finish, then tap Continue again."
            return false
        }
        guard let session = await mutate(prepare: { api in
            try await api.prepareContinue(messageID: messageID, sessionID: sessionID)
        }, { api, _ in
            try await api.postContinue(messageID: messageID, sessionID: sessionID)
        }) else { return false }
        if selectedSessionID == sessionID {
            apply(session)
        } else if let index = sessions.firstIndex(where: { $0.id == sessionID }) {
            sessions[index] = session
        }
        return true
    }

    /// Delete Message: the Mac removes the message's whole exchange (the prompt and its replies)
    /// from the tab's history and the model's context. The returned tab drops them right away.
    @discardableResult
    func deleteMessage(_ messageID: String, sessionID: String) async -> Bool {
        guard !isMutating else {
            errorMessage = "Wait for the current request to finish, then try deleting the message again."
            return false
        }
        guard let session = await mutate(prepare: { api in
            try await api.prepareDeleteMessage(sessionID: sessionID)
        }, { api, _ in
            try await api.postDeleteMessage(messageID: messageID, sessionID: sessionID)
        }) else { return false }
        if selectedSessionID == sessionID {
            apply(session)
        } else {
            if let index = sessions.firstIndex(where: { $0.id == sessionID }) { sessions[index] = session }
            if var cached = detailCache[sessionID] {
                cached.deletedMessageIDs = session.deletedMessageIDs
                CantripDeleteMessage.dropDeleted(from: &cached)
                detailCache[sessionID] = cached
            }
        }
        return true
    }

    @discardableResult
    func newConversation() async -> Bool {
        await sessionAction("new-conversation")
    }

    @discardableResult
    func closeSession(_ id: String) async -> Bool {
        guard sessions.contains(where: { $0.id == id }) else { return false }
        guard sessions.first(where: { $0.id == id })?.isLocked != true else {
            errorMessage = ChatTabError.locked.localizedDescription
            return false
        }
        guard let replacement = await mutate(sessionID: id, { api in
            try await api.closeSession(id: id)
        }) else { return false }

        sessions.removeAll { $0.id == id }
        if let index = sessions.firstIndex(where: { $0.id == replacement.id }) {
            sessions[index] = replacement
        } else {
            sessions.append(replacement)
        }

        if selectedSessionID == id {
            selectedSessionID = replacement.id
            apply(replacement)
        }
        return true
    }

    @discardableResult
    func updateTab(_ id: String, name: String? = nil, isLocked: Bool? = nil) async -> Bool {
        guard !isMutating else {
            errorMessage = "Wait for the current request to finish before editing this tab."
            return false
        }
        guard let session = await mutate(prepare: { api in
            try await api.prepareTabUpdate(id: id, name: name, isLocked: isLocked)
        }, { api, body in
            try await api.updateTab(id: id, body: body)
        }) else { return false }
        if selectedSessionID == id {
            apply(session)
        } else if let index = sessions.firstIndex(where: { $0.id == id }) {
            sessions[index] = session
        }
        return true
    }

    func sessionAction(_ action: String, sessionID: String? = nil, body: [String: String]? = nil) async -> Bool {
        guard let sessionID = sessionID ?? selectedSessionID else { return false }
        guard action != "new-conversation" || selectedSession?.isLocked != true else {
            errorMessage = ChatTabError.locked.localizedDescription
            return false
        }
        guard let session = await mutate(sessionID: sessionID, { api in
            try await api.action(action, sessionID: sessionID, body: body)
        }) else { return false }
        if selectedSessionID == sessionID {
            apply(session)
        } else if let index = sessions.firstIndex(where: { $0.id == sessionID }) {
            sessions[index] = session
        }
        return true
    }

    @discardableResult
    func moveTab(_ id: String, relativeTo targetID: String, after: Bool) async -> Bool {
        guard !isMutating else {
            errorMessage = "Wait for the current request to finish before reordering tabs."
            return false
        }
        guard let source = sessions.firstIndex(where: { $0.id == id }),
              let target = sessions.firstIndex(where: { $0.id == targetID }) else {
            errorMessage = "A tab is no longer open. Refresh the tabs and try again."
            return false
        }
        guard id != targetID else { return true }
        let previousOrder = sessions
        isReorderingTabs = true
        defer { isReorderingTabs = false }
        var preview = sessions
        let moved = preview.remove(at: source)
        preview.insert(moved, at: target - (source < target ? 1 : 0) + (after ? 1 : 0))
        sessions = preview
        guard let reordered = await mutate(prepare: { api in
            try await api.prepareTabMove(id: id, targetID: targetID, after: after)
        }, { api, body in
            try await api.moveTab(id: id, body: body)
        }) else {
            sessions = previousOrder
            return false
        }
        // A list response has no transcript. Keep the selected detail and draft mounted.
        sessions = reordered
        return true
    }

    @discardableResult
    func moveTab(_ id: String, offset: Int) async -> Bool {
        guard let index = sessions.firstIndex(where: { $0.id == id }),
              [-1, 1].contains(offset), sessions.indices.contains(index + offset) else {
            errorMessage = "The tab cannot move farther in that direction. Refresh the tabs and try again."
            return false
        }
        return await moveTab(id, relativeTo: sessions[index + offset].id, after: offset > 0)
    }

    // MARK: Tab sections

    /// Where this device's collapsed sections are kept: per paired Mac.
    var tabSectionScope: String { selectedServerID?.uuidString ?? usageIdentity.uuidString }

    /// Adds a section and, when `tabID` is given, files that tab in it.
    @discardableResult
    func createSection(named name: String, filing tabID: String? = nil) async -> Bool {
        // Like a reorder: the tab drawer stays open while the Mac saves it.
        isReorderingTabs = true
        defer { isReorderingTabs = false }
        guard let response = await mutate(prepare: { api in try await api.requireTabSections() }, { api, _ in
            let created = try await api.createSection(name: name)
            if let tabID, let section = created.section { _ = try await api.fileTab(id: tabID, sectionID: section.id) }
            return created
        }) else { return false }
        tabSections = response.sections
        await refreshNow()
        return true
    }

    @discardableResult
    func renameSection(_ id: String, to name: String) async -> Bool {
        // Like a reorder: the tab drawer stays open while the Mac saves it.
        isReorderingTabs = true
        defer { isReorderingTabs = false }
        guard let response = await mutate(prepare: { api in try await api.requireTabSections() }, { api, _ in
            try await api.updateSection(id: id, name: name)
        }) else { return false }
        tabSections = response.sections
        return true
    }

    /// Moves a section up (-1) or down (1) among the sections.
    @discardableResult
    func moveSection(_ id: String, offset: Int) async -> Bool {
        guard let index = tabSections.firstIndex(where: { $0.id == id }),
              tabSections.indices.contains(index + offset) else { return false }
        return await moveSection(id, to: index + offset)
    }

    /// Moves a section to `position` among the sections. The new order shows while the Mac saves
    /// it (a dragged row stays where it was dropped) and reverts if the Mac refuses.
    @discardableResult
    func moveSection(_ id: String, to position: Int) async -> Bool {
        guard let index = tabSections.firstIndex(where: { $0.id == id }),
              tabSections.indices.contains(position) else { return false }
        guard position != index else { return true }
        let previous = tabSections
        var reordered = tabSections
        reordered.insert(reordered.remove(at: index), at: position)
        tabSections = reordered
        isReorderingTabs = true
        defer { isReorderingTabs = false }
        guard let response = await mutate(prepare: { api in try await api.requireTabSections() }, { api, _ in
            try await api.updateSection(id: id, position: position)
        }) else {
            if tabSections == reordered { tabSections = previous }
            return false
        }
        tabSections = response.sections
        return true
    }

    /// Deletes a section; its tabs go back to Tabs.
    @discardableResult
    func deleteSection(_ id: String) async -> Bool {
        // Like a reorder: the tab drawer stays open while the Mac saves it.
        isReorderingTabs = true
        defer { isReorderingTabs = false }
        guard let response = await mutate(prepare: { api in try await api.requireTabSections() }, { api, _ in
            try await api.deleteSection(id: id)
        }) else { return false }
        tabSections = response.sections
        await refreshNow()
        return true
    }

    /// Files a tab under a section (nil: Tabs). The Mac puts it after the section's last tab.
    @discardableResult
    func fileTab(_ id: String, in sectionID: String?) async -> Bool {
        // Like a reorder: the tab drawer stays open while the Mac saves it.
        isReorderingTabs = true
        defer { isReorderingTabs = false }
        guard await mutate(prepare: { api in try await api.requireTabSections() }, { api, _ in
            try await api.fileTab(id: id, sectionID: sectionID)
        }) != nil else { return false }
        if let index = sessions.firstIndex(where: { $0.id == id }) { sessions[index].sectionID = sectionID }
        await refreshNow()
        return true
    }

    /// A new tab filed under a section, not opened (callers open it). Returns its ID.
    func createTab(inSection sectionID: String) async -> String? {
        guard let session = await mutate(prepare: { api in try await api.requireTabSections() }, { api, _ in
            try await api.createSession(sectionID: sectionID)
        }) else { return nil }
        if !sessions.contains(where: { $0.id == session.id }) { sessions.append(session) }
        return session.id
    }

    func mutate<T>(
        sessionID: String? = nil,
        _ operation: @escaping (CantripRemoteAPI) async throws -> T
    ) async -> T? {
        await mutate(prepare: { api in
            if let sessionID {
                _ = try await api.session(id: sessionID)
            } else {
                _ = try await api.sessions()
            }
        }, { api, _ in
            try await operation(api)
        })
    }

    func mutate<Prepared, T>(
        prepare: @escaping (CantripRemoteAPI) async throws -> Prepared,
        _ operation: @escaping (CantripRemoteAPI, Prepared) async throws -> T
    ) async -> T? {
        guard !isMutating, !isUploadingVideo else {
            errorMessage = "Wait for the current request to finish."
            return nil
        }
        mutationRevision += 1
        isMutating = true
        defer { isMutating = false }
        do {
            guard let token else { throw missingTokenError }
            let generation = configurationGeneration
            let result = try await requestGate.withLock {
                guard generation == self.configurationGeneration else { throw CancellationError() }
                return try await self.followingLeader(repeats: false) {
                    let profile = self.networkMonitor.currentProfile
                    let access = self.scopedAccessToken
                    return try await self.router.performMutation(prepare: { transport in
                        try await prepare(CantripRemoteAPI(
                            transport: transport, token: token, urlSession: self.urlSession,
                            networkProfile: profile, accessToken: access
                        ))
                    }, operation: { transport, prepared in
                        try await operation(CantripRemoteAPI(
                            transport: transport, token: token, urlSession: self.urlSession,
                            networkProfile: profile, accessToken: access
                        ), prepared)
                    })
                }
            }
            try Task.checkCancellation()
            guard generation == configurationGeneration else { throw CancellationError() }
            activeTransport = router.preferred
            markAuthenticatedSuccess()
            errorMessage = nil
            return result
        } catch is CancellationError {
            return nil
        } catch {
            if shouldDisconnect(for: error) {
                markDisconnected()
            }
            errorMessage = error.localizedDescription
            if CantripRemoteError.isRouteFailure(error) {
                errorMessage = "\(error.localizedDescription) The request may have reached Cantrip. Check the session before sending again."
            }
            return nil
        }
    }

}
