import Foundation
import CryptoKit

extension RemoteControlServer {
    @MainActor
    func route(_ request: HTTPRequest, json: [String: Any]?, on connection: RemoteRequestConnection,
                       voiceOnly: Bool = false, pairExchangeOnly: Bool = false) {
        if pairExchangeOnly {
            guard request.path == "/api/v1/pair/exchange" else {
                sendError(404, "not found", on: connection)
                return
            }
            handlePairExchange(request, json: json, on: connection, pairExchangeOnly: true)
            return
        }
        if voiceOnly {
            guard Self.isAllowedVoiceOnlyPath(request.path) else {
                sendError(404, "not found", on: connection)
                return
            }
            if case .failure(let failure) = watchDevices.verify(method: request.method, target: request.rawTarget ?? request.target,
                                                                 headers: request.headers, body: request.body) {
                sendError(401, failure.localizedDescription, on: connection)
                return
            }
            if request.path == "/api/v1/watch/location" {
                handleWatchLocation(request, on: connection)
                return
            }
            if request.path == "/api/v1/watch/decisions" || request.path.hasPrefix("/api/v1/watch/decisions/") {
                handleWatchDecisions(request, json: json, on: connection)
                return
            }
            handleVoice(request, on: connection, voiceOnly: true, watchAuthenticated: true)
            return
        }
        // Frame navigations cannot carry the pairing header, so views load
        // through short-lived single-use URLs minted by an authorized request.
        if request.method == "GET", request.path.hasPrefix("/mcp-app/") {
            serveMCPAppView(String(request.path.dropFirst("/mcp-app/".count)), on: connection)
            return
        }
        if request.method == "GET", request.path == "/" {
            send(page: .webApp, policy: webAppPolicy(request), on: connection)
            return
        }
        if request.method == "GET", request.path == "/familiar" {
            send(page: .familiar, on: connection)
            return
        }
        // Per-trigger HMAC-SHA256 webhook receiver (strictly 64 KiB cap, ±300s replay window, nonce cache).
        if request.path.hasPrefix("/api/v1/webhooks/") {
            handleWebhookTrigger(request, on: connection)
            return
        }
        // Single-use ephemeral QR pairing ticket exchange (strictly 4 KiB cap, rate-limited, never on voiceOnly Funnel).
        if request.path == "/api/v1/pair/exchange" {
            handlePairExchange(request, json: json, on: connection)
            return
        }
        if request.path.hasPrefix("/api/v1/voice/"), request.path != "/api/v1/voice/vocabulary" {
            // The pairing token, or the signature of a registered Apple Watch (voice only).
            var watchAuthenticated = false
            if !authorized(request.headers["authorization"]) {
                guard WatchDeviceRegistry.isSigned(request.headers) else {
                    sendError(401, "invalid pairing token", on: connection)
                    return
                }
                if case .failure(let failure) = watchDevices.verify(method: request.method, target: request.rawTarget ?? request.target,
                                                                     headers: request.headers, body: request.body) {
                    sendError(401, failure.localizedDescription, on: connection)
                    return
                }
                watchAuthenticated = true
            }
            handleVoice(request, on: connection, voiceOnly: false, watchAuthenticated: watchAuthenticated)
            return
        }
        if request.path == "/api/v1/watch/location" {
            if !authorized(request.headers["authorization"]) {
                guard WatchDeviceRegistry.isSigned(request.headers) else {
                    sendError(401, "invalid pairing token", on: connection)
                    return
                }
                if case .failure(let failure) = watchDevices.verify(method: request.method, target: request.rawTarget ?? request.target,
                                                                     headers: request.headers, body: request.body) {
                    sendError(401, failure.localizedDescription, on: connection)
                    return
                }
            }
            handleWatchLocation(request, on: connection)
            return
        }
        if request.path == "/api/v1/watch/decisions" || request.path.hasPrefix("/api/v1/watch/decisions/") {
            if !authorized(request.headers["authorization"]) {
                guard WatchDeviceRegistry.isSigned(request.headers) else {
                    sendError(401, "invalid pairing token", on: connection)
                    return
                }
                if case .failure(let failure) = watchDevices.verify(method: request.method, target: request.rawTarget ?? request.target,
                                                                     headers: request.headers, body: request.body) {
                    sendError(401, failure.localizedDescription, on: connection)
                    return
                }
            }
            handleWatchDecisions(request, json: json, on: connection)
            return
        }
        if request.path == "/api/v1/watch/devices" || request.path.hasPrefix("/api/v1/watch/devices/") {
            guard authorized(request.headers["authorization"]) else {
                sendError(401, "invalid pairing token", on: connection)
                return
            }
            handleWatchDevices(request, on: connection)
            return
        }
        guard request.path == "/api/v1/sessions"
                || request.path == "/api/v1/ready"
                || request.path.hasPrefix("/api/v1/sessions/")
                || request.path == "/api/v1/sections"
                || request.path.hasPrefix("/api/v1/sections/")
                || request.path == "/api/v1/home"
                || request.path.hasPrefix("/api/v1/home/")
                || request.path == "/api/v1/agents"
                || request.path.hasPrefix("/api/v1/agents/")
                || request.path == "/api/v1/familiar/team"
                || request.path.hasPrefix("/api/v1/familiar/team/")
                || request.path == "/api/v1/familiar/connect"
                || request.path.hasPrefix("/api/v1/familiar/connect/")
                || request.path == "/api/v1/familiar/roundups"
                || request.path.hasPrefix("/api/v1/familiar/roundups/")
                || request.path == "/api/v1/rules"
                || request.path.hasPrefix("/api/v1/rules/")
                || request.path == "/api/v1/github/builds"
                || request.path == "/api/v1/github/builds/fix"
                || request.path == "/api/v1/github/builds/dismiss"
                || request.path == "/api/v1/github/builds/settings"
                || request.path == "/api/v1/memory"
                || request.path == "/api/v1/memory/document"
                || request.path == "/api/v1/voice/vocabulary"
                || request.path == "/api/v1/notifications"
                || request.path == "/api/v1/notifications/opened"
                || request.path == "/api/v1/live-status"
                || request.path == "/api/v1/live-status/subscription"
                || request.path == "/api/v1/maintenance"
                || request.path == "/api/v1/mac-access" || Self.isAgentWindows(request.path)
                || request.path.hasPrefix("/api/v1/desktop/")
                || request.path == "/api/v1/copilot/usage"
                || request.path == "/api/v1/browser"
                || request.path == "/api/v1/browser/frame"
                || request.path == "/api/v1/browser/pick"
                || request.path == "/api/v1/browser/diagnostics"
                || request.path == "/api/v1/usage-fallback"
                || request.path == "/api/v1/policy"
                || request.path == "/api/v1/policy/privacy-test"
                || request.path == "/api/v1/sandbox/status"
                || request.path == "/api/v1/sandbox/test"
                || request.path == "/api/v1/telemetry/summary"
                || request.path == "/api/v1/eval/latest"
                || request.path == "/api/v1/eval/run"
                || request.path == "/api/v1/eval/runs"
                || request.path == "/api/v1/eval/compare"
                || request.path == "/api/v1/hooks"
                || request.path == "/api/v1/muse"
                || request.path.hasPrefix("/api/v1/muse/")
                || request.path == "/api/v1/actions"
                || request.path.hasPrefix("/api/v1/actions/")
                || request.path == "/api/v1/runs"
                || request.path.hasPrefix("/api/v1/runs/")
                || request.path == "/api/v1/model-tiers"
                || request.path == "/api/v1/mcp"
                || request.path == "/api/v1/backends"
                || request.path == "/api/v1/acp/profiles"
                || request.path == "/api/v1/skills"
                || request.path == "/api/v1/secrets"
                || request.path == "/api/v1/settings"
                || request.path == "/api/v1/mascot"
                || request.path == "/api/v1/mascots"
                || request.path.hasPrefix("/api/v1/mascots/")
                || request.path == "/api/v1/link-previews/image"
                || request.path.hasPrefix("/api/v1/link-previews/image/")
                || request.path == "/api/v1/map-tile" else {
            sendError(404, "not found", on: connection)
            return
        }
        guard authorized(request.headers["authorization"]) else {
            sendError(401, "invalid pairing token", on: connection)
            return
        }
        if request.path == "/api/v1/mascot" {
            guard request.method == "GET" else {
                sendError(405, "method not allowed", on: connection)
                return
            }
            do {
                guard let pack = try privateMascot.snapshot() else {
                    sendError(404, "No personal mascot is configured on this Mac.", on: connection)
                    return
                }
                if let revision = request.query("revision"), revision != pack.revision {
                    sendError(409, "The personal mascot changed. Refresh the tab list and try again.", on: connection)
                    return
                }
                sendEncoded(on: connection) { try JSONEncoder().encode(pack) }
            } catch {
                Log.write("private-mascot: \(error.localizedDescription)")
                sendError(500, "The personal mascot could not be loaded. Check its files on the Mac.", on: connection)
            }
            return
        }
        if request.path == "/api/v1/mascots" || request.path.hasPrefix("/api/v1/mascots/") {
            handleMascots(request, on: connection, allowMutations: true)
            return
        }
        if request.path == "/api/v1/mac-access" || request.path.hasPrefix("/api/v1/desktop/") {
            handleMacAccess(request, on: connection)
            return
        }
        if Self.isAgentWindows(request.path) { handleAgentWindows(request, on: connection); return }
        if request.path == "/api/v1/sandbox/status" || request.path == "/api/v1/sandbox/test" {
            handleGlobalSandbox(request, json: json, on: connection)
            return
        }
        if request.path == "/api/v1/telemetry/summary"
            || request.path == "/api/v1/eval/latest"
            || request.path == "/api/v1/eval/run"
            || request.path == "/api/v1/eval/runs"
            || request.path == "/api/v1/eval/compare" {
            handleTelemetryAndEval(request, json: json, on: connection)
            return
        }
        if request.path == "/api/v1/mcp" {
            handleMCP(request, on: connection)
            return
        }
        if request.method != "GET", HomeRole.isHomes(request.path), let why = HomeRole.refusal { return sendError(503, why, on: connection) }
        if request.path == "/api/v1/familiar/team" || request.path.hasPrefix("/api/v1/familiar/team/") {
            handleFamiliarTeam(request, json: json, on: connection)
            return
        }
        if request.path == "/api/v1/familiar/roundups" || request.path.hasPrefix("/api/v1/familiar/roundups/") {
            handleFamiliarRoundUps(request, json: json, on: connection)
            return
        }
        if request.path == "/api/v1/familiar/connect" || request.path.hasPrefix("/api/v1/familiar/connect/") {
            handleFamiliarConnect(request, json: json, on: connection)
            return
        }
        if request.path == "/api/v1/backends" {
            handleBackends(request, on: connection)
            return
        }
        if request.path == "/api/v1/acp/profiles" {
            handleACPProfiles(request, json: json, on: connection)
            return
        }
        if request.path == "/api/v1/skills" {
            handleSkills(request, on: connection)
            return
        }
        if request.path == "/api/v1/secrets" {
            handleSecrets(request, on: connection)
            return
        }
        if request.path == "/api/v1/settings" {
            handleSettings(request, json: json, on: connection)
            return
        }
        if request.path == "/api/v1/maintenance" {
            guard ["GET", "POST"].contains(request.method) else {
                sendError(405, "method not allowed", on: connection)
                return
            }
            guard let manager else {
                sendError(503, "session manager unavailable", on: connection)
                return
            }
            let maintenance = self.maintenance ?? RemoteMaintenance(manager: manager)
            self.maintenance = maintenance
            do {
                let value: RemoteMaintenanceSnapshot
                if request.method == "POST" {
                    guard request.body.count <= 1024, let json,
                          Set(json.keys) == ["id", "action", "revision"],
                          let action = try? JSONDecoder().decode(RemoteMaintenanceRequest.self, from: request.body) else {
                        sendError(400, "Provide UUID id and revision values, and one action: check, update, rebuild, or restart.", on: connection)
                        return
                    }
                    value = try maintenance.start(action)
                } else {
                    value = maintenance.snapshot()
                }
                sendEncoded(status: request.method == "POST" ? 202 : 200, on: connection) {
                    try JSONEncoder().encode(value)
                }
            } catch let error as RemoteMaintenanceError {
                sendError(error.status, error.message, on: connection)
            } catch {
                Log.write("remote-maintenance: request failed: \(error.localizedDescription)")
                sendError(500, "Could not save maintenance state on the Mac. No new operation was started.", on: connection)
            }
            return
        }
        if request.path == "/api/v1/notifications/opened" {
            // The device opened the app and cleared its icon badge; later pushes count only newer alerts.
            let fingerprint = RemoteLANProtocol.tokenFingerprint(token)
            struct Opened: Decodable { let installationID: UUID; let serverID: UUID; var topic: String? = nil }
            guard request.method == "POST" else {
                sendError(405, "method not allowed", on: connection)
                return
            }
            guard request.body.count <= 1024,
                  let opened = try? JSONDecoder().decode(Opened.self, from: request.body),
                  opened.topic == nil || RemotePushTopic.allowed.contains(opened.topic!) else {
                sendError(400, "Provide installationID and serverID (UUIDs).", on: connection)
                return
            }
            Task {
                do {
                    let badge = try await notifications.appOpened(installationID: opened.installationID,
                                                                  serverID: opened.serverID,
                                                                  fingerprint: fingerprint,
                                                                  topic: opened.topic)
                    sendJSON(["badge": badge], on: connection)
                } catch let error as RemotePushError {
                    sendError(error.status, error.message, on: connection)
                } catch {
                    sendError(500, "Could not update notifications on the Mac.", on: connection)
                }
            }
            return
        }
        if request.path == "/api/v1/notifications" {
            let fingerprint = RemoteLANProtocol.tokenFingerprint(token)
            guard ["GET", "POST", "DELETE"].contains(request.method) else {
                sendError(405, "method not allowed", on: connection)
                return
            }
            guard request.body.count <= 4096 else {
                sendError(413, "notification registration is too large", on: connection)
                return
            }
            let queryTopic = request.query("topic")
            if let queryTopic, !RemotePushTopic.allowed.contains(queryTopic) {
                sendError(400, "Unsupported notification topic.", on: connection)
                return
            }
            Task {
                do {
                    var statusTopic = queryTopic ?? RemotePushTopic.cantripAgent
                    if request.method == "POST" {
                        let registration: RemotePushRegistration
                        do { registration = try JSONDecoder().decode(RemotePushRegistration.self, from: request.body) }
                        catch { throw RemotePushError(status: 400, message: "Invalid notification registration.") }
                        try await notifications.register(registration, fingerprint: fingerprint, client: connection.client)
                        try keepClusterPush(registration, for: connection.client)
                        statusTopic = registration.effectiveTopic
                    } else if request.method == "DELETE" {
                        struct Removal: Decodable { let installationID: UUID; let serverID: UUID; var topic: String? = nil }
                        let removal: Removal
                        do { removal = try JSONDecoder().decode(Removal.self, from: request.body) }
                        catch { throw RemotePushError(status: 400, message: "Invalid notification removal.") }
                        if let topic = removal.topic, !RemotePushTopic.allowed.contains(topic) {
                            throw RemotePushError(status: 400, message: "Invalid notification removal.")
                        }
                        try await notifications.unregister(installationID: removal.installationID,
                                                           serverID: removal.serverID,
                                                           fingerprint: fingerprint,
                                                           topic: removal.topic)
                        try keepClusterPush(nil, for: connection.client)
                        statusTopic = removal.topic ?? statusTopic
                    }
                    let status = await notifications.status(topic: statusTopic)
                    sendEncoded(on: connection) { try JSONEncoder().encode(status) }
                } catch let error as RemotePushError {
                    sendError(error.status, error.message, on: connection)
                } catch {
                    Log.write("remote-notifications: request failed: \(error.localizedDescription)")
                    sendError(500, "Could not update notification registration on the Mac.", on: connection)
                }
            }
            return
        }
        if request.path == "/api/v1/live-status/subscription" {
            let fingerprint = RemoteLANProtocol.tokenFingerprint(token)
            guard ["GET", "POST", "DELETE"].contains(request.method) else {
                sendError(405, "method not allowed", on: connection)
                return
            }
            guard request.body.count <= 4096 else {
                sendError(413, "live status subscription is too large", on: connection)
                return
            }
            let activation = currentLiveStatusActivation()
            Task {
                do {
                    await activation?.value
                    if request.method == "POST" {
                        guard let json = request.json else {
                            throw RemotePushError(status: 400, message: "Invalid live status subscription.")
                        }
                        try await liveStatus.merge(RemoteLiveStatusSubscriptionUpdate(json: json),
                                                   fingerprint: fingerprint, client: connection.client)
                    } else if request.method == "DELETE" {
                        guard let json = request.json else {
                            throw RemotePushError(status: 400, message: "Invalid live status subscription removal.")
                        }
                        try await liveStatus.unregister(RemoteLiveStatusSubscriptionRemoval(json: json),
                                                        fingerprint: fingerprint)
                    }
                    let status = await liveStatus.status()
                    sendEncoded(on: connection) { try JSONEncoder().encode(status) }
                } catch let error as RemotePushError {
                    sendError(error.status, error.message, on: connection)
                } catch {
                    Log.write("remote-live-status: request failed: \(error.localizedDescription)")
                    sendError(500, "Could not update live status subscription on the Mac.", on: connection)
                }
            }
            return
        }
        if request.path == "/api/v1/memory" || request.path == "/api/v1/memory/document" {
            guard request.method == "GET" else {
                sendError(405, "method not allowed", on: connection)
                return
            }
            let path = AppSettings.shared.memoryPath
            guard !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                sendError(503, "Configure a Cantrip memory folder on the Mac first.", on: connection)
                return
            }
            serveMemory(request, directory: URL(fileURLWithPath: path),
                        enabled: AppSettings.shared.memoryEnabled, on: connection)
            return
        }
        if request.path == "/api/v1/voice/vocabulary" {
            guard request.method == "GET" else {
                sendError(405, "method not allowed", on: connection)
                return
            }
            serveVoiceVocabulary(on: connection)
            return
        }
        if request.path == "/api/v1/browser"
            || request.path == "/api/v1/browser/frame"
            || request.path == "/api/v1/browser/diagnostics"
            || request.path == "/api/v1/browser/pick" {
            let pairingToken = token
            if request.path == "/api/v1/browser/pick" {
                guard request.method == "POST" else {
                    sendError(405, "method not allowed", on: connection)
                    return
                }
                guard request.body.count <= 4096,
                      let pick = try? JSONDecoder().decode(BrowserPreview.PickRequest.self, from: request.body) else {
                    sendError(400, "Provide normalized x and y viewport coordinates in [0, 1].", on: connection)
                    return
                }
                Task {
                    do {
                        let picked = try await BrowserPreviewCapture.shared.pickElement(
                            normalizedX: pick.x,
                            normalizedY: pick.y,
                            onDemand: pick.onDemand ?? true
                        )
                        guard self.token == pairingToken, !self.token.isEmpty else {
                            sendError(401, "Pairing changed during inspection.", on: connection)
                            return
                        }
                        sendEncoded(on: connection) { try JSONEncoder().encode(picked) }
                    } catch let error as BrowserPreview.PreviewError {
                        sendError(error.status, error.message, on: connection)
                    } catch {
                        sendError(503, "The agent browser inspector isn't available.", on: connection)
                    }
                }
                return
            }
            guard request.method == "GET" else {
                sendError(405, "method not allowed", on: connection)
                return
            }
            let onDemandRaw = request.query("onDemand")?.lowercased()
            let onDemand = onDemandRaw == "1" || onDemandRaw == "true"
            if request.path == "/api/v1/browser" {
                Task {
                    let status = await BrowserPreviewCapture.shared.status()
                    guard self.token == pairingToken, !self.token.isEmpty else {
                        sendError(401, "Pairing changed during status check.", on: connection)
                        return
                    }
                    sendEncoded(on: connection) { try JSONEncoder().encode(status) }
                }
                return
            }
            if request.path == "/api/v1/browser/diagnostics" {
                Task {
                    do {
                        let snapshot = try await BrowserPreviewCapture.shared.diagnostics(onDemand: onDemand)
                        guard self.token == pairingToken, !self.token.isEmpty else {
                            sendError(401, "Pairing changed during inspection.", on: connection)
                            return
                        }
                        sendEncoded(on: connection) { try JSONEncoder().encode(snapshot) }
                    } catch let error as BrowserPreview.PreviewError {
                        sendError(error.status, error.message, on: connection)
                    } catch {
                        sendError(503, "The agent browser diagnostics aren't available.", on: connection)
                    }
                }
                return
            }
            let width = request.query("width").flatMap(Int.init)
            let after = request.query("after").flatMap(Int.init)
            Task {
                do {
                    let frame = try await BrowserPreviewCapture.shared.frame(width: width, after: after, onDemand: onDemand)
                    guard self.token == pairingToken, !self.token.isEmpty else {
                        sendError(401, "Pairing changed during capture.", on: connection)
                        return
                    }
                    sendEncoded(on: connection) { try JSONEncoder().encode(frame) }
                } catch let error as BrowserPreview.PreviewError {
                    sendError(error.status, error.message, on: connection)
                } catch {
                    sendError(503, "The agent browser preview isn't available.", on: connection)
                }
            }
            return
        }
        if request.path == "/api/v1/copilot/usage" {
            guard request.method == "GET" else {
                sendError(405, "method not allowed", on: connection)
                return
            }
            usage.refreshQuotas()
            var snapshot = usage.copilotUsage
            snapshot.activeBackend = AppSettings.shared.backend.rawValue
            snapshot.tiers = TierUsageSnapshot.current(usage)
            snapshot.endpoint = EndpointUsageLedger.shared.snapshot(
                enabled: AppSettings.shared.openAIEndpointEnabled,
                listening: AppSettings.shared.openAIEndpointListeningPort)
            sendEncoded(on: connection) { try JSONEncoder().encode(snapshot) }
            return
        }
        if request.path == "/api/v1/muse" || request.path.hasPrefix("/api/v1/muse/") {
            handleMuse(request, on: connection)
            return
        }
        if request.path == "/api/v1/actions" || request.path.hasPrefix("/api/v1/actions/") {
            handleActionBroker(request, on: connection)
            return
        }
        if request.path == "/api/v1/runs" || request.path.hasPrefix("/api/v1/runs/") {
            handleRunLedger(request, on: connection)
            return
        }
        if request.path == "/api/v1/policy/privacy-test" {
            guard request.method == "POST" else { sendError(405, "method not allowed", on: connection); return }
            Task { @MainActor in
                let result = await PrivacyGate.shared.testClassifier()
                self.sendEncoded(on: connection) { try JSONEncoder().encode(result) }
            }
            return
        }
        if request.path == "/api/v1/hooks" {
            let workdirs = manager?.sessions.map(\.workdir) ?? []
            let method = request.method
            let revision = request.query("revision")
            let body = request.body
            let bodyJSON = request.json
            Task.detached(priority: .userInitiated) { [weak self] in
                guard let self else { return }
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .iso8601
                do {
                    switch method {
                    case "GET":
                        let snap = CantripHooksRemote.snapshot(discoverWorkdirs: workdirs)
                        if let rev = revision, rev == snap.revision {
                            await MainActor.run {
                                self.sendJSON(["unchanged": true, "revision": rev], on: connection)
                            }
                            return
                        }
                        let encoded = try encoder.encode(snap)
                        await MainActor.run {
                            self.send(status: 200, contentType: "application/json", body: encoded, on: connection)
                        }
                    case "POST":
                        guard body.count <= 65_536, let json = bodyJSON else {
                            await MainActor.run { self.sendError(400, "Send a JSON object.", on: connection) }
                            return
                        }
                        let snap = try CantripHooksRemote.apply(json, discoverWorkdirs: workdirs, source: "Remote")
                        let encoded = try encoder.encode(snap)
                        await MainActor.run {
                            self.send(status: 200, contentType: "application/json", body: encoded, on: connection)
                        }
                    default:
                        await MainActor.run { self.sendError(405, "method not allowed", on: connection) }
                    }
                } catch let error as CantripHomeError {
                    await MainActor.run { self.sendError(error.status, error.message, on: connection) }
                } catch {
                    await MainActor.run { self.sendError(500, "Could not update hooks: \(error.localizedDescription)", on: connection) }
                }
            }
            return
        }
        if request.path == "/api/v1/policy" {
            do {
                let snapshot: AgentPolicyRemoteSnapshot
                switch request.method {
                case "GET": snapshot = AgentPolicyRemote.snapshot()
                case "POST":
                    guard request.body.count <= 262_144, let json = request.json else {
                        throw AgentPolicyStore.SaveError(status: 400, message: "Send a JSON object.")
                    }
                    snapshot = try AgentPolicyRemote.apply(json)
                default: throw AgentPolicyStore.SaveError(status: 405, message: "method not allowed")
                }
                sendEncoded(on: connection) {
                    let encoder = JSONEncoder()
                    encoder.dateEncodingStrategy = .iso8601
                    return try encoder.encode(snapshot)
                }
            } catch let error as AgentPolicyStore.SaveError {
                sendError(error.status, error.message, on: connection)
            } catch {
                sendError(500, "Could not read the agent policy on the Mac.", on: connection)
            }
            return
        }
        if request.path == "/api/v1/usage-fallback" {
            do {
                let snapshot: UsageFallbackSnapshot
                switch request.method {
                case "GET": snapshot = UsageFallbackRemote.snapshot()
                case "POST":
                    guard request.body.count <= 1024, let json else {
                        throw UsageFallbackError(status: 400, message: "Send a JSON object.")
                    }
                    snapshot = try UsageFallbackRemote.apply(json)
                default: throw UsageFallbackError(status: 405, message: "method not allowed")
                }
                sendEncoded(on: connection) { try JSONEncoder().encode(snapshot) }
            } catch let error as UsageFallbackError {
                sendError(error.status, error.message, on: connection)
            } catch {
                sendError(500, "Could not read the usage limit fallback on the Mac.", on: connection)
            }
            return
        }
        if request.path == "/api/v1/model-tiers" {
            do {
                let snapshot: ModelTierSnapshot
                switch request.method {
                case "GET":
                    AppSettings.shared.refreshInstalledTierModelCatalogsIfNeeded()
                    snapshot = ModelTierRemote.snapshot()
                case "POST":
                    guard request.body.count <= ModelTierRemote.maximumBody, let json else {
                        throw ModelTierError(status: 400, message: "Send a JSON object.")
                    }
                    snapshot = try ModelTierRemote.apply(json)
                default: throw ModelTierError(status: 405, message: "method not allowed")
                }
                sendEncoded(on: connection) { try JSONEncoder().encode(snapshot) }
            } catch let error as ModelTierError {
                sendError(error.status, error.message, on: connection)
            } catch {
                sendError(500, "Could not read the model tiers on the Mac.", on: connection)
            }
            return
        }
        if request.path == "/api/v1/github/builds"
            || request.path == "/api/v1/github/builds/fix"
            || request.path == "/api/v1/github/builds/dismiss"
            || request.path == "/api/v1/github/builds/settings" {
            handleGitHubBuildsAndAutoHeal(request, json: json, on: connection)
            return
        }
        if request.path == "/api/v1/link-previews/image" || request.path.hasPrefix("/api/v1/link-previews/image/") {
            guard request.method == "GET" else {
                sendError(405, "method not allowed", on: connection)
                return
            }
            let rawID = request.query("id") ?? String(request.path.dropFirst("/api/v1/link-previews/image/".count))
            guard LinkPreviewSecurity.isValidImageID(rawID) else {
                sendError(400, "Invalid preview image ID.", on: connection)
                return
            }
            let wantsRaw = request.query("raw") == "1" || request.query("format") == "raw"
            Task {
                let data = await LinkPreviewStore.shared.imageData(id: rawID)
                    ?? RunMetricLedger.shared.imageData(id: rawID)
                guard let data else {
                    self.sendError(404, "Preview image not found.", on: connection)
                    return
                }
                if wantsRaw {
                    self.send(status: 200, contentType: "image/jpeg", body: data, on: connection)
                } else {
                    self.sendJSON(["data": data.base64EncodedString()], on: connection)
                }
            }
            return
        }
        if request.path == "/api/v1/map-tile" {
            guard request.method == "GET" else {
                sendError(405, "method not allowed", on: connection)
                return
            }
            guard let z = request.query("z").flatMap(Int.init),
                  let x = request.query("x").flatMap(Int.init),
                  let y = request.query("y").flatMap(Int.init),
                  MapTileProxy.isValidTile(z: z, x: x, y: y) else {
                sendError(400, "Provide valid z, x, and y tile coordinates.", on: connection)
                return
            }
            let wantsJSON = request.query("format") == "json"
            Task {
                do {
                    let data = try await MapTileProxy.shared.tile(z: z, x: x, y: y)
                    if wantsJSON {
                        self.sendJSON(["data": data.base64EncodedString()], on: connection)
                    } else {
                        self.send(status: 200, contentType: "image/png", body: data, on: connection)
                    }
                } catch {
                    self.sendError(502, "Map tile unavailable.", on: connection)
                }
            }
            return
        }
        guard let manager else {
            sendError(503, "session manager unavailable", on: connection)
            return
        }

        if request.path == "/api/v1/live-status" {
            guard request.method == "GET" else {
                sendError(405, "method not allowed", on: connection)
                return
            }
            let snapshot = liveStatusSnapshot(from: manager)
            sendEncoded(on: connection) { try JSONEncoder().encode(snapshot) }
            return
        }

        if request.path == "/api/v1/ready" {
            guard request.method == "GET" else {
                sendError(405, "method not allowed", on: connection)
                return
            }
            let sessions = manager.sessions.filter { !$0.isPrivate }
                .map { snapshot($0, includeMessages: false, on: connection) }
            sendJSON(["status": "ready", "sessions": TabPlacements.merge(into: sessions), "supportsUsageFallback": true, "supportsModelTiers": true,
                      "supportsSettings": true, "settingsRevision": SettingsManifest.revision()], on: connection)
            return
        }
        let recentExchanges: Int?
        if connection.trace.usesPagedHistory, let raw = request.query("recentExchanges") {
            guard let count = Int(raw), (1...3).contains(count) else {
                sendError(400, "recentExchanges must be between 1 and 3.", on: connection)
                return
            }
            recentExchanges = count
        } else {
            recentExchanges = nil
        }
        if request.path == "/api/v1/sections" || request.path.hasPrefix("/api/v1/sections/") {
            handleTabSections(request, on: connection)
            return
        }
        if request.path == "/api/v1/agents" || request.path.hasPrefix("/api/v1/agents/") {
            handleAgents(request, on: connection)
            return
        }
        if request.path == "/api/v1/rules" || request.path.hasPrefix("/api/v1/rules/") {
            handleRules(request, on: connection)
            return
        }

        if request.path == "/api/v1/sessions" {
            switch request.method {
            case "GET":
                let sessions = manager.sessions
                    .filter { !$0.isPrivate }
                    .map { snapshot($0, includeMessages: false, on: connection) }
                var listing: [String: Any] = ["sessions": TabPlacements.merge(into: sessions), "uiRevision": Self.webAppRevision,
                                              "sections": manager.tabSections.map(\.json), "supportsTabSections": true,
                                              "supportsUsageFallback": true, "supportsModelTiers": true,
                                              "supportsSettings": true, "settingsRevision": SettingsManifest.revision(),
                                              "supportsSpecialistAgents": true,
                                              "agentsRevision": SpecialistAgentStore.shared.revision.uuidString,
                                              "rulesRevision": SharedRuleLibrary.shared.revision.uuidString,
                                              "agentWindows": agentWindows.count]
                listing.merge(TabPlacements.listing) { $1 }
                if !manager.agentSessions.isEmpty {
                    var agentSnapshots: [String: Any] = [:]
                    for (agentID, agentSession) in manager.agentSessions {
                        agentSnapshots[agentID.uuidString] = snapshot(agentSession, includeMessages: false, on: connection)
                    }
                    listing["agentSessions"] = agentSnapshots
                }
                do {
                    listing["privateMascotRevision"] = try privateMascot.snapshot()?.revision ?? NSNull()
                    privateMascotError = nil
                } catch {
                    if privateMascotError != error.localizedDescription {
                        Log.write("private-mascot: \(error.localizedDescription)")
                        privateMascotError = error.localizedDescription
                    }
                    listing["privateMascotRevision"] = NSNull()
                    listing["privateMascotError"] = "The personal mascot could not be loaded. Check its files on the Mac."
                }
                let mascotCatalog = mascotLibrary.catalog()
                listing["mascotProfile"] = mascotCatalog.profile.json
                listing["mascotCatalogRevision"] = mascotCatalog.catalogRevision
                if AppSettings.shared.cantripHomeEnabled {
                    // Web clients pin it as their first tab; tab-list clients ignore it.
                    listing["home"] = snapshot(manager.homeSession, includeMessages: false, on: connection)
                    listing["familiar"] = snapshot(manager.familiarSession, includeMessages: false, on: connection)
                }
                for (key, value) in homeSectionRevisions() { listing[key] = value }
                let homeInputs = Self.homeInputs()
                if !homeInputs.isEmpty { listing["homeInputs"] = homeInputs }
                sendJSON(listing, on: connection)
            case "POST":
                // Optional {"sectionID": "<uuid>"} files the new tab under a section.
                let rawSection = request.body.isEmpty ? nil : request.json?["sectionID"]
                let sectionID: UUID?
                if let rawSection, !(rawSection is NSNull) {
                    guard let text = rawSection as? String, let id = UUID(uuidString: text) else {
                        sendError(400, "sectionID must be a UUID or null.", on: connection)
                        return
                    }
                    sectionID = id
                } else {
                    sectionID = nil
                }
                do {
                    let session = try manager.newSession(inSection: sectionID)
                    sendSession(session, status: 201, recentExchanges: recentExchanges, on: connection)
                } catch let error as TabSectionError {
                    sendError(error.status, error.localizedDescription, on: connection)
                } catch {
                    sendError(500, error.localizedDescription, on: connection)
                }
            default:
                sendError(405, "method not allowed", on: connection)
            }
            return
        }

        if request.path == "/api/v1/home" || request.path.hasPrefix("/api/v1/home/") {
            handleCantripHome(
                request, json: json, manager: manager,
                recentExchanges: recentExchanges, on: connection
            )
            return
        }

        let tail = String(request.path.dropFirst("/api/v1/sessions/".count))
        let parts = tail.split(separator: "/", omittingEmptySubsequences: true)
        guard let rawID = parts.first,
              let id = UUID(uuidString: String(rawID))
        else {
            sendError(404, "session not found", on: connection)
            return
        }
        guard let session = manager.managedSession(id: id),
              !session.isPrivate,
              (!SessionManager.isCantripHomeReserved(session) || AppSettings.shared.cantripHomeEnabled)
        else {
            // Read-only assets and step/reasoning details for an archived (merged/closed) child tab,
            // so clients can replay its full conversation and generated images inline without restoring it.
            if request.method == "GET", parts.count >= 2,
               ["previews", "attachments", "messages"].contains(String(parts[1])),
               handleArchivedChildAsset(request, childID: id, parts: parts, manager: manager, on: connection) {
                return
            }
            sendError(404, "session not found", on: connection)
            return
        }

        if request.method != "GET", parts.count >= 2, parts[1] != "seen", SessionManager.isCantripHomeReserved(session), let why = HomeRole.refusal {
            sendError(503, why, on: connection)
            return
        }
        if parts.count >= 3, parts[1] == "apps" {
            handleMCPApp(request, json: json, session: session, appID: String(parts[2]),
                         action: parts.count == 4 ? String(parts[3]) : parts.count == 3 ? nil : "invalid",
                         on: connection)
            return
        }

        // Child tabs: fork a queued message; act on a child's card in its parent.
        if parts.count == 4, parts[1] == "queue", parts[3] == "fork" {
            guard request.method == "POST" else {
                sendError(405, "method not allowed", on: connection)
                return
            }
            guard let promptID = UUID(uuidString: String(parts[2])) else {
                sendError(400, "queued message ID must be a UUID", on: connection)
                return
            }
            Task {
                do {
                    let child = try await manager.childTabs.fork(parentID: session.id, itemID: promptID)
                    Log.write("remote-control: forked a queued message into a child tab")
                    var body = ["session": snapshot(session, on: connection)] as [String: Any]
                    body["childID"] = child.id.uuidString
                    sendJSON(body, on: connection)
                } catch let error as ChildTabError {
                    sendError(error.status, error.localizedDescription, on: connection)
                } catch {
                    sendError(409, error.localizedDescription, on: connection)
                }
            }
            return
        }
        if parts.count >= 2, parts[1] == "children" {
            if parts.count == 4, request.method == "GET", parts[3] == "conversation",
               let childID = UUID(uuidString: String(parts[2])) {
                guard let conversation = manager.readableChildConversation(childID: childID, parentID: session.id) else {
                    sendError(404, "child tab not found", on: connection)
                    return
                }
                let messages = conversation.messages
                let liveReplyID = conversation.liveReplyID
                let title = conversation.record.title
                let isOpen = conversation.isOpen
                let parentID = session.id
                let summaries = connection.trace.usesStepSummaries
                let reasoningSummaries = connection.trace.usesReasoningSummaries
                sendEncoded(on: connection, pool: detailWorkPool) {
                    let encodedMessages = messages.map {
                        self.messageSnapshot($0, sessionID: childID, liveReplyID: liveReplyID,
                                             stepSummaries: summaries, reasoningSummaries: reasoningSummaries)
                    }
                    let payload: [String: Any] = [
                        "conversation": [
                            "childID": childID.uuidString,
                            "parentID": parentID.uuidString,
                            "title": title,
                            "isOpen": isOpen,
                            "messages": encodedMessages,
                        ] as [String: Any],
                    ]
                    return try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
                }
                return
            }
            guard parts.count == 4, request.method == "POST", let childID = UUID(uuidString: String(parts[2])) else {
                sendError(404, "child tab action not found", on: connection)
                return
            }
            guard let record = ChildTabStore.shared.record(childID), record.parentID == session.id else {
                sendError(404, "child tab not found", on: connection)
                return
            }
            do {
                try manager.childTabs.perform(String(parts[3]), childID: childID)
                sendSession(session, recentExchanges: recentExchanges, on: connection)
            } catch let error as ChildTabError {
                sendError(error.status, error.localizedDescription, on: connection)
            } catch {
                sendError(409, error.localizedDescription, on: connection)
            }
            return
        }

        if parts.count >= 2, parts[1] == "commands" {
            guard parts.count == 2 else {
                sendError(404, "not found", on: connection)
                return
            }
            guard request.method == "GET" else {
                sendError(405, "method not allowed", on: connection)
                return
            }
            let refresh = request.query("refresh") == "true"
            Task { @MainActor in
                let list = await BackendCommandCatalog.shared.list(for: session, refresh: refresh)
                self.sendEncoded(on: connection) { try JSONEncoder().encode(list) }
            }
            return
        }

        if parts.count >= 2, parts[1] == "subagents" {
            guard parts.count == 4, parts[3] == "cancel", !parts[2].isEmpty, parts[2].count <= 128 else {
                sendError(404, "not found", on: connection)
                return
            }
            guard request.method == "POST" else {
                sendError(405, "method not allowed", on: connection)
                return
            }
            guard request.body.count <= 1024 else {
                sendError(400, "Stopping a subagent takes no request body.", on: connection)
                return
            }
            session.cancelSubagent(agentID: String(parts[2])) { [weak self] result in
                guard let self else { return }
                switch result {
                case .success(let cancelled):
                    self.sendJSON(["cancelled": cancelled], on: connection)
                case .failure(let error):
                    let notFound = (error as? SubagentCancelError) == .notFound
                    self.sendError(notFound ? 404 : 409, error.localizedDescription, on: connection)
                }
            }
            return
        }

        if parts.count >= 2, parts[1] == "input" {
            if parts.count == 2, request.method == "GET" {
                let requests = Self.presentedInputs(session)
                sendEncoded(on: connection) { try JSONEncoder().encode(["requests": requests]) }
            } else if parts.count == 3, request.method == "POST",
                      let requestID = UUID(uuidString: String(parts[2])) {
                guard request.body.count <= 12000, let json,
                      Set(json.keys).isSubset(of: ["decision", "text"]), json["decision"] is String,
                      json["text"] == nil || json["text"] is String else {
                    sendError(400, "Provide a decision and, only when requested, a text value.", on: connection)
                    return
                }
                do {
                    let answer = try JSONDecoder().decode(InputRequestAnswer.self, from: request.body)
                    try session.respondToInput(id: requestID, answer: answer)
                    sendJSON(["accepted": true], on: connection)
                } catch let error as InputRequestError {
                    sendError(error == .unavailable ? 409 : 400, error.localizedDescription, on: connection)
                } catch {
                    sendError(400, "Invalid input response.", on: connection)
                }
            } else { sendError(405, "method not allowed", on: connection) }
            return
        }

        if parts.count >= 2, parts[1] == "videos" {
            guard session.supportsRemoteImages else {
                sendError(409, "Choose a Claude, Copilot, or Codex backend to analyze videos.", on: connection)
                return
            }
            guard (parts.count == 3 || (parts.count == 4 && parts[3] == "prepare")),
                  let uploadID = UUID(uuidString: String(parts[2])) else {
                sendError(400, "invalid video upload ID", on: connection)
                return
            }
            let method = request.method
            guard (parts.count == 3 && ["GET", "PUT"].contains(method))
                    || (parts.count == 4 && method == "POST") else {
                sendError(405, "method not allowed", on: connection)
                return
            }
            Task {
                do {
                    let upload: RemoteVideoUpload?
                    if method == "GET" {
                        upload = try await RemoteVideoAttachments.shared.status(sessionID: id, uploadID: uploadID)
                    } else if method == "PUT" {
                        guard let offset = request.query("offset").flatMap(Int.init),
                              let total = request.query("totalBytes").flatMap(Int.init),
                              let format = request.query("format"), let name = request.query("name"),
                              let sha256 = request.query("sha256") else {
                            throw RemoteVideoError(status: 400, message: "Video upload metadata is required.")
                        }
                        upload = try await RemoteVideoAttachments.shared.receive(
                            sessionID: id, uploadID: uploadID, offset: offset,
                            upload: RemoteVideoUpload(totalBytes: total, format: format, name: name,
                                                      sha256: sha256, receivedBytes: 0),
                            data: request.body
                        )
                    } else {
                        try await RemoteVideoAttachments.shared.prepare(sessionID: id, uploadID: uploadID)
                        upload = nil
                    }
                    guard manager.managedSession(id: id).map({ !$0.isPrivate }) == true else {
                        sendError(404, "session not found", on: connection)
                        return
                    }
                    if let upload {
                        sendEncoded(on: connection) {
                            try JSONEncoder().encode(["upload": upload])
                        }
                    } else {
                        sendJSON(["ready": true], on: connection)
                    }
                } catch let error as RemoteVideoError {
                    sendError(error.status, error.message, on: connection)
                } catch {
                    Log.write("remote-control: video preparation failed: \(error.localizedDescription)")
                    sendError(422, "Could not save or decode this video on the Mac. Choose a playable MOV or MP4 and check disk space.", on: connection)
                }
            }
            return
        }

        if parts.count >= 2, parts[1] == "files" {
            guard session.supportsRemoteImages else {
                sendError(409, "Choose a Claude, Copilot, or Codex backend to attach files.", on: connection)
                return
            }
            guard parts.count == 3, let uploadID = UUID(uuidString: String(parts[2])) else {
                sendError(400, "invalid file upload ID", on: connection)
                return
            }
            let method = request.method
            guard ["GET", "PUT"].contains(method) else {
                sendError(405, "method not allowed", on: connection)
                return
            }
            Task {
                do {
                    let upload: RemoteFileUpload
                    if method == "GET" {
                        upload = try await RemoteFileAttachments.shared.status(sessionID: id, uploadID: uploadID)
                    } else {
                        guard let offset = request.query("offset").flatMap(Int.init),
                              let total = request.query("totalBytes").flatMap(Int.init),
                              let name = request.query("name"), let sha256 = request.query("sha256") else {
                            throw RemoteVideoError(status: 400, message: "File upload metadata is required.")
                        }
                        upload = try await RemoteFileAttachments.shared.receive(
                            sessionID: id, uploadID: uploadID, offset: offset,
                            upload: RemoteFileUpload(totalBytes: total, name: name, sha256: sha256, receivedBytes: 0),
                            data: request.body
                        )
                    }
                    guard manager.managedSession(id: id).map({ !$0.isPrivate }) == true else {
                        sendError(404, "session not found", on: connection)
                        return
                    }
                    sendEncoded(on: connection) { try JSONEncoder().encode(["upload": upload]) }
                } catch let error as RemoteVideoError {
                    sendError(error.status, error.message, on: connection)
                } catch {
                    Log.write("remote-control: file upload failed: \(error.localizedDescription)")
                    sendError(422, "Could not save this file on the Mac. Check disk space and try again.", on: connection)
                }
            }
            return
        }

        // A reply's reasoning in full (or incremental delta via ?afterStep=N), for clients that got titles only.
        if parts.count == 4, parts[1] == "messages", parts[3] == "reasoning", request.method == "GET" {
            guard let messageID = UUID(uuidString: String(parts[2])),
                  let message = session.messages.first(where: { $0.id == messageID }) else {
                sendError(404, "message no longer available", on: connection)
                return
            }
            let afterStep = request.query("afterStep").flatMap(Int.init)
            sendEncoded(on: connection, pool: detailWorkPool) {
                try JSONSerialization.data(withJSONObject: RemoteHistory.reasoning(message, afterStep: afterStep), options: [.sortedKeys])
            }
            return
        }
        // One step in full: its title, input and output, for clients that got `detailBytes` in its place.
        if parts.count == 5, parts[1] == "messages", parts[3] == "steps", request.method == "GET" {
            guard let messageID = UUID(uuidString: String(parts[2])),
                  let message = session.messages.first(where: { $0.id == messageID }),
                  let activity = message.activities.first(where: { $0.id == String(parts[4]) }) else {
                sendError(404, "step no longer available", on: connection)
                return
            }
            let object = RemoteHistory.step(activity)
            sendEncoded(on: connection, pool: detailWorkPool) {
                try JSONSerialization.data(withJSONObject: ["step": object], options: [.sortedKeys])
            }
            return
        }
        if parts.count == 3, parts[1] == "messages", request.method == "GET" {
            guard let messageID = UUID(uuidString: String(parts[2])),
                  let message = session.messages.first(where: { $0.id == messageID }) else {
                sendError(404, "message no longer available", on: connection)
                return
            }
            let index = session.messages.firstIndex { $0.id == messageID } ?? 0
            let tags = ThreadTags.tags(in: session.messages, range: index..<index + 1, sessionID: id)
            let object = messageSnapshot(message, sessionID: id, liveReplyID: session.liveReplyID,
                                         home: HomeReplyView(session), thread: tags[messageID])
            sendEncoded(on: connection, pool: detailWorkPool) {
                try JSONSerialization.data(withJSONObject: ["message": object], options: [.sortedKeys])
            }
            return
        }
        // A thread tag's thread: its prompt and the earlier messages in it (Home).
        if parts.count == 3, parts[1] == "threads", request.method == "GET" {
            let home = HomeReplyView(session)
            guard let threadID = UUID(uuidString: String(parts[2])),
                  let thread = ThreadTags.thread(
                    threadID, in: session.messages, before: request.query("before").flatMap(UUID.init(uuidString:)),
                    sessionID: id, visibleText: { message in
                        message.role == .assistant ? home?.text(of: message) ?? message.text : message.text
                    },
                    tabConversation: { [manager] handoff in
                        // Enforce Familiar's personal/coding firewall inside thread previews too.
                        if session.isFamiliar {
                            guard handoff.isAgent == true,
                                  SpecialistAgentStore.shared.agent(id: handoff.tabID)?.canAccessCodingProjects != true else {
                                return nil
                            }
                        }
                        // The tab's side of a handoff: an open or archived tab other tabs may read.
                        guard let tab = try? TabInsight.resolve(handoff.tabID.uuidString, in: manager) else { return nil }
                        return .init(tabID: tab.id, tabTitle: tab.title,
                                     messages: CantripHomeDelegations.conversation(of: handoff, in: tab.messages))
                    }
                  ) else {
                sendError(404, "This thread's first message is no longer available.", on: connection)
                return
            }
            sendEncoded(on: connection, pool: detailWorkPool) {
                try JSONSerialization.data(withJSONObject: ["thread": thread], options: [.sortedKeys])
            }
            return
        }
        if parts.count == 2, ["private-settings", "private-models", "private-tools"].contains(String(parts[1])) {
            do {
                guard session.isLocalPrivate else { throw SessionModelSettingsError(404, "Private Local tab not found.") }
                if parts[1] == "private-tools" {
                    // The servers Private Local may use and each one's read-only tools.
                    guard request.method == "GET" else { throw SessionModelSettingsError(405, "method not allowed") }
                    let refresh = request.query("refresh") == "1"
                    Task {
                        let tools = PrivateLocalTools.shared
                        let servers = tools.summary(await tools.catalog(refresh: refresh))
                        let encoder = JSONEncoder()
                        if let data = try? encoder.encode(["servers": servers]) {
                            send(status: 200, contentType: "application/json; charset=utf-8", body: data, on: connection)
                        } else {
                            sendError(500, "Couldn't list Private Local tools.", on: connection)
                        }
                    }
                    return
                }
                if parts[1] == "private-models" {
                    guard request.method == "GET" else { throw SessionModelSettingsError(405, "method not allowed") }
                    var configuration = try session.privateLocalConfiguration()
                    if let baseURL = request.query("baseURL") { configuration.baseURL = baseURL }
                    // Older clients send only the URL and keep the saved server API.
                    if let api = request.query("api") {
                        guard let value = PrivateLocalAPI(rawValue: api) else {
                            throw SessionModelSettingsError(400, "Choose Ollama or an OpenAI-compatible server API.")
                        }
                        configuration.api = value
                    }
                    try configuration.validate(requireModel: false)
                    Task {
                        let client = PrivateLocalClient()
                        defer { client.close() }
                        do {
                            let models = try await client.models(configuration)
                            sendJSON(["models": models], on: connection)
                        } catch {
                            sendError(502, error.localizedDescription, on: connection)
                        }
                    }
                    return
                }
                if request.method == "POST" {
                    guard let json, Set(json.keys) == ["revision", "configuration"],
                          let revision = json["revision"] as? String,
                          let fields = json["configuration"] as? [String: Any] else {
                        throw SessionModelSettingsError(400, "Provide revision and the complete Private Local configuration.")
                    }
                    let saved = try session.privateLocalConfiguration()
                    let configuration = try PrivateLocalConfiguration.remote(fields, savedAPI: saved.api, savedTools: saved.tools)
                    try session.updatePrivateLocalSettings(configuration, revision: revision)
                } else if request.method != "GET" {
                    throw SessionModelSettingsError(405, "method not allowed")
                }
                let data = try JSONEncoder().encode(session.privateLocalSnapshot())
                send(status: 200, contentType: "application/json; charset=utf-8", body: data, on: connection)
            } catch let error as SessionModelSettingsError {
                sendError(error.status, error.message, on: connection)
            } catch {
                sendError(400, "Could not read or save Private Local settings. Reload before retrying.", on: connection)
            }
            return
        }
        if parts.count >= 2, parts[1] == "sandbox" {
            handleSessionSandbox(request, session: session, subpath: parts, json: json, on: connection)
            return
        }
        if parts.count >= 2, parts[1] == "gate" {
            handleSessionMainTabGate(request, session: session, subpath: parts, on: connection)
            return
        }
        if parts.count >= 2, parts[1] == "checkpoints" {
            handleSessionCheckpoints(request, json: json, session: session, subpath: parts, on: connection)
            return
        }
        if parts.count == 2, parts[1] == "model-settings" {
            do {
                guard !session.isLocalPrivate else {
                    throw SessionModelSettingsError(409, "Private Local cannot use cloud models. Open Private Local Settings.")
                }
                guard !session.isCantripHomeBackground else {
                    throw SessionModelSettingsError(409, "Background runs use Cantrip Home's model. Change it in Home.")
                }
                // `?backend=Claude Code` (or `mac`): the settings this tab would have there, unsaved.
                var preview: BackendKind?
                if request.method == "POST" {
                    guard let json, let revision = json["revision"] as? String else {
                        throw SessionModelSettingsError(400, "Provide revision and usesDefaults.")
                    }
                    // `backend`: one of the tab backends, or null for the Mac's; absent keeps it.
                    var change = TabBackendChange.unchanged
                    if let value = json["backend"] {
                        if value is NSNull {
                            change = .mac
                        } else if let name = value as? String, let kind = BackendKind(rawValue: name) {
                            change = .backend(kind)
                        } else {
                            throw SessionModelSettingsError(400, "backend must be a backend's name or null.")
                        }
                    }
                    let fields = Set(json.keys).subtracting(["backend"])
                    if fields == ["revision"], change != .unchanged {
                        try session.updateModelSettings(nil, revision: revision, backend: change, keepsSelection: true)
                    } else {
                        guard let inherit = json["usesDefaults"] as? NSNumber, CFGetTypeID(inherit) == CFBooleanGetTypeID() else {
                            throw SessionModelSettingsError(400, "Provide revision and usesDefaults.")
                        }
                        let selection: SessionModelSelection?
                        if inherit.boolValue {
                            guard fields == ["revision", "usesDefaults"] else {
                                throw SessionModelSettingsError(400, "Do not include overrides when using Mac defaults.")
                            }
                            selection = nil
                        } else {
                            guard fields == ["revision", "usesDefaults", "model", "effort", "contextTier"],
                                  let model = json["model"] as? String, let effort = json["effort"] as? String,
                                  let tier = json["contextTier"] as? String else {
                                throw SessionModelSettingsError(400, "Provide model, effort and contextTier strings.")
                            }
                            selection = SessionModelSelection(model: model, effort: effort, contextTier: tier)
                        }
                        try session.updateModelSettings(selection, revision: revision, backend: change)
                    }
                } else if request.method == "GET" {
                    if let name = request.query("backend") {
                        if name == "mac" {
                            preview = session.isLocalPrivate ? nil : session.settings.backend
                        } else if let kind = BackendKind(rawValue: name), AppSettings.tabBackends.contains(kind) {
                            preview = kind
                        } else {
                            throw SessionModelSettingsError(400, "Ask about Copilot, Claude Code, Codex, Antigravity or mac.")
                        }
                    }
                    let backend = AppSettings.tabModelBackend(for: preview ?? session.effectiveBackendKind)
                    if request.query("refresh") == "true" {
                        session.settings.refreshTabModels(for: backend)
                    } else if session.settings.tabModelCatalog(for: backend).refreshError == nil {
                        session.settings.refreshTabModelsIfNeeded(for: backend)
                    }
                } else {
                    throw SessionModelSettingsError(405, "method not allowed")
                }
                let data = try JSONEncoder().encode(session.modelSettingsSnapshot(on: preview))
                send(status: 200, contentType: "application/json; charset=utf-8", body: data, on: connection)
            } catch let error as SessionModelSettingsError {
                sendError(error.status, error.message, on: connection)
            } catch {
                Log.write("remote-control: model settings failed: \(error.localizedDescription)")
                sendError(500, "Could not save model settings on the Mac. Reload before retrying.", on: connection)
            }
            return
        }
        if parts.count == 2, parts[1] == "move" {
            guard request.method == "POST" else {
                sendError(405, "method not allowed", on: connection)
                return
            }
            guard let json, Set(json.keys) == ["targetID", "placement"],
                  let rawTarget = json["targetID"] as? String,
                  let targetID = UUID(uuidString: rawTarget),
                  let placement = json["placement"] as? String,
                  ["before", "after"].contains(placement) else {
                sendError(400, "targetID must be a UUID and placement must be before or after", on: connection)
                return
            }
            guard manager.sessions.contains(where: { $0.id == targetID && !$0.isPrivate }) else {
                sendError(404, "session not found", on: connection)
                return
            }
            do {
                try manager.moveSession(id, relativeTo: targetID, after: placement == "after")
                let sessions = manager.sessions.filter { !$0.isPrivate }
                    .map { snapshot($0, includeMessages: false, on: connection) }
                sendJSON(["sessions": sessions, "sections": manager.tabSections.map(\.json)], on: connection)
            } catch {
                sendError(409, error.localizedDescription, on: connection)
            }
            return
        }

        if parts.count >= 2, parts[1] == "terminal" {
            let from = request.query("from").flatMap(Int.init)
            let epoch = request.query("epoch")
            switch (request.method, parts.count) {
            case ("GET", 2):
                guard !session.isLocalPrivate else {
                    sendError(409, "Shell commands and tools are disabled in Private Local.", on: connection)
                    return
                }
                let snapshot = TabTerminalRemote.snapshot(session, from: from, epoch: epoch)
                sendEncoded(on: connection) { try JSONEncoder().encode(snapshot) }
            case ("POST", 2), ("POST", 3):
                guard request.body.count <= TabTerminalRemote.maximumCommandLength + 1024 else {
                    sendError(413, "That command is too long for the terminal.", on: connection)
                    return
                }
                do {
                    let snapshot = try TabTerminalRemote.perform(parts.count == 3 ? String(parts[2]) : nil,
                                                                 json: json, session: session,
                                                                 from: from, epoch: epoch)
                    sendEncoded(on: connection) { try JSONEncoder().encode(snapshot) }
                } catch let error as TabTerminalError {
                    sendError(error.status, error.message, on: connection)
                } catch {
                    sendError(500, "The terminal could not run that on the Mac.", on: connection)
                }
            default:
                sendError(parts.count > 3 ? 404 : 405, parts.count > 3 ? "not found" : "method not allowed",
                          on: connection)
            }
            return
        }
        if parts.count >= 2, parts[1] == "previews" {
            guard request.method == "GET" else {
                sendError(405, "method not allowed", on: connection)
                return
            }
            guard parts.count == 4 || (parts.count == 5 && parts[4] == "thumbnail"),
                  let messageID = UUID(uuidString: String(parts[2])) else {
                sendError(404, "preview not found", on: connection)
                return
            }
            let imageID = "previews/\(parts[2])/\(parts[3])"
            guard !session.isLocalPrivate, RemoteGeneratedImages.validID(imageID),
                  let text = Self.previewSourceText(in: session, id: messageID),
                  let reference = RemoteGeneratedImages.presentation(
                    text,
                    messageID: messageID,
                    additionalRoots: generatedImageRoots(sessionID: session.id)
                  )
                    .images.first(where: { $0.id == imageID }) else {
                sendError(404, "preview not found in this session", on: connection)
                return
            }
            Task {
                do {
                    let data = try await generatedImages.read(reference, sessionID: id, thumbnail: parts.count == 5)
                    guard                     let current = manager.managedSession(id: id), !current.isPrivate,
                          let text = Self.previewSourceText(in: current, id: messageID),
                          RemoteGeneratedImages.presentation(
                            text,
                            messageID: messageID,
                            additionalRoots: generatedImageRoots(sessionID: current.id)
                          )
                            .images.contains(where: { $0.id == imageID }) else {
                        sendError(404, "preview not found in this session", on: connection)
                        return
                    }
                    sendJSON(["data": data.base64EncodedString()], on: connection)
                } catch {
                    Log.write("remote-control: generated preview failed: \(error.localizedDescription)")
                    sendError(404, "The generated image is no longer available or cannot be previewed on the Mac.",
                              on: connection)
                }
            }
            return
        }
        if parts.count >= 2, parts[1] == "attachments" {
            guard request.method == "GET" else {
                sendError(405, "method not allowed", on: connection)
                return
            }
            guard parts.count == 4 || (parts.count == 5 && parts[4] == "thumbnail") else {
                sendError(404, "image not found", on: connection)
                return
            }
            let imageID = "\(parts[2])/\(parts[3])"
            let prompts = session.messages.filter { $0.role == .user }.map(\.text)
                + session.queued.map(\.text)
            guard RemoteImageAttachments.validID(imageID),
                  prompts.contains(where: {
                      RemoteImageAttachments.presentation($0, sessionID: id).imageIDs.contains(imageID)
                  }) else {
                sendError(404, "image not found in this session", on: connection)
                return
            }
            let thumbnail = parts.count == 5
            Task {
                do {
                    let data = try await Task.detached(priority: .userInitiated) {
                        try RemoteImageAttachments.read(id: imageID, sessionID: id, thumbnail: thumbnail)
                    }.value
                    guard manager.managedSession(id: id).map({ !$0.isPrivate }) == true else {
                        sendError(404, "session not found", on: connection)
                        return
                    }
                    sendJSON(["data": data.base64EncodedString()], on: connection)
                } catch {
                    Log.write("remote-control: attachment read failed: \(error.localizedDescription)")
                    sendError(404, "The attached image is no longer available on the Mac.", on: connection)
                }
            }
            return
        }
        if parts.count == 2, parts[1] == "events" {
            guard request.method == "GET" else {
                sendError(405, "method not allowed", on: connection)
                return
            }
            handleSSEStream(session: session, request: request, on: connection)
            return
        }
        if parts.count == 1, request.method == "GET" {
            if connection.trace.usesPagedHistory {
                let summary = snapshot(session, includeMessages: false, on: connection)
                if request.query("before") == nil,
                   request.query("revision") == summary["historyRevision"] as? String {
                    sendJSON(["unchanged": true], on: connection)
                    return
                }
                var end = session.messages.endIndex
                if let before = request.query("before") {
                    guard let cursor = UUID(uuidString: before),
                          let index = session.messages.firstIndex(where: { $0.id == cursor }) else {
                        sendError(409, "History changed. Refresh the conversation before loading older messages.", on: connection)
                        return
                    }
                    end = index
                }
                let afterMessageID = request.query("before") == nil
                    ? request.query("afterMessageID").flatMap(UUID.init(uuidString:))
                    : nil
                let afterSeq = request.query("before") == nil
                    ? request.query("afterSeq").flatMap(UInt64.init)
                    : nil
                sendPagedSession(session, summary: summary, end: end,
                                 recentExchanges: request.query("before") == nil ? recentExchanges : nil,
                                 afterMessageID: afterMessageID,
                                 afterSeq: afterSeq,
                                 on: connection)
                return
            }
            sendJSON(["session": snapshot(session, on: connection)], on: connection)
            return
        }
        if handleQueueManagementRoute(parts: parts, request: request, session: session,
                                      recentExchanges: recentExchanges, on: connection) {
            return
        }
        if parts.count == 3, parts[1] == "queue", request.method == "DELETE" {
            guard let promptID = UUID(uuidString: String(parts[2])) else {
                sendError(400, "queued message ID must be a UUID", on: connection)
                return
            }
            guard let index = session.queued.firstIndex(where: { $0.id == promptID }) else {
                sendError(409, "This message is no longer queued. It may have started or been removed on another device.", on: connection)
                return
            }
            // Resolve and remove on the main actor without yielding to queue draining.
            let removed = session.queued[index]
            session.removeQueued(at: index)
            CantripHomeDelegations.shared.syncRemovedQueuedItem(tabID: session.id, item: removed)
            sendSession(session, recentExchanges: recentExchanges, on: connection)
            return
        }
        if parts.count == 4, parts[1] == "queue", parts[3] == "send" {
            guard request.method == "POST" else {
                sendError(405, "method not allowed", on: connection)
                return
            }
            guard request.body.count <= 1024 else {
                sendError(400, "Sending a queued message now takes no request body.", on: connection)
                return
            }
            guard let promptID = UUID(uuidString: String(parts[2])) else {
                sendError(400, "queued message ID must be a UUID", on: connection)
                return
            }
            if let problem = session.sendQueuedNow(id: promptID) {
                sendError(409, problem, on: connection)
                return
            }
            sendSession(session, recentExchanges: recentExchanges, on: connection)
            return
        }
        guard request.method == "POST", parts.count == 2 else {
            sendError(405, "method not allowed", on: connection)
            return
        }

        switch parts[1] {
        case "seen":
            // A client opened the tab or agent: its alerts stop counting toward that app icon's badge.
            let topics = session.pushTopics
            Task {
                var badge = 0
                for topic in topics {
                    badge = await notifications.markSeen(session.id, topic: topic)
                }
                sendJSON(["badge": badge], on: connection)
            }
        case "metadata":
            guard let body = json,
                  !body.isEmpty,
                  Set(body.keys).isSubset(of: [
                      "customTitle", "isLocked", "sectionID", "mergeChildTabsWhenIdle",
                      "postTurnGateEnabled", "postTurnGateAutoFix",
                  ]),
                  body["customTitle"] == nil || body["customTitle"] is String,
                  ["isLocked", "mergeChildTabsWhenIdle"].allSatisfy({ key in
                      body[key] == nil || (body[key] as? NSNumber).map({ CFGetTypeID($0) == CFBooleanGetTypeID() }) == true
                  }),
                  ["postTurnGateEnabled", "postTurnGateAutoFix"].allSatisfy({ key in
                      body[key] == nil || body[key] is NSNull
                          || (body[key] as? NSNumber).map({ CFGetTypeID($0) == CFBooleanGetTypeID() }) == true
                  }),
                  body["sectionID"] == nil || body["sectionID"] is NSNull
                    || (body["sectionID"] as? String).flatMap(UUID.init(uuidString:)) != nil else {
                sendError(400, "Provide customTitle (string), isLocked (boolean), mergeChildTabsWhenIdle (boolean), postTurnGateEnabled/postTurnGateAutoFix (boolean or null), and/or sectionID (UUID or null).", on: connection)
                return
            }
            do {
                if body.keys.contains("sectionID") {
                    try manager.setSection((body["sectionID"] as? String).flatMap(UUID.init(uuidString:)), for: session.id)
                }
                try session.updateTab(name: body["customTitle"] as? String,
                                      isLocked: body["isLocked"] as? Bool)
                if let whenIdle = body["mergeChildTabsWhenIdle"] as? Bool { try session.setMergesChildTabsWhenIdle(whenIdle) }
                if body.keys.contains("postTurnGateEnabled") || body.keys.contains("postTurnGateAutoFix") {
                    try session.updatePostTurnGateOverrides(
                        hasEnabledKey: body.keys.contains("postTurnGateEnabled"),
                        enabled: body["postTurnGateEnabled"] as? Bool,
                        hasAutoFixKey: body.keys.contains("postTurnGateAutoFix"),
                        autoFix: body["postTurnGateAutoFix"] as? Bool
                    )
                }
                sendSession(session, recentExchanges: recentExchanges, on: connection)
            } catch let error as SessionTabError {
                sendError(400, error.localizedDescription, on: connection)
            } catch let error as TabSectionError {
                sendError(error.status, error.localizedDescription, on: connection)
            } catch let error as SessionModelSettingsError {
                sendError(error.status, error.message, on: connection)
            } catch {
                Log.write("remote-control: tab metadata storage failed: \(error.localizedDescription)")
                sendError(500, "Could not save the tab on the Mac.", on: connection)
            }
        case "messages":
            if let message = session.privateStorageError {
                sendError(503, message, on: connection)
                return
            }
            guard let body = json,
                  let text = body["text"] as? String
            else {
                sendError(400, "message text is required", on: connection)
                return
            }
            do { try session.validateBotMessage(text) }
            catch {
                sendError(422, error.localizedDescription, on: connection)
                return
            }
            guard let rawMode = (body["mode"] ?? "auto") as? String,
                  let mode = MessageDeliveryMode(rawValue: rawMode) else {
                sendError(400, "mode must be auto, queue, interrupt, or inject", on: connection)
                return
            }
            let compactAck = request.query("ack")?.lowercased() == "compact"
                || request.headers["x-cantrip-ack"]?.lowercased() == "compact"
            let clientMessageID: UUID?
            do {
                let bodyID: UUID?
                if let value = body["clientMessageID"], !(value is NSNull) {
                    guard let raw = value as? String, let parsed = UUID(uuidString: raw) else {
                        sendError(400, "clientMessageID must be a UUID.", on: connection)
                        return
                    }
                    bodyID = parsed
                } else {
                    bodyID = nil
                }
                let headerID: UUID?
                if let rawHeader = request.headers["idempotency-key"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !rawHeader.isEmpty {
                    guard let parsed = UUID(uuidString: rawHeader) else {
                        sendError(400, "Idempotency-Key must be a UUID.", on: connection)
                        return
                    }
                    headerID = parsed
                } else {
                    headerID = nil
                }
                if let bodyID, let headerID, bodyID != headerID {
                    sendError(400, "clientMessageID and Idempotency-Key must match.", on: connection)
                    return
                }
                clientMessageID = bodyID ?? headerID
            }
            let replyNow: (UUID?, Bool, Bool, Bool?) -> Void = { messageID, wasQueued, deduplicated, copied in
                if compactAck {
                    self.sendCompactMessageAck(
                        session,
                        clientMessageID: clientMessageID,
                        messageID: messageID,
                        queued: wasQueued,
                        deduplicated: deduplicated,
                        copied: copied,
                        on: connection
                    )
                } else {
                    self.sendSession(session, status: 202, recentExchanges: recentExchanges, on: connection)
                }
            }
            // A cluster that copies Home says yes once the other devices that could take over have the message too.
            let replyAccepted: (UUID?, Bool, Bool) -> Void = { messageID, wasQueued, deduplicated in
                Self.afterHomeCopy(of: session) { replyNow(messageID, wasQueued, deduplicated, $0) }
            }
            var idempotencyToken: RemoteMessageIdempotencyStore.Token?
            let failAndSend: (Int, String) -> Void = { status, message in
                if let token = idempotencyToken {
                    self.messageIdempotency.fail(token, status: status, message: message)
                    idempotencyToken = nil
                }
                self.sendError(status, message, on: connection)
            }
            let recordAcceptedAndReply: (Set<UUID>, Set<UUID>) -> Void = { beforeRecentUserIDs, beforeQueuedIDs in
                let newQueued = session.queued.last(where: { !beforeQueuedIDs.contains($0.id) })
                let wasQueued = newQueued != nil
                let acceptedMessageID: UUID? = newQueued?.id
                    ?? session.messages.suffix(16).last(where: { $0.role == .user && !beforeRecentUserIDs.contains($0.id) })?.id
                if let token = idempotencyToken {
                    let persist = !session.isPrivate && !session.isLocalPrivate
                    let record = self.messageIdempotency.complete(
                        token, messageID: acceptedMessageID, queued: wasQueued, persist: persist
                    )
                    idempotencyToken = nil
                    replyAccepted(record.messageID, record.queued, false)
                } else {
                    replyAccepted(acceptedMessageID, wasQueued, false)
                }
            }
            do {
                let inputRequestID: UUID?
                if let value = body["inputRequestID"] {
                    guard let raw = value as? String, let parsed = UUID(uuidString: raw), mode == .auto else {
                        sendError(400, "A chat reply requires an input request UUID and auto delivery.", on: connection)
                        return
                    }
                    inputRequestID = parsed
                } else { inputRequestID = nil }
                let images = try RemoteImageAttachments.decode(body["images"])
                let replyRequest = try MessageReplyRequest.parse(body["replyTo"])
                // Cantrip's own panel on this Mac (the background agents' app): the selected text and
                // screenshots it took, so the message runs like one typed into the panel.
                let sendsMacContext = body["macContext"] != nil
                if sendsMacContext, !LocalClientKey.matches(request.headers[LocalClientKey.header]) {
                    sendError(403, "Only Cantrip on this Mac can send what's on its screen.", on: connection)
                    return
                }
                var videoID: UUID?
                if let value = body["videoID"] {
                    guard let raw = value as? String, let uploadID = UUID(uuidString: raw) else {
                        sendError(400, "videoID must be a video upload ID.", on: connection)
                        return
                    }
                    videoID = uploadID
                }
                var fileIDs: [UUID] = []
                if let value = body["fileIDs"] {
                    let raw = value as? [String] ?? []
                    fileIDs = raw.compactMap(UUID.init(uuidString:))
                    guard !raw.isEmpty, raw.count <= RemoteFileAttachments.maximumCount,
                          fileIDs.count == raw.count, Set(fileIDs).count == fileIDs.count else {
                        sendError(400, "Attach up to five files, each sent once.", on: connection)
                        return
                    }
                }
                if let clientMessageID {
                    let digest = RemoteMessageIdempotencyStore.requestDigest(
                        text: text,
                        mode: mode,
                        inputRequestID: inputRequestID,
                        replyRequest: replyRequest,
                        images: images,
                        videoID: videoID,
                        fileIDs: fileIDs,
                        sendsMacContext: sendsMacContext
                    )
                    switch messageIdempotency.begin(sessionID: id, clientMessageID: clientMessageID, digest: digest) {
                    case .reserved(let token):
                        idempotencyToken = token
                    case .completed(let existing):
                        replyAccepted(existing.messageID, existing.queued, true)
                        return
                    case .awaiting(let waiter):
                        Task { @MainActor in
                            switch await waiter.wait() {
                            case .success(let existing):
                                replyAccepted(existing.messageID, existing.queued, true)
                            case .failure(let error):
                                self.sendError(error.status, error.message, on: connection)
                            }
                        }
                        return
                    case .conflict:
                        sendError(409, "clientMessageID was already used for a different message.", on: connection)
                        return
                    }
                }
                if let inputRequestID {
                    try session.validateChatInput(id: inputRequestID)
                }
                let replyTo = try replyRequest.map { try session.resolveReplyReference($0) }
                // Where the device is, when its "Share location" setting is on; nil means the Mac's
                // location stands in. Only the message's backend prompt carries it.
                let location = try RemoteClientLocation.parse(body["location"])
                let macContext = sendsMacContext
                    ? try RemoteMacContext.parse(body["macContext"], captureDirectory: CantripPaths.cache) : nil
                if videoID != nil || !fileIDs.isEmpty {
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard session.supportsRemoteImages else {
                        failAndSend(409, videoID != nil
                                    ? "The selected backend does not support video analysis."
                                    : "The selected backend can't read attached files.")
                        return
                    }
                    guard !trimmed.hasPrefix("!"), !trimmed.hasPrefix("/") else {
                        failAndSend(400, "Attach videos and files to an agent prompt, not a shell or slash command.")
                        return
                    }
                    Task { @MainActor in
                        do {
                            var video: String?
                            if let videoID {
                                video = try await RemoteVideoAttachments.shared.claim(sessionID: id, uploadID: videoID)
                            }
                            var files: [String] = []
                            for fileID in fileIDs {
                                files.append(try await RemoteFileAttachments.shared.claim(sessionID: id, uploadID: fileID))
                            }
                            guard manager.managedSession(id: id) === session, !session.isPrivate,
                                  session.supportsRemoteImages else {
                                failAndSend(409, "The session changed before the attachments could be sent.")
                                return
                            }
                            let prompt = try RemoteImageAttachments.preparePrompt(
                                RemoteFileAttachments.prompt(trimmed, video: video, files: files, imageCount: images.count),
                                images: images, sessionID: session.id
                            )
                            let beforeRecentUserIDs = Set(session.messages.suffix(16).map(\.id))
                            let beforeQueuedIDs = Set(session.queued.map(\.id))
                            if let inputRequestID { try session.respondInChat(id: inputRequestID, text: prompt) }
                            else if let macContext { session.submitFromMac(prompt, mode: mode, context: macContext, replyTo: replyTo) }
                            // A paired client's queued message may auto-fork, like one sent with Auto.
                            else {
                                let client = RemoteClientMessage(location: await location?.named())
                                session.submitRemote(prompt, mode: mode, autoForkEligible: true, client: client, fromUser: true, replyTo: replyTo)
                            }
                            recordAcceptedAndReply(beforeRecentUserIDs, beforeQueuedIDs)
                        } catch let error as InputRequestError {
                            failAndSend(error == .unavailable ? 409 : 400, error.localizedDescription)
                        } catch let error as RemoteVideoError {
                            failAndSend(error.status, error.message)
                        } catch let error as RemoteImageAttachmentError {
                            failAndSend(400, error.localizedDescription)
                        } catch {
                            Log.write("remote-control: attachment claim failed: \(error.localizedDescription)")
                            failAndSend(500, "Could not retain the attachments for this session.")
                        }
                    }
                    return
                }
                guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || !images.isEmpty else {
                    failAndSend(400, "message text or images are required")
                    return
                }
                guard images.isEmpty || session.supportsRemoteImages else {
                    failAndSend(409, "The selected Cantrip backend does not support image attachments.")
                    return
                }
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard images.isEmpty || (!trimmed.hasPrefix("!") && !trimmed.hasPrefix("/")) else {
                    failAndSend(400, "Attach images to an agent prompt, not a shell or slash command.")
                    return
                }
                let prompt = try RemoteImageAttachments.preparePrompt(
                    text, images: images, sessionID: session.id
                )
                let beforeRecentUserIDs = Set(session.messages.suffix(16).map(\.id))
                let beforeQueuedIDs = Set(session.queued.map(\.id))
                if let inputRequestID { try session.respondInChat(id: inputRequestID, text: prompt) }
                else if let macContext { session.submitFromMac(prompt, mode: mode, context: macContext, replyTo: replyTo) }
                else if let location, location.label == nil {
                    // Name the place first (a browser or Windows PC sends coordinates only).
                    Task { @MainActor in
                        let client = RemoteClientMessage(location: await location.named())
                        guard manager.managedSession(id: id) === session, !session.isPrivate else {
                            failAndSend(409, "The session closed before the message could be sent.")
                            return
                        }
                        let asyncBeforeUserIDs = Set(session.messages.suffix(16).map(\.id))
                        let asyncBeforeQueuedIDs = Set(session.queued.map(\.id))
                        session.submitRemote(prompt, mode: mode, autoForkEligible: true, client: client, fromUser: true, replyTo: replyTo)
                        recordAcceptedAndReply(asyncBeforeUserIDs, asyncBeforeQueuedIDs)
                    }
                    return
                } else {
                    session.submitRemote(prompt, mode: mode, autoForkEligible: true,
                                         client: RemoteClientMessage(location: location), fromUser: true, replyTo: replyTo)
                }
                recordAcceptedAndReply(beforeRecentUserIDs, beforeQueuedIDs)
                return
            } catch let error as MessageReplyRequest.Invalid {
                failAndSend(400, error.localizedDescription)
                return
            } catch let error as SessionModelSettingsError {
                failAndSend(error.status, error.message)
                return
            } catch let error as RemoteClientLocation.Invalid {
                failAndSend(400, error.localizedDescription)
                return
            } catch let error as RemoteMacContext.Invalid {
                failAndSend(400, error.localizedDescription)
                return
            } catch let error as InputRequestError {
                failAndSend(error == .unavailable ? 409 : 400, error.localizedDescription)
                return
            } catch let error as RemoteImageAttachmentError {
                failAndSend(400, error.localizedDescription)
                return
            } catch {
                Log.write("remote-control: image storage failed: \(error.localizedDescription)")
                failAndSend(500, "Could not save the attached images on the Mac.")
                return
            }
        case "cancel":
            // Stop: the running turn ends and the queue waits, paused, for resumeQueue.
            session.stop()
            sendSession(session, recentExchanges: recentExchanges, on: connection)
        case "pauseQueue":
            session.pauseQueue()
            sendSession(session, recentExchanges: recentExchanges, on: connection)
        case "resumeQueue":
            session.resumeQueue()
            sendSession(session, recentExchanges: recentExchanges, on: connection)
        case "steer":
            guard request.body.count <= 16_384,
                  let message = (json?["message"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !message.isEmpty else {
                sendError(400, "Send {\"message\": \"...\"}.", on: connection)
                return
            }
            let source = (json?["source"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            session.steerActiveTurn(message, source: (source?.isEmpty == false) ? source! : "Cantrip Remote") { [weak self] outcome in
                guard let self else { return }
                switch outcome {
                case .success(let result):
                    var payload = result.json
                    payload["session"] = self.snapshot(session, on: connection)
                    self.sendJSON(payload, on: connection)
                case .failure(let error):
                    let status = (error as? TabControlError)?.status ?? 409
                    self.sendError(status, error.localizedDescription, on: connection)
                }
            }
        case "pause":
            let reason = (json?["reason"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            do {
                let result = try session.cleanPauseTab(reason: reason)
                var payload = result.json
                payload["session"] = snapshot(session, on: connection)
                sendJSON(payload, on: connection)
            } catch let error as TabControlError {
                sendError(error.status, error.localizedDescription, on: connection)
            } catch {
                sendError(400, error.localizedDescription, on: connection)
            }
        case "resumeTab":
            do {
                let result = try session.resumePausedTab()
                var payload = result.json
                payload["session"] = snapshot(session, on: connection)
                sendJSON(payload, on: connection)
            } catch let error as TabControlError {
                sendError(error.status, error.localizedDescription, on: connection)
            } catch {
                sendError(400, error.localizedDescription, on: connection)
            }
        case "delete-message":
            // Deletes a prompt and its replies everywhere the Mac keeps them (ChatSession.deleteExchange).
            guard request.body.count <= 1024, let body = json, Set(body.keys) == ["messageID"],
                  let messageID = (body["messageID"] as? String).flatMap(UUID.init(uuidString:)) else {
                sendError(400, "Send {\"messageID\": <message UUID>}.", on: connection)
                return
            }
            do {
                try session.deleteExchange(containing: messageID)
                sendSession(session, recentExchanges: recentExchanges, on: connection)
            } catch let error as SessionModelSettingsError {
                sendError(error.status, error.message, on: connection)
            } catch {
                sendError(500, "Could not delete the message on the Mac.", on: connection)
            }
        case "resume":
            // Continue on a failed run's message: {"messageID": …} from `continuableMessageIDs`.
            if let raw = json?["messageID"] {
                guard let messageID = (raw as? String).flatMap(UUID.init(uuidString:)) else {
                    sendError(400, "messageID must be a message UUID.", on: connection)
                    return
                }
                if let reason = session.continueFailedRun(from: messageID, includesAmbientContext: false) {
                    sendError(409, reason, on: connection)
                    return
                }
                sendSession(session, status: 202, recentExchanges: recentExchanges, on: connection)
                return
            }
            guard session.canResume, !session.isStreaming else {
                sendError(409, "session is not resumable", on: connection)
                return
            }
            session.resumeInterrupted()
            sendSession(session, status: 202, recentExchanges: recentExchanges, on: connection)
        case "new-conversation":
            guard !session.isLocked else {
                sendError(409, session.lockedReason, on: connection)
                return
            }
            guard !session.isStreaming else {
                sendError(409, "stop the running session before resetting it", on: connection)
                return
            }
            session.newConversation()
            sendSession(session, recentExchanges: recentExchanges, on: connection)
        case "start-fresh":
            guard request.body.count <= 1024, json?.isEmpty ?? true else {
                sendError(400, "Starting fresh takes no request body.", on: connection)
                return
            }
            do {
                try session.startFresh()
                sendSession(session, recentExchanges: recentExchanges, on: connection)
            } catch let error as SessionModelSettingsError {
                sendError(error.status, error.message, on: connection)
            } catch {
                sendError(500, "Could not start this tab fresh on the Mac.", on: connection)
            }
        case "close":
            guard !session.isLocked else {
                sendError(409, session.lockedReason, on: connection)
                return
            }
            guard let sessionIndex = manager.sessions.firstIndex(where: { $0 === session }) else {
                sendError(409, "This permanent session cannot be closed.", on: connection)
                return
            }
            manager.close(sessionIndex)
            let candidate = manager.sessions[min(sessionIndex, manager.sessions.count - 1)]
            let replacement = candidate.isPrivate
                ? manager.sessions.first(where: { !$0.isPrivate }) ?? manager.newSession()
                : candidate
            sendSession(replacement, recentExchanges: recentExchanges, afterJournal: session, on: connection)
        default:
            sendError(404, "action not found", on: connection)
        }
    }

    /// Serves read-only generated image previews, user image attachments, and message details for
    /// an archived (merged/settled) child tab whose parent is open and non-private, without
    /// restoring the child tab into the open tab list.
    @MainActor
    func handleArchivedChildAsset(
        _ request: HTTPRequest,
        childID: UUID,
        parts: [Substring],
        manager: SessionManager,
        on connection: RemoteRequestConnection
    ) -> Bool {
        guard let record = ChildTabStore.shared.record(childID),
              let parent = manager.managedSession(id: record.parentID),
              !parent.isPrivate else {
            return false
        }
        let messages = SessionManager.loadArchivedMessages(id: childID) ?? []
        if parts[1] == "previews" {
            guard parts.count == 4 || (parts.count == 5 && parts[4] == "thumbnail"),
                  let messageID = UUID(uuidString: String(parts[2])) else {
                sendError(404, "preview not found", on: connection)
                return true
            }
            let imageID = "previews/\(parts[2])/\(parts[3])"
            guard RemoteGeneratedImages.validID(imageID),
                  let message = messages.first(where: { $0.id == messageID && $0.role == .assistant }),
                  let reference = RemoteGeneratedImages.presentation(
                    message.text,
                    messageID: messageID,
                    additionalRoots: generatedImageRoots(sessionID: childID)
                  ).images.first(where: { $0.id == imageID }) else {
                sendError(404, "preview not found in this session", on: connection)
                return true
            }
            let thumbnail = parts.count == 5
            let parentID = record.parentID
            Task {
                do {
                    let data = try await generatedImages.read(reference, sessionID: childID, thumbnail: thumbnail)
                    guard manager.managedSession(id: parentID).map({ !$0.isPrivate }) == true else {
                        sendError(404, "session not found", on: connection)
                        return
                    }
                    sendJSON(["data": data.base64EncodedString()], on: connection)
                } catch {
                    Log.write("remote-control: archived child preview failed: \(error.localizedDescription)")
                    sendError(404, "The generated image is no longer available or cannot be previewed on the Mac.",
                              on: connection)
                }
            }
            return true
        }
        if parts[1] == "attachments" {
            guard parts.count == 4 || (parts.count == 5 && parts[4] == "thumbnail") else {
                sendError(404, "image not found", on: connection)
                return true
            }
            let imageID = "\(parts[2])/\(parts[3])"
            let prompts = messages.filter { $0.role == .user }.map(\.text)
            guard RemoteImageAttachments.validID(imageID),
                  prompts.contains(where: {
                      RemoteImageAttachments.presentation($0, sessionID: childID).imageIDs.contains(imageID)
                  }) else {
                sendError(404, "image not found in this session", on: connection)
                return true
            }
            let thumbnail = parts.count == 5
            let parentID = record.parentID
            Task {
                do {
                    let data = try await Task.detached(priority: .userInitiated) {
                        try RemoteImageAttachments.read(id: imageID, sessionID: childID, thumbnail: thumbnail)
                    }.value
                    guard manager.managedSession(id: parentID).map({ !$0.isPrivate }) == true else {
                        sendError(404, "session not found", on: connection)
                        return
                    }
                    sendJSON(["data": data.base64EncodedString()], on: connection)
                } catch {
                    Log.write("remote-control: archived child attachment read failed: \(error.localizedDescription)")
                    sendError(404, "The attached image is no longer available on the Mac.", on: connection)
                }
            }
            return true
        }
        if parts[1] == "messages", parts.count >= 3, let messageID = UUID(uuidString: String(parts[2])),
           let message = messages.first(where: { $0.id == messageID }) {
            if parts.count == 4, parts[3] == "reasoning" {
                let afterStep = request.query("afterStep").flatMap(Int.init)
                sendEncoded(on: connection, pool: detailWorkPool) {
                    try JSONSerialization.data(withJSONObject: RemoteHistory.reasoning(message, afterStep: afterStep), options: [.sortedKeys])
                }
                return true
            }
            if parts.count == 5, parts[3] == "steps",
               let activity = message.activities.first(where: { $0.id == String(parts[4]) }) {
                let object = RemoteHistory.step(activity)
                sendEncoded(on: connection, pool: detailWorkPool) {
                    try JSONSerialization.data(withJSONObject: ["step": object], options: [.sortedKeys])
                }
                return true
            }
            if parts.count == 3 {
                let object = messageSnapshot(message, sessionID: childID, liveReplyID: nil)
                sendEncoded(on: connection, pool: detailWorkPool) {
                    try JSONSerialization.data(withJSONObject: ["message": object], options: [.sortedKeys])
                }
                return true
            }
        }
        return false
    }
}
