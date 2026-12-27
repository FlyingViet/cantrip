import Foundation

extension RemoteControlServer {
    /// `/api/v1/home/views`: Home's saved views (docs/views.md). Clients get cards Cantrip built
    /// from each view's sources; actions run only with `confirmed: true`.
    @MainActor
    func handleHomeViews(_ request: HTTPRequest, json: [String: Any]?, parts: [Substring],
                                 manager: SessionManager, on connection: RemoteRequestConnection) {
        let views = HomeViews.shared
        do {
            if parts.count == 4 {
                guard request.method == "GET" else { throw CantripHomeError(405, "Views are made conversationally in Cantrip Home.") }
                if views.storageError == nil, request.query("revision") == views.revision.uuidString {
                    sendJSON(["unchanged": true, "revision": views.revision.uuidString], on: connection)
                    return
                }
                sendJSON(views.listPayload(), on: connection)
                return
            }
            guard let id = UUID(uuidString: String(parts[4])), views.find(id) != nil else {
                throw CantripHomeError(404, "view not found")
            }
            if parts.count == 5 {
                switch request.method {
                case "GET":
                    sendJSON(try views.detail(id), on: connection)
                case "DELETE":
                    try views.delete(id)
                    sendJSON(["deleted": true], on: connection)
                default:
                    throw CantripHomeError(405, "method not allowed")
                }
                return
            }
            guard request.method == "POST", request.body.count <= 4_096 else {
                throw CantripHomeError(405, "Use POST with a small JSON body.")
            }
            switch String(parts[5]) {
            case "refresh" where parts.count == 6:
                Task { @MainActor in
                    _ = await RunCards.bounded(20) { await views.refresh(id); return true }
                    guard let view = views.find(id) else { return self.sendError(404, "view not found", on: connection) }
                    self.sendJSON(views.payload(view), on: connection)
                }
            case "pin" where parts.count == 6:
                guard let pinned = json?["pinned"] as? Bool else { throw CantripHomeError(400, "Send {\"pinned\": true or false}.") }
                let view = try views.setPinned(id, pinned)
                sendEncoded(on: connection) { try CardDocument.encoder.encode(views.summary(view)) }
            case "actions" where parts.count == 7:
                let confirmed = json?["confirmed"] as? Bool == true
                let action: (button: HomeViewButtonTemplate, shown: CardDocument.Button)
                do {
                    action = try views.action(viewID: id, actionID: String(parts[6]), confirmed: confirmed)
                } catch let needed as HomeViews.ConfirmationRequired {
                    // Nothing ran: the client shows this confirmation, then posts again with `confirmed`.
                    sendJSON(["error": "Confirm this action first.",
                              "confirmation": ["title": needed.button.confirmTitle, "message": needed.button.confirmMessage ?? "",
                                               "label": needed.button.label]],
                             status: 428, on: connection)
                    return
                }
                try performViewAction(action.button, viewID: id, manager: manager, on: connection)
            default:
                throw CantripHomeError(404, "not found")
            }
        } catch let error as CantripHomeError {
            sendError(error.status, error.message, on: connection)
        } catch {
            Log.write("views: request failed: \(error.localizedDescription)")
            sendError(500, "Could not update the view on the Mac.", on: connection)
        }
    }

    /// Runs a confirmed view button: what the Mac does itself, or where the client goes next.
    @MainActor
    func performViewAction(_ button: HomeViewButtonTemplate, viewID: UUID, manager: SessionManager,
                                   on connection: RemoteRequestConnection) throws {
        let views = HomeViews.shared
        switch button.kind {
        case "open":
            sendJSON(["result": "open", "url": button.url ?? ""], on: connection)
        case "openRecord":
            guard let taskID = button.taskID.flatMap(UUID.init(uuidString:)),
                  let recordID = button.recordID.flatMap(UUID.init(uuidString:)),
                  CantripHomeStore.shared.tasks.first(where: { $0.id == taskID })?.workspace?.records
                    .contains(where: { $0.id == recordID }) == true else {
                throw CantripHomeError(404, "That record was deleted.")
            }
            sendJSON(["result": "record", "taskID": taskID.uuidString, "recordID": recordID.uuidString], on: connection)
        case "runTask":
            guard let taskID = button.taskID.flatMap(UUID.init(uuidString:)) else { throw CantripHomeError(404, "That task was deleted.") }
            let task = try CantripHomeStore.shared.runner.runNow(taskID: taskID)
            sendJSON(["result": "started", "taskID": taskID.uuidString, "message": "\(task.title) is running."], on: connection)
        case "refresh":
            Task { @MainActor in
                _ = await RunCards.bounded(20) { await views.refresh(viewID); return true }
                guard let view = views.find(viewID) else { return self.sendError(404, "view not found", on: connection) }
                var body = views.payload(view)
                body["result"] = "refreshed"
                self.sendJSON(body, on: connection)
            }
        case "ask":
            guard let prompt = button.prompt?.trimmingCharacters(in: .whitespacesAndNewlines), !prompt.isEmpty else {
                throw CantripHomeError(400, "This button has no question.")
            }
            manager.homeSession.submitRemote(prompt, mode: .queue)
            sendJSON(["result": "sent", "message": "Asked Cantrip Home."], on: connection)
        default:
            throw CantripHomeError(400, "This client can't run that action.")
        }
    }

    /// `/api/v1/home/spaces`: interactive agent-built mini-apps ("Spaces"). Clients run their
    /// HTML/CSS/JS inside an offline sandboxed WebView with persistent Mac-synced state, verified
    /// read-only data bindings, and confirmation-gated actions.
    @MainActor
    func handleHomeSpaces(_ request: HTTPRequest, json: [String: Any]?, parts: [Substring],
                                  manager: SessionManager, on connection: RemoteRequestConnection) {
        let spaces = HomeSpaces.shared
        let compactSpaceData = request.query("spaceData")?.lowercased() == "compact"
            || request.headers["x-cantrip-space-data"]?.lowercased() == "compact"
        let knownBundleRevision = (request.headers["x-cantrip-bundle-revision"] ?? request.query("bundleRevision"))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let omitBundleRequested = request.query("includeBundle")?.lowercased() == "false"
            || request.query("includeBundle") == "0"
            || request.query("dataOnly") == "1"
            || request.query("dataOnly")?.lowercased() == "true"
        let rawRevalidate = (request.headers["x-cantrip-space-revalidate"] ?? request.query("revalidate"))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let explicitRevalidate: Bool?
        switch rawRevalidate {
        case "1", "true", "yes": explicitRevalidate = true
        case "0", "false", "no": explicitRevalidate = false
        default: explicitRevalidate = nil
        }
        let revalidateOnGet = explicitRevalidate ?? (knownBundleRevision?.isEmpty != false)
        let maxAgeSeconds: TimeInterval? = (request.query("maxAge") ?? request.headers["x-cantrip-space-max-age"])
            .flatMap(Double.init)
            .flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        do {
            if parts.count == 4 {
                guard request.method == "GET" else {
                    throw CantripHomeError(405, "Spaces are created conversationally in Home or Familiar.")
                }
                if spaces.storageError == nil, request.query("revision") == spaces.revision.uuidString {
                    sendJSON(["unchanged": true, "revision": spaces.revision.uuidString], on: connection)
                    return
                }
                sendJSON(spaces.listPayload(), on: connection)
                return
            }
            if parts.count == 5, parts[4] == "from-canvas" {
                guard request.method == "POST",
                      request.body.count <= InlineCanvasValidation.maximumBundleBytes + 8_192,
                      let proposal = try? JSONDecoder().decode(InlineCanvasProposal.self, from: request.body) else {
                    throw CantripHomeError(400, "Provide a valid inline canvas payload to save as a Space.")
                }
                let created = try spaces.createFromCanvas(proposal)
                sendJSON(spaces.payload(created, compactData: compactSpaceData), status: 201, on: connection)
                return
            }
            // Which tabs may publish. Allowing one waits for a yes on this Mac's screen; the token alone doesn't.
            if parts.count == 5, parts[4] == "publishers" {
                let publishers = HomeSpacePublishers.shared
                var isAsking = false
                if request.method == "POST" {
                    guard request.body.count <= 4_096, let allowed = json?["allowed"] as? Bool,
                          let tabID = (json?["tabID"] as? String).flatMap(UUID.init(uuidString:)) else {
                        throw CantripHomeError(400, "Send {\"tabID\": \"…\", \"allowed\": true or false}.")
                    }
                    if allowed { isAsking = try publishers.requestAllow(tabID, manager: manager) } else { try publishers.revoke(tabID) }
                } else if request.method != "GET" {
                    throw CantripHomeError(405, "method not allowed")
                }
                sendJSON(publishers.payload(manager: manager), status: isAsking ? 202 : 200, on: connection)
                return
            }
            guard let id = UUID(uuidString: String(parts[4])), spaces.find(id) != nil else {
                throw CantripHomeError(404, "space not found")
            }
            if parts.count == 5 {
                switch request.method {
                case "GET":
                    sendJSON(try spaces.detail(
                        id,
                        compactData: compactSpaceData,
                        knownBundleRevision: knownBundleRevision,
                        omitBundle: omitBundleRequested,
                        revalidate: revalidateOnGet,
                        maxAgeSeconds: maxAgeSeconds
                    ), on: connection)
                case "DELETE":
                    try spaces.delete(id)
                    sendJSON(["deleted": true], on: connection)
                default:
                    throw CantripHomeError(405, "method not allowed")
                }
                return
            }
            switch String(parts[5]) {
            case "state" where parts.count == 6:
                guard request.method == "POST" || request.method == "PUT",
                      request.body.count <= HomeSpaceValidation.maximumStateBytes + 2_048,
                      let body = json else {
                    throw CantripHomeError(400, "Send a JSON body with `patch` or `state`.")
                }
                let expected = body["stateRevision"] as? String
                let patch = (body["patch"] as? [String: Any])?.mapValues(HomeViewJSON.init(any:))
                let replacement = (body["state"] as? [String: Any])?.mapValues(HomeViewJSON.init(any:))
                let updated = try spaces.updateState(id: id, patch: patch, replace: replacement, expectedRevision: expected)
                sendJSON([
                    "state": updated.state.mapValues(\.any),
                    "stateRevision": updated.stateRevision.uuidString,
                    "updatedAt": ISO8601DateFormatter().string(from: updated.updatedAt),
                ], on: connection)
            case "history" where parts.count == 6 && request.method == "GET":
                sendJSON(try spaces.historyPayload(id), on: connection)
            case "data" where parts.count == 6:
                guard request.method == "GET", let space = spaces.find(id) else {
                    throw CantripHomeError(405, "method not allowed")
                }
                let resolved = spaces.resolveData(for: space, compact: compactSpaceData)
                sendJSON([
                    "data": resolved.sources,
                    "problems": resolved.problems,
                    "stateRevision": space.stateRevision.uuidString,
                    "bundleRevision": space.bundle.revision.uuidString,
                ], on: connection)
            case "refresh" where parts.count == 6:
                guard request.method == "POST", request.body.count <= 4_096 else {
                    throw CantripHomeError(405, "Use POST.")
                }
                Task { @MainActor in
                    _ = await RunCards.bounded(20) { await spaces.refresh(id); return true }
                    guard let space = spaces.find(id) else { return self.sendError(404, "space not found", on: connection) }
                    self.sendJSON(
                        spaces.payload(
                            space,
                            compactData: compactSpaceData,
                            knownBundleRevision: knownBundleRevision,
                            omitBundle: omitBundleRequested
                        ),
                        on: connection
                    )
                }
            case "pin" where parts.count == 6:
                guard request.method == "POST", request.body.count <= 4_096,
                      let pinned = json?["pinned"] as? Bool else {
                    throw CantripHomeError(400, "Send {\"pinned\": true or false}.")
                }
                let space = try spaces.setPinned(id, pinned)
                sendEncoded(on: connection) { try CardDocument.encoder.encode(spaces.summary(space)) }
            case "actions" where parts.count == 7:
                guard request.method == "POST", request.body.count <= 8_192 else {
                    throw CantripHomeError(405, "Use POST with a small JSON body.")
                }
                let confirmed = json?["confirmed"] as? Bool == true
                let extraInput = (json?["input"] as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .prefix(1_000)
                let target = (json?["target"] as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                let resolved: (action: HomeSpaceAction, shown: HomeSpaceResolvedAction)
                do {
                    resolved = try spaces.action(spaceID: id, actionID: String(parts[6]), confirmed: confirmed)
                } catch let needed as HomeSpaces.ConfirmationRequired {
                    sendJSON([
                        "error": "Confirm this action first.",
                        "confirmation": [
                            "title": needed.action.confirmTitle,
                            "message": needed.action.confirmMessage ?? "",
                            "label": needed.action.label,
                        ],
                    ], status: 428, on: connection)
                    return
                }
                try performSpaceAction(
                    resolved.action, spaceID: id,
                    extraInput: extraInput.map(String.init),
                    target: target,
                    compactData: compactSpaceData,
                    knownBundleRevision: knownBundleRevision,
                    omitBundle: omitBundleRequested,
                    manager: manager, on: connection
                )
            default:
                throw CantripHomeError(404, "not found")
            }
        } catch let error as CantripHomeError {
            sendError(error.status, error.message, on: connection)
        } catch {
            Log.write("spaces: request failed: \(error.localizedDescription)")
            sendError(500, "Could not update the Space on the Mac.", on: connection)
        }
    }

    @MainActor
    func performSpaceAction(_ action: HomeSpaceAction, spaceID: UUID, extraInput: String?,
                                    target: String? = nil, compactData: Bool = false,
                                    knownBundleRevision: String? = nil, omitBundle: Bool = false,
                                    manager: SessionManager, on connection: RemoteRequestConnection) throws {
        let spaces = HomeSpaces.shared
        switch action.kind {
        case "open":
            sendJSON(["result": "open", "url": action.url ?? ""], on: connection)
        case "runTask":
            guard let taskID = action.taskID.flatMap(UUID.init(uuidString:)) else {
                throw CantripHomeError(404, "That task was deleted.")
            }
            let task = try CantripHomeStore.shared.runner.runNow(taskID: taskID)
            sendJSON(["result": "started", "taskID": taskID.uuidString, "message": "\(task.title) is running."], on: connection)
        case "refresh":
            Task { @MainActor in
                _ = await RunCards.bounded(20) { await spaces.refresh(spaceID); return true }
                guard let space = spaces.find(spaceID) else { return self.sendError(404, "space not found", on: connection) }
                var body = spaces.payload(
                    space,
                    compactData: compactData,
                    knownBundleRevision: knownBundleRevision,
                    omitBundle: omitBundle
                )
                body["result"] = "refreshed"
                self.sendJSON(body, on: connection)
            }
        case "ask":
            guard let base = action.prompt?.trimmingCharacters(in: .whitespacesAndNewlines), !base.isEmpty else {
                throw CantripHomeError(400, "This action has no prompt.")
            }
            let spaceName = spaces.find(spaceID)?.name ?? "Space"
            let prompt: String
            if let extraInput, !extraInput.isEmpty {
                prompt = "\(base)\n\n(Context from Space “\(spaceName)” [\(spaceID.uuidString)]: \(extraInput))"
            } else {
                prompt = "\(base)\n\n(From Space “\(spaceName)” [\(spaceID.uuidString)])"
            }
            if target == "home" {
                manager.homeSession.submitRemote(prompt, mode: .queue)
                sendJSON(["result": "sent", "message": "Sent to Cantrip Home."], on: connection)
            } else {
                manager.familiarSession.submitRemote(prompt, mode: .queue)
                sendJSON(["result": "sent", "message": "Sent to Familiar."], on: connection)
            }
        default:
            throw CantripHomeError(400, "Unsupported Space action.")
        }
    }

    /// `/api/v1/home/suggestions`: proactive suggestions ("For You") and Proactive Scout config.
    @MainActor
    func handleHomeSuggestions(_ request: HTTPRequest, json: [String: Any]?, parts: [Substring],
                                       manager: SessionManager, on connection: RemoteRequestConnection) {
        let store = HomeSuggestions.shared
        do {
            if parts.count == 4 {
                guard request.method == "GET" else { throw CantripHomeError(405, "method not allowed") }
                store.sweep()
                if store.storageError == nil, request.query("revision") == store.revision.uuidString {
                    sendJSON(["unchanged": true, "revision": store.revision.uuidString], on: connection)
                    return
                }
                sendJSON(store.listPayload(), on: connection)
                return
            }
            if parts.count == 5, parts[4] == "config" {
                guard request.method == "POST", request.body.count <= 8_192 else {
                    throw CantripHomeError(405, "Use POST with a JSON config patch.")
                }
                let patch = try JSONDecoder().decode(HomeSuggestionConfigPatch.self, from: request.body)
                let updated = try store.updateConfig(patch)
                sendEncoded(on: connection) { try CardDocument.encoder.encode(updated) }
                return
            }
            if parts.count == 5, parts[4] == "scout" {
                guard request.method == "POST", request.body.count <= 1_024 else {
                    throw CantripHomeError(405, "Use POST.")
                }
                let runID = try CantripHomeStore.shared.runner.submitScout()
                sendJSON(["started": true, "runID": runID.uuidString], on: connection)
                return
            }
            if parts.count == 5, parts[4] == "unmute" {
                guard request.method == "POST", request.body.count <= 1_024,
                      let topicKey = (json?["topicKey"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !topicKey.isEmpty else {
                    throw CantripHomeError(400, "Send {\"topicKey\": \"...\"}.")
                }
                try store.unmuteTopic(topicKey)
                sendJSON(store.listPayload(), on: connection)
                return
            }
            guard parts.count == 6, let id = UUID(uuidString: String(parts[4])) else {
                throw CantripHomeError(404, "suggestion not found")
            }
            guard request.method == "POST" else { throw CantripHomeError(405, "Use POST.") }
            // Approve may carry a whole edited request; the other actions are a few fields.
            guard request.body.count <= (parts[5] == "accept" ? HomeSuggestions.maximumAcceptBodyBytes : 4_096) else {
                throw CantripHomeError(413, "That request is too long.")
            }
            switch String(parts[5]) {
            case "accept":
                if let edited = json?["prompt"], !(edited is String) {
                    throw CantripHomeError(400, "prompt must be text.")
                }
                let suggestion = try store.accept(id, editedPrompt: json?["prompt"] as? String)
                Task { await notifications.markSeen(suggestion.id, topic: RemotePushTopic.familiar) }
                try performSuggestionAction(suggestion, manager: manager, on: connection)
            case "dismiss":
                let mute = json?["muteTopic"] as? Bool == true
                let days = json?["cooldownDays"] as? Int ?? HomeSuggestions.defaultDismissCooldownDays
                _ = try store.dismiss(id, muteTopic: mute, cooldownDays: days)
                Task { await notifications.markSeen(id, topic: RemotePushTopic.familiar) }
                sendJSON(store.listPayload(), on: connection)
            case "snooze":
                let until: Date
                if let iso = json?["until"] as? String, let parsed = ISODate.date(from: iso) {
                    until = parsed
                } else {
                    let hours = min(max((json?["hours"] as? Double) ?? 3, 0.25), 24 * 14)
                    until = Date().addingTimeInterval(hours * 3600)
                }
                _ = try store.snooze(id, until: until)
                Task { await notifications.markSeen(id, topic: RemotePushTopic.familiar) }
                sendJSON(store.listPayload(), on: connection)
            default:
                throw CantripHomeError(404, "not found")
            }
        } catch let error as CantripHomeError {
            sendError(error.status, error.message, on: connection)
        } catch {
            Log.write("suggestions: request failed: \(error.localizedDescription)")
            sendError(500, "Could not update suggestions on the Mac.", on: connection)
        }
    }

    @MainActor
    func performSuggestionAction(_ suggestion: HomeSuggestion, manager: SessionManager,
                                         on connection: RemoteRequestConnection) throws {
        let action = suggestion.action
        switch action.kind {
        case "ask", "createSpace":
            guard let prompt = action.prompt?.trimmingCharacters(in: .whitespacesAndNewlines), !prompt.isEmpty else {
                throw CantripHomeError(400, "This suggestion has no prompt.")
            }
            manager.familiarSession.submitRemote(prompt, mode: .queue)
            sendJSON(["result": "sent", "message": "Started in Familiar.", "suggestionID": suggestion.id.uuidString], on: connection)
        case "runTask":
            guard let taskID = action.taskID.flatMap(UUID.init(uuidString:)) else {
                throw CantripHomeError(404, "That task was deleted.")
            }
            let task = try CantripHomeStore.shared.runner.runNow(taskID: taskID)
            sendJSON(["result": "started", "taskID": taskID.uuidString, "message": "\(task.title) is running."], on: connection)
        case "openSpace":
            guard let spaceID = action.spaceID else { throw CantripHomeError(404, "That Space was deleted.") }
            sendJSON(["result": "openSpace", "spaceID": spaceID], on: connection)
        case "openURL":
            sendJSON(["result": "open", "url": action.url ?? ""], on: connection)
        default:
            throw CantripHomeError(400, "Unsupported suggestion action.")
        }
    }

    @MainActor
    func handleCantripHome(
        _ request: HTTPRequest,
        json: [String: Any]?,
        manager: SessionManager,
        recentExchanges: Int?,
        on connection: RemoteRequestConnection
    ) {
        guard AppSettings.shared.cantripHomeEnabled else {
            sendError(409, "Turn on Cantrip Home in the Mac's Cantrip settings first.", on: connection)
            return
        }
        let store = CantripHomeStore.shared
        let parts = request.path.split(separator: "/", omittingEmptySubsequences: true)
        func backgroundSnapshot() -> CantripHomeBackgroundSnapshot {
            var value = store.backgroundSnapshot()
            value.builds = Self.buildQueueSnapshot(manager: manager)
            value.fleet = FleetCoordinator.shared.cachedBackgroundSnapshot()
            return value
        }
        // The Background list, with each tab's running background agents (`tabTasks`) beside Home's runs.
        func sendBackground(_ value: CantripHomeBackgroundSnapshot) {
            let tabTasks = Self.tabBackgroundTasks(manager: manager)
            sendEncoded(on: connection) {
                let data = try JSONEncoder().encode(value)
                guard !tabTasks.isEmpty, var object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    return data
                }
                object["tabTasks"] = tabTasks
                return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            }
        }
        if parts.count == 3 {
            guard request.method == "GET" else {
                sendError(405, "method not allowed", on: connection)
                return
            }
            let session = manager.homeSession
            if connection.trace.usesPagedHistory {
                let summary = snapshot(session, includeMessages: false, on: connection)
                if request.query("revision") == summary["historyRevision"] as? String {
                    sendJSON(["unchanged": true], on: connection)
                    return
                }
                let afterMessageID = request.query("afterMessageID").flatMap(UUID.init(uuidString:))
                let afterSeq = request.query("afterSeq").flatMap(UInt64.init)
                sendPagedSession(
                    session, summary: summary, end: session.messages.endIndex,
                    recentExchanges: recentExchanges, afterMessageID: afterMessageID,
                    afterSeq: afterSeq,
                    on: connection
                )
            } else {
                sendJSON(["session": snapshot(session, on: connection)], on: connection)
            }
            return
        }
        guard parts.count >= 4 else {
            sendError(404, "not found", on: connection)
            return
        }
        switch String(parts[3]) {
        case "events":
            guard parts.count == 4 else {
                sendError(404, "not found", on: connection)
                return
            }
            guard request.method == "GET" else {
                sendError(405, "method not allowed", on: connection)
                return
            }
            handleSSEStream(session: manager.homeSession, request: request, on: connection)
            return
        case "familiar":
            if parts.count == 5, parts[4] == "events" {
                guard request.method == "GET" else {
                    sendError(405, "method not allowed", on: connection)
                    return
                }
                handleSSEStream(session: manager.familiarSession, request: request, on: connection)
                return
            }
            guard parts.count == 4 else {
                sendError(404, "not found", on: connection)
                return
            }
            guard request.method == "GET" else {
                sendError(405, "method not allowed", on: connection)
                return
            }
            let session = manager.familiarSession
            if connection.trace.usesPagedHistory {
                let summary = snapshot(session, includeMessages: false, on: connection)
                if request.query("revision") == summary["historyRevision"] as? String {
                    sendJSON(["unchanged": true], on: connection)
                    return
                }
                let afterMessageID = request.query("afterMessageID").flatMap(UUID.init(uuidString:))
                let afterSeq = request.query("afterSeq").flatMap(UInt64.init)
                sendPagedSession(
                    session, summary: summary, end: session.messages.endIndex,
                    recentExchanges: recentExchanges, afterMessageID: afterMessageID,
                    afterSeq: afterSeq,
                    on: connection
                )
            } else {
                sendJSON(["session": snapshot(session, on: connection)], on: connection)
            }
            return
        case "tasks":
            if parts.count == 4 {
                guard request.method == "GET" else {
                    sendError(405, "Tasks are created conversationally in Cantrip Home.", on: connection)
                    return
                }
                LiveCards.shared.check(store.liveRunCards())
                // `liveCards=separate`: live run cards come as stored and `live-cards` has their
                // current versions, so a rebuilt forecast leaves this list (and its tag) unchanged.
                let separate = request.query("liveCards") == "separate"
                let revision = separate ? store.revision.uuidString : store.revisionWithLiveCards
                // Clients clear the warning on "unchanged", so send it in full while one stands.
                let warning = store.storageError ?? Consolidator.healthWarning
                if warning == nil, request.query("revision") == revision {
                    sendJSON(["unchanged": true, "revision": revision], on: connection)
                    return
                }
                let value = CantripHomeTasksSnapshot(
                    tasks: store.tasks, revision: revision,
                    error: warning, separateLiveCards: separate
                )
                sendEncoded(on: connection) { try Self.stableEncoder.encode(value) }
                return
            }
            guard parts.count >= 5, let id = UUID(uuidString: String(parts[4])) else {
                sendError(404, "task not found", on: connection)
                return
            }
            do {
                if parts.count == 5 {
                    switch request.method {
                    case "PATCH":
                        guard request.body.count <= 16_384, let json,
                              !json.isEmpty,
                              Set(json.keys).isSubset(of: ["title", "prompt", "enabled"]),
                              json["title"] == nil || json["title"] is String,
                              json["prompt"] == nil || json["prompt"] is String,
                              json["enabled"] == nil || (json["enabled"] as? NSNumber).map({
                                  CFGetTypeID($0) == CFBooleanGetTypeID()
                              }) == true else {
                            throw CantripHomeError(400, "Provide title, prompt, and/or enabled.")
                        }
                        let update = try JSONDecoder().decode(
                            CantripHomeTaskUpdate.self, from: request.body
                        )
                        let task = try store.update(id: id, update: update)
                        sendEncoded(on: connection) { try JSONEncoder().encode(task) }
                    case "DELETE":
                        try store.delete(id: id)
                        sendJSON(["deleted": true], on: connection)
                    default:
                        sendError(405, "method not allowed", on: connection)
                    }
                    return
                }
                if parts.count == 6, String(parts[5]) == "move" {
                    guard request.method == "POST" else {
                        throw CantripHomeError(405, "Use POST to move a task.")
                    }
                    guard request.body.count <= 4_096, let json,
                          Set(json.keys) == ["targetID", "placement"],
                          let rawTarget = json["targetID"] as? String,
                          let targetID = UUID(uuidString: rawTarget),
                          let placement = json["placement"] as? String,
                          ["before", "after"].contains(placement) else {
                        throw CantripHomeError(
                            400, "targetID must be a task UUID and placement must be before or after."
                        )
                    }
                    try store.move(id: id, relativeTo: targetID, after: placement == "after")
                    let separate = request.query("liveCards") == "separate"
                    let value = CantripHomeTasksSnapshot(
                        tasks: store.tasks,
                        revision: separate ? store.revision.uuidString : store.revisionWithLiveCards,
                        error: store.storageError, separateLiveCards: separate
                    )
                    sendEncoded(on: connection) { try Self.stableEncoder.encode(value) }
                    return
                }
                guard String(parts[5]) == "records" else {
                    throw CantripHomeError(404, "task record not found")
                }
                if parts.count == 6 {
                    guard request.method == "POST", request.body.count <= 65_536 else {
                        throw CantripHomeError(405, "Use POST to create a task record.")
                    }
                    let update = try JSONDecoder().decode(
                        CantripHomeTaskRecordUpdate.self, from: request.body
                    )
                    let task = try store.upsertRecord(
                        taskID: id, recordID: nil, values: update.values
                    )
                    sendEncoded(on: connection) { try JSONEncoder().encode(task) }
                    return
                }
                if parts.count == 8, String(parts[7]) == "cards" {
                    // GET …/records/<record id>/cards: the record's weather and map cards.
                    guard request.method == "GET" else { throw CantripHomeError(405, "Use GET for a record's cards.") }
                    guard let recordID = UUID(uuidString: String(parts[6])),
                          let task = store.tasks.first(where: { $0.id == id }),
                          task.workspace?.records.contains(where: { $0.id == recordID }) == true else {
                        throw CantripHomeError(404, "task record not found")
                    }
                    Task { @MainActor in
                        let cards = await RecordCards.shared.cards(task: task, recordID: recordID)
                        let body: [String: Any] = ["cards": cards.map(\.snapshot), "refreshAfter": RecordCards.refreshAfter]
                        self.sendJSON(body, on: connection)
                    }
                    return
                }
                guard parts.count == 7,
                      let recordID = UUID(uuidString: String(parts[6])) else {
                    throw CantripHomeError(404, "task record not found")
                }
                let task: CantripHomeTask
                switch request.method {
                case "PATCH":
                    guard request.body.count <= 65_536 else {
                        throw CantripHomeError(413, "The task record update is too large.")
                    }
                    let update = try JSONDecoder().decode(
                        CantripHomeTaskRecordUpdate.self, from: request.body
                    )
                    task = try store.upsertRecord(
                        taskID: id, recordID: recordID, values: update.values
                    )
                case "DELETE":
                    task = try store.deleteRecord(taskID: id, recordID: recordID)
                default:
                    throw CantripHomeError(405, "method not allowed")
                }
                sendEncoded(on: connection) { try JSONEncoder().encode(task) }
            } catch let error as CantripHomeError {
                sendError(error.status, error.message, on: connection)
            } catch is DecodingError {
                sendError(400, "Task data must match the documented JSON shape.", on: connection)
            } catch {
                Log.write("home: task update failed: \(error.localizedDescription)")
                sendError(500, "Could not save the task on the Mac.", on: connection)
            }
        case "live-cards":
            // GET /api/v1/home/live-cards[?revision=]: current versions of the latest runs' live cards.
            guard parts.count == 4 else {
                sendError(404, "not found", on: connection)
                return
            }
            guard request.method == "GET" else {
                sendError(405, "method not allowed", on: connection)
                return
            }
            LiveCards.shared.check(store.liveRunCards())
            let revision = store.revisionWithLiveCards
            if request.query("revision") == revision {
                sendJSON(["unchanged": true, "revision": revision], on: connection)
                return
            }
            let value = CantripHomeLiveCardsSnapshot(tasks: store.tasks, revision: revision)
            sendEncoded(on: connection) { try Self.stableEncoder.encode(value) }
        case "artifacts":
            if parts.count == 4 {
                guard request.method == "GET" else {
                    sendError(405, "method not allowed", on: connection)
                    return
                }
                let revision = store.revision.uuidString
                if store.storageError == nil, request.query("revision") == revision {
                    sendJSON(["unchanged": true, "revision": revision], on: connection)
                    return
                }
                let value = CantripHomeArtifactsSnapshot(
                    artifacts: store.artifacts, revision: revision
                )
                sendEncoded(on: connection) { try Self.stableEncoder.encode(value) }
                return
            }
            if parts.count == 6, parts[5] == "file" || parts[5] == "folder" {
                // GET /api/v1/home/artifacts/<id>/file: the artifact's original bytes, streamed.
                // GET /api/v1/home/artifacts/<id>/folder: the registered artifacts in its folder, as a zip.
                guard request.method == "GET" else {
                    sendError(405, "method not allowed", on: connection)
                    return
                }
                guard let id = UUID(uuidString: String(parts[4])) else {
                    sendError(404, "artifact not found", on: connection)
                    return
                }
                do {
                    let download = parts[5] == "file"
                        ? try store.artifactDownload(id: id)
                        : try store.artifactFolderDownload(id: id)
                    sendDownload(download, on: connection)
                } catch let error as CantripHomeError {
                    sendError(error.status, error.message, on: connection)
                } catch {
                    sendError(404, "Artifact is no longer available on the Mac.", on: connection)
                }
                return
            }
            if parts.count == 6, parts[5] == "thumbnail" {
                // GET /api/v1/home/artifacts/<id>/thumbnail: a cached JPEG for images and videos.
                guard request.method == "GET" else {
                    sendError(405, "method not allowed", on: connection)
                    return
                }
                guard let id = UUID(uuidString: String(parts[4])),
                      let artifact = store.artifacts.first(where: { $0.id == id }) else {
                    sendError(404, "artifact not found", on: connection)
                    return
                }
                guard CantripHomeArtifactThumbnails.supports(artifact) else {
                    sendError(404, "This artifact has no thumbnail.", on: connection)
                    return
                }
                Task {
                    do {
                        let thumbnail = try await CantripHomeArtifactThumbnails.shared.thumbnail(for: artifact)
                        var object: [String: Any] = [
                            "data": thumbnail.jpeg.base64EncodedString(),
                            "width": thumbnail.width, "height": thumbnail.height,
                        ]
                        if let duration = thumbnail.durationSeconds { object["durationSeconds"] = duration }
                        sendJSON(object, on: connection)
                    } catch {
                        Log.write("home: thumbnail for \(id.uuidString.prefix(8)) unavailable: \(error)")
                        sendError(404, "A thumbnail is not available for this artifact.", on: connection)
                    }
                }
                return
            }
            guard parts.count == 5,
                  let id = UUID(uuidString: String(parts[4])) else {
                sendError(404, "artifact not found", on: connection)
                return
            }
            do {
                switch request.method {
                case "GET":
                    let (artifact, data) = try store.artifactData(id: id)
                    sendJSON([
                        "artifact": [
                            "id": artifact.id.uuidString,
                            "title": artifact.title,
                            "mimeType": artifact.mimeType,
                        ],
                        "data": data.base64EncodedString(),
                    ], on: connection)
                case "DELETE":
                    try store.deleteArtifact(id: id)
                    sendJSON(["deleted": true], on: connection)
                default:
                    sendError(405, "method not allowed", on: connection)
                }
            } catch let error as CantripHomeError {
                sendError(error.status, error.message, on: connection)
            } catch {
                Log.write("home: artifact request failed: \(error.localizedDescription)")
                sendError(
                    request.method == "DELETE" ? 500 : 404,
                    request.method == "DELETE"
                        ? "Could not delete the artifact from the Mac."
                        : "Artifact is no longer available on the Mac.",
                    on: connection
                )
            }
        case "builds":
            // Read-only: the Mac's over-the-air install page (~/Sites/ota). Publishing and
            // removal stay on the Mac (ota-publish.py).
            guard request.method == "GET" else {
                sendError(405, "Builds are published on the Mac.", on: connection)
                return
            }
            if parts.count == 4 {
                // The folder scan runs on the encoding queue, off the main actor.
                sendEncoded(on: connection) { try JSONEncoder().encode(CantripHomeOTABuilds.snapshot()) }
                return
            }
            // GET /api/v1/home/builds/<bundle id>/<build folder>/icon
            guard parts.count == 7, parts[6] == "icon" else {
                sendError(404, "build not found", on: connection)
                return
            }
            let id = "\(parts[4])/\(parts[5])"
            guard let data = CantripHomeOTABuilds.iconData(id: id) else {
                sendError(404, "This build has no icon.", on: connection)
                return
            }
            sendJSON(["data": data.base64EncodedString(), "mimeType": "image/png"], on: connection)
        case "views":
            handleHomeViews(request, json: json, parts: parts, manager: manager, on: connection)
        case "spaces":
            handleHomeSpaces(request, json: json, parts: parts, manager: manager, on: connection)
        case "suggestions":
            handleHomeSuggestions(request, json: json, parts: parts, manager: manager, on: connection)
        case "upcoming":
            handleHomeUpcoming(request, json: json, parts: parts, on: connection)
        case "calendar":
            handleHomeCalendar(request, parts: parts, on: connection)
        case "goals":
            handleHomeGoals(request, json: json, parts: parts, on: connection)
        case "decisions":
            handleHomeDecisions(request, json: json, parts: parts, on: connection)
        case "leases":
            handleHomeLeases(request, json: json, parts: parts, on: connection)
        case "triggers":
            handleHomeTriggers(request, on: connection)
        case "background":
            if parts.count == 6, parts[5] == "stop" {
                // POST /api/v1/home/background/<run id>/stop
                guard request.method == "POST" else {
                    sendError(405, "method not allowed", on: connection)
                    return
                }
                guard request.body.count <= 1024, let runID = UUID(uuidString: String(parts[4])) else {
                    sendError(400, "Stopping a background run takes its ID and no body.", on: connection)
                    return
                }
                do {
                    try store.stopBackgroundRun(id: runID)
                    sendBackground(backgroundSnapshot())
                } catch let error as CantripHomeError {
                    sendError(error.status, error.message, on: connection)
                } catch {
                    sendError(500, "Could not stop the background run.", on: connection)
                }
                return
            }
            guard parts.count == 4 else {
                sendError(404, "not found", on: connection)
                return
            }
            guard request.method == "GET" else {
                sendError(405, "method not allowed", on: connection)
                return
            }
            sendBackground(backgroundSnapshot())
        default:
            sendError(404, "not found", on: connection)
        }
    }

    /// `/api/v1/home/upcoming`: GET lists everything scheduled to run later (`HomeUpcoming`), with
    /// `?revision=` answering {"unchanged": true}; POST `cancel` or `resume` with {"id"} acts on one
    /// item and answers the new list with a `message` saying what happened.
    @MainActor
    func handleHomeUpcoming(_ request: HTTPRequest, json: [String: Any]?, parts: [Substring],
                                    on connection: RemoteRequestConnection) {
        let upcoming = HomeUpcoming.shared
        func list(message: String? = nil) {
            let items = upcoming.items().map(\.json)
            let data = (try? JSONSerialization.data(withJSONObject: items, options: [.sortedKeys])) ?? Data()
            let revision = String(format: "%08x", data.reduce(into: UInt32(2_166_136_261)) { $0 = ($0 ^ UInt32($1)) &* 16_777_619 })
            if message == nil, request.query("revision") == revision {
                sendJSON(["unchanged": true, "revision": revision], on: connection)
                return
            }
            var body: [String: Any] = ["items": items, "revision": revision]
            body["message"] = message
            sendJSON(body, on: connection)
        }
        if parts.count == 4 {
            guard request.method == "GET" else {
                sendError(405, "method not allowed", on: connection)
                return
            }
            // `ps` and launchd are read off the main thread when the list's copy is too old.
            upcoming.prepared { list() }
            return
        }
        guard parts.count == 5, ["cancel", "resume"].contains(String(parts[4])) else {
            sendError(404, "not found", on: connection)
            return
        }
        guard request.method == "POST" else {
            sendError(405, "method not allowed", on: connection)
            return
        }
        guard request.body.count <= 2_048, let id = json?["id"] as? String, !id.isEmpty else {
            sendError(400, "Give the item's id.", on: connection)
            return
        }
        let action = String(parts[4])
        upcoming.prepared(changing: id) { [self] in
            do {
                let message = action == "cancel" ? try upcoming.cancel(id) : try upcoming.resume(id)
                Log.write("remote-control: Upcoming \(action) \(id.split(separator: ":").first ?? "")")
                upcoming.prepared { list(message: message) }
            } catch let error as HomeUpcoming.Failure {
                sendError(error.status, error.message, on: connection)
            } catch {
                sendError(409, error.localizedDescription, on: connection)
            }
        }
    }

    /// Tabs with background agents still running (watchers, parallel requests), in tab order:
    /// `{tabID, tabTitle, tasks}` with each agent as a reply's `subagents` entry, so clients draw and
    /// stop it the same way. Home's own and its hidden runs are listed elsewhere.
    @MainActor
    static func tabBackgroundTasks(manager: SessionManager) -> [[String: Any]] {
        manager.sessions.compactMap { session -> [String: Any]? in
            // Private tabs stay out of remote lists, like the tab list itself.
            guard !SessionManager.isCantripHomeReserved(session), !session.isPrivate else { return nil }
            let tasks = session.liveBackgroundAgents.compactMap { RemoteHistory.subagent($0) }
            guard !tasks.isEmpty else { return nil }
            return ["tabID": session.id.uuidString, "tabTitle": session.title, "tasks": tasks]
        }
    }

    /// The build queue for Home's Background list, naming each build's tab.
    @MainActor
    static func buildQueueSnapshot(manager: SessionManager) -> BuildQueue.Snapshot? {
        let settings = AppSettings.shared
        let jobs = MachineJobs.Live.shared.current(queued: BuildQueue.queuedProcessIDs())
        return BuildQueue.snapshot(policy: .init(slots: settings.buildQueueSlots), enabled: settings.buildQueueEnabled,
                                   jobs: jobs) { id in
            manager.sessions.first { $0.id.uuidString == id }?.title
        }
    }
}
