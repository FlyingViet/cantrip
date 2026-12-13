import Foundation

extension RemoteControlServer {
    /// Handles:
    /// - `GET  /api/v1/github/builds` (standard `GitHubBuildSnapshot` + additive `autoHeal` payload)
    /// - `POST /api/v1/github/builds/fix` (`{"itemID": "...", "sessionID"?: "..."}`)
    /// - `POST /api/v1/github/builds/dismiss` (`{"itemID": "..."}`)
    /// - `POST /api/v1/github/builds/settings` (`{"autoQueuePRBranches": true|false}`)
    @MainActor
    func handleGitHubBuildsAndAutoHeal(
        _ request: HTTPRequest,
        json: [String: Any]?,
        on connection: RemoteRequestConnection
    ) {
        if request.path == "/api/v1/github/builds" {
            guard request.method == "GET" else {
                sendError(405, "method not allowed", on: connection)
                return
            }
            Task { @MainActor in
                let buildSnapshot = await buildMonitor.snapshot()
                let autoHeal = GitHubAutoHealCoordinator.shared.snapshot()
                struct CombinedResponse: Encodable {
                    let repositories: [GitHubBuildRepository]
                    let isRefreshing: Bool
                    let error: String?
                    let autoHeal: GitHubAutoHealSnapshot
                }
                let combined = CombinedResponse(
                    repositories: buildSnapshot.repositories,
                    isRefreshing: buildSnapshot.isRefreshing,
                    error: buildSnapshot.error,
                    autoHeal: autoHeal
                )
                sendEncoded(on: connection) { try JSONEncoder().encode(combined) }
            }
            return
        }

        if request.path == "/api/v1/github/builds/fix" {
            guard request.method == "POST" else {
                sendError(405, "method not allowed", on: connection)
                return
            }
            guard request.body.count <= 2_048 else {
                sendError(413, "Request body too large.", on: connection)
                return
            }
            guard let json,
                  Set(json.keys).isSubset(of: ["itemID", "sessionID"]),
                  let itemID = (json["itemID"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  GitHubAutoHealLedger.isValidItemID(itemID) else {
                sendError(400, "Provide a valid itemID (string) and optional sessionID (UUID).", on: connection)
                return
            }
            let explicitSessionID: UUID?
            if json.keys.contains("sessionID") {
                if json["sessionID"] is NSNull {
                    explicitSessionID = nil
                } else if let rawSession = json["sessionID"] as? String,
                          !rawSession.isEmpty,
                          let parsed = UUID(uuidString: rawSession) {
                    explicitSessionID = parsed
                } else {
                    sendError(400, "Invalid sessionID: must be a valid UUID string or omitted.", on: connection)
                    return
                }
            } else {
                explicitSessionID = nil
            }
            do {
                let result = try GitHubAutoHealCoordinator.shared.fixInTab(
                    itemID: itemID,
                    explicitSessionID: explicitSessionID
                )
                sendEncoded(status: 202, on: connection) { try JSONEncoder().encode(result) }
            } catch let err as CantripHomeError {
                sendError(err.status, err.message, on: connection)
            } catch {
                sendError(500, "Could not queue CI/PR fix: \(error.localizedDescription)", on: connection)
            }
            return
        }

        if request.path == "/api/v1/github/builds/dismiss" {
            guard request.method == "POST" else {
                sendError(405, "method not allowed", on: connection)
                return
            }
            guard request.body.count <= 1_024 else {
                sendError(413, "Request body too large.", on: connection)
                return
            }
            guard let json,
                  Set(json.keys) == ["itemID"],
                  let itemID = (json["itemID"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  GitHubAutoHealLedger.isValidItemID(itemID) else {
                sendError(400, "Provide a valid itemID (string).", on: connection)
                return
            }
            do {
                try GitHubAutoHealCoordinator.shared.dismiss(itemID: itemID)
                let updated = GitHubAutoHealCoordinator.shared.snapshot(triggerRefreshIfStale: false)
                sendEncoded(on: connection) { try JSONEncoder().encode(updated) }
            } catch let err as CantripHomeError {
                sendError(err.status, err.message, on: connection)
            } catch {
                sendError(500, "Could not dismiss CI/PR item.", on: connection)
            }
            return
        }

        if request.path == "/api/v1/github/builds/settings" {
            guard request.method == "POST" else {
                sendError(405, "method not allowed", on: connection)
                return
            }
            guard request.body.count <= 512 else {
                sendError(413, "Request body too large.", on: connection)
                return
            }
            guard let json,
                  Set(json.keys) == ["autoQueuePRBranches"],
                  let rawAuto = json["autoQueuePRBranches"] as? NSNumber,
                  CFGetTypeID(rawAuto) == CFBooleanGetTypeID() else {
                sendError(400, "Provide autoQueuePRBranches (boolean).", on: connection)
                return
            }
            GitHubAutoHealCoordinator.shared.setAutoQueuePRBranches(rawAuto.boolValue)
            let updated = GitHubAutoHealCoordinator.shared.snapshot(triggerRefreshIfStale: false)
            sendEncoded(on: connection) { try JSONEncoder().encode(updated) }
            return
        }

        sendError(404, "not found", on: connection)
    }

    /// Handles `POST /api/v1/sessions/{id}/gate/run` for explicit main-tab verification runs.
    @MainActor
    func handleSessionMainTabGate(
        _ request: HTTPRequest,
        session: ChatSession,
        subpath: [Substring],
        on connection: RemoteRequestConnection
    ) {
        if subpath.count == 2, request.method == "GET" {
            sendJSON(["gate": session.mainTabGateSnapshot.json], on: connection)
            return
        }
        guard subpath.count == 3, subpath[2] == "run", request.method == "POST" else {
            sendError(405, "method not allowed", on: connection)
            return
        }
        guard session.isMainCodingTabForGate else {
            sendError(409, "Post-turn verification gates are only available on main coding Project Tabs.", on: connection)
            return
        }
        Task { @MainActor in
            let snap = await session.runMainTabGateNow()
            sendJSON(["gate": snap.json], on: connection)
        }
    }
}
