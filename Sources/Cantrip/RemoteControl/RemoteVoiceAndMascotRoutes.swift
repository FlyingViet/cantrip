import Foundation
import CryptoKit

extension RemoteControlServer {
    // MARK: - Voice turns

    /// Voice turns answered by Cantrip Home, created on first use (main actor: it reads Home's chat).
    @MainActor
    var voiceTurns: VoiceTurns {
        if let voiceTurnsStore { return voiceTurnsStore }
        let turns = VoiceTurns()
        turns.home = { [weak self] in
            guard let self, AppSettings.shared.cantripHomeEnabled else { return nil }
            return self.manager?.managedSession(id: ChatSession.cantripHomeID)
        }
        turns.extraPendingInputs = { [weak self] in
            self?.collectWatchInputs() ?? []
        }
        voiceTurnsStore = turns
        return turns
    }

    /// Collects all currently pending non-secret input requests across active non-private sessions
    /// (Home, Familiar, project/child tabs, and live Home background runs).
    @MainActor
    func collectWatchInputs() -> [(sessionID: UUID, sessionTitle: String?, request: InputRequestSnapshot)] {
        var collected: [(sessionID: UUID, sessionTitle: String?, request: InputRequestSnapshot)] = []
        var seen: Set<UUID> = []
        func add(session: ChatSession, titleOverride: String? = nil) {
            guard !session.isPrivate, !session.isLocalPrivate else { return }
            let title = titleOverride ?? session.title
            for input in session.pendingInputs where input.kind != .secret && seen.insert(input.id).inserted {
                collected.append((session.id, title, input))
            }
        }
        if let home = voiceTurns.home() {
            add(session: home)
        }
        for session in manager?.sessions ?? [] {
            add(session: session)
        }
        if AppSettings.shared.cantripHomeEnabled {
            for entry in CantripHomeStore.shared.runner.runsNeedingInput {
                add(session: entry.session, titleOverride: entry.run.label)
            }
        }
        return collected
    }

    /// Finds the active non-private session owning `requestID` and delivers `answer`. Refuses `.secret`
    /// requests so passwords never transit Watch voice endpoints.
    @MainActor
    func respondToWatchInput(requestID: UUID, answer: InputRequestAnswer, isWatchSigned: Bool = false) throws -> String {
        if let actionCard = ActionBroker.shared.card(id: requestID) {
            guard actionCard.isOpen else {
                throw WatchSurfaceActionError.conflict("This action was already \(actionCard.state.rawValue).")
            }
            switch answer.decision {
            case .approve:
                // Never allow plain bearer-token callers on /api/v1/voice/ to forge Watch approvals.
                guard isWatchSigned else {
                    throw WatchSurfaceActionError.forbidden("Action Broker approval via Watch requires a cryptographically signed Apple Watch device.")
                }
                guard actionCard.kind != .clusterShare else {
                    throw WatchSurfaceActionError.conflict("Cluster setting approvals require Touch ID or Face ID on your Mac or iPhone.")
                }
                guard !WatchSurfaceBuilder.isTooLongToApprove(actionCard) else {
                    throw WatchSurfaceActionError.conflict("This change is too long to read on the Watch. Answer on your iPhone or Mac.")
                }
                let rev = actionCard.revision
                let digest = actionCard.payloadDigest
                let nonce = actionCard.approvalNonce
                Task { @MainActor in
                    _ = try? await ActionBroker.shared.approve(
                        id: actionCard.id, revision: rev, payloadDigest: digest,
                        approvalNonce: nonce, gesture: "watch", executorLabel: "Apple Watch"
                    )
                }
                return "approved"
            case .deny, .cancel:
                _ = try ActionBroker.shared.cancel(id: actionCard.id, actor: "watch")
                return "cancelled"
            case .submit, .unanswered:
                throw WatchSurfaceActionError.badRequest("Use Approve or Cancel on Apple Watch; edit on iPhone or Mac.")
            }
        }
        var candidates: [ChatSession] = []
        if let home = voiceTurns.home() { candidates.append(home) }
        candidates.append(contentsOf: manager?.sessions ?? [])
        if AppSettings.shared.cantripHomeEnabled {
            candidates.append(contentsOf: CantripHomeStore.shared.runner.runsNeedingInput.map(\.session))
        }
        var seenSessions: Set<UUID> = []
        for session in candidates where seenSessions.insert(session.id).inserted {
            guard !session.isPrivate, !session.isLocalPrivate else { continue }
            guard let match = session.pendingInputs.first(where: { $0.id == requestID }) else { continue }
            if match.kind == .secret {
                throw WatchSurfaceActionError.forbidden("Secret prompts must be answered on your Mac or iPhone.")
            }
            do {
                try session.respondToInput(id: requestID, answer: answer)
                switch answer.decision {
                case .approve: return "approved"
                case .deny: return "denied"
                case .submit: return "submitted"
                case .cancel: return "cancelled"
                case .unanswered: return "expired" // respondToInput rejects it; kept exhaustive
                }
            } catch let error as InputRequestError {
                if error == .unavailable {
                    WatchSurfaceStore.shared.markInputResolved(requestID: requestID, status: "expired", detail: error.localizedDescription)
                    throw WatchSurfaceActionError.conflict(error.localizedDescription)
                }
                throw WatchSurfaceActionError.badRequest(error.localizedDescription)
            }
        }
        if let existing = WatchSurfaceStore.shared.surface(id: WatchSurfaceBuilder.inputSurfaceID(for: requestID)) {
            if existing.status != "active" {
                throw WatchSurfaceActionError.conflict("This request was already \(existing.status).")
            }
            WatchSurfaceStore.shared.markInputResolved(requestID: requestID, status: "expired", detail: "Request expired or already resolved.")
        }
        throw WatchSurfaceActionError.conflict(InputRequestError.unavailable.localizedDescription)
    }

    /// Live non-private tab counts surfaced to CantripWatch for Watch Face Mode status indicators.
    @MainActor
    func watchTabCounts() -> (working: Int, total: Int) {
        let regular = (manager?.sessions ?? []).filter { !$0.isPrivate && !$0.isLocalPrivate }
        let workingRegular = regular.filter(\.isStreaming).count
        let workingHomeRuns = (manager?.homeRuns ?? []).filter { !$0.isPrivate && !$0.isLocalPrivate && $0.isStreaming }.count
        return (working: workingRegular + workingHomeRuns, total: regular.count)
    }

    static func sanitizedTelemetryToken(_ raw: Any?, limit: Int = 180) -> String {
        guard let text = raw as? String else { return "-" }
        let collapsed = text
            .replacingOccurrences(of: #"[\r\n\t]+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collapsed.isEmpty else { return "-" }
        return String(collapsed.prefix(limit))
    }

    /// Unified host-served mascot catalog, profile sync, generation, upload, and pack fetch:
    /// - Main API (`/api/v1/mascots[/*]`): `allowMutations = true` (paired Bearer clients).
    /// - Watch API (`/api/v1/voice/mascots[/*]`): `allowMutations = false` (allows GET catalog,
    ///   GET pack payload, and PUT/POST profile rename/selection over P-256 + `:8799` Funnel).
    @MainActor
    func handleMascots(
        _ request: HTTPRequest,
        on connection: RemoteRequestConnection,
        allowMutations: Bool
    ) {
        let prefix = request.path.hasPrefix("/api/v1/voice/mascots")
            ? "/api/v1/voice/mascots"
            : "/api/v1/mascots"
        let tail = String(request.path.dropFirst(prefix.count))
        let parts = tail.split(separator: "/").map(String.init)

        switch (request.method, parts.count, parts.first) {
        case ("GET", 0, nil):
            let catalog = mascotLibrary.catalog()
            sendEncoded(on: connection) { try JSONEncoder().encode(catalog) }

        case ("PUT", 1, "profile"), ("PATCH", 1, "profile"), ("POST", 1, "profile"):
            guard request.body.count <= 4_096, let body = request.json else {
                sendError(400, "Send a JSON object with `name` and/or `activeMascotID`.", on: connection)
                return
            }
            let name = body["name"] as? String
            let activeID = body["activeMascotID"] as? String
            guard name != nil || activeID != nil else {
                sendError(400, "Include `name` and/or `activeMascotID`.", on: connection)
                return
            }
            do {
                _ = try mascotLibrary.updateProfile(name: name, activeMascotID: activeID)
                publishMVCCSnapshot()
                let catalog = mascotLibrary.catalog()
                sendEncoded(on: connection) { try JSONEncoder().encode(catalog) }
            } catch let failure as MascotLibrary.Failure {
                let code: Int = switch failure {
                case .notFound: 404
                default: 400
                }
                sendError(code, failure.localizedDescription, on: connection)
            } catch {
                sendError(500, error.localizedDescription, on: connection)
            }

        case ("POST", 1, "generate"):
            guard allowMutations else {
                sendError(403, "Only paired Cantrip clients can generate new mascots.", on: connection)
                return
            }
            guard request.body.count <= 8_192, let body = request.json,
                  let prompt = body["prompt"] as? String else {
                sendError(400, "Send a JSON object with `prompt`.", on: connection)
                return
            }
            let title = body["title"] as? String
            let id = body["id"] as? String
            let style = MascotStyle.parse(body["style"] as? String)
            let mode = (body["mode"] as? String) ?? "ai"
            let activate = (body["activate"] as? Bool) ?? true
            let library = self.mascotLibrary
            let generator = self.mascotGenerator
            Task { [weak self] in
                do {
                    let result = try await generator.generate(
                        prompt: prompt,
                        title: title,
                        id: id,
                        style: style,
                        mode: mode,
                        activate: activate,
                        library: library
                    )
                    let catalog = library.catalog()
                    struct Response: Encodable {
                        let pack: MascotLibrary.PackSummary
                        let catalog: MascotLibrary.CatalogSnapshot
                        let generator: String
                        let model: String?
                        let fallbackReason: String?
                    }
                    await MainActor.run {
                        self?.publishMVCCSnapshot()
                        self?.sendEncoded(on: connection) {
                            try JSONEncoder().encode(Response(
                                pack: result.pack,
                                catalog: catalog,
                                generator: result.generator,
                                model: result.model,
                                fallbackReason: result.fallbackReason
                            ))
                        }
                    }
                } catch let failure as MascotLibrary.Failure {
                    await MainActor.run { self?.sendError(400, failure.localizedDescription, on: connection) }
                } catch {
                    await MainActor.run { self?.sendError(500, error.localizedDescription, on: connection) }
                }
            }

        case ("POST", 1, "import"):
            guard allowMutations else {
                sendError(403, "Only paired Cantrip clients can import custom mascot images.", on: connection)
                return
            }
            guard let body = request.json,
                  let rawImageB64 = body["image"] as? String,
                  let imageData = Data(base64Encoded: rawImageB64), !imageData.isEmpty else {
                sendError(400, "Send a JSON object with base64 `image` and optional `title`, `removeBackground`, `activate`, `extraFrames`.", on: connection)
                return
            }
            let title = (body["title"] as? String) ?? "Custom Mascot"
            let id = body["id"] as? String
            let removeBG = (body["removeBackground"] as? Bool) ?? true
            let activate = (body["activate"] as? Bool) ?? true
            var extraFrames: [String: Data] = [:]
            if let rawExtras = body["extraFrames"] as? [String: String] {
                for (state, b64) in rawExtras {
                    guard let decoded = Data(base64Encoded: b64) else {
                        sendError(400, "Extra frame '\(state)' must be valid base64 image data.", on: connection)
                        return
                    }
                    extraFrames[state] = decoded
                }
            }
            let library = self.mascotLibrary
            let generator = self.mascotGenerator
            let extraFramesCopy = extraFrames
            Task { @MainActor [weak self] in
                do {
                    let result = try await Task.detached(priority: .userInitiated) {
                        try generator.importImage(
                            imageData: imageData,
                            title: title,
                            id: id,
                            removeBackground: removeBG,
                            extraFrames: extraFramesCopy,
                            activate: activate,
                            library: library
                        )
                    }.value
                    let catalog = library.catalog()
                    struct Response: Encodable {
                        let pack: MascotLibrary.PackSummary
                        let catalog: MascotLibrary.CatalogSnapshot
                        let removedBackground: Bool
                    }
                    self?.publishMVCCSnapshot()
                    self?.sendEncoded(on: connection) {
                        try JSONEncoder().encode(Response(
                            pack: result.pack,
                            catalog: catalog,
                            removedBackground: result.removedBackground
                        ))
                    }
                } catch let err as MascotImageImporter.ImportError {
                    self?.sendError(400, err.localizedDescription, on: connection)
                } catch let failure as MascotLibrary.Failure {
                    self?.sendError(400, failure.localizedDescription, on: connection)
                } catch {
                    self?.sendError(500, error.localizedDescription, on: connection)
                }
            }

        case ("POST", 0, nil):
            guard allowMutations else {
                sendError(403, "Only paired Cantrip clients can upload mascot packs.", on: connection)
                return
            }
            guard let body = request.json,
                  let manifestObj = body["manifest"] else {
                sendError(400, "Send a JSON object with `manifest` and optional `frames`.", on: connection)
                return
            }
            let activate = (body["activate"] as? Bool) ?? false
            do {
                let manifestData = try JSONSerialization.data(withJSONObject: manifestObj)
                let manifest = try JSONDecoder().decode(MascotLibrary.PackManifest.self, from: manifestData)
                var frames: [String: Data] = [:]
                if let rawFrames = body["frames"] as? [String: String] {
                    for (state, b64) in rawFrames {
                        guard let decoded = Data(base64Encoded: b64) else {
                            sendError(400, "Frame '\(state)' must be valid base64 PNG data.", on: connection)
                            return
                        }
                        frames[state] = decoded
                    }
                }
                let pack = try mascotLibrary.installPack(manifest: manifest, frames: frames, activate: activate)
                publishMVCCSnapshot()
                let catalog = mascotLibrary.catalog()
                struct Response: Encodable {
                    let pack: MascotLibrary.PackSummary
                    let catalog: MascotLibrary.CatalogSnapshot
                }
                sendEncoded(on: connection) { try JSONEncoder().encode(Response(pack: pack, catalog: catalog)) }
            } catch let failure as MascotLibrary.Failure {
                sendError(400, failure.localizedDescription, on: connection)
            } catch {
                sendError(400, error.localizedDescription, on: connection)
            }

        case ("GET", 1, let id?):
            guard id != "profile", id != "generate", id != "import" else {
                sendError(405, "method not allowed", on: connection)
                return
            }
            let maxDim = request.query("maxDim").flatMap(Int.init)
            do {
                let payload = try mascotLibrary.packPayload(id: id, maxDimension: maxDim)
                if let rev = request.query("revision"), !rev.isEmpty, rev != payload.revision {
                    sendError(409, "Mascot pack changed. Refresh the catalog and try again.", on: connection)
                    return
                }
                sendEncoded(on: connection) { try JSONEncoder().encode(payload) }
            } catch let failure as MascotLibrary.Failure {
                let code: Int = switch failure {
                case .notFound: 404
                default: 400
                }
                sendError(code, failure.localizedDescription, on: connection)
            } catch {
                sendError(500, error.localizedDescription, on: connection)
            }

        case ("DELETE", 1, let id?):
            guard allowMutations else {
                sendError(403, "Only paired Cantrip clients can delete mascot packs.", on: connection)
                return
            }
            do {
                try mascotLibrary.deletePack(id: id)
                publishMVCCSnapshot()
                let catalog = mascotLibrary.catalog()
                sendEncoded(on: connection) { try JSONEncoder().encode(catalog) }
            } catch let failure as MascotLibrary.Failure {
                let code: Int = switch failure {
                case .notFound: 404
                case .protectedPack: 403
                default: 400
                }
                sendError(code, failure.localizedDescription, on: connection)
            } catch {
                sendError(500, error.localizedDescription, on: connection)
            }

        default:
            sendError(405, "method not allowed", on: connection)
        }
    }

    /// `/api/v1/voice/config`, `/api/v1/voice/turns`, `/api/v1/voice/turns/<id>`,
    /// `/api/v1/voice/duplex[/{status,config,telemetry}]`, `/api/v1/voice/surfaces`,
    /// `/api/v1/voice/surfaces/<id>/action`, and `/api/v1/voice/inputs/<id>`.
    /// Auth (pairing token or Watch P-256 `cantrip-device-v1` signature) has already been verified
    /// by `route(_:json:on:voiceOnly:)` before reaching this handler.
    @MainActor
    func handleVoice(
        _ request: HTTPRequest,
        on connection: RemoteRequestConnection,
        voiceOnly: Bool = false,
        watchAuthenticated: Bool = false
    ) {
        let parts = request.path.split(separator: "/").dropFirst(3).map(String.init)
        switch (request.method, parts.count, parts.first) {
        case ("GET", 1, "config"):
            let tabCounts = watchTabCounts()
            let mascotCatalog = mascotLibrary.catalog()
            Task { @MainActor in
                let duplex = await DuplexVoiceGateway.shared.status(forceRefresh: false)
                self.sendJSON([
                    "home": ["available": self.voiceTurns.home() != nil],
                    "internet": self.internetVoiceURL ?? NSNull(),
                    "surfaces": ["version": WatchSurface.currentVersion],
                    "supportsClientLocation": true,
                    "tabs": [
                        "working": tabCounts.working,
                        "total": tabCounts.total,
                    ],
                    "mascot": [
                        "name": mascotCatalog.profile.name,
                        "activeMascotID": mascotCatalog.profile.activeMascotID,
                        "revision": mascotCatalog.profile.revision,
                        "catalogRevision": mascotCatalog.catalogRevision,
                    ],
                    "duplex": [
                        "enabled": duplex.enabled,
                        "configured": duplex.configured,
                        "reachable": duplex.reachable,
                        "model": duplex.model ?? NSNull(),
                        "protocolVersion": duplex.protocolVersion,
                    ],
                ], on: connection)
            }
        case (_, 1, "mascots"), (_, 2, "mascots"):
            handleMascots(request, on: connection, allowMutations: false)
        case ("GET", 1, "duplex"):
            // Both paired clients (Bearer token) and registered Watches (P-256 cantrip-device-v1
            // over main or :8799 voice-only listener) may open a duplex voice WebSocket.
            _ = voiceTurns
            VoiceTurns.shared.home = { [weak self] in
                guard let self, AppSettings.shared.cantripHomeEnabled else { return nil }
                return self.manager?.managedSession(id: ChatSession.cantripHomeID)
            }
            DuplexVoiceGateway.shared.sessionProvider = { [weak self] kind in
                guard let self else { return nil }
                if kind == "watch" {
                    return self.manager?.ensureWatchVoiceSession()
                }
                guard AppSettings.shared.cantripHomeEnabled else { return nil }
                let targetID = kind == "familiar" ? ChatSession.familiarID : ChatSession.cantripHomeID
                return self.manager?.managedSession(id: targetID)
            }
            DuplexVoiceGateway.shared.pendingInputsProvider = { [weak self] in
                self?.collectWatchInputs() ?? []
            }
            let watchDeviceID = request.headers[DeviceSignature.deviceHeader]
            let isWatchClient = watchDeviceID != nil
            let watchName = watchDeviceID
                .flatMap(UUID.init(uuidString:))
                .flatMap { id in watchDevices.all.first(where: { $0.id == id })?.name }
            do {
                _ = try DuplexVoiceGateway.shared.upgrade(
                    request: request,
                    connection: connection,
                    isWatchClient: isWatchClient,
                    watchDeviceID: watchDeviceID,
                    watchName: watchName
                )
            } catch let error as CantripHomeError {
                sendError(error.status, error.message, on: connection)
            } catch {
                sendError(500, error.localizedDescription, on: connection)
            }
        case ("GET", 2, "duplex") where parts[1] == "status":
            let force = request.query("refresh") == "1" || request.query("refresh") == "true"
            Task { @MainActor in
                let status = await DuplexVoiceGateway.shared.status(forceRefresh: force)
                self.sendEncoded(on: connection) { try JSONEncoder().encode(status) }
            }
        case ("POST", 2, "duplex") where parts[1] == "telemetry":
            guard request.body.count <= 2_048, let body = request.json,
                  let rawEvent = body["event"] as? String,
                  !rawEvent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                sendError(400, "Send a JSON object with `event`.", on: connection)
                return
            }
            let devicePrefix = (request.headers[DeviceSignature.deviceHeader] ?? "paired").prefix(8)
            let event = Self.sanitizedTelemetryToken(rawEvent, limit: 48)
            let route = Self.sanitizedTelemetryToken(body["route"], limit: 32)
            let reason = Self.sanitizedTelemetryToken(body["reason"], limit: 120)
            let detail = Self.sanitizedTelemetryToken(body["detail"], limit: 220)
            let audioRoute = Self.sanitizedTelemetryToken(body["audioRoute"], limit: 80)
            Log.write("duplex-voice: watch telemetry [dev=\(devicePrefix) voiceOnly=\(voiceOnly)] event=\(event) route=\(route) reason=\(reason) audio=\(audioRoute) detail=\(detail)")
            sendJSON(["ok": true], on: connection)
        case ("POST", 2, "duplex") where parts[1] == "config":
            guard !voiceOnly else {
                sendError(404, "not found", on: connection)
                return
            }
            guard authorized(request.headers["authorization"]) else {
                sendError(403, "Only paired clients can change duplex voice settings.", on: connection)
                return
            }
            guard request.body.count <= 4_096, let body = request.json else {
                sendError(400, "Send a JSON object with `enabled`, `workerURL`, `brainModel`, and/or `brainEffort`.", on: connection)
                return
            }
            let enabled = body["enabled"] as? Bool
            let workerURL = body["workerURL"] as? String
            let brainModel = body["brainModel"] as? String
            let brainEffort = body["brainEffort"] as? String
            Task { @MainActor in
                do {
                    let status = try await DuplexVoiceGateway.shared.updateConfiguration(
                        enabled: enabled,
                        workerURL: workerURL,
                        brainModel: brainModel,
                        brainEffort: brainEffort
                    )
                    self.sendEncoded(on: connection) { try JSONEncoder().encode(status) }
                } catch let error as DuplexVoiceURLPolicy.ValidationError {
                    self.sendError(422, error.message, on: connection)
                } catch {
                    self.sendError(400, error.localizedDescription, on: connection)
                }
            }
        case ("GET", 1, "surfaces"):
            let liveInputs = collectWatchInputs()
            let surfaces = WatchSurfaceStore.shared.snapshot(liveInputs: liveInputs)
            let tabCounts = watchTabCounts()
            sendJSON([
                "version": WatchSurface.currentVersion,
                "pendingInputCount": liveInputs.count,
                "workingTabCount": tabCounts.working,
                "totalTabCount": tabCounts.total,
                "surfaces": surfaces.map(\.jsonObject),
            ], on: connection)
        case ("POST", 3, "surfaces") where parts[2] == "action":
            let surfaceID = parts[1]
            guard request.body.count <= 4_096, let body = request.json,
                  let actionID = (body["actionId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !actionID.isEmpty else {
                sendError(400, "Send a JSON object with `actionId`.", on: connection)
                return
            }
            let stateKey = (body["stateKey"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let value = WatchStateValue.fromAny(body["value"])
            // Ensure live inputs are hydrated in WatchSurfaceStore before invoking an approval/choice action.
            _ = WatchSurfaceStore.shared.snapshot(liveInputs: collectWatchInputs())
            do {
                let result = try WatchSurfaceStore.shared.invokeAction(
                    surfaceID: surfaceID,
                    actionID: actionID,
                    stateKey: stateKey,
                    value: value,
                    respondInput: { [weak self] reqID, answer in
                        guard let self else { throw WatchSurfaceActionError.conflict("Host unavailable.") }
                        return try self.respondToWatchInput(requestID: reqID, answer: answer, isWatchSigned: watchAuthenticated)
                    },
                    startTurn: { [weak self] prompt in
                        guard let self else { throw VoiceTurns.StartError.homeOff }
                        return try self.voiceTurns.start(prompt)
                    }
                )
                var response: [String: Any] = [
                    "ok": true,
                    "status": result.status,
                ]
                if let surface = result.surface { response["surface"] = surface.jsonObject }
                if let turn = result.turn { response["turn"] = turn.json }
                if let message = result.message { response["message"] = message }
                sendJSON(response, on: connection)
            } catch let error as WatchSurfaceActionError {
                sendError(error.statusCode, error.localizedDescription, on: connection)
            } catch VoiceTurns.StartError.homeOff {
                sendError(503, VoiceTurns.StartError.homeOff.localizedDescription, on: connection)
            } catch {
                sendError(400, error.localizedDescription, on: connection)
            }
        case ("POST", 2, "inputs"):
            guard let requestID = UUID(uuidString: parts[1]) else {
                sendError(404, "input request not found", on: connection)
                return
            }
            guard request.body.count <= 4_096, let body = request.json,
                  Set(body.keys).isSubset(of: ["decision", "text"]),
                  body["decision"] is String,
                  body["text"] == nil || body["text"] is String else {
                sendError(400, "Send `decision` (`approve`, `deny`, `submit`, or `cancel`) and optional `text`.", on: connection)
                return
            }
            do {
                let answer = try JSONDecoder().decode(InputRequestAnswer.self, from: request.body)
                let status = try respondToWatchInput(requestID: requestID, answer: answer, isWatchSigned: watchAuthenticated)
                sendJSON([
                    "accepted": true,
                    "requestId": requestID.uuidString,
                    "status": status,
                ], on: connection)
            } catch let error as WatchSurfaceActionError {
                sendError(error.statusCode, error.localizedDescription, on: connection)
            } catch {
                sendError(400, "Invalid input response.", on: connection)
            }
        case ("POST", 1, "turns"):
            startVoiceTurn(request, on: connection)
        case ("GET", 2, "turns"):
            guard let id = UUID(uuidString: parts[1]) else {
                sendError(404, "voice turn not found", on: connection)
                return
            }
            let wait = Double(request.query("wait") ?? "0") ?? 0
            let turns = voiceTurns
            Task { @MainActor in
                guard let turn = await turns.wait(id, seconds: wait) else {
                    self.sendError(404, "voice turn not found", on: connection)
                    return
                }
                self.sendJSON(["turn": turn.json], on: connection)
            }
        case (_, 1, "config"), (_, 1, "turns"), (_, 2, "turns"), (_, 1, "duplex"), (_, 2, "duplex"),
             (_, 1, "surfaces"), (_, 3, "surfaces") where parts[2] == "action", (_, 2, "inputs"):
            sendError(405, "method not allowed", on: connection)
        default:
            sendError(404, "not found", on: connection)
        }
    }

    /// `/api/v1/watch/devices`: list, register (`{"name", "publicKey"}`) and remove watches. Pairing token only.
    @MainActor
    func handleWatchDevices(_ request: HTTPRequest, on connection: RemoteRequestConnection) {
        let parts = request.path.split(separator: "/").dropFirst(3).map(String.init)
        switch (request.method, parts.count) {
        case ("GET", 1):
            sendJSON(["devices": watchDevices.all.map(WatchDeviceRegistry.json), "internet": internetVoiceURL ?? NSNull()],
                     on: connection)
        case ("POST", 1):
            guard request.body.count <= 4_096, let body = request.json,
                  let name = body["name"] as? String, let key = body["publicKey"] as? String else {
                sendError(400, "Send {\"name\": …, \"publicKey\": <base64 X9.63 P-256 key>}.", on: connection)
                return
            }
            do {
                let (device, created) = try watchDevices.register(name: name, publicKey: key, client: connection.client)
                Log.write("watch: \(created ? "added" : "re-registered") \(device.id.uuidString.prefix(8))")
                sendJSON(["device": WatchDeviceRegistry.json(device), "internet": internetVoiceURL ?? NSNull()],
                         status: created ? 201 : 200, on: connection)
            } catch let failure as WatchDeviceRegistry.Failure {
                sendError(failure == .tooMany ? 409 : 400, failure.localizedDescription, on: connection)
            } catch {
                sendError(500, "Could not save the watch on the Mac.", on: connection)
            }
        case ("DELETE", 2):
            guard let id = UUID(uuidString: parts[1]) else {
                sendError(404, "watch not found", on: connection)
                return
            }
            do {
                guard try watchDevices.remove(id) else {
                    sendError(404, "watch not found", on: connection)
                    return
                }
                Log.write("watch: removed \(id.uuidString.prefix(8))")
                sendJSON(["removed": true], on: connection)
            } catch {
                sendError(500, "Could not save the watch list on the Mac.", on: connection)
            }
        case (_, 1), (_, 2):
            sendError(405, "method not allowed", on: connection)
        default:
            sendError(404, "not found", on: connection)
        }
    }

    /// `POST /api/v1/watch/location`: lightweight authenticated Watch GPS update (accepted on
    /// direct Tailscale and `:8799` Funnel), asynchronously forwarded to Home Assistant if enabled.
    @MainActor
    func handleWatchLocation(_ request: HTTPRequest, on connection: RemoteRequestConnection) {
        guard request.method == "POST" else {
            sendError(405, "method not allowed", on: connection)
            return
        }
        guard request.body.count <= 4_096, let body = request.json else {
            sendError(400, "Send a JSON location object.", on: connection)
            return
        }
        let rawLocation: Any = body["location"] ?? body
        let location: RemoteClientLocation?
        do {
            location = try RemoteClientLocation.parse(rawLocation)
        } catch let error as RemoteClientLocation.Invalid {
            sendError(400, error.localizedDescription, on: connection)
            return
        } catch {
            sendError(400, RemoteClientLocation.Invalid().localizedDescription, on: connection)
            return
        }
        let watchDeviceID = request.headers[DeviceSignature.deviceHeader]
        let watchName = watchDeviceID
            .flatMap(UUID.init(uuidString:))
            .flatMap { id in watchDevices.all.first(where: { $0.id == id })?.name }
        if let location {
            haLocationForwarder.forwardAsync(location, watchDeviceID: watchDeviceID, watchName: watchName)
        }
        sendJSON(["ok": true, "accepted": location != nil], status: 202, on: connection)
    }

    /// A clip (`audio/mp4` or `audio/wav`) is transcribed on the Mac first; `{"text": …}` goes as is.
    @MainActor
    func startVoiceTurn(_ request: HTTPRequest, on connection: RemoteRequestConnection) {
        let turns = voiceTurns
        guard turns.home() != nil else {
            sendError(503, VoiceTurns.StartError.homeOff.localizedDescription, on: connection)
            return
        }
        let watchDeviceID = request.headers[DeviceSignature.deviceHeader]
        let watchName = watchDeviceID
            .flatMap(UUID.init(uuidString:))
            .flatMap { id in watchDevices.all.first(where: { $0.id == id })?.name }
        func start(_ text: String, location: RemoteClientLocation?) {
            if let location, watchDeviceID != nil || location.device == "Apple Watch" {
                haLocationForwarder.forwardAsync(location, watchDeviceID: watchDeviceID, watchName: watchName)
            }
            do {
                let turn = try turns.start(text, client: RemoteClientMessage(location: location))
                sendJSON(["turn": turn.json], status: 202, on: connection)
            } catch VoiceTurns.StartError.empty {
                sendError(422, VoiceTurns.StartError.empty.localizedDescription, on: connection)
            } catch {
                sendError(503, error.localizedDescription, on: connection)
            }
        }
        let type = (request.headers["content-type"] ?? "").lowercased()
        if type.hasPrefix("application/json") {
            guard let json = request.json, let text = json["text"] as? String else {
                sendError(400, "Send {\"text\": …} or an audio clip.", on: connection)
                return
            }
            let location: RemoteClientLocation?
            do {
                if json["location"] != nil {
                    location = try RemoteClientLocation.parse(json["location"])
                } else {
                    location = try RemoteClientLocation.parseHeader(request.headers[RemoteClientLocation.headerName])
                }
            } catch let error as RemoteClientLocation.Invalid {
                sendError(400, error.localizedDescription, on: connection)
                return
            } catch {
                sendError(400, RemoteClientLocation.Invalid().localizedDescription, on: connection)
                return
            }
            if let location, location.label == nil {
                Task { @MainActor in
                    start(text, location: await location.named())
                }
            } else {
                start(text, location: location)
            }
            return
        }
        guard type.hasPrefix("audio/mp4") || type.hasPrefix("audio/m4a") || type.hasPrefix("audio/x-m4a")
                || type.hasPrefix("audio/wav") || type.hasPrefix("audio/x-wav") else {
            sendError(415, "Send audio/mp4 (AAC), audio/wav, or JSON text.", on: connection)
            return
        }
        let location: RemoteClientLocation?
        do {
            location = try RemoteClientLocation.parseHeader(request.headers[RemoteClientLocation.headerName])
        } catch let error as RemoteClientLocation.Invalid {
            sendError(400, error.localizedDescription, on: connection)
            return
        } catch {
            sendError(400, RemoteClientLocation.Invalid().localizedDescription, on: connection)
            return
        }
        guard !request.body.isEmpty, request.body.count <= Self.maximumVoiceClipBytes else {
            sendError(request.body.isEmpty ? 400 : 413, "Send a clip of up to 4 MB.", on: connection)
            return
        }
        let clip = FileManager.default.temporaryDirectory
            .appendingPathComponent("cantrip-voice-\(UUID().uuidString).\(type.contains("wav") ? "wav" : "m4a")")
        do {
            try request.body.write(to: clip, options: .atomic)
        } catch {
            sendError(500, "Could not keep the clip on the Mac.", on: connection)
            return
        }
        let hints = VoiceTranscription.hints(from: voiceVocabulary.cachedData())
        let transcribe = self.transcribe
        Task { @MainActor in
            defer { try? FileManager.default.removeItem(at: clip) }
            do {
                let transcript = try await transcribe(clip, hints)
                let namedLocation = transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? location
                    : await location?.named()
                start(transcript, location: namedLocation)
            } catch {
                self.sendError(500, error.localizedDescription, on: connection)
            }
        }
    }

    /// Read-only and cached for 10 minutes; sources are read on `vocabularyQueue`, and the main
    /// actor only copies tab names, Home tasks and the memory path.
    @MainActor
    func serveVoiceVocabulary(on connection: RemoteRequestConnection) {
        if let data = voiceVocabulary.cachedData() {
            send(status: 200, contentType: "application/json; charset=utf-8", body: data, on: connection)
            return
        }
        let inputs = VoiceVocabularyService.Inputs.current(manager: manager)
        let vocabulary = voiceVocabulary
        connection.trace.enter(.encodeWait)
        vocabularyQueue.async {
            connection.trace.enter(.encode)
            do {
                let data = try vocabulary.responseData(for: inputs)
                self.send(status: 200, contentType: "application/json; charset=utf-8", body: data, on: connection)
            } catch {
                self.requestLog("remote-voice-vocabulary: id=\(connection.trace.id) outcome=encoding_error")
                self.sendError(500, "Could not prepare the voice vocabulary on the Mac.", on: connection)
            }
        }
    }

}
