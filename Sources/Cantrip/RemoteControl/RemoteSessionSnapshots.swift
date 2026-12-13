import Foundation
import CryptoKit

extension RemoteControlServer {
    /// `/api/v1/sections`: GET lists them; POST {"name"} adds one; `/api/v1/sections/{id}` PATCH
    /// {"name"?, "position"?} renames or reorders it; DELETE removes it (its tabs go back to Tabs).
    @MainActor
    func handleTabSections(_ request: HTTPRequest, on connection: RemoteRequestConnection) {
        guard let manager else {
            sendError(503, "Cantrip is shutting down.", on: connection)
            return
        }
        let parts = request.path.split(separator: "?")[0].split(separator: "/").dropFirst(3)
        func reply(_ status: Int = 200, extra: [String: Any] = [:]) {
            var body: [String: Any] = ["sections": manager.tabSections.map(\.json)]
            body.merge(extra) { $1 }
            sendJSON(body, status: status, on: connection)
        }
        do {
            if parts.isEmpty {
                switch request.method {
                case "GET":
                    reply()
                case "POST":
                    guard let json = request.json, Set(json.keys) == ["name"], let name = json["name"] as? String else {
                        sendError(400, "Provide the section's name.", on: connection)
                        return
                    }
                    let section = try manager.createSection(named: name)
                    publishMVCCSnapshot()
                    Log.write("remote-control: tab section added")
                    reply(201, extra: ["section": section.json])
                default:
                    sendError(405, "method not allowed", on: connection)
                }
                return
            }
            guard parts.count == 1, let id = UUID(uuidString: String(parts.first!)) else {
                sendError(404, "section not found", on: connection)
                return
            }
            switch request.method {
            case "PATCH":
                guard let json = request.json, !json.isEmpty, Set(json.keys).isSubset(of: ["name", "position"]),
                      json["name"] == nil || json["name"] is String,
                      json["position"] == nil || (json["position"] as? NSNumber).map({
                          CFGetTypeID($0) != CFBooleanGetTypeID() && $0.doubleValue == $0.doubleValue.rounded()
                      }) == true else {
                    sendError(400, "Provide name (string) and/or position (integer).", on: connection)
                    return
                }
                if let name = json["name"] as? String { try manager.renameSection(id, to: name) }
                if let position = json["position"] as? NSNumber { try manager.moveSection(id, to: position.intValue) }
                publishMVCCSnapshot()
                reply()
            case "DELETE":
                try manager.deleteSection(id)
                publishMVCCSnapshot()
                Log.write("remote-control: tab section removed")
                let sessions = manager.sessions.filter { !$0.isPrivate }
                    .map { snapshot($0, includeMessages: false, on: connection) }
                reply(extra: ["sessions": sessions])
            default:
                sendError(405, "method not allowed", on: connection)
            }
        } catch let error as TabSectionError {
            sendError(error.status, error.localizedDescription, on: connection)
        } catch {
            Log.write("remote-control: tab section change failed: \(error.localizedDescription)")
            sendError(500, "Could not save the section on the Mac.", on: connection)
        }
    }

    @MainActor
    func sendSession(_ session: ChatSession, status: Int = 200,
                             recentExchanges: Int?,
                             afterJournal journalSession: ChatSession? = nil,
                             on connection: RemoteRequestConnection) {
        // A device opened the Muse tab: it checks Muse's chat for news (at most once a minute).
        if session.isMuseTab { Task { @MainActor in MuseTab.shared.viewed() } }
        connection.trace.enter(.journalWait)
        Task {
            do {
                try await (journalSession ?? session).flushJournal()
                guard !session.isPrivate else {
                    sendError(404, "session not found", on: connection)
                    return
                }
                publishMVCCSnapshot()
                if connection.trace.usesPagedHistory {
                    let summary = snapshot(session, includeMessages: false, on: connection)
                    sendPagedSession(session, summary: summary, end: session.messages.endIndex,
                                     status: status, recentExchanges: recentExchanges, on: connection)
                } else {
                    sendJSON(["session": snapshot(session, on: connection)], status: status, on: connection)
                }
            } catch {
                requestLog("remote-request: id=\(connection.trace.id) outcome=journal_error")
                sendError(500, "The action may have applied, but run history could not be saved. Check the session before retrying.", on: connection)
            }
        }
    }

    /// Lightweight `POST /messages?ack=compact` reply so weak cellular links confirm acceptance
    /// in a few hundred bytes instead of transferring the tab's recent transcript in the write reply.
    @MainActor
    func sendCompactMessageAck(
        _ session: ChatSession,
        clientMessageID: UUID?,
        messageID: UUID?,
        queued: Bool,
        deduplicated: Bool,
        on connection: RemoteRequestConnection
    ) {
        connection.trace.enter(.journalWait)
        Task {
            do {
                try await session.flushJournal()
                guard !session.isPrivate else {
                    sendError(404, "session not found", on: connection)
                    return
                }
                publishMVCCSnapshot()
                let summary = snapshot(session, includeMessages: false, on: connection)
                var payload: [String: Any] = [
                    "ok": true,
                    "accepted": true,
                    "deduplicated": deduplicated,
                    "sessionID": session.id.uuidString,
                    "queued": queued,
                    "isStreaming": session.isStreaming,
                    "queuedCount": session.queued.count,
                    "latestSeq": session.latestSeq,
                ]
                if let clientMessageID { payload["clientMessageID"] = clientMessageID.uuidString }
                if let messageID { payload["messageID"] = messageID.uuidString }
                if let historyRevision = summary["historyRevision"] as? String {
                    payload["historyRevision"] = historyRevision
                }
                sendJSON(payload, status: 202, on: connection)
            } catch {
                requestLog("remote-request: id=\(connection.trace.id) outcome=journal_error")
                sendError(500, "The action may have applied, but run history could not be saved. Check the session before retrying.", on: connection)
            }
        }
    }

    /// `GET/POST /api/v1/settings` (`SettingsManifest`). Cantrip's own windows on this Mac send
    /// `LocalClientKey`, which adds the app's settings and the ones paired devices only see.
    @MainActor
    func handleSettings(_ request: HTTPRequest, json: [String: Any]?, on connection: RemoteRequestConnection) {
        let local = LocalClientKey.matches(request.headers[LocalClientKey.header])
        switch request.method {
        case "GET":
            sendJSON(SettingsManifest.manifest(local: local), on: connection)
        case "POST":
            guard request.body.count <= SettingsManifest.maximumBody, let json else {
                sendError(400, "Send a JSON object.", on: connection)
                return
            }
            Task { @MainActor in
                do {
                    let reply = try await SettingsManifest.handle(json, local: local, connection: connection)
                    publishMVCCSnapshot()
                    sendJSON(reply, on: connection)
                } catch let error as SettingsManifestError {
                    var body: [String: Any] = ["error": error.message]
                    if !error.fields.isEmpty { body["fields"] = error.fields }
                    if error.status == 409 { body["settings"] = SettingsManifest.manifest(local: local) }
                    sendJSON(body, status: error.status, on: connection)
                } catch {
                    sendError(500, "Could not change settings on the Mac.", on: connection)
                }
            }
        default:
            sendError(405, "method not allowed", on: connection)
        }
    }

    static func inputObject(_ request: InputRequestSnapshot) -> [String: Any] {
        var object: [String: Any] = [
            "id": request.id.uuidString, "kind": request.kind.rawValue,
            "source": request.source, "title": request.title, "detail": request.detail,
            "choices": request.choices, "allowsFreeform": request.allowsFreeform,
            "expiresAt": request.expiresAt
        ]
        if let url = request.url { object["url"] = url }
        if let code = request.code { object["code"] = code }
        if let displayText = request.displayText, let images = request.images, !images.isEmpty {
            object["displayText"] = displayText
            object["images"] = images.map { ["id": $0.id, "altText": $0.altText] }
        }
        return object
    }

    /// Home background runs waiting on the user. Their sessions are never tabs, so the tab list
    /// carries them for clients without a Home view (browser and Mac Remote).
    @MainActor
    static func homeInputs() -> [[String: Any]] {
        guard AppSettings.shared.cantripHomeEnabled else { return [] }
        return CantripHomeStore.shared.runner.runsNeedingInput.map { entry in
            ["runID": entry.run.id.uuidString, "sessionID": entry.session.id.uuidString,
             "label": entry.run.label, "requests": presentedInputs(entry.session).map(inputObject)]
        }
    }

    @MainActor
    func snapshot(
        _ session: ChatSession,
        includeMessages: Bool = true,
        on connection: RemoteRequestConnection
    ) -> [String: Any] {
        connection.trace.enter(.snapshot)
        defer { connection.trace.enter(.handler) }
        return snapshotFields(
            session,
            includeMessages: includeMessages,
            stepSummaries: connection.trace.usesStepSummaries,
            reasoningSummaries: connection.trace.usesReasoningSummaries
        )
    }

    @MainActor
    func snapshotFields(
        _ session: ChatSession,
        includeMessages: Bool = true,
        stepSummaries: Bool = false,
        reasoningSummaries: Bool = false
    ) -> [String: Any] {
        var result: [String: Any] = [
            "id": session.id.uuidString,
            "title": session.title,
            "customTitle": session.tabMetadata.customTitle ?? "",
            "isLocked": session.isLocked,
            "isLocalPrivate": session.isLocalPrivate,
            "isCantripHome": session.isCantripHome,
            "isFamiliar": session.isFamiliar,
            "isSpecialistAgent": session.isSpecialistAgent,
            "isCantripHomeBackground": session.isCantripHomeBackground,
            "supportsPrivateLocalSettings": session.isLocalPrivate,
            "supportsInputRequests": true,
            "supportsChatInputReplies": true,
            "pendingInputCount": session.pendingInputs.count,
            "supportsTabMetadata": !SessionManager.isCantripHomeReserved(session),
            "supportsTabReordering": !SessionManager.isCantripHomeReserved(session) && manager?.parentID(ofChild: session.id) == nil,
            "supportsTabSections": !SessionManager.isCantripHomeReserved(session) && manager?.parentID(ofChild: session.id) == nil,
            // Child tabs: queued messages can move into child tabs (POST …/queue/{id}/fork), and
            // queue items carry a suggested plan.
            "supportsChildTabs": session.supportsChildTabs,
            // GET /api/v1/sessions/{parentID}/children/{childID}/conversation reads a child tab's
            // full conversation (and its generated images) without restoring closed child tabs.
            "supportsChildConversation": true,
            "mergeChildTabsWhenIdle": session.mergesChildTabsWhenIdle,
            "supportsQueuePlans": true,
            // POST …/messages accepts {"replyTo": {messageID, quote?, sourceSessionID?}} so users
            // can quote-reply to a specific response to clarify parts of it.
            "supportsMessageReplies": !session.isMuseTab && !session.isCantripHomeBackground,
            "supportsModelSettings": !session.isLocalPrivate && !session.isCantripHomeBackground && !session.isMuseTab,
            "isMuse": session.isMuseTab,
            "modelSettingsRevision": session.modelSettingsRevision,
            // The backend this tab runs on (its own, or the Mac's) and whether it chose its own.
            "backend": session.effectiveBackendKind.rawValue,
            "hasOwnBackend": session.tabMetadata.backend != nil,
            "workdir": session.workdir,
            "isStreaming": session.isStreaming,
            "canResume": session.canResume,
            "councilMode": session.councilMode,
            "queuedCount": session.queued.count,
            // Stop pauses the queue (Macs before this cleared it); pauseQueue pauses without stopping.
            "queuePaused": session.queuePaused,
            "supportsQueuePause": true,
            "supportsQueuePauseControl": true,
            "supportsImageAttachments": session.supportsRemoteImages,
            "supportsVideoAttachments": session.supportsRemoteImages,
            "supportsFileAttachments": session.supportsRemoteImages,
            // One message may carry images, a video and files together.
            "supportsMixedAttachments": true,
            "supportsAutoDelivery": true,
            // Messages from Cantrip's own panel on this Mac may carry its selection and screenshots.
            "supportsMacContext": true,
            "supportsQueueRemoval": true,
            "supportsQueueSendNow": true,
            "supportsQueueEdit": !session.isPrivate && !session.isLocalPrivate && !session.isMuseTab,
            "supportsQueueMerge": !session.isPrivate && !session.isLocalPrivate && !session.isMuseTab,
            "supportsQueueReorder": !session.isPrivate && !session.isLocalPrivate && !session.isMuseTab,
            "supportsTabSteering": !session.isPrivate && !session.isLocalPrivate && !session.isMuseTab,
            "supportsCleanPause": !session.isPrivate && !session.isLocalPrivate && !session.isMuseTab,
            "tabPaused": session.isTabCleanPaused,
            "supportsPagedHistory": true,
            "supportsIdempotentSend": true,
            "supportsTurnCheckpoints": session.supportsTurnCheckpoints,
            "supportsStartFresh": session.supportsStartFresh,
            // GET /api/v1/sessions/{id}/commands: the backend's slash commands and skills.
            "supportsBackendCommands": true,
            // "@" in this tab's composer suggests tabs; a picked one is sent as
            // @[Label](cantrip-tab:<ID>) in the text (TabMentions).
            "supportsTabMentions": TabMentions.supportsMentions(session),
            // Other tabs' and Home's composers may suggest this tab.
            "mentionable": TabInsight.isReadable(session),
            // Seatbelt per-tab workspace sandbox state.
            "supportsSandbox": true,
            "sandboxMode": session.effectiveSandboxMode.rawValue,
            "sandboxInherited": session.effectiveSandboxResolution.inheritedFromProject,
            "sandboxVerified": session.sandboxVerifiedActive,
            "sandboxViolationCount": session.sandboxViolations.count,
        ]
        if let tabOverride = session.tabMetadata.sandboxMode { result["sandboxOverride"] = tabOverride.rawValue }
        if let projectDefault = session.effectiveSandboxResolution.projectDefault {
            result["sandboxProjectDefault"] = projectDefault.rawValue
        }
        // Main-tab post-turn verification gate status & opt-in settings.
        result["supportsMainTabGate"] = session.isMainCodingTabForGate
        if session.isMainCodingTabForGate {
            result["mainTabGate"] = session.mainTabGateSnapshot.json
        }
        if let status = session.statusText { result["status"] = status }
        if let agentID = session.specialistAgentID { result["specialistAgentID"] = agentID.uuidString }
        // The project's environment profile (Xcode, Node, PATH): names and versions, never values.
        if let environment = EnvironmentProfiles.resolved(for: session.workdir) { result["environment"] = environment.payload }
        if let section = manager?.sectionID(of: session) { result["sectionID"] = section.uuidString }
        if let parentID = manager?.parentID(ofChild: session.id), let record = ChildTabStore.shared.record(session.id) {
            result["parentID"] = parentID.uuidString
            var child: [String: Any] = ["state": record.state.rawValue, "title": record.title,
                                        "parentTitle": record.parentTitle, "statusLine": record.statusLine]
            child["branch"] = record.branch
            child["baseBranch"] = record.targetBranch
            child["repoName"] = record.repoName
            result["child"] = child
        }
        if session.supportsChildTabs, let reason = manager?.childTabs.forkUnavailableReason(session) {
            result["childTabsUnavailableReason"] = reason
        }
        if session.isTabCleanPaused, let reason = session.tabPausedReason {
            result["tabPausedReason"] = reason
        }
        if let steeredNote = session.tabSteeredNote {
            result["steeredNote"] = steeredNote
            if let steeredAt = session.tabSteeredAt {
                result["steeredAt"] = steeredAt.timeIntervalSince1970
            }
        }
        if let status = session.deliveryStatus { result["deliveryStatus"] = status }
        if let holdReason = session.queueHoldReason { result["queueHoldReason"] = holdReason }
        let holdingWaits = session.queueHoldingActiveWaits
        if !holdingWaits.isEmpty {
            result["activeWaitCount"] = holdingWaits.count
            result["activeWaitTitles"] = holdingWaits.map(\.title)
            result["activeWaits"] = holdingWaits.map { wait -> [String: Any] in
                var entry: [String: Any] = [
                    "id": wait.id.uuidString,
                    "title": wait.title,
                    "createdAt": wait.createdAt.timeIntervalSince1970,
                ]
                if let detail = wait.detail, !detail.isEmpty { entry["detail"] = detail }
                if let until = wait.until { entry["until"] = until.timeIntervalSince1970 }
                return entry
            }
            if let earliestUntil = holdingWaits.compactMap(\.until).min() {
                result["activeWaitUntil"] = earliestUntil.timeIntervalSince1970
            }
            if !session.isStreaming && session.pendingInputs.isEmpty {
                result["isWaiting"] = true
            }
        }
        if session.childMergeHold { result["childMergeHold"] = true }
        if session.queueHeldByFailedRun || session.hasRestoredInterruptedRun {
            result["queueHeldByFailedRun"] = true
        }
        if session.isStreaming || session.hasRestoredInterruptedRun || session.autoResumePending,
           let current = session.currentTaskPrompt,
           let summary = Self.concisePromptSummary(current) {
            result["currentTaskSummary"] = summary
        }
        if let repeated = session.repeatedErrorMessageID {
            result["repeatedErrorMessageID"] = repeated.uuidString
        }
        // Failed runs' messages that offer Continue (POST …/resume with {"messageID"}).
        result["supportsContinueFromMessage"] = true
        // The tab's persistent shell (…/terminal); busy while a command (yours or the agent's) runs.
        result["supportsTerminal"] = !session.isLocalPrivate && !session.isMuseTab
        result["terminalBusy"] = session.shell.isRunning || session.shell.hasAgentCommandRunning
        result["continuableMessageIDs"] = session.continuableMessageIDs.map(\.uuidString).sorted()
        // POST …/delete-message {"messageID"} deletes a prompt and its reply; clients drop
        // cached copies of every message listed in deletedMessageIDs.
        result["supportsDeleteMessage"] = !session.isCantripHomeRun
        // GET …/events exposes authenticated Server-Sent Events live token/status streaming.
        result["supportsSSE"] = !session.isPrivate && !session.isLocalPrivate
        // Unified durable monotonic per-session sequence cursor shared by SSE Last-Event-ID and ?afterSeq=.
        result["supportsSeqSync"] = !session.isPrivate && !session.isLocalPrivate
        result["latestSeq"] = session.latestSeq
        // POST …/messages takes {"location": {latitude, longitude, label?, accuracy?, precise?,
        // timeZone?, age?, device?}}; without it, the model is told to use the Mac's location.
        result["supportsClientLocation"] = !session.isLocalPrivate && !session.isMuseTab
        if !session.deletedMessageIDs.isEmpty {
            result["deletedMessageIDs"] = session.deletedMessageIDs.map(\.uuidString)
        }
        // A tab's running background agents, for tab lists' "2 in background" (Home lists its own).
        // `backgroundTaskIDs` names them (each a reply's `subagents[].id`): a client's cached copy of
        // an older reply can still show a finished agent running, so clients settle any not listed.
        if !SessionManager.isCantripHomeReserved(session) {
            let background = session.liveBackgroundAgents
            if !background.isEmpty { result["backgroundTaskCount"] = background.count }
            result["backgroundTaskIDs"] = background.map(\.id)
        }
        if session.isCantripHome || session.isFamiliar {
            result["supportsGoals"] = true
            result["supportsLeases"] = true
            result["supportsDecisions"] = true
            result["supportsTelemetry"] = true
        }
        if session.isCantripHome {
            // Drives the Background button badge without fetching the run list.
            result["supportsBackgroundRuns"] = true
            result["backgroundActiveCount"] = CantripHomeStore.shared.runner.activeCount
            result["backgroundInputCount"] = CantripHomeStore.shared.runner.runsNeedingInput
                .reduce(0) { $0 + $1.session.pendingInputs.count }
            // The build queue's and other long jobs' counts, for tab lists' Background jobs row.
            if let builds = BuildQueue.counts(enabled: AppSettings.shared.buildQueueEnabled,
                                              jobs: MachineJobs.Live.shared.current(queued: BuildQueue.queuedProcessIDs())) {
                result["buildsRunning"] = builds.running
                result["buildsWaiting"] = builds.waiting
            }
        }
        // Hash only small metadata and mutation tokens, never the full transcript.
        var hasher = SHA256()
        for key in result.keys.sorted() {
            let value = String(describing: result[key]!)
            hasher.update(data: Data("\(key.utf8.count):\(key)\(value.utf8.count):\(value)".utf8))
        }
        hasher.update(data: Data(session.remoteMessageRevision.uuidString.utf8))
        hasher.update(data: Data(session.remoteQueueRevision.uuidString.utf8))
        result["historyRevision"] = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        // Tab lists (Cantrip Home's drawer, Gateway's sidebar) show each tab's age and latest
        // outcome; kept out of the revision so they never force a transcript reload.
        if !SessionManager.isCantripHomeReserved(session) {
            if let date = session.lastActivityDate { result["lastActivityAt"] = date.timeIntervalSince1970 }
            if !session.isStreaming, let preview = session.tabPreview() { result["preview"] = preview }
        }
        result["pendingInputs"] = Self.presentedInputs(session).map(Self.inputObject)
        if includeMessages {
            let queuedMeta = Self.queuedMetadata(for: session)
            result["queued"] = session.queued.map {
                Self.queuedPromptSnapshot($0, sessionID: session.id, plan: session.queuePlans[$0.id]?.snapshot,
                                          meta: queuedMeta[$0.id], includeEmptyImages: false)
            }
            let home = HomeReplyView(session)
            let live = session.liveReplyID
            let tags = ThreadTags.tags(in: session.messages, range: session.messages.indices, sessionID: session.id)
            result["messages"] = session.messages.map {
                messageSnapshot($0, sessionID: session.id, liveReplyID: live, home: home, thread: tags[$0.id],
                                stepSummaries: stepSummaries, reasoningSummaries: reasoningSummaries)
            }
            result["threadReplies"] = ThreadTags.replyCountsObject(in: session.messages, sessionID: session.id)
        }
        return result
    }

    /// Text whose image refs a preview ID may name: an assistant reply, or a waiting question.
    @MainActor
    static func previewSourceText(in session: ChatSession, id: UUID) -> String? {
        if let message = session.messages.first(where: { $0.id == id && $0.role == .assistant }) {
            return message.text
        }
        return session.pendingInputs.first(where: { $0.id == id && $0.kind == .question })?.detail
    }

    /// What Home's off-main message snapshots need from the session: which reply is still
    /// streaming, and the text an in-progress block correction will restore.
    struct HomeReplyView {
        let streamingID: UUID?
        let correction: (messageID: UUID, prefix: String)?

        @MainActor
        init?(_ session: ChatSession) {
            guard SessionManager.isCantripHomeReserved(session) else { return nil }
            streamingID = session.isStreaming
                ? session.messages.last(where: { $0.role == .assistant })?.id : nil
            correction = session.cantripHomeCorrection
        }

        func text(of message: ChatMessage) -> String {
            // A correction reply is written for Cantrip; the user keeps seeing the original.
            if let correction, correction.messageID == message.id { return correction.prefix }
            return CantripHomeProtocol.visibleText(message.text, streaming: message.id == streamingID)
        }
    }

    func messageSnapshot(_ message: ChatMessage, sessionID: UUID, liveReplyID: UUID?,
                                 home: HomeReplyView? = nil, thread: [String: Any]? = nil,
                                 stepSummaries: Bool = false, reasoningSummaries: Bool = false) -> [String: Any] {
        // Tool marks count the saved text, so the split comes before Home trims its blocks.
        let work = message.workSplit(live: message.id == liveReplyID)
        var message = message
        if let home, message.role == .assistant { message.text = home.text(of: message) }
        var object = RemoteHistory.message(message, stepSummaries: stepSummaries, reasoningSummaries: reasoningSummaries)
        object["work"] = work?.snapshot
        object["thread"] = thread
        object["isLocalPrivate"] = sessionID == ChatSession.privateLocalID
        if message.role == .user {
            let presentation = RemoteImageAttachments.presentation(message.text, sessionID: sessionID)
            if presentation.replacesText {
                object["displayText"] = presentation.text
                object["images"] = presentation.imageIDs.map { ["id": $0] }
            }
        } else if message.role == .assistant, sessionID != ChatSession.privateLocalID {
            let presentation = RemoteGeneratedImages.presentation(
                message.text,
                messageID: message.id,
                additionalRoots: generatedImageRoots(sessionID: sessionID)
            )
            if !presentation.images.isEmpty {
                object["displayText"] = TabMentions.stripConversationLinks(presentation.text)
                object["images"] = presentation.images.map(\.snapshot)
            }
        }
        return object
    }

    /// Folders this session owns: they preview even inside Cantrip's reserved folders (Home's
    /// artifacts). Images anywhere else on the Mac preview for every session.
    nonisolated static func generatedImageRoots(sessionID: UUID) -> [URL] {
        (SessionManager.isCantripHomeReserved(sessionID) ? [RemoteGeneratedImages.homeArtifactRoot] : [])
            + SessionOutputFolders.shared.roots(for: sessionID)
    }

    func generatedImageRoots(sessionID: UUID) -> [URL] {
        Self.generatedImageRoots(sessionID: sessionID)
    }

    /// A question's detail previews Mac images like an assistant reply. The request ID stands in
    /// for the message ID, and the answered question's transcript copy keeps that ID.
    nonisolated static func presentedInput(_ request: InputRequestSnapshot, sessionID: UUID,
                                           isLocalPrivate: Bool) -> InputRequestSnapshot {
        guard request.kind == .question, !isLocalPrivate, sessionID != ChatSession.privateLocalID else {
            return request
        }
        let presentation = RemoteGeneratedImages.presentation(
            request.detail, messageID: request.id, additionalRoots: generatedImageRoots(sessionID: sessionID)
        )
        guard !presentation.images.isEmpty else { return request }
        var presented = request
        presented.displayText = presentation.text
        presented.images = presentation.images.map { .init(id: $0.id, altText: $0.altText) }
        return presented
    }

    @MainActor
    static func presentedInputs(_ session: ChatSession) -> [InputRequestSnapshot] {
        session.pendingInputs.map {
            presentedInput($0, sessionID: session.id, isLocalPrivate: session.isLocalPrivate)
        }
    }

    @MainActor
    func sendPagedSession(_ session: ChatSession, summary: [String: Any], end: Int,
                          status: Int = 200, recentExchanges: Int? = nil,
                          afterMessageID: UUID? = nil,
                          afterSeq: UInt64? = nil,
                          on connection: RemoteRequestConnection) {
        let sessionID = session.id
        var exchangeStart: Int?
        if var remaining = recentExchanges {
            for index in session.messages[..<end].indices.reversed() where session.messages[index].role == .user {
                exchangeStart = index
                remaining -= 1
                if remaining == 0 { break }
            }
        }
        var fallbackStart = exchangeStart ?? max(0, end - RemoteHistory.pageSize)
        if fallbackStart < end, session.messages[fallbackStart].role != .user,
           let prompt = session.messages[..<fallbackStart].lastIndex(where: { $0.role == .user }) {
            fallbackStart = prompt
        }
        let live = session.liveReplyID
        let currentSeq = session.latestSeq

        struct SeqDeltaInfo {
            let start: Int
            let anchorID: UUID?
            let afterSeq: UInt64
            let latestSeq: UInt64
            let events: [[String: Any]]
        }

        // Resolve optional `?afterSeq=` durable monotonic cursor when polling the live tail.
        // Future/reset/deleted/overflow cursors fall back cleanly to `?afterMessageID=` or full recent page.
        let seqDeltaInfo: SeqDeltaInfo? = {
            guard let afterSeq, end == session.messages.endIndex,
                  !session.isPrivate, !session.isLocalPrivate,
                  afterSeq <= currentSeq else {
                return nil
            }
            let maxEvents = 256
            let stored = (try? StateStore.shared.sessionEvents(
                sessionID: sessionID,
                afterSeq: afterSeq,
                limit: maxEvents
            )) ?? []
            if stored.count >= maxEvents { return nil }
            if stored.contains(where: { $0.kind == "conversation_reset" || $0.kind == "sse_message_deleted" }) {
                return nil
            }
            let eventObjects: [[String: Any]] = stored.map { ev in
                var obj: [String: Any] = [
                    "seq": ev.seq,
                    "kind": ev.kind,
                    "timestamp": ev.timestamp.timeIntervalSince1970,
                ]
                if let mid = ev.messageID { obj["messageID"] = mid.uuidString }
                if let sseEvent = ev.sseEvent { obj["sseEvent"] = sseEvent }
                return obj
            }
            if afterSeq == currentSeq {
                return SeqDeltaInfo(
                    start: end,
                    anchorID: session.messages.last?.id,
                    afterSeq: afterSeq,
                    latestSeq: currentSeq,
                    events: []
                )
            }
            var touchedMessageIDs = Set(stored.compactMap(\.messageID))
            if let live { touchedMessageIDs.insert(live) }
            let earliestTouched = session.messages[..<end].firstIndex { touchedMessageIDs.contains($0.id) }
            let deltaStart = earliestTouched ?? end
            guard end - deltaStart <= RemoteHistory.pageSize else { return nil }
            let anchorID = deltaStart < end ? session.messages[deltaStart].id : session.messages.last?.id
            return SeqDeltaInfo(
                start: deltaStart,
                anchorID: anchorID,
                afterSeq: afterSeq,
                latestSeq: currentSeq,
                events: eventObjects
            )
        }()

        // Resolve optional `?afterMessageID=` delta anchor when polling the live tail (`end == endIndex`).
        // Unknown, deleted, compacted, or overly stale (> pageSize) anchors fall back cleanly to normal recent history.
        let deltaInfo: (start: Int, anchorID: UUID)? = {
            guard seqDeltaInfo == nil, let afterMessageID, end == session.messages.endIndex,
                  let anchorIndex = session.messages[..<end].lastIndex(where: { $0.id == afterMessageID }) else {
                return nil
            }
            var deltaStart = anchorIndex
            if let live, let liveIndex = session.messages[..<end].lastIndex(where: { $0.id == live }), liveIndex < deltaStart {
                deltaStart = liveIndex
            }
            guard end - deltaStart <= RemoteHistory.pageSize else { return nil }
            return (start: deltaStart, anchorID: afterMessageID)
        }()

        let activeDeltaStart = seqDeltaInfo?.start ?? deltaInfo?.start
        let candidateStart = activeDeltaStart.map { min(fallbackStart, $0) } ?? fallbackStart
        let candidates = Array(session.messages[candidateStart..<end])
        let fallbackOffset = fallbackStart - candidateStart
        let precedingIDs: [String?] = (candidateStart..<end).map { idx in
            idx > 0 ? session.messages[idx - 1].id.uuidString : nil
        }
        let tailPrecedingID = end > 0 ? session.messages[end - 1].id.uuidString : nil
        let includesCompleteExchanges = exchangeStart != nil
        let historyStartID = session.messages.first?.id.uuidString ?? "empty"
        let queued = session.queued
        let plans = session.queuePlans.mapValues(\.snapshot)
        let queuedMeta = Self.queuedMetadata(for: session)
        let home = HomeReplyView(session)
        let tags = ThreadTags.tags(in: session.messages, range: candidateStart..<end, sessionID: sessionID)
        // For every loaded page: a client updates prompts it cached from older pages too.
        let replyCounts = ThreadTags.replyCountsObject(in: session.messages, sessionID: sessionID)
        let summaries = connection.trace.usesStepSummaries
        let reasoningSummaries = connection.trace.usesReasoningSummaries
        // Full-message sizing and encoding belong off the main actor and tab-list queue.
        sendEncoded(status: status, on: connection, pool: detailWorkPool) {
            var result = summary
            result["threadReplies"] = replyCounts
            let queuedSnapshot = queued.map { prompt -> [String: Any] in
                Self.queuedPromptSnapshot(prompt, sessionID: sessionID, plan: plans[prompt.id],
                                          meta: queuedMeta[prompt.id], includeEmptyImages: true)
            }
            if let seqDelta = seqDeltaInfo {
                let deltaOffset = seqDelta.start - candidateStart
                let deltaCandidates = deltaOffset < candidates.count ? Array(candidates[deltaOffset...]) : []
                let deltaMessages = deltaCandidates.map {
                    self.messageSnapshot($0, sessionID: sessionID, liveReplyID: live, home: home, thread: tags[$0.id],
                                         stepSummaries: summaries, reasoningSummaries: reasoningSummaries)
                }
                let deltaBytes = try deltaMessages.reduce(0) {
                    try $0 + JSONSerialization.data(withJSONObject: $1).count
                }
                if deltaMessages.count <= 1 || deltaBytes <= RemoteHistory.recentPageBytes {
                    result["messages"] = deltaMessages
                    result["isDelta"] = true
                    result["afterSeq"] = seqDelta.afterSeq
                    result["latestSeq"] = seqDelta.latestSeq
                    result["events"] = seqDelta.events
                    if let anchorID = seqDelta.anchorID {
                        result["deltaAnchorID"] = anchorID.uuidString
                    }
                    result["historyStartID"] = historyStartID
                    result["hasOlderMessages"] = seqDelta.start > 0
                    if deltaOffset >= 0, deltaOffset < precedingIDs.count,
                       let previousMessageID = precedingIDs[deltaOffset] {
                        result["previousMessageID"] = previousMessageID
                    } else if deltaMessages.isEmpty, let tailPrecedingID {
                        result["previousMessageID"] = tailPrecedingID
                    }
                    result["queued"] = queuedSnapshot
                    return try JSONSerialization.data(withJSONObject: ["session": result], options: [.sortedKeys])
                }
            }
            if let deltaInfo {
                let deltaOffset = deltaInfo.start - candidateStart
                let deltaCandidates = Array(candidates[deltaOffset...])
                let deltaMessages = deltaCandidates.map {
                    self.messageSnapshot($0, sessionID: sessionID, liveReplyID: live, home: home, thread: tags[$0.id],
                                         stepSummaries: summaries, reasoningSummaries: reasoningSummaries)
                }
                let deltaBytes = try deltaMessages.reduce(0) {
                    try $0 + JSONSerialization.data(withJSONObject: $1).count
                }
                if deltaMessages.count == 1 || deltaBytes <= RemoteHistory.recentPageBytes {
                    result["messages"] = deltaMessages
                    result["isDelta"] = true
                    result["deltaAnchorID"] = deltaInfo.anchorID.uuidString
                    result["historyStartID"] = historyStartID
                    result["hasOlderMessages"] = deltaInfo.start > 0
                    if deltaOffset >= 0, deltaOffset < precedingIDs.count,
                       let previousMessageID = precedingIDs[deltaOffset] {
                        result["previousMessageID"] = previousMessageID
                    }
                    result["queued"] = queuedSnapshot
                    return try JSONSerialization.data(withJSONObject: ["session": result], options: [.sortedKeys])
                }
            }

            let fallbackCandidates = Array(candidates[fallbackOffset...])
            let fallbackPrecedingIDs = Array(precedingIDs[fallbackOffset...])
            var messages: [[String: Any]] = []
            if includesCompleteExchanges {
                messages = fallbackCandidates.map {
                    self.messageSnapshot($0, sessionID: sessionID, liveReplyID: live, home: home, thread: tags[$0.id],
                                         stepSummaries: summaries, reasoningSummaries: reasoningSummaries)
                }
                // Whole exchanges, oldest dropped first, until they fit; the newest one always stays.
                let sizes = try messages.map { try JSONSerialization.data(withJSONObject: $0).count }
                var total = sizes.reduce(0, +)
                var start = 0
                for prompt in fallbackCandidates.indices.dropFirst() where fallbackCandidates[prompt].role == .user {
                    guard total > RemoteHistory.recentPageBytes else { break }
                    total -= sizes[start..<prompt].reduce(0, +)
                    start = prompt
                }
                messages.removeFirst(start)
            } else {
                var bytes = 0
                for candidate in fallbackCandidates.suffix(RemoteHistory.pageSize).reversed() {
                    let message = self.messageSnapshot(candidate, sessionID: sessionID, liveReplyID: live,
                                                       home: home, thread: tags[candidate.id], stepSummaries: summaries,
                                                       reasoningSummaries: reasoningSummaries)
                    let size = try JSONSerialization.data(withJSONObject: message).count
                    if !messages.isEmpty, bytes + size > RemoteHistory.pageBytes { break }
                    messages.insert(message, at: 0)
                    bytes += size
                    if bytes >= RemoteHistory.pageBytes { break }
                }
                let start = fallbackCandidates.count - messages.count
                // Soft limits must not separate a response (including council bubbles) from its prompt.
                if start < fallbackCandidates.count, fallbackCandidates[start].role != .user,
                   let prompt = fallbackCandidates[..<start].lastIndex(where: { $0.role == .user }) {
                    messages = fallbackCandidates[prompt..<start].map {
                        self.messageSnapshot($0, sessionID: sessionID, liveReplyID: live, home: home,
                                             thread: tags[$0.id], stepSummaries: summaries,
                                             reasoningSummaries: reasoningSummaries)
                    } + messages
                }
            }
            result["messages"] = messages
            result["historyStartID"] = historyStartID
            result["hasOlderMessages"] = end > messages.count
            let firstCandidateIndex = fallbackCandidates.count - messages.count
            if !messages.isEmpty, firstCandidateIndex >= 0, firstCandidateIndex < fallbackPrecedingIDs.count,
               let previousMessageID = fallbackPrecedingIDs[firstCandidateIndex] {
                result["previousMessageID"] = previousMessageID
            }
            result["queued"] = queuedSnapshot
            return try JSONSerialization.data(withJSONObject: ["session": result], options: [.sortedKeys])
        }
    }

    struct QueuedItemMetadata: Sendable {
        let handoffID: String?
        let handoffSummary: String?
        let mergedCount: Int?
        let batchedWithCount: Int?
    }

    @MainActor
    static func queuedMetadata(for session: ChatSession) -> [UUID: QueuedItemMetadata] {
        let batchIDs: Set<UUID>
        let batchCount: Int
        if let group = session.groupingPlan?.group, group.count >= 2 {
            batchIDs = Set(group.map(\.id))
            batchCount = group.count
        } else {
            batchIDs = []
            batchCount = 0
        }
        var out: [UUID: QueuedItemMetadata] = [:]
        for prompt in session.queued {
            let handoff = CantripHomeDelegations.shared.queuedDelegation(inTab: session.id, for: prompt)
            let mergedFrom = handoff?.mergedFromIDs?.count ?? 0
            let mergedCount: Int? = mergedFrom > 0 ? (mergedFrom + 1) : Self.inferredMergedCount(from: prompt.text)
            let batched: Int? = batchIDs.contains(prompt.id) ? batchCount : nil
            if handoff != nil || mergedCount != nil || batched != nil {
                out[prompt.id] = QueuedItemMetadata(
                    handoffID: handoff?.id.uuidString,
                    handoffSummary: handoff?.summary,
                    mergedCount: mergedCount,
                    batchedWithCount: batched
                )
            }
        }
        return out
    }

    private nonisolated static func inferredMergedCount(from text: String) -> Int? {
        guard let range = text.range(of: #"merged from (\d+) queued items"#, options: .regularExpression),
              let digits = text[range].split(separator: " ").dropFirst(2).first,
              let count = Int(digits), count >= 2 else { return nil }
        return count
    }

    nonisolated static func queuedPromptSnapshot(
        _ prompt: QueuedPrompt,
        sessionID: UUID,
        plan: [String: Any]?,
        meta: QueuedItemMetadata?,
        includeEmptyImages: Bool
    ) -> [String: Any] {
        let presentation = RemoteImageAttachments.presentation(prompt.text, sessionID: sessionID)
        var object: [String: Any] = [
            "id": prompt.id.uuidString,
            "text": prompt.text,
        ]
        if includeEmptyImages {
            object["displayText"] = TabMentions.plain(presentation.text)
            object["images"] = presentation.imageIDs.map { ["id": $0] }
        } else if presentation.replacesText {
            object["displayText"] = TabMentions.plain(presentation.text)
            object["images"] = presentation.imageIDs.map { ["id": $0] }
        } else if TabMentions.plain(prompt.text) != prompt.text {
            object["displayText"] = TabMentions.plain(prompt.text)
        }
        object["plan"] = plan
        if let handoffID = meta?.handoffID { object["handoffID"] = handoffID }
        if let handoffSummary = meta?.handoffSummary, !handoffSummary.isEmpty {
            object["handoffSummary"] = handoffSummary
        }
        if let mergedCount = meta?.mergedCount, mergedCount >= 2 {
            object["mergedCount"] = mergedCount
        }
        if let batchedWithCount = meta?.batchedWithCount, batchedWithCount >= 2 {
            object["batchedWithCount"] = batchedWithCount
        }
        let deps = ChatSession.extractDependencies(from: [prompt.text])
        if !deps.isEmpty { object["dependsOn"] = deps }
        if let wait = prompt.waitNotice {
            object["isWaitNotice"] = true
            if !wait.title.isEmpty { object["waitNoticeTitle"] = wait.title }
        }
        return object
    }

    /// Concise 1-line summary of the active/interrupted prompt with handoff boilerplate stripped.
    private nonisolated static func concisePromptSummary(_ text: String) -> String? {
        let plain = TabMentions.plain(text).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !plain.isEmpty else { return nil }
        if let notice = AutomatedNotice.parse(plain) {
            let line = TabInsight.oneLine(notice.compactPreview, 120)
            return line.isEmpty ? nil : line
        }
        let paragraphs = plain.components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        var body = paragraphs.first(where: { !$0.hasPrefix("(Handed off by") }) ?? plain
        if body.hasPrefix("Goal:") {
            body = String(body.dropFirst("Goal:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let line = TabInsight.oneLine(body, 120)
        return line.isEmpty ? nil : line
    }

    func serveMemory(_ request: HTTPRequest, directory: URL, enabled: Bool,
                             on connection: RemoteRequestConnection) {
        let memory = RemoteMemory(directory: directory)
        connection.trace.enter(.encodeWait)
        memoryQueue.async {
            connection.trace.enter(.encode)
            do {
                let data: Data
                if request.path == "/api/v1/memory" {
                    data = try JSONEncoder().encode(memory.catalog(
                        enabled: enabled, query: request.query("q") ?? "", after: request.query("after")
                    ))
                } else {
                    guard let id = request.query("id"),
                          let offset = Int(request.query("offset") ?? "0") else {
                        throw RemoteMemoryError(status: 400, message: "Invalid memory file or page.")
                    }
                    data = try JSONEncoder().encode(memory.document(
                        id: id, offset: offset, revision: request.query("revision")
                    ))
                }
                self.send(status: 200, contentType: "application/json; charset=utf-8", body: data, on: connection)
            } catch let error as RemoteMemoryError {
                self.sendError(error.status, error.message, on: connection)
            } catch {
                self.requestLog("remote-memory: id=\(connection.trace.id) error=\(error.localizedDescription)")
                self.sendError(500, "Could not read Cantrip memory. Check file access on the Mac.", on: connection)
            }
        }
    }

    // MARK: - MCP App views

    @MainActor
    func handleMCPApp(_ request: HTTPRequest, json: [String: Any]?, session: ChatSession,
                              appID: String, action: String?, on connection: RemoteRequestConnection) {
        guard AppSettings.shared.copilotMCPApps else {
            sendError(404, "Interactive MCP App views are turned off on the Mac.", on: connection)
            return
        }
        guard let app = session.messages.lazy.flatMap(\.apps).last(where: { $0.id == appID }) else {
            sendError(404, "This view is no longer in the conversation.", on: connection)
            return
        }
        switch (request.method, action) {
        case ("GET", nil):
            sendEncoded(on: connection) { try JSONEncoder().encode(app) }
        case ("POST", "view"):
            let now = Date()
            mcpAppViewTokens = mcpAppViewTokens.filter { $0.value.expires > now }
            guard mcpAppViewTokens.count < 64 else {
                sendError(409, "Too many views are loading. Try again shortly.", on: connection)
                return
            }
            var bytes = [UInt8](repeating: 0, count: 24)
            guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
                sendError(500, "Could not create a view address.", on: connection)
                return
            }
            let token = bytes.map { String(format: "%02x", $0) }.joined()
            mcpAppViewTokens[token] = (session.id, app.id, now.addingTimeInterval(60))
            sendJSON(["url": "/mcp-app/\(token)"], on: connection)
        case ("POST", "request"):
            guard request.body.count <= 256 * 1024, let json, Set(json.keys).isSubset(of: ["method", "params"]),
                  let method = json["method"] as? String,
                  ["tools/call", "tools/list", "resources/read"].contains(method),
                  json["params"] == nil || json["params"] is [String: Any] else {
                sendError(400, "Provide method tools/call, tools/list or resources/read, and params as an object.", on: connection)
                return
            }
            session.mcpAppRequest(app, method: method, params: json["params"] as? [String: Any] ?? [:]) { [weak self] result in
                switch result {
                case .success(let value): self?.sendJSON(["result": value], on: connection)
                case .failure(let error): self?.sendError(502, error.localizedDescription, on: connection)
                }
            }
        case ("POST", "message"):
            guard request.body.count <= 16 * 1024, let json, Set(json.keys) == ["text"],
                  let raw = json["text"] as? String else {
                sendError(400, "Provide the approved message text.", on: connection)
                return
            }
            let text = MCPAppHost.messageText(raw)
            guard !text.isEmpty else {
                sendError(400, "The message is empty.", on: connection)
                return
            }
            session.submitMCPAppMessage(text, from: app)
            sendJSON(["accepted": true, "text": text], on: connection)
        case ("POST", "context"):
            guard request.body.count <= 16 * 1024, let json, Set(json.keys) == ["text"],
                  json["text"] is String || json["text"] is NSNull else {
                sendError(400, "Provide text as a string, or null to clear it.", on: connection)
                return
            }
            let text = (json["text"] as? String).map { String($0.prefix(8_000)) }
            session.setMCPAppContext(app, text: text?.isEmpty == false ? text : nil)
            sendJSON(["accepted": true], on: connection)
        case (_, nil), (_, "view"), (_, "request"), (_, "message"), (_, "context"):
            sendError(405, "method not allowed", on: connection)
        default:
            sendError(404, "not found", on: connection)
        }
    }

    @MainActor
    func serveMCPAppView(_ token: String, on connection: RemoteRequestConnection) {
        guard token.count == 48, let entry = mcpAppViewTokens.removeValue(forKey: token),
              entry.expires > Date(), AppSettings.shared.copilotMCPApps,
              let session = manager?.managedSession(id: entry.sessionID), !session.isPrivate,
              let app = session.messages.lazy.flatMap(\.apps).last(where: { $0.id == entry.appID }) else {
            sendError(404, "This view address expired. Reload the conversation.", on: connection)
            return
        }
        // The sandbox directive keeps the view on an opaque origin even when
        // opened directly, so it can never read the Remote page's pairing token.
        send(status: 200, contentType: "text/html; charset=utf-8",
             body: Data(MCPAppDocument.viewHTML(app).utf8),
             contentSecurityPolicy: app.csp.policy + "; frame-ancestors 'self'; sandbox allow-scripts allow-forms",
             on: connection)
    }

}
